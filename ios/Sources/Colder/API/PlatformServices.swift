import Foundation
import CommonCrypto
import Compression

// MARK: - 平台服务注册（总协调在 ColderState 里调一次）

/// 把各平台服务全部注册进注册表。酷狗概念版只保留登录+听歌领会员
/// （2026-12-19 用户定），不作为独立内容平台出现（各内容面只遍历
/// contentPlatforms）；服务仍注册，只为概念版歌单合并进酷狗歌单后
/// 点进取曲/播放走概念版账号（同日用户定歌单合并）。
enum PlatformServices {
    @MainActor static func registerAll(into registry: PlatformRegistry) {
        registry.register(NeteaseAPIService())
        registry.register(QQMusicAPIService())
        registry.register(KugouAPIService())
        registry.register(KugouAPIService(platform: .kugouLite))
        registry.register(QishuiAPIService())
        registry.register(BodianAPIService())
        registry.register(AppleMusicAPIService())
        registry.register(LXService())
        registry.register(DJAPIService())
    }
}

// MARK: - 登录凭证读取接口（登录组提供）
//
// 登录组（Auth/）需要实现这个协议，并把实例挂到 `ColderCredentials.provider`。
// 凭证只读：这里不写任何 Keychain 代码，字段值由登录组从 Keychain 读出。
// 未登录的平台返回 [:]，各服务自动走游客态。
//
// 字段名约定（登录组按此提供；缺字段 = 该路能力不可用，不报错、只降级）：
// - 网易 .netease：["MUSIC_U": ..., "__csrf": ...]
// - QQ .qq：["musickey": ..., "uin": ..., "loginType": "1", "cookie": <整罐 Cookie 头>]
// - 酷狗 .kugou：["token": ..., "userid": ..., "vip_type": ..., "vip_token": ...,
//   "cookie": <整罐 Cookie 头>]
// - 汽水 .qishui：["ticket": ..., "guardKey": ..., "guardCert": ..., "guardTsSign": ...,
//   "accessCode": ..., "deviceId": ..., "userId": ...]
// - 波点 .bodian：["uid": ..., "token": ...]
// - DJ串烧 .dj：["uid": ..., "token": ...]
protocol ColderCredentialProvider: AnyObject {
    func credentialFields(for platform: Platform) -> [String: String]
}

enum ColderCredentials {
    static weak var provider: (any ColderCredentialProvider)?

    static func fields(for platform: Platform) -> [String: String] {
        provider?.credentialFields(for: platform) ?? [:]
    }

    static func cookieHeader(for platform: Platform) -> String? {
        guard let c = fields(for: platform)["cookie"], !c.isEmpty else { return nil }
        return c
    }
}

// MARK: - 通用错误

func colderError(_ message: String, code: Int = 2) -> NSError {
    NSError(domain: "colder", code: code, userInfo: [NSLocalizedDescriptionKey: message])
}

// MARK: - 列表加载失败原因（界面显示真实原因用）
//
// PlatformRegistry / ColderState 的列表加载是「失败回空列表」的口径，
// 错误原因到不了界面，界面只能显示「暂无」。各平台服务在列表接口失败时
// 把带接口+业务码的原因记到这里（成功时清掉），界面加载完读出来显示；
// 只记原因文案，不记任何凭证。
enum ColderLoadErrors {
    enum Kind: String {
        case recommendedPlaylists
        case myPlaylists
        case playlistTracks
        case recommend
    }

    private static let lock = NSLock()
    private static var messages: [String: String] = [:]

    private static func key(_ platform: Platform, _ kind: Kind) -> String {
        "\(platform.rawValue):\(kind.rawValue)"
    }

    static func record(_ message: String, platform: Platform, kind: Kind) {
        lock.lock()
        messages[key(platform, kind)] = message
        lock.unlock()
    }

    static func clear(platform: Platform, kind: Kind) {
        lock.lock()
        messages.removeValue(forKey: key(platform, kind))
        lock.unlock()
    }

    static func message(platform: Platform, kind: Kind) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return messages[key(platform, kind)]
    }
}

// MARK: - JSON 宽容读取

func cdStr(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }

