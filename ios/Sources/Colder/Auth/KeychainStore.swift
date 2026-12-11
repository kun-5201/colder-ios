import Foundation
import Security
import CommonCrypto

// MARK: - 登录错误（只传阶段与业务码，不含任何凭证内容）

enum AuthError: LocalizedError {
    case network(String)
    case invalidResponse(String)
    case expired(String)
    case cancelled
    case upstream(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .network(let m): return m
        case .invalidResponse(let m): return m
        case .expired(let m): return m
        case .cancelled: return "已取消"
        case .upstream(_, let m): return m
        }
    }
}

// MARK: - 扫码状态机（各平台 flow 统一映射到这 5 态）

enum QRLoginState: Equatable {
    case waiting
    case scanned(nickname: String?)
    case expired
    case confirmed
    case failed(String)
}

// MARK: - 扫码登录 flow 协议（LoginSheet 只认这个协议）

@MainActor
protocol QRLoginFlow: AnyObject {
    var platform: Platform { get }
    /// 扫码提示，如“请用网易云音乐 App 扫码”
    var scanHint: String { get }
    /// 轮询间隔（秒）
    var pollInterval: TimeInterval { get }
    /// CIFilter 本地画码用的扫码内容；图片型二维码（QQ ptqrshow / 汽水上游给图）时为 nil
    var qrContent: String? { get }
    /// 上游直接给图的二维码（QQ ptqrshow 图片 / 汽水 base64 PNG 解码后）
    var qrImageData: Data? { get }

    /// 取码（成功后 qrContent / qrImageData 就绪）
    func fetchQR() async throws
    /// 轮一轮状态
    func pollOnce() async throws -> QRLoginState
    /// 轮询确认后：换凭证、取画像、凭证进 Keychain、返回 Account
    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account
    /// 取消（尽力通知上游，不阻塞关闭）
    func cancel()
    /// 登出：清 Keychain 里本平台凭证
    func logout(auth: AuthStore)
}

// MARK: - Keychain：凭证唯一落点

/// 凭证只进 Keychain（kSecClassGenericPassword，service "colder-accounts"，
/// kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly）。
/// 绝不写 UserDefaults、绝不写明文 cookies.json、绝不记日志。
enum ColderKeychain {
    static let service = "colder-accounts"

    /// 每个平台一条记录，account = 平台 rawValue，value = JSON 编码的凭证
    static func save<T: Encodable>(_ value: T, for platform: Platform) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        save(data: data, account: platform.rawValue)
    }

    static func load<T: Decodable>(_ type: T.Type, for platform: Platform) -> T? {
        guard let data = loadData(account: platform.rawValue) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func delete(for platform: Platform) {
        delete(account: platform.rawValue)
    }

    /// 设备标识（非账号凭证，如酷狗 GUID / 汽水 deviceId / 波点 deviceId）也放 Keychain，
    /// 不放 UserDefaults。account = "device-<平台>"。
    static func saveDevice(_ value: String, key: String) {
        guard let data = value.data(using: .utf8) else { return }
        save(data: data, account: "device-\(key)")
    }

    static func loadDevice(key: String) -> String? {
        guard let data = loadData(account: "device-\(key)") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: 底层

    private static func save(data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attrs) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private static func loadData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 轻量 HTTP（URLSession 直连官方接口，不走任何中转）

enum AuthHTTP {
    /// 返回 (JSON 对象, HTTP 响应头里的 Set-Cookie 值列表)
    @discardableResult
    static func json(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> (obj: [String: Any], setCookies: [String]) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AuthError.network("网络请求无响应")
        }
        let cookies: [String] = setCookieValues(from: http)
        guard (200...299).contains(http.statusCode) else {
            throw AuthError.network("接口返回 HTTP \(http.statusCode)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AuthError.invalidResponse("接口返回无法解析")
        }
        return (obj, cookies)
    }

    /// 只取原始字节（QQ ptqrshow 二维码图等），返回 (数据, Set-Cookie)
    static func raw(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> (data: Data, setCookies: [String], status: Int) {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AuthError.network("网络请求无响应")
        }
        let cookies: [String] = setCookieValues(from: http)
        return (data, cookies, http.statusCode)
    }

    /// 从 allHeaderFields 里遍历取 Set-Cookie（直接 as? [String: String] 转型不可靠）
    static func setCookieValues(from http: HTTPURLResponse) -> [String] {
        var out: [String] = []
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, ks.lowercased() == "set-cookie",
               let vs = v as? String {
                out.append(vs)
            }
        }
        return out
    }

    /// form 表单编码（application/x-www-form-urlencoded）
    static func formBody(_ pairs: [(String, String)]) -> Data {
        Data(formEncode(pairs).utf8)
    }

    static func formEncode(_ pairs: [(String, String)]) -> String {
        pairs.map { k, v in
            "\(percentEncode(k))=\(percentEncode(v))"
        }.joined(separator: "&")
    }

    static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// "a=b; c=d" 形式的 Cookie 头解析成字典（只取键值，不记日志）
    static func parseCookieHeader(_ header: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in header.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespaces)
            let v = kv[1].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    /// 多条 Set-Cookie 合并进已有 Cookie 字典（同名覆盖）
    static func mergeSetCookies(_ setCookies: [String], into jar: inout [String: String]) {
        for raw in setCookies {
            // 一条 Set-Cookie 只取第一个 "k=v" 段，后面是属性（Path/Expires/HttpOnly）
            let first = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
            let kv = first.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            jar[String(kv[0]).trimmingCharacters(in: .whitespaces)] =
                String(kv[1]).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Cookie 字典拼成请求头
    static func cookieHeader(_ jar: [String: String]) -> String {
        jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }
}

// MARK: - JSON 取值小工具（字段缺失时给空值，不崩）

func jsonDict(_ obj: Any?) -> [String: Any] { obj as? [String: Any] ?? [:] }

func jsonStr(_ dict: [String: Any], _ keys: String...) -> String {
    for k in keys {
        if let s = dict[k] as? String, !s.isEmpty { return s }
        if let n = dict[k] as? NSNumber { return n.stringValue }
    }
    return ""
}

func jsonInt(_ dict: [String: Any], _ keys: String...) -> Int {
    for k in keys {
        if let n = dict[k] as? NSNumber { return n.intValue }
        if let s = dict[k] as? String, let v = Int(s) { return v }
    }
    return 0
}

func jsonDouble(_ dict: [String: Any], _ keys: String...) -> Double {
    for k in keys {
        if let n = dict[k] as? NSNumber { return n.doubleValue }
        if let s = dict[k] as? String, let v = Double(s) { return v }
    }
    return 0
}

func jsonBool(_ dict: [String: Any], _ keys: String...) -> Bool? {
    for k in keys {
        if let b = dict[k] as? Bool { return b }
        if let n = dict[k] as? NSNumber { return n.boolValue }
    }
    return nil
}

// MARK: - MD5（波点签名、网易 eapi 摘要共用）

enum MD5 {
    static func hex(_ text: String) -> String {
        guard let data = text.data(using: .utf8) else { return "" }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 随机串

enum RandomString {
    static func hexBytes(_ count: Int) -> String {
        (0..<count).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func alphanumerics(_ count: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return (0..<count).map { _ in String(chars[Int.random(in: 0..<chars.count)]) }.joined()
    }

    static func digits(_ count: Int) -> String {
        (0..<count).map { _ in String(Int.random(in: 0...9)) }.joined()
    }
}
