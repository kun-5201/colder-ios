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

    struct Credential: Codable {
        var uid: String
        var token: String
        var nickname: String
        var avatarURL: String
        var savedAt: TimeInterval
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        let obj = try await call(path: "/api/ucenter/login/qrCode", signed: true)
        let data = jsonDict(obj["data"])
        let key = jsonStr(data, "qrCode")
        guard !key.isEmpty else {
            throw AuthError.invalidResponse("取二维码失败：上游未返回 qrCode")
        }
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
        switch jsonInt(data, "status") {
        case 1:
            return .waiting
        case 2:
            return .expired
        case 3:
            // 已确认：换 token（上游 11027 表示已扫未确认，走 scanned）
            do {
                _ = try await exchangeLogin(key: key)
                return .confirmed
            } catch let e as AuthError {
                if case .upstream(let code, _) = e, code == "11027" {
                    return .scanned(nickname: nil)
                }
                throw e
            }
        default:
            throw AuthError.invalidResponse("波点扫码状态异常")
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
        let credential = try await exchangeLogin(key: key)
        ColderKeychain.save(credential, for: .bodian)
        let account = AuthStore.Account(
            platform: .bodian,
            nickname: credential.nickname,
            avatarURL: URL(string: credential.avatarURL),
            vipLabel: nil // 波点无会员校验接口，恒未知，不编 VIP
        )
        auth.setAccount(account)
        qrKey = nil
        qrContent = nil
        return account
    }

    func cancel() {
        qrKey = nil
        qrContent = nil
    }

    func logout(auth: AuthStore) {
        ColderKeychain.delete(for: .bodian)
        auth.logout(.bodian)
    }

    // MARK: 换 token / 画像

    private func exchangeLogin(key: String) async throws -> Credential {
        let obj = try await call(path: "/api/ucenter/users/login",
                                 body: ["authType": 10, "qrCode": key],
                                 signed: true, method: "POST")
        let data = jsonDict(obj["data"])
        let token = jsonStr(data, "token")
        // 用户信息可能在 data.user 里，也可能直接在 data 本体
        let user = jsonDict(data["user"])
        let merged: [String: Any] = user.isEmpty ? data : user
        let uid = jsonStr(merged, "id", "uid", "userId")
        guard !token.isEmpty, !uid.isEmpty,
              uid.range(of: #"^[1-9]\d{0,19}$"#, options: .regularExpression) != nil else {
            throw AuthError.invalidResponse("波点登录返回缺 token/uid")
        }
        let nickname = jsonStr(merged, "nickname", "nick_name", "name", "username")
        let avatar = jsonStr(merged, "avatar", "avatar_url", "pic", "head_pic")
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
        let session: Credential? = ColderKeychain.load(Credential.self, for: .bodian)
        var pairs: [(String, String)] = [
            ("uid", session?.uid ?? "-1"),
            ("token", session?.token ?? ""),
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
            "devid": Self.deviceId(),
            "qimei36": Self.deviceId(),
            "Accept-Encoding": "gzip",
        ]
        if !isGET { headers["Content-Type"] = "application/json" }
        if let session, !session.token.isEmpty {
            headers["Cookie"] = "token=\(session.token); uid=\(session.uid)"
        }
        let (obj, _) = try await AuthHTTP.json(
            url: url, method: method, headers: headers,
            body: isGET ? nil : Data(bodyText.utf8)
        )
        let code = jsonInt(obj, "code")
        guard code == 200 else {
            let msg = jsonStr(obj, "msg", "message")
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

    /// 设备 id：首次生成后存 Keychain 不变
    private static func deviceId() -> String {
        if let saved = ColderKeychain.loadDevice(key: "bodian"), !saved.isEmpty {
            return saved
        }
        let d = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        ColderKeychain.saveDevice(d, key: "bodian")
        return d
    }
}
