import Foundation
import Security
import CommonCrypto

// MARK: - 网易云音乐：扫码登录（unikey）
//
// 流程（只学接口与流程，不抄任何第三方代码）：
//   取码  POST https://music.163.com/eapi/login/qrcode/unikey（type 3）
//   轮询  POST https://music.163.com/eapi/login/qrcode/client/login（1.2s 一轮）
//         状态 800 过期 / 801 等待 / 802 已扫（带昵称）/ 803 成功
//         803 时响应 Set-Cookie 由本类吸收进 Keychain（绝不写明文 cookies.json）
//   画像  weapi POST /w/nuser/account/get（昵称 / 头像 / vipType）
//   续期  eapi /login/token/refresh，每天最多一次（Coda 同款口径）
// eapi 加密：AES-128-ECB（key "e82ckenh8dichen8"），明文 = 路径 + 分隔符 + JSON + 分隔符 + MD5 摘要。
// weapi 加密：双层 AES-128-CBC + RSA 原始加密（固定公钥，标准 NeteaseCrypto 做法）。

@MainActor
final class NeteaseAuth: ObservableObject, QRLoginFlow {
    let platform: Platform = .netease
    var scanHint: String { "请用网易云音乐 App 扫码登录（单设备：截图二维码，到 App 扫一扫里选相册识别）" }
    var pollInterval: TimeInterval { 2 }

    private(set) var qrContent: String?
    private(set) var qrImageData: Data? = nil

    private var unikey: String?
    private var cookieJar: [String: String] = [:]
    /// 易盾反作弊 token（X-antiCheatToken）：不带它扫码轮询会被上游
    /// 风控回 8821「请切换其他登录方式或升级新版本再试」（Lizi 实测，
    /// 取码/轮询两条都要带）。取不到时不带头继续，不阻塞流程。
    private var antiCheatToken: String?
    /// 连续 8821 次数：先刷新 token 重试几轮，不一回就判死。
    private var consecutive8821 = 0
    /// 上一轮轮询 code（只在变化时记日志，避免每 2s 刷屏）
    private var lastPollCode: Int?
    private var csrf: String { cookieJar["__csrf"] ?? "" }
    private var cancelled = false

    struct Credential: Codable {
        var cookies: [String: String]
        var userId: String
        var nickname: String
        var avatarURL: String
        var vipLabel: String?
        var lastTokenRefreshDay: String  // yyyy-MM-dd，token/refresh 每日一次
        var savedAt: TimeInterval
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        cancelled = false
        // 重新登录先清罐：旧 MUSIC_U 留在罐里会让 803 误判、画像读到旧会话
        cookieJar = [:]
        unikey = nil
        consecutive8821 = 0
        lastPollCode = nil
        antiCheatToken = await Self.fetchAntiCheatToken()
        AppLog.info("登录-网易", "取码开始 反作弊token=\(antiCheatToken == nil ? "未取到(不带头继续)" : "已取到")")
        let (obj, setCookies) = try await eapiRequest(path: "/login/qrcode/unikey", payload: ["type": 3], checkToken: true)
        // 取码下发的 NMTID 等匿名 cookie 必须收进罐、轮询带上，
        // 丢了它上游认不出匿名会话（旧写法直接丢弃）。
        AuthHTTP.mergeSetCookies(setCookies, into: &cookieJar)
        guard let key = jsonStr(jsonDict(obj["data"]), "unikey").nilIfEmpty
                ?? jsonStr(obj, "unikey").nilIfEmpty else {
            AppLog.error("登录-网易", "取码失败：回包无 unikey code=\(jsonInt(obj, "code"))")
            throw AuthError.invalidResponse("取二维码失败：上游未返回 unikey")
        }
        AppLog.info("登录-网易", "取码成功 code=\(jsonInt(obj, "code")) unikey长度=\(key.count) 匿名cookie数=\(cookieJar.count)")
        unikey = key
        qrContent = "https://music.163.com/login?codekey=\(key)"
    }