func cdNum(_ v: Any?) -> Int {
    if let n = v as? Int { return n }
    if let n = v as? NSNumber { return n.intValue }
    if let s = v as? String, let n = Int(s) { return n }
    if let f = v as? Double, f.isFinite { return Int(min(max(f, -9e15), 9e15)) }
    return 0
}

func cdInt(_ d: [String: Any], _ k: String) -> Int { cdNum(d[k]) }

func cdArr(_ d: [String: Any], _ k: String) -> [[String: Any]] { d[k] as? [[String: Any]] ?? [] }

func cdDict(_ d: [String: Any], _ k: String) -> [String: Any] { d[k] as? [String: Any] ?? [:] }

func cdStrOrNum(_ d: [String: Any], _ k: String) -> String {
    if let s = d[k] as? String { return s }
    if let n = d[k] as? NSNumber { return n.stringValue }
    return ""
}

func cdFirstStr(_ d: [String: Any], _ keys: String...) -> String {
    for k in keys {
        let s = cdStr(d, k)
        if !s.isEmpty { return s }
    }
    return ""
}

func cdFirstInt(_ d: [String: Any], _ keys: String...) -> Int {
    for k in keys where d[k] != nil { return cdInt(d, k) }
    return 0
}

// MARK: - HTTP（专用 session，不走共享 Cookie 罐）
//
// 教训（Lizi 实测）：URLSession.shared 自带共享 Cookie 罐，匿名请求回的
// Set-Cookie 会被收进罐，之后带登录 Cookie 的请求发出去时新旧两份签名
// 一起发，上游直接判登录过期。这里所有平台请求都走这只私有 session，
// 只有各服务显式设置的 Cookie 头会被发出去。
enum ColderHTTP {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        // 平台接口全是动态数据：禁用 URLCache，否则发现页下拉/切平台
        // 可能直接吃旧响应、一直那几首歌（2026-12-13 用户报）。
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    static func fetch(url: URL, headers: [String: String] = [:], method: String = "GET",
                      body: Data? = nil, timeout: TimeInterval = 20) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw colderError("无 HTTP 响应")
        }
        return (data, http)
    }

    static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func jsonData(_ obj: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: obj)
    }
}

// MARK: - MD5（CommonCrypto）

enum ColderCrypto {
    static func md5Hex(_ text: String) -> String {
        guard let data = text.data(using: .utf8) else { return "" }
        return md5Hex(data)
    }

    static func md5Hex(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 设备身份（非账号凭证，存 UserDefaults 即可）

enum ColderDevice {
    static func persistedID(key: String, generate: () -> String) -> String {
        if let v = UserDefaults.standard.string(forKey: key), !v.isEmpty { return v }
        let v = generate()
        UserDefaults.standard.set(v, forKey: key)
        return v
    }
}

/// 表单编码（URLSearchParams 同款）：未保留字符 [0-9A-Za-z*-._] 原样，
/// 空格 → +，其余字节 → %XX。`.urlQueryAllowed` 会把值里的 + 原样留下
///（服务端解成空格）还会漏编 & 与 =，签名与解析都会错，不能用。
func colderFormEncode(_ s: String) -> String {
    var out = ""
    for byte in s.utf8 {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2A, 0x2D, 0x2E, 0x5F:
            out.append(Character(UnicodeScalar(byte)))
        case 0x20:
            out.append("+")
        default:
            out.append(String(format: "%%%02X", byte))
        }
    }
    return out
}

func colderFormEncodePairs(_ pairs: [(String, String)]) -> String {
    pairs.map { "\(colderFormEncode($0.0))=\(colderFormEncode($0.1))" }.joined(separator: "&")
}

// MARK: - 歌词解析

/// LRC 行级解析：`[mm:ss.xx]文本` → [LyricLine]；`<...>` 逐字标签先剥掉。
/// 拿不到时间戳的行跳过，不编假时间。
func parseLRC(_ text: String) -> [LyricLine] {
    var out: [LyricLine] = []
    let re = try? NSRegularExpression(pattern: #"^\[(\d+):(\d+(?:[.:]\d+)?)\](.*)$"#)
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, let re else { continue }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4 else { continue }
        let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
        let ss = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
        var content = ns.substring(with: m.range(at: 3))
        content = content.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { continue }
        out.append(LyricLine(time: mm * 60 + ss, text: content))
    }
    return out.sorted { $0.time < $1.time }
}

/// KRC 行格式 `[起始ms,时长ms]<字偏移,字时长,0>字…` → 行级 LRC 文本。
func krcToLrc(_ krc: String) -> String {
    var out: [String] = []
    let lineRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    for raw in krc.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineRe else { continue }
        let ns = line as NSString
        guard let m = lineRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4,
              let r1 = Range(m.range(at: 1), in: line),
              let r3 = Range(m.range(at: 3), in: line) else { continue }
        let start = Int(line[r1]) ?? 0
        let content = String(line[r3])
            .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { continue }
        out.append("[\(String(format: "%02d:%05.2f", start / 60000, Double(start % 60000) / 1000.0))]\(content)")
    }
    return out.joined(separator: "\n")
}

