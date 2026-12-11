import Foundation

// MARK: - 酷狗音乐：扫码登录（v2/qrcode）
//
// 流程（只学接口与流程，不抄任何第三方代码）：
//   取码  GET https://login-user.kugou.com/v2/qrcode（appid 1001，type 1，plat 4，srcappid 2919）
//         二维码本地 CIFilter 生成，内容
//         https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=<key>
//   轮询  GET /v2/get_userinfo_qrcode（plat 4，appid 1005，srcappid 2919），2.5s 一轮
//         status 2 已扫 / 3 过期；成功直接回 token + userid + 昵称 + 头像 + vip_type
//   设备  GUID / MID / MAC / DEV 在 Keychain 里生成并持久化；dfid 由服务端下发后存回
//         （Lizi 的 /risk/v2/r_register_dev 设备注册是播放取链侧的逻辑，登录流不依赖它；
//         若后续取链报 20010，由 API 组按 Lizi 的 register_dev 流程补）
//   续期  无刷新接口，Cookie 长期有效，失效了等用户重新扫码。
//   校验  gateway.kugou.com/v1/user_verify 可作已存账号有效性校验（签名算法未在本机确认，
//         见文件末尾注释；登录流本身不依赖它）。

@MainActor
final class KugouAuth: ObservableObject, QRLoginFlow {
    let platform: Platform = .kugou
    var scanHint: String { "请用酷狗音乐 App 扫码登录" }
    var pollInterval: TimeInterval { 2.5 }

    private(set) var qrContent: String?
    private(set) var qrImageData: Data? = nil

    private var qrKey: String?
    private var device: DeviceIdentity
    private var scannedNickname: String?

    struct DeviceIdentity: Codable {
        var guid: String   // KUGOU_API_GUID：UUID
        var mid: String    // KUGOU_API_MID：GUID 的 MD5 前 15 位 hex 转 UInt64（十进制串）
        var mac: String    // KUGOU_API_MAC：12 位随机 hex
        var dev: String    // KUGOU_API_DEV：16 位随机字符
        var dfid: String   // 服务端下发后存回，无为 "-"
    }

    struct Credential: Codable {
        var token: String
        var userid: String
        var nickname: String
        var avatarURL: String
        var vipType: Int
        var device: DeviceIdentity
        var savedAt: TimeInterval
    }

    init() {
        self.device = Self.loadOrCreateDevice()
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        let device = self.device
        var comps = URLComponents(string: "https://login-user.kugou.com/v2/qrcode")!
        comps.queryItems = [
            URLQueryItem(name: "appid", value: "1001"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "plat", value: "4"),
            URLQueryItem(name: "srcappid", value: "2919"),
            URLQueryItem(name: "uuid", value: device.guid),
            URLQueryItem(name: "mid", value: device.mid),
        ]
        guard let url = comps.url else { throw AuthError.invalidResponse("二维码地址构造失败") }
        let (obj, _) = try await AuthHTTP.json(url: url, headers: ["User-Agent": Self.ua])
        // 上游字段可能是 data.qrcode 或 data.key，两种都认
        let data = jsonDict(obj["data"])
        let key = jsonStr(data, "qrcode", "key")
        guard !key.isEmpty else {
            throw AuthError.invalidResponse("取二维码失败：上游未返回 qrcode")
        }
        qrKey = key
        qrContent = "https://h5.kugou.com/apps/loginQRCode/html/index.html?qrcode=\(key)"
    }