    func pollOnce() async throws -> QRLoginState {
        guard let key = unikey else { throw AuthError.invalidResponse("二维码未生成") }
        let (obj, setCookies) = try await eapiRequest(
            path: "/login/qrcode/client/login",
            payload: ["key": key, "type": 3],
            checkToken: true
        )
        AuthHTTP.mergeSetCookies(setCookies, into: &cookieJar)
        if jsonInt(obj, "code") != 8821 { consecutive8821 = 0 }
        if lastPollCode != jsonInt(obj, "code") {
            lastPollCode = jsonInt(obj, "code")
            AppLog.info("登录-网易", "轮询状态码变化 code=\(jsonInt(obj, "code"))（800过期/801等待/802已扫/803成功/8821风控）")
        }
        switch jsonInt(obj, "code") {
        case 8821:
            // 风控拦截：刷新反作弊 token 后继续轮询几轮再判死，
            // 不一回 8821 就报登录失败。
            consecutive8821 += 1
            AppLog.warn("登录-网易", "轮询被风控 8821 连续=\(consecutive8821)/5，刷新反作弊token重试")
            if consecutive8821 <= 5 {
                antiCheatToken = await Self.fetchAntiCheatToken()
                return .waiting
            }
            AppLog.error("登录-网易", "轮询连续 8821 超过 5 次判死")
            return .failed("扫码状态异常（code 8821），请重新获取二维码")
        case 800: return .expired
        case 801: return .waiting
        case 802:
            let nickname = jsonStr(jsonDict(obj["data"]), "nickname")
                .nilIfEmpty ?? jsonStr(obj, "nickname").nilIfEmpty
            return .scanned(nickname: nickname)
        case 803:
            // 成功：Set-Cookie 已吸收；个别响应不下 Set-Cookie、只在响应体
            // cookie 字段里给整串，兜底解析一遍再判 MUSIC_U
            if cookieJar["MUSIC_U"] == nil {
                for holder in [obj, jsonDict(obj["data"])] {
                    let bodyCookie = jsonStr(holder, "cookie")
                    if !bodyCookie.isEmpty {
                        for (k, v) in AuthHTTP.parseCookieHeader(bodyCookie) {
                            cookieJar[k] = v
                        }
                    }
                }
            }
            guard cookieJar["MUSIC_U"] != nil else {
                AppLog.error("登录-网易", "轮询 803 但罐里无 MUSIC_U（cookie键=\(cookieJar.keys.sorted().joined(separator: ","))）")
                return .failed("扫码成功但未拿到登录 Cookie，请重新扫码")
            }
            AppLog.info("登录-网易", "扫码确认成功，已拿到 MUSIC_U（长度=\(cookieJar["MUSIC_U"]?.count ?? 0)）cookie键数=\(cookieJar.count)")
            return .confirmed
        default:
            AppLog.error("登录-网易", "轮询未知状态码 code=\(jsonInt(obj, "code"))")
            return .failed("扫码状态异常（code \(jsonInt(obj, "code"))）")
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        // 先落盘 MUSIC_U 再取画像：803 已授权，画像接口抖动不能让
        // 整单失败、凭证丢失（Lizi 同口径）。画像失败用占位昵称，
        // 下次启动恢复时再补。
        var credential = Credential(
            cookies: cookieJar,
            userId: "",
            nickname: "网易云用户",
            avatarURL: "",
            vipLabel: nil,
            lastTokenRefreshDay: "",
            savedAt: Date().timeIntervalSince1970
        )
        guard ColderKeychain.save(credential, for: .netease) else {
            AppLog.error("登录-网易", "凭证首次落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
            throw AuthError.invalidResponse("登录凭证保存失败（Keychain \(ColderKeychain.lastSaveStatus)），请重新扫码")
        }
        AppLog.info("登录-网易", "凭证已落盘，开始取画像")
        // 强制用本次扫码的 cookieJar 快照，绝不让 Keychain 旧凭证覆盖
        let profile: Profile
        do {
            profile = try await fetchProfile(useCurrentJar: true)
        } catch {
            AppLog.warn("登录-网易", "画像获取失败（凭证已落盘，用占位昵称）：\(AppLog.scrub(error.localizedDescription))")
            profile = Profile(userId: "", nickname: "网易云用户", avatarURL: nil, vipLabel: nil)
        }
        credential.userId = profile.userId
        credential.nickname = profile.nickname
        credential.avatarURL = profile.avatarURL?.absoluteString ?? ""
        credential.vipLabel = profile.vipLabel
        credential.cookies = cookieJar
        if !ColderKeychain.save(credential, for: .netease) {
            AppLog.warn("登录-网易", "画像回写落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)（首次凭证已落盘，不判登录失败）")
        }
        AppLog.info("登录-网易", "登录完成 昵称=\(profile.nickname) vip=\(profile.vipLabel ?? "无/未知")")
        let account = AuthStore.Account(
            platform: .netease,
            nickname: profile.nickname,
            avatarURL: profile.avatarURL,
            vipLabel: profile.vipLabel
        )
        auth.setAccount(account)
        return account
    }

    func cancel() {
        cancelled = true
        unikey = nil
        qrContent = nil
    }

    func logout(auth: AuthStore) {
        // 隔离请求撤销服务端会话，失败也不阻塞本地登出。
        // CredentialBridge 新建的实例 cookieJar 是空的，必须从 Keychain
        // 读已存凭证带上再发，否则 /logout 是匿名请求、撤不掉会话。
        let saved: Credential? = ColderKeychain.load(Credential.self, for: .netease)
        let jar = saved?.cookies ?? cookieJar
        if !jar.isEmpty {
            Task {
                _ = try? await eapiRequest(path: "/logout", payload: [:], cookies: jar)
            }
        }
        cookieJar = [:]
        AppLog.info("登录-网易", "退出登录（服务端撤销尽力而为，本地清凭证）")
        ColderKeychain.delete(for: .netease)
        auth.logout(.netease)
    }

    // MARK: 画像 / 续期（供总协调的刷新入口调用）

    struct Profile {
        var userId: String
        var nickname: String
        var avatarURL: URL?
        var vipLabel: String?
    }

    /// weapi /w/nuser/account/get 取画像。
    /// useCurrentJar=true（finishLogin 路径）：强制用当前 cookieJar 快照，
    /// 不读 Keychain——重登时旧凭证会覆盖本次扫码的新 Cookie。
    /// 否则优先 Keychain 已存凭证，罐里有现成会话时用罐里的。
    func fetchProfile(useCurrentJar: Bool = false) async throws -> Profile {
        if useCurrentJar {
            guard !cookieJar.isEmpty else {
                throw AuthError.invalidResponse("没有网易登录凭证")
            }
        } else if let saved: Credential = ColderKeychain.load(Credential.self, for: .netease) {
            cookieJar = saved.cookies
        } else if cookieJar.isEmpty {
            throw AuthError.invalidResponse("没有网易登录凭证")
        }
        // 路径必须是 /weapi/w/nuser/account/get（同 API 侧 NeteaseAPI）；
        // 旧写法拼成 /weapi/api/nuser/account/get 实测 404
        let (obj, setCookies) = try await weapiRequest(
            path: "/w/nuser/account/get", payload: ["csrf_token": csrf])
        AuthHTTP.mergeSetCookies(setCookies, into: &cookieJar)
        let data = jsonDict(obj["data"])
        // profile 可能在顶层、也可能在 data 里，两处都认
        var profile = jsonDict(obj["profile"])
        if profile.isEmpty { profile = jsonDict(data["profile"]) }
        let nickname = jsonStr(profile, "nickname")
        guard !nickname.isEmpty else {
            AppLog.warn("登录-网易", "画像回包缺昵称 code=\(jsonInt(obj, "code"))（登录可能已失效）")
            throw AuthError.invalidResponse("网易画像返回缺昵称（登录可能已失效）")
        }
        let userId = jsonStr(profile, "userId")
        let avatar = jsonStr(profile, "avatarUrl")
        let vipType = jsonInt(profile, "vipType")
        // vipInfo 的 expireTime 参与判定：过期不算 VIP（Coda 同款口径）
        var vipInfo = jsonDict(data["vipInfo"])
        if vipInfo.isEmpty { vipInfo = jsonDict(obj["vipInfo"]) }
        let vipExpire = jsonDouble(vipInfo, "expireTime")
        let vipActive = vipExpire <= 0 || vipExpire > Date().timeIntervalSince1970 * 1000
        let vipLabel: String? = {
            guard vipActive else { return nil }
            if vipType >= 10 { return "SVIP" }
            if vipType > 0 { return "VIP" }
            return nil
        }()
        AppLog.info("登录-网易", "画像成功 昵称=\(nickname) vipType=\(vipType) vip=\(vipLabel ?? "无") 有头像=\(!avatar.isEmpty)")
        return Profile(
            userId: userId,
            nickname: nickname,
            avatarURL: URL(string: avatar),
            vipLabel: vipLabel
        )
    }

    /// token/refresh：每天最多一次。返回 true 表示已刷新并写回 Keychain。
    @discardableResult
    func refreshTokenIfNeeded() async throws -> Bool {
        guard var saved: Credential = ColderKeychain.load(Credential.self, for: .netease) else {
            return false
        }
        let today = Self.dayString(Date())
        guard saved.lastTokenRefreshDay != today else { return false }
        cookieJar = saved.cookies
        let (_, setCookies) = try await eapiRequest(path: "/login/token/refresh", payload: [:])
        AuthHTTP.mergeSetCookies(setCookies, into: &cookieJar)
        saved.cookies = cookieJar
        saved.lastTokenRefreshDay = today
        // 写失败不算刷新成功（下次启动还会再试）
        let savedOK = ColderKeychain.save(saved, for: .netease)
        AppLog.info("登录-网易", "token 每日续期完成 落盘=\(savedOK)")
        return savedOK
    }

    /// 续期循环：启动即查一次，之后每 30 分钟查一次（同 QQ 节奏）；
    /// refreshTokenIfNeeded 内部有每日一次的闸，不会频繁打上游。
    static func startRenewalLoop() async {
        while !Task.isCancelled {
            _ = try? await NeteaseAuth().refreshTokenIfNeeded()
            try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
        }
    }

    /// 启动时恢复已存会话（只恢复 Cookie，不自动判登录；画像由调用方另行校验）
    func restoreSession() {
        if let saved: Credential = ColderKeychain.load(Credential.self, for: .netease) {
            cookieJar = saved.cookies
        }
    }

    // MARK: 内部请求

    private func eapiRequest(path: String, payload: [String: Any],
                             cookies: [String: String]? = nil,
                             checkToken: Bool = false) async throws -> (obj: [String: Any], setCookies: [String]) {
        let apiPath = path.hasPrefix("/api") ? path : "/api" + path
        // 显式传 cookies 时（登出）csrf 也从那份罐里取，不读实例罐
        let effectiveCsrf = cookies?["__csrf"] ?? csrf
        guard let params = NetEaseCrypto.eapi(apiPath: apiPath, object: payload, csrf: effectiveCsrf) else {
            throw AuthError.invalidResponse("eapi 加密失败")
        }
        guard let url = URL(string: "https://music.163.com/eapi\(path)") else {
            throw AuthError.invalidResponse("请求地址构造失败")
        }
        var headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "Origin": "https://music.163.com",
            // PC 客户端 UA（与 eapi header 的 os=pc/appver 一致；
            // 用浏览器 UA 与客户端 header 对不上会被风控）。
            "User-Agent": Self.desktopUA,
        ]
        // Cookie 头恒带：罐里的 + 设备指纹 cookie（_ntes_nuid 等匿名身份，
        // 上游风控按它认匿名会话；首次生成后持久化，不随请求变化）。
        var jar = Self.deviceCookies()
        for (k, v) in (cookies ?? cookieJar) { jar[k] = v }
        headers["Cookie"] = AuthHTTP.cookieHeader(jar)
        if checkToken, let token = antiCheatToken, !token.isEmpty {
            headers["X-antiCheatToken"] = token
        }
        return try await AuthHTTP.json(url: url, method: "POST", headers: headers,
                                       body: AuthHTTP.formBody([("params", params)]))
    }

    private func weapiRequest(path: String, payload: [String: Any]) async throws -> (obj: [String: Any], setCookies: [String]) {
        // 同 API 侧 NeteaseAPI.weapiRequest：payload 里补 csrf_token，
        // URL 是 /weapi + path 原样（不再拼 /api 前缀）
        var obj = payload
        if obj["csrf_token"] == nil { obj["csrf_token"] = csrf }
        guard let enc = NetEaseCrypto.weapi(obj) else {
            throw AuthError.invalidResponse("weapi 加密失败")
        }
        guard let url = URL(string: "https://music.163.com/weapi\(path)") else {
            throw AuthError.invalidResponse("请求地址构造失败")
        }
        var headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "Origin": "https://music.163.com",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
        ]
        if !cookieJar.isEmpty { headers["Cookie"] = AuthHTTP.cookieHeader(cookieJar) }
        return try await AuthHTTP.json(url: url, method: "POST", headers: headers,
                                       body: AuthHTTP.formBody([("params", enc.params), ("encSecKey", enc.encSecKey), ("csrf_token", csrf)]))
    }