/// 逐字 YRC（`[行起点,行时长](字绝对起点,字时长,0)字…`）→ 行级 LRC 文本。
/// YRC 的词标签是绝对毫秒，直接取行起点 + 行文本。
func yrcToLrc(_ yrc: String) -> String {
    var out: [String] = []
    let lineRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    for raw in yrc.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineRe else { continue }
        let ns = line as NSString
        guard let m = lineRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4,
              let r1 = Range(m.range(at: 1), in: line),
              let r3 = Range(m.range(at: 3), in: line) else { continue }
        let start = Int(line[r1]) ?? 0
        let content = String(line[r3])
            .replacingOccurrences(of: "\\(\\d+,\\d+,\\d+\\)", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { continue }
        out.append("[\(String(format: "%02d:%05.2f", start / 60000, Double(start % 60000) / 1000.0))]\(content)")
    }
    return out.joined(separator: "\n")
}

/// zlib 解压（COMPRESSION_ZLIB 是裸 DEFLATE；缓冲不够 ×4 再试）。
/// KRC 解出的是带 78 9c 头的 zlib 包装流：裸解失败时剥 2 字节头 +
/// 4 字节 Adler 校验再试，否则酷狗歌词一直是空的。
func colderZlibInflate(_ data: Data) -> Data? {
    guard !data.isEmpty else { return nil }
    // 系统 zlib 流式 inflate 优先（Compression 框架真机解 QRC/KRC
    // 恒失败，2026-12-14 日志实证），失败再退旧裸解。
    if let out = QQMusicAPIService.qrcInflate(data) { return out }
    if let out = colderRawInflate(data) { return out }
    // zlib 包装（78 xx 头 + adler32 尾）：Apple COMPRESSION_ZLIB
    // 实为 raw deflate，要剥头尾；QRC 密文 ECB 分组尾部还有
    // 0 填充，剥 adler 前先去尾零，否则 deflate 流带垃圾尾
    // 解不开（2026-12-14 QQ QRC 两路解密都空根因）。
    var trimmed = data
    while trimmed.last == 0 { trimmed.removeLast() }
    if trimmed.count > 6, trimmed[0] == 0x78 {
        if let out = colderRawInflate(Data(trimmed.dropFirst(2).dropLast(4))) { return out }
        if let out = colderRawInflate(Data(trimmed.dropFirst(2))) { return out }
    }
    if trimmed.count != data.count, let out = colderRawInflate(trimmed) { return out }
    return nil
}

private func colderRawInflate(_ data: Data) -> Data? {
    guard !data.isEmpty else { return nil }
    var size = max(data.count * 8, 65536)
    for _ in 0..<4 {
        var out = Data(count: size)
        var decoded = 0
        let ok: Bool = data.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                guard let s = src.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                decoded = compression_decode_buffer(d, size, s, data.count, nil, COMPRESSION_ZLIB)
                return decoded > 0
            }
        }
        if ok { out.count = decoded; return out }
        size *= 4
    }
    return nil
}

