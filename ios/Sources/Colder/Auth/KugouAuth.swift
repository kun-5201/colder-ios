import Foundation

// MARK: - 酷狗音乐：扫码登录（v2/qrcode，web 签名口径）
//
// 流程（只学接口与流程，不抄任何第三方代码；口径同 Lizi KugouAPI 的
// web 签名通道，审计已实测取码成功、轮询未扫码 data.status=1）：
//   取码  GET https://login-user.kugou.com/v2/qrcode
//         参数 appid=1001、type=1、plat=4、srcappid=2919、
//         qrcode_txt=https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=1005&
//         外加网关默认参数 dfid/mid/uuid=-/clientver=11440/clienttime，
//         signature=MD5(webSalt + 按 key 排序的 k=v 串 + webSalt)，
//         头带 dfid/clienttime/mid/kg-*。缺 qrcode_txt 或签名会被上游拒
//         （error_code 20006）。
//         二维码本地 CIFilter 生成，内容
//         https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=<key>
//   轮询  GET /v2/get_userinfo_qrcode（plat=4、appid=1005、srcappid=2919、
//         qrcode，有 kugou_api_dev 时带 dev），同款默认参数/签名/头，2.5s 一轮。
//         data.status：0 过期 / 1 等待 / 2·3 已扫 / 4 成功（token+userid+
//         昵称+头像+vip_type+vip_token 直接在 data 里）。
//         成功那一轮的 data 与 Set-Cookie 缓存下来，finishLogin 直接用，
//         不二次轮询。
//   设备  guid/mid/dfid 登录与 API 共用一处（KugouDevice）：guid 去横线
//         32 位 hex，mid=MD5(guid) 完整转十进制，dfid 注册 register_dev
//         后回写同一处。
//   续期  概念版 token 刷新走 /v5/login_by_token（AES+RSA 加密族，
//         公开资料只确认端点与 lite 密钥族、参数构造未核全），不编
//         未核实的续期请求；改为启动恢复时 user_verify 校验，明确
//         失效标「登录已过期」提示到「我的」重新扫码（见
//         CredentialBridge.restoreAccounts），不假装还登录着。
//
// 酷狗概念版（2026-12-19 用户定，与现有酷狗并列）：本类按
// platform 参数化，.kugou / .kugouLite 各一份扫码流程，取码
// qrcode_txt 与轮询 appid 均为概念版 3116（现有酷狗路线本来
// 就走此口径）；凭证进 Keychain account=平台 rawValue、设备
// 身份 device-<平台> 分开存，两路账号互不串号。概念版扫码
// 须用酷狗概念版 App，待真机验。

@MainActor
final class KugouAuth: ObservableObject, QRLoginFlow {
    let platform: Platform
    var scanHint: String {
        platform == .kugouLite ? "请用酷狗概念版 App 扫码登录" : "请用酷狗音乐 App 扫码登录"
    }
    /// 日志分类（登录-酷狗 / 登录-酷狗概念版），两路可区分、不记凭证。
    private var logTag: String { platform == .kugouLite ? "登录-酷狗概念版" : "登录-酷狗" }
    var pollInterval: TimeInterval { 2.5 }

    private(set) var qrContent: String?
    private(set) var qrImageData: Data? = nil

    private var qrKey: String?
    private var device: DeviceIdentity
    /// pollOnce 成功那一轮缓存的 data / Set-Cookie，finishLogin 直接用
    private var confirmedData: [String: Any]?
    private var confirmedSetCookies: [String] = []
    /// 上一轮轮询 status（只在变化时记日志，避免每 2.5s 刷屏）
    private var lastPollStatus: Int?

    struct DeviceIdentity: Codable, Equatable {
        var guid: String   // 32 位小写 hex（UUID 去横线）
        var mid: String    // MD5(guid) 完整 hex 转十进制串
        var mac: String    // 12 位随机 hex
        var dev: String    // 16 位随机字符
        var dfid: String   // register_dev 下发后存回，无为 "-"
    }

    struct Credential: Codable {
        var token: String
        var userid: String
        var nickname: String
        var avatarURL: String
        var vipType: Int
        var vipToken: String
        /// 轮询成功响应下发的非账号 Cookie（kugou_api_dev 等），API 整罐用
        var webCookies: [String: String]
        var device: DeviceIdentity
        var savedAt: TimeInterval