    nonisolated static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.17.204416"

    /// 易盾反作弊 token v3：GET ac.dun.163yun.com/v3/b，解析 null([200,ts,"TOKEN"])。
    /// 取不到返回 nil，调用方不带头继续。
    private static func fetchAntiCheatToken() async -> String? {
        guard let url = URL(string: "https://ac.dun.163yun.com/v3/b?pn=YD00000558929251") else { return nil }
        do {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "GET"
            let (data, _) = try await AuthHTTP.session.data(for: req)
            let text = String(data: data, encoding: .utf8) ?? ""
            if let range = text.range(of: #"null\(\[200,\d+,"([^"]+)"\]\)"#, options: .regularExpression) {
                let m = String(text[range])
                if let first = m.firstIndex(of: "\""), let last = m.lastIndex(of: "\""), first != last {
                    return String(m[m.index(after: first)..<last])
                }
            }
        } catch { /* 取不到就不带头 */ }
        return nil
    }

    /// 设备指纹 cookie：首次生成存 UserDefaults（不是账号凭证），之后沿用。
    nonisolated static func deviceCookies() -> [String: String] {
        let key = "colder.netease.deviceCookies"
        if let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: String],
           !saved.isEmpty {
            return saved
        }
        let nuid = randomHex(32)
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        let info: [String: String] = [
            "os": "pc",
            "osver": "Microsoft-Windows-10-Professional-build-19045-64bit",
            "appver": "3.1.17.204416",
            "versioncode": "140",
            "mobilename": "",
            "resolution": "1920x1080",
            "channel": "netease",
            "deviceId": UUID().uuidString.uppercased(),
            "_ntes_nuid": nuid,
            "_ntes_nnid": "\(nuid),\(nowMs)",
            "WNMCID": "\(randomLetters(6)).\(nowMs).01.0",
            "WEVNSM": "1.0.0",
            "__remember_me": "true",
            "ntes_kaola_ad": "1",
        ]
        UserDefaults.standard.set(info, forKey: key)
        return info
    }

    nonisolated private static func randomHex(_ n: Int) -> String {
        String((0..<n).map { _ in "0123456789abcdef".randomElement()! })
    }

    nonisolated private static func randomLetters(_ n: Int) -> String {
        String((0..<n).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
    }

    private static func dayString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }
}