    func pollOnce() async throws -> QRLoginState {
        guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
        var comps = URLComponents(string: "https://login-user.kugou.com/v2/get_userinfo_qrcode")!
        comps.queryItems = [
            URLQueryItem(name: "plat", value: "4"),
            URLQueryItem(name: "appid", value: "1005"),
            URLQueryItem(name: "srcappid", value: "2919"),
            URLQueryItem(name: "qrcode", value: key),
            URLQueryItem(name: "uuid", value: device.guid),
            URLQueryItem(name: "mid", value: device.mid),
        ]
        guard let url = comps.url else { throw AuthError.invalidResponse("轮询地址构造失败") }
        let (obj, _) = try await AuthHTTP.json(url: url, headers: ["User-Agent": Self.ua])
        let status = jsonInt(obj, "status")
        let data = jsonDict(obj["data"])
        // 成功：轮询响应直接给 token（status 4 或 data.token 非空）
        let token = jsonStr(data, "token")
        if !token.isEmpty {
            scannedNickname = jsonStr(data, "nickname", "nick_name", "username")
            return .confirmed
        }
        switch status {
        case 3: return .expired
        case 2:
            let nickname = jsonStr(data, "nickname", "nick_name", "username")
            return .scanned(nickname: nickname.isEmpty ? nil : nickname)
        case 1: return .waiting
        default:
            // 有些返回用 errcode / status 0 表示等待
            if jsonInt(obj, "errcode") == 0 { return .waiting }
            return .waiting
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        guard let key = qrKey else { throw AuthError.invalidResponse("二维码未生成") }
        // 确认后立即再拉一次轮询接口拿全量画像（token/userid/昵称/头像/vip_type）
        var comps = URLComponents(string: "https://login-user.kugou.com/v2/get_userinfo_qrcode")!
        comps.queryItems = [
            URLQueryItem(name: "plat", value: "4"),
            URLQueryItem(name: "appid", value: "1005"),
            URLQueryItem(name: "srcappid", value: "2919"),
            URLQueryItem(name: "qrcode", value: key),
            URLQueryItem(name: "uuid", value: device.guid),
            URLQueryItem(name: "mid", value: device.mid),
        ]
        guard let url = comps.url else { throw AuthError.invalidResponse("画像地址构造失败") }
        let (obj, _) = try await AuthHTTP.json(url: url, headers: ["User-Agent": Self.ua])
        let data = jsonDict(obj["data"])
        let token = jsonStr(data, "token")
        let userid = jsonStr(data, "userid", "user_id")
        guard !token.isEmpty, !userid.isEmpty else {
            throw AuthError.invalidResponse("登录成功但未拿到 token，请重新扫码")
        }
        let nickname = jsonStr(data, "nickname", "nick_name", "username")
        let avatar = jsonStr(data, "pic", "avatar", "user_pic", "sizable_avatar")
        let vipType = jsonInt(data, "vip_type", "vipType")
        // dfid：服务端下发就存回设备身份
        let dfid = jsonStr(data, "dfid")
        if !dfid.isEmpty {
            device.dfid = dfid
            saveDevice()
        }
        let credential = Credential(
            token: token,
            userid: userid,
            nickname: nickname.isEmpty ? "酷狗用户 \(userid)" : nickname,
            avatarURL: avatar,
            vipType: vipType,
            device: device,
            savedAt: Date().timeIntervalSince1970
        )
        ColderKeychain.save(credential, for: .kugou)
        let account = AuthStore.Account(
            platform: .kugou,
            nickname: credential.nickname,
            avatarURL: URL(string: avatar),
            vipLabel: Self.vipLabel(for: vipType)
        )
        auth.setAccount(account)
        return account
    }

    func cancel() {
        qrKey = nil
        qrContent = nil
    }

    func logout(auth: AuthStore) {
        ColderKeychain.delete(for: .kugou)
        auth.logout(.kugou)
    }

    // MARK: 画像 / 校验（供总协调调用）

    /// 已存账号画像：登录时画像已随轮询响应拿到并存进 Keychain，这里直接读；
    /// 若昵称缺失，调用方应提示用户重新扫码（酷狗无独立画像接口可补）。
    static func storedProfile() -> (nickname: String, avatarURL: URL?, vipLabel: String?)? {
        guard let cred: Credential = ColderKeychain.load(Credential.self, for: .kugou) else { return nil }
        return (cred.nickname, URL(string: cred.avatarURL), vipLabel(for: cred.vipType))
    }

    /// Cookie 头（API 组取链时用）：userid / token / KUGOU_API_MID / dfid，
    /// vipType > 0 时追加 vipType。
    nonisolated static func cookieHeader() -> String {
        guard let cred: Credential = ColderKeychain.load(Credential.self, for: .kugou) else { return "" }
        var parts = [
            "userid=\(cred.userid)",
            "token=\(cred.token)",
            "KUGOU_API_MID=\(cred.device.mid)",
        ]
        if !cred.device.dfid.isEmpty, cred.device.dfid != "-" {
            parts.append("dfid=\(cred.device.dfid)")
        }
        if cred.vipType > 0 { parts.append("vipType=\(cred.vipType)") }
        return parts.joined(separator: "; ")
    }

    // MARK: 内部

    private static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"

    private static func vipLabel(for vipType: Int) -> String? {
        switch vipType {
        case 6: return "超级VIP"
        case 11: return "豪华VIP"
        case 1...: return "VIP"
        default: return nil
        }
    }

    private static func loadOrCreateDevice() -> DeviceIdentity {
        if let raw = ColderKeychain.loadDevice(key: "kugou"),
           let data = raw.data(using: .utf8),
           let saved = try? JSONDecoder().decode(DeviceIdentity.self, from: data) {
            return saved
        }
        // 首次生成后不变（存在 Keychain 的设备记录里）
        let guid = UUID().uuidString.lowercased()
        let md5 = MD5.hex(guid)
        let midHex = String(md5.prefix(15))
        let midValue = UInt64(midHex, radix: 16) ?? 0
        let device = DeviceIdentity(
            guid: guid,
            mid: String(midValue),
            mac: RandomString.hexBytes(6),
            dev: RandomString.alphanumerics(16),
            dfid: "-"
        )
        if let data = try? JSONEncoder().encode(device),
           let raw = String(data: data, encoding: .utf8) {
            ColderKeychain.saveDevice(raw, key: "kugou")
        }
        return device
    }

    private func saveDevice() {
        if let data = try? JSONEncoder().encode(device),
           let raw = String(data: data, encoding: .utf8) {
            ColderKeychain.saveDevice(raw, key: "kugou")
        }
    }
}

// MARK: - 备注：/v1/user_verify 有效性校验（未接，原因如下）
//
// Coda 的 loginValidity 调 gateway.kugou.com/v1/user_verify，
// 要求 Android 签名（signature 字段，算法与 KugouAPI 的 androidSignature 同款）。
// Lizi 的 FoliaKugou 里有 gateway 签名逻辑，但 user_verify 的具体签名字段
// （哪些参数进签、签名 key）没有在对比报告里写全，本机也无法验证，
// 所以登录流不依赖它：有效性只靠轮询成功时拿到的 token + 后续取链是否成功判断。
// 若 API 组后续补 user_verify，按 KugouAPI.gateway 的签名方式拼
// GET https://gateway.kugou.com/v1/user_verify?userid=&token=&dfid=&mid= 即可。