/// 逐字歌词解析（照开源流程：网易 yrc / 酷狗 krc / 汽水 KRC 形）。
/// yrc 行：[startMs,durMs](s,d,0)字(s,d,0)字…
func parseYRC(_ text: String) -> [LyricLine] {
    var out: [LyricLine] = []
    let lineRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    let wordRe = try? NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)"#)
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineRe, let wordRe else { continue }
        let ns = line as NSString
        guard let m = lineRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4,
              let r1 = Range(m.range(at: 1), in: line),
              let r3 = Range(m.range(at: 3), in: line) else { continue }
        let startMs = Double(line[r1]) ?? 0
        let content = String(line[r3])
        let cns = content as NSString
        let matches = wordRe.matches(in: content, range: NSRange(location: 0, length: cns.length))
        var words: [LyricWord] = []
        for (i, wm) in matches.enumerated() {
            guard wm.numberOfRanges == 3,
                  let sr = Range(wm.range(at: 1), in: content),
                  let dr = Range(wm.range(at: 2), in: content) else { continue }
            let textStart = wm.range.location + wm.range.length
            let textEnd = i + 1 < matches.count ? matches[i + 1].range.location : cns.length
            guard textEnd > textStart else { continue }
            let wtext = cns.substring(with: NSRange(location: textStart, length: textEnd - textStart))
            if wtext.isEmpty { continue }
            words.append(LyricWord(text: wtext,
                                   start: (Double(content[sr]) ?? startMs) / 1000,
                                   duration: max(0.05, (Double(content[dr]) ?? 300) / 1000)))
        }
        let joined = words.map(\.text).joined()
            .trimmingCharacters(in: .whitespaces)
        if !joined.isEmpty {
            out.append(LyricLine(time: startMs / 1000, text: joined, words: words))
        }
    }
    return out.sorted { $0.time < $1.time }
}

/// krc 行：[startMs,durMs]<offMs,durMs,0>字<offMs,durMs,0>字…
/// （酷狗 KRC 与汽水 lyric_entity 同形）。
func parseKRC(_ text: String) -> [LyricLine] {
    var out: [LyricLine] = []
    let lineRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    let wordRe = try? NSRegularExpression(pattern: #"<(\d+),(\d+),-?\d+>"#)
    for raw in text.components(separatedBy: "\n") {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineRe, let wordRe else { continue }
        let ns = line as NSString
        guard let m = lineRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4,
              let r1 = Range(m.range(at: 1), in: line),
              let r3 = Range(m.range(at: 3), in: line) else { continue }
        let startMs = Double(line[r1]) ?? 0
        let content = String(line[r3])
        let cns = content as NSString
        let matches = wordRe.matches(in: content, range: NSRange(location: 0, length: cns.length))
        var words: [LyricWord] = []
        for (i, wm) in matches.enumerated() {
            guard wm.numberOfRanges == 3,
                  let sr = Range(wm.range(at: 1), in: content),
                  let dr = Range(wm.range(at: 2), in: content) else { continue }
            let textStart = wm.range.location + wm.range.length
            let textEnd = i + 1 < matches.count ? matches[i + 1].range.location : cns.length
            guard textEnd > textStart else { continue }
            let wtext = cns.substring(with: NSRange(location: textStart, length: textEnd - textStart))
            if wtext.isEmpty { continue }
            words.append(LyricWord(text: wtext,
                                   start: (startMs + (Double(content[sr]) ?? 0)) / 1000,
                                   duration: max(0.05, (Double(content[dr]) ?? 300) / 1000)))
        }
        let joined = words.map(\.text).joined()
            .trimmingCharacters(in: .whitespaces)
        if !joined.isEmpty {
            out.append(LyricLine(time: startMs / 1000, text: joined, words: words))
        }
    }
    return out.sorted { $0.time < $1.time }
}

/// 把翻译 LRC 按时间对齐并入主歌词（容差 0.6 秒）。
func mergeLyricTranslation(_ lines: [LyricLine], translation: [LyricLine]) -> [LyricLine] {
    guard !translation.isEmpty else { return lines }
    return lines.map { line in
        var l = line
        if let t = translation.min(by: { abs($0.time - line.time) < abs($1.time - line.time) }),
           abs(t.time - line.time) < 0.6, t.text != line.text {
            l.translation = t.text
        }
        return l
    }
}
