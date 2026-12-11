import Foundation

// MARK: - 波点音乐：扫码登录（仅扫码）
//
// 流程（只学接口与流程，不抄任何第三方代码；上游为 bodian-music-api 同款接口）：
//   取码  GET https://bd-api.kuwo.cn/api/ucenter/login/qrCode（signed，匿名，uid=-1）
//         data.qrCode 本身就是 key；内存 5 分钟、同时最多 5 个待扫
//         二维码本地 CIFilter 生成，内容
//         https://bodian-oia.kuwo.cn/bodian/download.html?pageName=login_pc&pt=3&id=<key>
//   轮询  GET /api/ucenter/login/qrCodeStatus?qrCode=<key>（signed），2.2s 一轮
//         status 1 等待 / 2 过期 / 3 → POST /api/ucenter/users/login {authType: 10, qrCode}
//         上游业务码 11027 视为已扫（等待确认）
//   画像  登录响应 data 里的用户信息（id / nickname / avatar）；无会员校验接口，vip 恒未知
//   签名  query = URLSearchParams(params)；seed = "kuwotest" + query 里全部字母数字字符排序后拼接；
//         有 body 时 seed += MD5(body + "kuwotest")；sign = MD5(seed + path)
//   请求头 Dart/3.3（dart:io），plat win，channel W1，ver 1.1.7，devid/qimei36 为设备 id

@MainActor
final class BodianAuth: ObservableObject, QRLoginFlow {
    let platform: Platform = .bodian
    var scanHint: String { "请用波点音乐 App 扫码登录" }
    var pollInterval: TimeInterval { 2.2 }

    private(set) var qrContent: String?
    private(set) var qrImageData: Data? = nil

    private var qrKey: String?
    private var qrExpires: Date?
    /// pollOnce status=3 时换到的凭证缓存，finishLogin 直接用，不二次换票
    /// （qrCode 一次性，第二次 exchangeLogin 会被上游拒）
    private var confirmedCredential: Credential?
    /// 上一轮轮询 status（只在变化时记日志，避免每 2.2s 刷屏）
    private var lastPollStatus: Int?

    struct Credential: Codable {
        var uid: String
        var token: String
        var nickname: String
        var avatarURL: String
        var savedAt: TimeInterval
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        confirmedCredential = nil
        lastPollStatus = nil
        AppLog.info("登录-波点", "取码开始")
        let obj = try await call(path: "/api/ucenter/login/qrCode", signed: true)
        let data = jsonDict(obj["data"])
        let key = jsonStr(data, "qrCode")
        guard !key.isEmpty else {
            AppLog.error("登录-波点", "取码失败：回包无 qrCode code=\(jsonInt(obj, "code")) data键=\(data.keys.sorted().joined(separator: ","))")
            throw AuthError.invalidResponse("取二维码失败：上游未返回 qrCode")
        }
        AppLog.info("登录-波点", "取码成功 code=\(jsonInt(obj, "code")) qrCode长度=\(key.count)")
        qrKey = key
        qrExpires = Date().addingTimeInterval(300)
        qrContent = "https://bodian-oia.kuwo.cn/bodian/download.html?pageName=login_pc&pt=3&id=\(key)"
    }