        init(token: String, userid: String, nickname: String, avatarURL: String,
             vipType: Int, vipToken: String = "", webCookies: [String: String] = [:],
             device: DeviceIdentity, savedAt: TimeInterval) {
            self.token = token
            self.userid = userid
            self.nickname = nickname
            self.avatarURL = avatarURL
            self.vipType = vipType
            self.vipToken = vipToken
            self.webCookies = webCookies
            self.device = device
            self.savedAt = savedAt
        }

        private enum CodingKeys: String, CodingKey {
            case token, userid, nickname, avatarURL, vipType, vipToken
            case webCookies, device, savedAt
        }

        // vipToken / webCookies 是后加字段，旧存量凭证没有这两键，缺省给空
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            token = try c.decode(String.self, forKey: .token)
            userid = try c.decode(String.self, forKey: .userid)
            nickname = try c.decode(String.self, forKey: .nickname)
            avatarURL = try c.decode(String.self, forKey: .avatarURL)
            vipType = try c.decode(Int.self, forKey: .vipType)
            vipToken = try c.decodeIfPresent(String.self, forKey: .vipToken) ?? ""
            webCookies = try c.decodeIfPresent([String: String].self, forKey: .webCookies) ?? [:]
            device = try c.decode(DeviceIdentity.self, forKey: .device)
            savedAt = try c.decode(TimeInterval.self, forKey: .savedAt)
        }
    }

    init(platform: Platform = .kugou) {
        self.platform = platform == .kugouLite ? .kugouLite : .kugou
        self.device = KugouDevice.current(platform: self.platform)
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        confirmedData = nil
        confirmedSetCookies = []
        lastPollStatus = nil
        AppLog.info(logTag, "取码开始 平台=\(platform.displayName) appid=3116（概念版口径）")
        let (obj, _) = try await loginGateway(path: "/v2/qrcode", params: [
            "appid": "1001",
            "type": "1",
            "plat": "4",
            "qrcode_txt": "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=3116&",
            "srcappid": "2919",
        ])
        let data = jsonDict(obj["data"])
        let key = jsonStr(data, "qrcode", "qrkey", "key", "ticket")
        guard !key.isEmpty else {
            let code = jsonInt(obj, "error_code", "errcode")
            AppLog.error(logTag, "取码失败 error_code=\(code) data键=\(data.keys.sorted().joined(separator: ","))")
            throw AuthError.invalidResponse(
                code != 0 ? "取二维码失败（error_code \(code)）" : "取二维码失败：上游未返回 qrcode")
        }
        AppLog.info(logTag, "取码成功 error_code=\(jsonInt(obj, "error_code", "errcode")) qrcode长度=\(key.count)")
        qrKey = key
        qrContent = "https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=\(key)"
    }

    func pollOnce() async throws -> QRLoginState {
        guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
        var params: [String: String] = [
            "plat": "4",
            "appid": "3116",
            "srcappid": "2919",
            "qrcode": key,
        ]
        if let dev = Self.storedWebCookies(platform: platform)["kugou_api_dev"], !dev.isEmpty {
            params["dev"] = dev
        }
        let (obj, setCookies) = try await loginGateway(
            path: "/v2/get_userinfo_qrcode", params: params)
        let data = jsonDict(obj["data"])
        let token = jsonStr(data, "token")
        let userid = jsonStr(data, "userid", "user_id", "uid")
        // 状态在 data.status，不在顶层：0 过期 / 1 等待 / 2·3 已扫 / 4 成功
        let hasStatus = data["status"] != nil || data["code"] != nil
        let status = jsonInt(data, "status", "code")
        if lastPollStatus != status {
            lastPollStatus = status
            AppLog.info(logTag, "轮询状态变化 status=\(status)（0过期/1等待/2·3已扫/4成功）error_code=\(jsonInt(obj, "error_code", "errcode")) 带token=\(!token.isEmpty) 带userid=\(!userid.isEmpty)")
        }
        switch status {
        case 0 where hasStatus:
            return .expired
        case 1:
            return .waiting
        case 2, 3:
            let nickname = jsonStr(data, "nickname", "nick_name", "username")
            return .scanned(nickname: nickname.isEmpty ? nil : nickname)
        case 4:
            guard !token.isEmpty, !userid.isEmpty else {
                AppLog.warn(logTag, "轮询 status=4 但缺 token/userid，继续等待 token长度=\(token.count) userid长度=\(userid.count)")
                return .waiting
            }
            AppLog.info(logTag, "扫码确认成功 token长度=\(token.count) vip_type=\(jsonInt(data, "vip_type", "vipType"))")
            confirmedData = data
            confirmedSetCookies = setCookies
            return .confirmed
        default:
            if !token.isEmpty, !userid.isEmpty {
                AppLog.info(logTag, "轮询 status=\(status) 但已带 token/userid，按确认成功处理")
                confirmedData = data
                confirmedSetCookies = setCookies
                return .confirmed
            }
            let code = jsonInt(obj, "error_code", "errcode")
            if code != 0 {
                AppLog.error(logTag, "轮询失败 error_code=\(code) status=\(status)")
                throw AuthError.upstream(code: String(code),
                                         message: "\(platform.displayName)轮询失败（error_code \(code)）")
            }
            if !hasStatus {
                AppLog.warn(logTag, "轮询回包无 status/error_code，继续等待 data键=\(data.keys.sorted().joined(separator: ","))")
                return .waiting
            }
            AppLog.error(logTag, "轮询未知状态 status=\(status)")
            return .failed("\(platform.displayName)扫码状态异常（\(status)）")
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        // 直接用 pollOnce 缓存的 data，不二次轮询
        guard let data = confirmedData else {
            throw AuthError.invalidResponse("扫码未完成，请重新扫码")
        }
        let token = jsonStr(data, "token")
        let userid = jsonStr(data, "userid", "user_id", "uid")
        guard !token.isEmpty, !userid.isEmpty else {
            AppLog.error(logTag, "finishLogin 缓存 data 缺 token/userid")
            throw AuthError.invalidResponse("登录成功但未拿到 token，请重新扫码")
        }
        AppLog.info(logTag, "开始保存凭证（画像随轮询响应）")
        let nickname = jsonStr(data, "nickname", "nick_name", "username")
        let avatar = jsonStr(data, "pic", "avatar", "user_pic", "sizable_avatar")
        let vipType = jsonInt(data, "vip_type", "vipType")
        // 收割成功响应 Set-Cookie：非账号项进 webCookies（整罐 Cookie 用）
        var jar: [String: String] = [:]
        AuthHTTP.mergeSetCookies(confirmedSetCookies, into: &jar)
        let vipToken = jsonStr(data, "vip_token", "vipToken").isEmpty
            ? (jar["vip_token"] ?? "") : jsonStr(data, "vip_token", "vipToken")
        var webCookies = jar
        for k in ["token", "userid", "user_id"] { webCookies.removeValue(forKey: k) }
        if webCookies.isEmpty { webCookies = Self.storedWebCookies(platform: platform) }
        // dfid：响应带了就回写统一设备身份（登录与 API 共用）
        let dfid = jsonStr(data, "dfid").isEmpty ? (jar["dfid"] ?? "") : jsonStr(data, "dfid")
        if !dfid.isEmpty, dfid != "-" {
            KugouDevice.saveDfid(dfid, platform: platform)
        }
        device = KugouDevice.current(platform: platform)
        let credential = Credential(
            token: token,
            userid: userid,
            nickname: nickname.isEmpty ? "\(platform.displayName)用户 \(userid)" : nickname,
            avatarURL: avatar,
            vipType: vipType,
            vipToken: vipToken,
            webCookies: webCookies,
            device: device,
            savedAt: Date().timeIntervalSince1970
        )
        guard ColderKeychain.save(credential, for: platform) else {
            AppLog.error(logTag, "凭证落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
            throw AuthError.invalidResponse("登录凭证保存失败，请重新扫码")
        }
        AppLog.info(logTag, "登录完成 昵称=\(credential.nickname) vipType=\(vipType) vip=\(Self.vipLabel(for: vipType) ?? "无") webCookies键数=\(webCookies.count)")
        // 立即注册设备：dfid 与 token 同代绑定，歌单/会员/云盘才认。
        let service = KugouAPIService(platform: platform)
        let registered = await service.registerDeviceAfterLogin()
        let valid = await service.verifyLoginValid()
        AppLog.info(logTag, "登录后注册设备结果=\(registered ? "成功" : "失败（后续接口被拒时自动重试）") dfid=\(KugouDevice.current(platform: platform).dfid == "-" ? "未注册" : "已注册") user_verify=\(valid.map { $0 ? "有效" : "失效" } ?? "未知")")
        if valid == false {
            ColderKeychain.delete(for: platform)
            throw AuthError.invalidResponse("\(platform.displayName)凭证未通过校验，请重新扫码登录")
        }
        let account = AuthStore.Account(
            platform: platform,
            nickname: credential.nickname,
            avatarURL: URL(string: avatar),
            vipLabel: Self.vipLabel(for: vipType)
        )
        auth.setAccount(account)
        if platform == .kugouLite {
            // 换号/新登录立即切自动领取分账并重新检查该账号
            // 进度与领取状态，未领且达标自动领（不沿用旧账号标记）。
            KugouConceptVipStore.shared.accountDidChange(reason: "概念版登录完成")
        }
        confirmedData = nil
        confirmedSetCookies = []
        return account
    }

    func cancel() {
        qrKey = nil
        qrContent = nil
        confirmedData = nil
        confirmedSetCookies = []
    }

    func logout(auth: AuthStore) {
        AppLog.info(logTag, "退出登录 平台=\(platform.displayName)（只清本地凭证）")
        ColderKeychain.delete(for: platform)
        auth.logout(platform)
        if platform == .kugouLite {
            KugouConceptVipStore.shared.accountDidChange(reason: "概念版退出登录")
        }
    }

    // MARK: 画像 / Cookie（供总协调与 API 调用）

    /// 已存账号画像：登录时画像已随轮询响应拿到并存进 Keychain，这里直接读。
    static func storedProfile(platform: Platform = .kugou) -> (nickname: String, avatarURL: URL?, vipLabel: String?)? {
        guard let cred: Credential = ColderKeychain.load(Credential.self, for: platform) else { return nil }
        return (cred.nickname, URL(string: cred.avatarURL), vipLabel(for: cred.vipType))
    }

    /// Cookie 头（API 取链时用）：webCookies 整罐 + userid/token/
    /// KUGOU_API_MID/dfid/vip_token 覆盖同名项；dfid 取统一设备身份的现值。
    nonisolated static func cookieHeader(platform: Platform = .kugou) -> String {
        guard let cred: Credential = ColderKeychain.load(Credential.self, for: platform) else { return "" }
        let dev = KugouDevice.current(platform: platform)
        var parts = [
            "userid=\(cred.userid)",
            "token=\(cred.token)",
            "KUGOU_API_MID=\(dev.mid)",
        ]
        // kg_dfid 是浏览器设备 dfid，透传进 Android 网关会被拒 20010
        // （lizikun 实测结论），与 dfid 一起剔除，只发注册 dfid。
        let handled: Set<String> = ["userid", "user_id", "token", "KUGOU_API_MID",
                                    "dfid", "kg_dfid", "vipType", "vip_token"]
        for k in cred.webCookies.keys.sorted() where !handled.contains(k) {
            if let v = cred.webCookies[k], !v.isEmpty { parts.append("\(k)=\(v)") }
        }
        if !dev.dfid.isEmpty, dev.dfid != "-" {
            parts.append("dfid=\(dev.dfid)")
        }
        if cred.vipType > 0 { parts.append("vipType=\(cred.vipType)") }
        if !cred.vipToken.isEmpty { parts.append("vip_token=\(cred.vipToken)") }
        return parts.joined(separator: "; ")
    }

    private static func storedWebCookies(platform: Platform) -> [String: String] {
        let cred: Credential? = ColderKeychain.load(Credential.self, for: platform)
        return cred?.webCookies ?? [:]
    }

    // MARK: 登录网关（web 签名）

    private static let webSalt = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    private static let gatewayUA = "Android15-1070-11083-46-0-DiscoveryDRADprotocol-wifi"

    /// 网关默认参数 + web 签名 + kg-* 头，同 Lizi gateway(encrypt: .web) 口径；
    /// 登录流匿名，不带旧 token/userid 参数（已存 webCookies 作 Cookie 头带上，
    /// kugou_api_dev 等设备项对轮询有用）。
    private func loginGateway(path: String, params: [String: String])
        async throws -> (obj: [String: Any], setCookies: [String]) {
        device = KugouDevice.current(platform: platform)
        let clienttime = String(Int(Date().timeIntervalSince1970))
        var all: [String: String] = [
            "dfid": device.dfid,
            "mid": device.mid,
            "uuid": "-",
            "appid": "3116",
            "clientver": "11440",
            "clienttime": clienttime,
        ]
        for (k, v) in params { all[k] = v }
        let sorted = all.keys.sorted().map { "\($0)=\(all[$0] ?? "")" }.joined()
        all["signature"] = MD5.hex(Self.webSalt + sorted + Self.webSalt)
        var comps = URLComponents(string: "https://login-user.kugou.com" + path)!
        comps.queryItems = all.keys.sorted().map { URLQueryItem(name: $0, value: all[$0]) }
        guard let url = comps.url else {
            throw AuthError.invalidResponse("\(platform.displayName)请求地址构造失败")
        }
        var headers: [String: String] = [
            "dfid": device.dfid,
            "clienttime": clienttime,
            "mid": device.mid,
            "kg-rc": "1",
            "kg-thash": "5d816a0",
            "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "User-Agent": Self.gatewayUA,
        ]
        let jar = Self.storedWebCookies(platform: platform)
        if !jar.isEmpty { headers["Cookie"] = AuthHTTP.cookieHeader(jar) }
        let result = try await AuthHTTP.json(url: url, headers: headers)
        let gatewayCode = jsonInt(result.obj, "error_code", "errcode")
        if gatewayCode != 0 {
            AppLog.warn(logTag, "登录网关 \(path) error_code=\(gatewayCode) 地址=\(AppLog.safeURL(url))")
        }
        return result
    }

    private static func vipLabel(for vipType: Int) -> String? {
        switch vipType {
        case 6: return "超级VIP"
        case 11: return "豪华VIP"
        case 1...: return "VIP"
        default: return nil
        }
    }
}

// MARK: - 酷狗设备身份（登录与 API 共用一处）
//
// 唯一落点：Keychain device-kugou（JSON）。旧版两处身份迁移合并：
// Auth 旧身份（guid 带横线、mid=MD5 前 15 位）在 Keychain，API 旧身份
// （guid 去横线、dfid）在 UserDefaults colder.kugou.guid/dfid。
// 优先保留已注册 dfid 的那对 guid+dfid（register_dev 绑的是它），
// 统一口径：guid 去横线小写，mid=MD5(guid) 完整转十进制。
// 之后镜像 guid/dfid 回 UserDefaults，老读者读到的也是同一份。
enum KugouDevice {
    /// 设备身份按平台隔离：酷狗 device-kugou / colder.kugou.*（存量
    /// 迁移只对酷狗），概念版 device-kugouLite / colder.kugouLite.*
    /// 全新生成，dfid 各自 register_dev 绑定，不串号。
    /// 并发保护：取链/歌词/会员多路同时读设备身份，current() 可能
    /// persist 写 Keychain/UserDefaults，无锁并发是数据竞争面。
    private static let lock = NSLock()

    static func current(platform: Platform = .kugou) -> KugouAuth.DeviceIdentity {
        lock.lock()
        defer { lock.unlock() }
        return currentLocked(platform: platform)
    }

    private static func currentLocked(platform: Platform) -> KugouAuth.DeviceIdentity {
        let defaults = UserDefaults.standard
        let udGuid = defaults.string(forKey: "colder.\(platform.rawValue).guid") ?? ""
        let udDfid = defaults.string(forKey: "colder.\(platform.rawValue).dfid") ?? ""
        var stored: KugouAuth.DeviceIdentity?
        if let raw = ColderKeychain.loadDevice(key: platform.rawValue),
           let data = raw.data(using: .utf8) {
            stored = try? JSONDecoder().decode(KugouAuth.DeviceIdentity.self, from: data)
        }
        let base: KugouAuth.DeviceIdentity
        if let stored, isRealDfid(stored.dfid) || !isRealDfid(udDfid) || udGuid.isEmpty {
            var d = stored
            if !isRealDfid(d.dfid), isRealDfid(udDfid) { d.dfid = udDfid }
            base = d
        } else if !udGuid.isEmpty {
            // API 旧身份带已注册 dfid：整对采用，mac/dev 沿用 Auth 旧值
            base = KugouAuth.DeviceIdentity(
                guid: udGuid,
                mid: "",
                mac: stored?.mac ?? RandomString.hexBytes(6),
                dev: stored?.dev ?? RandomString.alphanumerics(16),
                dfid: udDfid)
        } else if let cred: KugouAuth.Credential =
                    ColderKeychain.load(KugouAuth.Credential.self, for: platform) {
            var d = cred.device
            if !isRealDfid(d.dfid), isRealDfid(udDfid) { d.dfid = udDfid }
            base = d
        } else {
            base = KugouAuth.DeviceIdentity(
                guid: UUID().uuidString,
                mid: "",
                mac: RandomString.hexBytes(6),
                dev: RandomString.alphanumerics(16),
                dfid: isRealDfid(udDfid) ? udDfid : "-")
        }
        let normalized = normalize(base)
        if normalized != stored
            || defaults.string(forKey: "colder.\(platform.rawValue).guid") != normalized.guid
            || defaults.string(forKey: "colder.\(platform.rawValue).dfid") != normalized.dfid {
            persist(normalized, platform: platform)
        }
        return normalized
    }

    /// register_dev 拿到 dfid 后回写同一处（API 侧调这里）
    static func saveDfid(_ dfid: String, platform: Platform = .kugou) {
        guard isRealDfid(dfid) else { return }
        lock.lock()
        defer { lock.unlock() }
        var d = currentLocked(platform: platform)
        guard d.dfid != dfid else { return }
        d.dfid = dfid
        persist(d, platform: platform)
    }

    static func save(_ device: KugouAuth.DeviceIdentity, platform: Platform = .kugou) {
        lock.lock()
        defer { lock.unlock() }
        persist(normalize(device), platform: platform)
    }

    private static func isRealDfid(_ dfid: String) -> Bool {
        !dfid.isEmpty && dfid != "-"
    }

    private static func normalize(_ d: KugouAuth.DeviceIdentity) -> KugouAuth.DeviceIdentity {
        var out = d
        out.guid = d.guid.replacingOccurrences(of: "-", with: "").lowercased()
        if out.guid.isEmpty {
            out.guid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        // mid 口径照 Coda/KuGouMusicApi calculateMid：MD5(guid) 前 15 位
        // hex 转十进制（约 18 位）。旧写法完整 MD5 转十进制有 39 位，
        // 超出上游 mid 长度预期，登录态接口（如 /v7/get_all_list）会
        // 把已登录请求拒成 20017 误报失效（2026-12-12 真机实测）。
        out.mid = hexToDecimal(String(MD5.hex(out.guid).prefix(15)))
        if out.mac.isEmpty { out.mac = RandomString.hexBytes(6) }
        if out.dev.isEmpty { out.dev = RandomString.alphanumerics(16) }
        if out.dfid.isEmpty { out.dfid = "-" }
        return out
    }

    private static func persist(_ d: KugouAuth.DeviceIdentity, platform: Platform) {
        if let data = try? JSONEncoder().encode(d),
           let raw = String(data: data, encoding: .utf8) {
            ColderKeychain.saveDevice(raw, key: platform.rawValue)
        }
        UserDefaults.standard.set(d.guid, forKey: "colder.\(platform.rawValue).guid")
        UserDefaults.standard.set(d.dfid, forKey: "colder.\(platform.rawValue).dfid")
    }

    /// 完整 MD5 hex 转十进制串（同 API 侧旧口径）
    private static func hexToDecimal(_ hex: String) -> String {
        var digits: [Int] = [0]
        for ch in hex.lowercased() {
            guard let v = Int(String(ch), radix: 16) else { continue }
            var carry = v
            for i in (0..<digits.count).reversed() {
                let cur = digits[i] * 16 + carry
                digits[i] = cur % 10
                carry = cur / 10
            }
            while carry > 0 { digits.insert(carry % 10, at: 0); carry /= 10 }
        }
        return digits.map(String.init).joined()
    }
}