// MARK: - 网易 eapi / weapi 加密（标准算法实现，不抄任何第三方代码）

enum NetEaseCrypto {
    private static let presetKey = "0CoJUm6Qyw8W8jud"
    private static let iv = "0102030405060708"
    private static let pubKeyHex = "010001"
    private static let modulusHex = "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"
    private static let eapiKey = "e82ckenh8dichen8"
    private static let eapiSep = "-36cd479b6b5-"
    /// 固定设备 id（网易把进程内随机 id 当不可信客户端）
    private static let deviceId = "kumone"

    private static let base62 = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    static func randomKey() -> String {
        (0..<16).map { _ in String(base62[Int.random(in: 0..<62)]) }.joined()
    }

    // MARK: AES

    private static func aesEncrypt(_ data: Data, key: Data, iv: Data?, mode: CCOptions) -> Data? {
        var outLen = 0
        let outCapacity = data.count + kCCBlockSizeAES128
        var out = Data(count: outCapacity)
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    if let iv {
                        return iv.withUnsafeBytes { ivPtr in
                            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), mode,
                                    keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                    dataPtr.baseAddress, data.count,
                                    outPtr.baseAddress, outCapacity, &outLen)
                        }
                    }
                    return CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), mode,
                                   keyPtr.baseAddress, key.count, nil,
                                   dataPtr.baseAddress, data.count,
                                   outPtr.baseAddress, outCapacity, &outLen)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out
    }

    /// AES-128-CBC + PKCS7，返回 base64
    static func aesCBC(_ text: String, key: String) -> String? {
        guard let data = text.data(using: .utf8),
              let keyData = key.data(using: .utf8),
              let ivData = iv.data(using: .utf8),
              let enc = aesEncrypt(data, key: keyData, iv: ivData, mode: CCOptions(kCCOptionPKCS7Padding)) else { return nil }
        return enc.base64EncodedString()
    }

    /// AES-128-ECB + PKCS7，返回大写 hex
    static func aesECBHex(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let keyData = eapiKey.data(using: .utf8),
              let enc = aesEncrypt(data, key: keyData, iv: nil, mode: CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)) else { return nil }
        return enc.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: weapi / eapi

    /// weapi：{ params, encSecKey }
    static func weapi(_ object: [String: Any]) -> (params: String, encSecKey: String)? {
        guard let json = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: json, encoding: .utf8) else { return nil }
        let key = randomKey()
        guard let step1 = aesCBC(text, key: presetKey),
              let params = aesCBC(step1, key: key),
              let encSecKey = rsaEncrypt(key) else { return nil }
        return (params, encSecKey)
    }

    /// eapi：明文 = 路径 + 分隔符 + JSON（含 header）+ 分隔符 + MD5 摘要，AES-128-ECB 后大写 hex
    static func eapi(apiPath: String, object: [String: Any], csrf: String = "") -> String? {
        var merged = object
        merged["header"] = eapiHeader(csrf: csrf)
        guard let json = try? JSONSerialization.data(withJSONObject: merged),
              let text = String(data: json, encoding: .utf8) else { return nil }
        let digest = MD5.hex("nobody" + apiPath + "use" + text + "md5forencrypt")
        let plain = apiPath + eapiSep + text + eapiSep + digest
        return aesECBHex(plain)
    }

    private static func eapiHeader(csrf: String = "") -> [String: Any] {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        return [
            "osver": "Microsoft-Windows-10-Professional-build-19045-64bit",
            "deviceId": deviceId,
            "appver": "3.1.17.204416",
            "versioncode": "140",
            "mobilename": "",
            "buildver": String(nowMs / 1000),
            "resolution": "1920x1080",
            "__csrf": csrf,
            "os": "pc",
            "channel": "netease",
            "requestId": "\(nowMs)_\(String(format: "%04d", Int.random(in: 0..<1000)))",
        ]
    }

    // MARK: RSA 原始加密（m^e mod n，SecKey RSAEncryptionRaw）

    private static var cachedPublicKey: SecKey?
    private static let publicKeyLock = NSLock()

    private static func rsaPublicKey() -> SecKey? {
        publicKeyLock.lock()
        defer { publicKeyLock.unlock() }
        if let k = cachedPublicKey { return k }
        let modulus = hexToData(modulusHex)
        let exponent = hexToData(pubKeyHex)
        var inner = Data()
        inner.append(derInteger(modulus))
        inner.append(derInteger(exponent))
        let rsaSeq = derSequence(inner)
        var algId = Data()
        algId.append(derOID([1, 2, 840, 113549, 1, 1, 1]))
        algId.append(derNull())
        let algSeq = derSequence(algId)
        var bitStringContent = Data([0x00])
        bitStringContent.append(rsaSeq)
        var spki = Data()
        spki.append(algSeq)
        spki.append(derBitString(bitStringContent))
        let spkiSeq = derSequence(spki)
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(spkiSeq as CFData, attrs as CFDictionary, nil) else { return nil }
        cachedPublicKey = key
        return key
    }

    /// weapi encSecKey：密钥倒序 → 右对齐 128 字节 → 原始 RSA → 256 位 hex
    static func rsaEncrypt(_ text: String) -> String? {
        let reversed = String(text.reversed())
        guard let reversedData = reversed.data(using: .utf8),
              let key = rsaPublicKey() else { return nil }
        let modulusLen = 128
        var plain = Data(count: modulusLen)
        guard reversedData.count <= modulusLen else { return nil }
        plain.replaceSubrange(modulusLen - reversedData.count..<modulusLen, with: reversedData)
        var error: Unmanaged<CFError>?
        guard let cipher = SecKeyCreateEncryptedData(
            key, .rsaEncryptionRaw, plain as CFData, &error) as Data? else { return nil }
        return cipher.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: DER 小工具

    static func hexToData(_ hex: String) -> Data {
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            if let b = UInt8(hex[idx..<next], radix: 16) { data.append(b) }
            idx = next
        }
        return data
    }

    private static func derLength(_ n: Int) -> Data {
        if n < 128 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derInteger(_ data: Data) -> Data {
        var body = [UInt8](data)
        var start = 0
        while start + 1 < body.count && body[start] == 0x00 { start += 1 }
        body = Array(body[start...])
        if body.isEmpty { body = [0x00] }
        if body[0] & 0x80 != 0 { body = [0x00] + body }
        return Data([0x02]) + derLength(body.count) + Data(body)
    }

    private static func derSequence(_ body: Data) -> Data {
        Data([0x30]) + derLength(body.count) + body
    }

    private static func derBitString(_ body: Data) -> Data {
        Data([0x03]) + derLength(body.count) + body
    }

    private static func derNull() -> Data { Data([0x05, 0x00]) }

    private static func derOID(_ arcs: [Int]) -> Data {
        var body = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var stack: [UInt8] = [UInt8(arc & 0x7f)]
            var v = arc >> 7
            while v > 0 { stack.insert(UInt8((v & 0x7f) | 0x80), at: 0); v >>= 7 }
            body.append(contentsOf: stack)
        }
        return Data([0x06]) + derLength(body.count) + body
    }
}

// MARK: - 小工具

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