    func pollOnce() async throws -> QRLoginState {
        guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
        guard let expires = qrExpires, Date() < expires else { return .expired }
        let obj = try await call(path: "/api/ucenter/login/qrCodeStatus",
                                 params: [("qrCode", key)], signed: true)
        let data = jsonDict(obj["data"])
        let status = jsonInt(data, "status")
        if lastPollStatus != status {
            lastPollStatus = status
            AppLog.info("登录-波点", "轮询状态变化 status=\(status)（1等待/2过期/3已确认）code=\(jsonInt(obj, "code"))")
        }
        switch status {
        case 1:
            return .waiting
        case 2:
            return .expired
        case 3:
            // 已确认：换 token 并缓存（上游 11027 表示已扫未确认，走 scanned）
            do {
                AppLog.info("登录-波点", "扫码已确认，开始换 token")
                confirmedCredential = try await exchangeLogin(key: key)
                AppLog.info("登录-波点", "换 token 成功，已缓存凭证待落盘")
                return .confirmed
            } catch let e as AuthError {
                if case .upstream(let code, _) = e, code == "11027" {
                    AppLog.info("登录-波点", "已扫码等待确认（上游 11027）")
                    return .scanned(nickname: nil)
                }
                AppLog.error("登录-波点", "换 token 失败：\(AppLog.scrub(e.localizedDescription))")
                throw e
            }
        default:
            AppLog.error("登录-波点", "轮询未知状态 status=\(status) code=\(jsonInt(obj, "code"))")
            throw AuthError.invalidResponse("波点扫码状态异常")
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        // 优先用 pollOnce 缓存的凭证；没有缓存才现场换（兜底）
        let credential: Credential
        if let cached = confirmedCredential {
            AppLog.info("登录-波点", "用轮询缓存凭证落盘")
            credential = cached
        } else {
            guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
            AppLog.info("登录-波点", "无缓存凭证，现场换 token 后落盘")
            credential = try await exchangeLogin(key: key)
        }
        guard ColderKeychain.save(credential, for: .bodian) else {
            AppLog.error("登录-波点", "凭证落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
            throw AuthError.invalidResponse("登录凭证保存失败，请重新扫码")
        }
        AppLog.info("登录-波点", "登录完成 昵称=\(credential.nickname)")
        let account = AuthStore.Account(
            platform: .bodian,
            nickname: credential.nickname,
            avatarURL: URL(string: credential.avatarURL),
            vipLabel: nil // 波点无会员校验接口，恒未知，不编 VIP
        )
        auth.setAccount(account)
        qrKey = nil
        qrContent = nil
        confirmedCredential = nil
        return account
    }

    func cancel() {
        qrKey = nil
        qrContent = nil
        confirmedCredential = nil
    }

    func logout(auth: AuthStore) {
        AppLog.info("登录-波点", "退出登录（只清本地凭证）")
        ColderKeychain.delete(for: .bodian)
        auth.logout(.bodian)
    }

    // MARK: 换 token / 画像

    private func exchangeLogin(key: String) async throws -> Credential {
        let obj = try await call(path: "/api/ucenter/users/login",
                                 body: ["authType": 10, "qrCode": key],
                                 signed: true, method: "POST")
        let data = jsonDict(obj["data"])
        let token = jsonStr(data, "token").isEmpty
            ? jsonStr(jsonDict(data["user"]), "token") : jsonStr(data, "token")
        // uid/昵称/头像多处收集：data 本体、data.user、data.userInfo、
        // data.login 里都可能有（只认一处会把 id 在 data、user 里没 id
        // 的响应误判成缺 uid）。
        let holders = [data, jsonDict(data["user"]), jsonDict(data["userInfo"]),
                       jsonDict(data["login"]), obj]
        func pick(_ keys: [String]) -> String {
            for holder in holders {
                let v = jsonStr(holder, keys[0], keys.count > 1 ? keys[1] : keys[0],
                                keys.count > 2 ? keys[2] : keys[0],
                                keys.count > 3 ? keys[3] : keys[0])
                if !v.isEmpty { return v }
            }
            return ""
        }
        let uid = pick(["id", "uid", "userId", "user_id"])
        guard !token.isEmpty, !uid.isEmpty,
              uid.range(of: #"^[1-9]\d{0,19}$"#, options: .regularExpression) != nil else {
            AppLog.error("登录-波点", "换 token 回包缺 token/uid或uid不合法 code=\(jsonInt(obj, "code")) token长度=\(token.count) uid长度=\(uid.count) data键=\(data.keys.sorted().joined(separator: ","))")
            throw AuthError.invalidResponse("波点登录返回缺 token/uid")
        }
        let nickname = pick(["nickname", "nick_name", "name", "username"])
        let avatar = pick(["avatar", "avatar_url", "headImg", "avatarUrl"])
        AppLog.info("登录-波点", "换 token 成功 code=\(jsonInt(obj, "code")) token长度=\(token.count) 昵称=\(nickname.isEmpty ? "未拿到" : nickname) 有头像=\(!avatar.isEmpty)")
        return Credential(
            uid: uid,
            token: token,
            nickname: nickname.isEmpty ? "波点用户 \(uid)" : nickname,
            avatarURL: avatar,
            savedAt: Date().timeIntervalSince1970
        )
    }

    // MARK: 内部请求

    private static let base = "https://bd-api.kuwo.cn"
    private static let ua = "Dart/3.3 (dart:io)"

    private func call(path: String, params: [(String, String)] = [],
                      body: [String: Any]? = nil, signed: Bool = false,
                      method: String = "GET") async throws -> [String: Any] {
        guard path.hasPrefix("/"), !path.contains("..") else {
            throw AuthError.invalidResponse("非法波点路径")
        }
        // 登录三接口（取码/轮询/换票）强制匿名：uid=-1、token 空、不带 Cookie，
        // 绝不读 Keychain 旧凭证——带旧会话取码/换票会被上游当已登录拒绝或串号
        var pairs: [(String, String)] = [
            ("uid", "-1"),
            ("token", ""),
        ]
        pairs.append(contentsOf: params)
        let isGET = method.uppercased() == "GET"
        let bodyText: String
        if !isGET, let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else {
                throw AuthError.invalidResponse("波点请求体构造失败")
            }
            bodyText = String(data: data, encoding: .utf8) ?? ""
        } else {
            bodyText = ""
        }
        if signed {
            pairs.append(("timestamp", String(Int(Date().timeIntervalSince1970 * 1000))))
        }
        var query = AuthHTTP.formEncode(pairs)
        if signed {
            query += "&sign=\(Self.signQuery(path: path, query: query, body: bodyText))"
        }
        guard let url = URL(string: "\(Self.base)\(path)?\(query)") else {
            throw AuthError.invalidResponse("波点请求构造失败")
        }
        var headers: [String: String] = [
            "User-Agent": Self.ua,
            "plat": "win",
            "channel": "W1",
            "ver": "1.1.7",
            "svrver": "13",
            "api-ver": "application/json",
            "brand": "Windows",
            "net": "wifi",
            "devid": Self.sharedDeviceId(),
            "qimei36": Self.sharedDeviceId(),
            "Accept-Encoding": "gzip",
        ]
        if !isGET { headers["Content-Type"] = "application/json" }
        // 匿名：不设 Cookie 头
        let (obj, _) = try await AuthHTTP.json(
            url: url, method: method, headers: headers,
            body: isGET ? nil : Data(bodyText.utf8)
        )
        let code = jsonInt(obj, "code")
        guard code == 200 else {
            let msg = jsonStr(obj, "msg", "message")
            AppLog.warn("登录-波点", "接口 \(path) 业务码 code=\(code) msg=\(AppLog.scrub(msg)) 地址=\(AppLog.safeURL(url))")
            throw AuthError.upstream(code: String(code),
                                     message: msg.isEmpty ? "波点接口失败（\(code)）" : msg)
        }
        return obj
    }

    /// 签名：query 里全部字母数字字符排序拼接，前面加 "kuwotest"；
    /// 有 body 时再加 MD5(body + "kuwotest")；最后加 path 再 MD5。
    private static func signQuery(path: String, query: String, body: String) -> String {
        let alnum = query.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        var seed = "kuwotest" + String(String.UnicodeScalarView(alnum.sorted()))
        if !body.isEmpty { seed += MD5.hex(body + "kuwotest") }
        return MD5.hex(seed + path)
    }

    /// 设备 id 统一一处：登录与 API 共用（API/BodianAPI 调这里）。
    /// 唯一落点 Keychain device-bodian（32 位小写 hex）；旧版 API 存在
    /// UserDefaults colder.bodian.deviceId 的值迁移进来，之后镜像回
    /// UserDefaults 保持两处一致，老读者也不会读到另一份。
    nonisolated static func sharedDeviceId() -> String {
        if let saved = ColderKeychain.loadDevice(key: "bodian"), !saved.isEmpty {
            if UserDefaults.standard.string(forKey: "colder.bodian.deviceId") != saved {
                UserDefaults.standard.set(saved, forKey: "colder.bodian.deviceId")
            }
            return saved
        }
        if let legacy = UserDefaults.standard.string(forKey: "colder.bodian.deviceId"),
           !legacy.isEmpty {
            ColderKeychain.saveDevice(legacy, key: "bodian")
            return legacy
        }
        let d = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        ColderKeychain.saveDevice(d, key: "bodian")
        UserDefaults.standard.set(d, forKey: "colder.bodian.deviceId")
        return d
    }
}
