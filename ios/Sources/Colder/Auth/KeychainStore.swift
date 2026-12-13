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
    /// 最近一次保存的 OSStatus（失败时带进错误文案，方便真机诊断
    /// errSecMissingEntitlement -34018 等签名问题）。
    private(set) static var lastSaveStatus: OSStatus = errSecSuccess

    /// 每个平台一条记录，account = 平台 rawValue，value = JSON 编码的凭证。
    /// 返回是否真写进去了：finishLogin 写失败必须报错，不能假装登录成功。
    @discardableResult
    static func save<T: Encodable>(_ value: T, for platform: Platform) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else {
            AppLog.error("Keychain", "凭证 JSON 编码失败 account=\(platform.rawValue)，未保存")
            return false
        }
        let ok = save(data: data, account: platform.rawValue)
        if ok { ListDiskCache.invalidate(prefix: "my-playlists-\(platform.rawValue)") }
        return ok
    }

    static func load<T: Decodable>(_ type: T.Type, for platform: Platform) -> T? {
        guard let data = loadData(account: platform.rawValue) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func delete(for platform: Platform) {
        delete(account: platform.rawValue)
        ListDiskCache.invalidate(prefix: "my-playlists-\(platform.rawValue)")
    }

    /// 设备标识（非账号凭证，如酷狗 GUID / 汽水 deviceId / 波点 deviceId）也放 Keychain，
    /// 不放 UserDefaults。account = "device-<平台>"。
    @discardableResult
    static func saveDevice(_ value: String, key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return save(data: data, account: "device-\(key)")
    }

    static func loadDevice(key: String) -> String? {
        guard let data = loadData(account: "device-\(key)") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 通用字符串凭证（如哲风 cookies）：account 自定，只存本机 Keychain。
    @discardableResult
    static func saveString(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return save(data: data, account: account)
    }
    static func loadString(account: String) -> String? {
        guard let data = loadData(account: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func deleteString(account: String) { delete(account: account) }

    // MARK: 底层

    @discardableResult
    private static func save(data: Data, account: String) -> Bool {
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
        if status == errSecSuccess {
            lastSaveStatus = status
            AppLog.debug("Keychain", "save 更新成功 account=\(account) OSStatus=\(status) 字节数=\(data.count)")
            return true
        }
        if status == errSecItemNotFound {
            var add = query
            add.merge(attrs) { _, new in new }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            lastSaveStatus = addStatus
            if addStatus == errSecSuccess {
                AppLog.debug("Keychain", "save 新增成功 account=\(account) OSStatus=\(addStatus) 字节数=\(data.count)")
            } else {
                AppLog.error("Keychain", "save 新增失败 account=\(account) OSStatus=\(addStatus)")
            }
            return addStatus == errSecSuccess
        }
        lastSaveStatus = status
        AppLog.error("Keychain", "save 更新失败 account=\(account) OSStatus=\(status)")
        return false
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
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            // 查无此项是常态（未登录），不记；其他状态是真异常
            if status != errSecItemNotFound {
                AppLog.warn("Keychain", "load 失败 account=\(account) OSStatus=\(status)")
            }
            return nil
        }
        return result as? Data
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess {
            AppLog.info("Keychain", "delete 成功 account=\(account) OSStatus=\(status)")
        } else if status == errSecItemNotFound {
            AppLog.debug("Keychain", "delete 无此项（本来就没有）account=\(account) OSStatus=\(status)")
        } else {
            AppLog.error("Keychain", "delete 失败 account=\(account) OSStatus=\(status)")
        }
    }
}

// MARK: - 轻量 HTTP（URLSession 直连官方接口，不走任何中转）

enum AuthHTTP {
    /// 私有 session：ephemeral + 不收不发共享 Cookie 罐。
    /// URLSession.shared 的共享罐会把匿名响应 Set-Cookie 收进去，之后与手工
    /// Cookie 头一起发出去，新旧两份票据同发，上游判登录过期（Lizi 实测坑）。
    /// 登录流全部走这只 session，cookie 只手工收发（同 API 侧 ColderHTTP）。
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }()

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
        let (data, resp) = try await session.data(for: req)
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
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw AuthError.network("网络请求无响应")
        }
        let cookies: [String] = setCookieValues(from: http)
        return (data, cookies, http.statusCode)
    }

    /// 从 allHeaderFields 里遍历取 Set-Cookie（直接 as? [String: String] 转型不可靠）。
    /// Foundation 会把多条 Set-Cookie 合并成一条逗号分隔的字符串，必须逗号感知
    /// 切分后逐条返回，否则多条 cookie 只剩第一条（MUSIC_U 等关键票据会丢）。
    static func setCookieValues(from http: HTTPURLResponse) -> [String] {
        var out: [String] = []
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, ks.lowercased() == "set-cookie",
               let vs = v as? String {
                out.append(contentsOf: splitSetCookieHeader(vs))
            }
        }
        return out
    }

    /// 逗号感知切分合并的 Set-Cookie：只在「, 后跟 token=」处切，
    /// Expires 日期里的逗号（如 "Expires=Wed, 21 Oct ..."）后面跟的是
    /// 日期数字+空格、不是 token=，不会被误切。
    static func splitSetCookieHeader(_ raw: String) -> [String] {
        let tokenChars = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "!#$%&'*+-.^_`|~"))
        var parts: [String] = []
        var start = raw.startIndex
        var i = raw.startIndex
        while i < raw.endIndex {
            if raw[i] == "," {
                var j = raw.index(after: i)
                while j < raw.endIndex, raw[j] == " " { j = raw.index(after: j) }
                var k = j
                while k < raw.endIndex,
                      let scalar = raw[k].unicodeScalars.first,
                      raw[k].unicodeScalars.count == 1,
                      tokenChars.contains(scalar) {
                    k = raw.index(after: k)
                }
                if k > j, k < raw.endIndex, raw[k] == "=" {
                    parts.append(String(raw[start..<i])
                        .trimmingCharacters(in: .whitespaces))
                    start = j
                    i = k
                    continue
                }
            }
            i = raw.index(after: i)
        }
        parts.append(String(raw[start...]).trimmingCharacters(in: .whitespaces))
        return parts.filter { !$0.isEmpty }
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
            // 入参可能仍是合并串（调用方直接传原始头时），再切一遍兜底
            for single in splitSetCookieHeader(raw) {
                // 一条 Set-Cookie 只取第一个 "k=v" 段，后面是属性（Path/Expires/HttpOnly）
                let first = single.split(separator: ";", maxSplits: 1).first.map(String.init) ?? single
                let kv = first.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let name = String(kv[0]).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                jar[name] = String(kv[1]).trimmingCharacters(in: .whitespaces)
            }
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
