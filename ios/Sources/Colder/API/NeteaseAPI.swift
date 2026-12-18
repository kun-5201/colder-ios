import Foundation
import CommonCrypto
import Security

// MARK: - 网易云 weapi / eapi 加密
//
// 流程与常量见 ~/workspace/lizi-ios/specs/netease.md §3、§4（Lizi 自家实现，
// 只学流程；这里按规格重写）。
// - weapi：AES-128-CBC 两段式（PRESET_KEY → 随机 key）+ RSA 模幂 encSecKey。
// - eapi：明文 = 路径 + "-36cd479b6b5-" + JSON(含 header) + "-36cd479b6b5-" + MD5，
//   AES-128-ECB 加密后转大写 hex；签名路径用 /api/... 形式，实际打到 /eapi/...。
// - 密钥、token、账号绝不写进代码；MUSIC_U/__csrf 只从 ColderCredentials 读。
enum ColderNetEaseCrypto {
    static let presetKey = "0CoJUm6Qyw8W8jud"
    static let iv = "0102030405060708"
    static let pubKey = "010001"
    static let modulus = "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"
    static let eapiKey = "e82ckenh8dichen8"
    static let eapiSep = "-36cd479b6b5-"

    private static let base62 = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    static func randomKey() -> String {
        (0..<16).map { _ in String(base62[Int.random(in: 0..<62)]) }.joined()
    }

    private static func aesEncrypt(_ data: Data, key: Data, iv: Data?, mode: CCOptions) -> Data? {
        var outLen = 0
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let outCapacity = out.count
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

    static func aesCBC(_ text: String, key: String) -> String? {
        guard let data = text.data(using: .utf8),
              let keyData = key.data(using: .utf8),
              let ivData = iv.data(using: .utf8),
              let enc = aesEncrypt(data, key: keyData, iv: ivData, mode: CCOptions(kCCOptionPKCS7Padding)) else { return nil }
        return enc.base64EncodedString()
    }

    static func aesECBHex(_ text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let keyData = eapiKey.data(using: .utf8),
              let enc = aesEncrypt(data, key: keyData, iv: nil, mode: CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)) else { return nil }
        return enc.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: RSA（原始 RSA：m^e mod n）

    private static var cachedPublicKey: SecKey?
    private static let publicKeyLock = NSLock()

    static func rsaPublicKey() -> SecKey? {
        publicKeyLock.lock()
        defer { publicKeyLock.unlock() }
        if let k = cachedPublicKey { return k }
        let modulusBytes = hexToData(modulus)
        let exponentBytes = hexToData(pubKey)
        var inner = Data()
        inner.append(derInteger(modulusBytes))
        inner.append(derInteger(exponentBytes))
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

    private static func derLength(_ n: Int) -> Data {
        if n < 128 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    private static func derInteger(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var start = 0
        while start + 1 < bytes.count && bytes[start] == 0x00 { start += 1 }
        var body: [UInt8] = bytes.isEmpty ? [0x00] : Array(bytes[start...])
        if body[0] & 0x80 != 0 { body = [0x00] + body }
        return Data([0x02]) + derLength(body.count) + Data(body)
    }

    private static func derSequence(_ body: Data) -> Data { Data([0x30]) + derLength(body.count) + body }
    private static func derBitString(_ body: Data) -> Data { Data([0x03]) + derLength(body.count) + body }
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

    static func rsaEncrypt(_ text: String) -> String? {
        let reversed = String(text.reversed())
        guard let reversedData = reversed.data(using: .utf8),
              let key = rsaPublicKey() else { return nil }
        let modulusLen = 128
        var plain = Data(count: modulusLen)
        if reversedData.count > modulusLen { return nil }
        plain.replaceSubrange(modulusLen - reversedData.count..<modulusLen, with: reversedData)
        var error: Unmanaged<CFError>?
        guard let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, plain as CFData, &error) as Data? else { return nil }
        return cipher.map { String(format: "%02x", $0) }.joined()
    }

    static func weapi(_ object: [String: Any]) -> (params: String, encSecKey: String)? {
        guard let json = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: json, encoding: .utf8) else { return nil }
        let key = randomKey()
        guard let step1 = aesCBC(text, key: presetKey),
              let params = aesCBC(step1, key: key),
              let encSecKey = rsaEncrypt(key) else { return nil }
        return (params, encSecKey)
    }

    // eapi header：deviceId 固定 "kumone"（Moumusic 同款固定值；
    // 进程内随机 id 会被网易当不可信客户端）。
    static func eapiHeader(csrf: String = "") -> [String: Any] {
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        return [
            "osver": "Microsoft-Windows-10-Professional-build-19045-64bit",
            "deviceId": "kumone",
            "appver": "3.1.17.204416",
            "versioncode": "140",
            "mobilename": "",
            "buildver": String(nowMs / 1000).prefix(10).description,
            "resolution": "1920x1080",
            "__csrf": csrf,
            "os": "pc",
            "channel": "netease",
            "requestId": "\(nowMs)_\(String(format: "%04d", Int.random(in: 0..<1000)))",
        ]
    }

    static func eapi(apiPath: String, object: [String: Any], csrf: String = "") -> String? {
        var merged = object
        merged["header"] = eapiHeader(csrf: csrf)
        guard let json = try? JSONSerialization.data(withJSONObject: merged),
              let text = String(data: json, encoding: .utf8) else { return nil }
        let digest = ColderCrypto.md5Hex("nobody" + apiPath + "use" + text + "md5forencrypt")
        let plain = apiPath + eapiSep + text + eapiSep + digest
        return aesECBHex(plain)
    }
}

// MARK: - 网易云服务
//
// 路由（Lizi 规格 netease.md + Lizi NetEase.swift 校验过的通道）：
// - 推荐：weapi /personalized/newsong（新歌速递，匿名可用）
// - 搜索：eapi /cloudsearch/pc type 1（回的歌自带 al.picUrl，不用再补封面）
// - 取链：eapi /song/enhance/player/url/v1（encodeType 恒 flac；未登录上游
//   仍降级到 exhigh 320k，返回的 level/br 原样透传、如实显示）
// - 歌词：weapi /song/lyric/v1（逐字 yrc 只在登录后下发，匿名只有行级 lrc）
// 游客态全程可用；登录后 MUSIC_U 进 Cookie 头，音质与逐字歌词随之上线。
final class NeteaseAPIService: PlatformService {
    var platform: Platform { .netease }

    private static let baseURL = "https://music.163.com"
    private static let weapiUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    private static let neteaseUA = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.17.204416"

    private var csrf: String { ColderCredentials.fields(for: .netease)["__csrf"] ?? "" }

    /// 整罐 Cookie：登录时下发的 NMTID 等 + 设备指纹 cookie 一起带，
    /// 与登录 eapi 同一口径。旧版只带 MUSIC_U+__csrf 两项，VIP 歌
    /// （fee=1/8 payed=1）官方给链但 CDN 全档 403、免费歌（fee=0）
    /// 正常 206（2026-12-13 1.0.18–1.0.21 日志实证），疑会话不完整
    /// 被上游当不可信客户端、直链签名不认。只记键数，绝不记值。
    private var cookieHeader: String {
        let f = ColderCredentials.fields(for: .netease)
        var jar: [String: String] = [:]
        if let device = UserDefaults.standard.dictionary(forKey: "colder.netease.deviceCookies") as? [String: String] {
            for (k, v) in device { jar[k] = v }
        }
        for pair in (f["cookie"] ?? "").split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                jar[kv[0].trimmingCharacters(in: .whitespaces)] = String(kv[1])
            }
        }
        if let m = f["MUSIC_U"], !m.isEmpty { jar["MUSIC_U"] = m }
        if let c = f["__csrf"], !c.isEmpty { jar["__csrf"] = c }
        return jar.keys.sorted().map { "\($0)=\(jar[$0] ?? "")" }.joined(separator: "; ")
    }

    private var cookieKeyCount: Int {
        cookieHeader.split(separator: ";").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    // MARK: 传输

    private func fetchUpstream(url: URL, headers: [String: String], body: Data,
                               timeout: TimeInterval = 15, attempts: Int = 2) async throws -> [String: Any] {
        var lastError: Error?
        for attempt in 0..<max(1, attempts) {
            do {
                var req = URLRequest(url: url, timeoutInterval: timeout)
                req.httpMethod = "POST"
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                req.httpBody = body
                let (data, resp) = try await ColderHTTP.session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw colderError("网易无 HTTP 响应")
                }
                guard let obj = ColderHTTP.jsonObject(data) else {
                    throw colderError("网易返回无法解析")
                }
                _ = http
                return obj
            } catch {
                lastError = error
                if attempt < max(1, attempts) - 1 {
                    try? await Task.sleep(nanoseconds: UInt64(400 * (attempt + 1)) * 1_000_000)
                }
            }
        }
        throw lastError ?? colderError("网易上游失败")
    }

    /// form-urlencoded：必须用严格字符集（.urlQueryAllowed 不转义 +，
    /// 而 weapi 的 params 是 base64（含 +），+ 会被服务端解成空格 →
    /// base64 损坏 → AES 解密失败）。
    private func formBody(_ fields: [(String, String)]) -> Data {
        let strict = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let s = fields.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: strict) ?? "")"
        }.joined(separator: "&")
        return Data(s.utf8)
    }

    func weapiRequest(_ apiPath: String, _ payload: [String: Any]) async throws -> [String: Any] {
        var obj = payload
        obj["csrf_token"] = csrf
        guard let enc = ColderNetEaseCrypto.weapi(obj) else {
            throw colderError("weapi 加密失败")
        }
        let url = URL(string: Self.baseURL + "/weapi" + apiPath)!
        let headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "User-Agent": Self.weapiUA,
            "Cookie": cookieHeader,
            "X-Real-IP": "118.88.88.88",
            "X-Forwarded-For": "118.88.88.88",
        ]
        let body = formBody([("params", enc.params), ("encSecKey", enc.encSecKey), ("csrf_token", csrf)])
        return try await fetchUpstream(url: url, headers: headers, body: body)
    }

    private func eapiRequest(_ apiPath: String, _ payload: [String: Any]) async throws -> [String: Any] {
        let signedPath = apiPath.hasPrefix("/api") ? apiPath : "/api" + apiPath
        guard let params = ColderNetEaseCrypto.eapi(apiPath: signedPath, object: payload, csrf: csrf) else {
            throw colderError("eapi 加密失败")
        }
        let url = URL(string: Self.baseURL + "/eapi" + apiPath)!
        // eapi 绝不带伪造 X-Real-IP/X-Forwarded-For（照 lizikun/Coda：
        // 只有 weapi 带）。CDN 直链 authSecret 按取链时声明的 IP 签发，
        // 伪造 118.88.88.88 后真机真实 IP 拉流全档 403（fee=1 payed=1
        // 会员已购也 403，2026-12-12 真机日志实证）。
        let headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "Origin": "https://music.163.com",
            "User-Agent": Self.neteaseUA,
            "Cookie": cookieHeader,
        ]
        let body = formBody([("params", params)])
        return try await fetchUpstream(url: url, headers: headers, body: body)
    }

    // MARK: 归一化

    private func toTrack(_ s: [String: Any]) -> Track? {
        guard let id = s["id"] as? Int ?? (s["id"] as? NSNumber)?.intValue else { return nil }
        let artists = (s["ar"] as? [[String: Any]]) ?? (s["artists"] as? [[String: Any]]) ?? []
        let album = (s["al"] as? [String: Any]) ?? (s["album"] as? [String: Any]) ?? [:]
        let names = artists.compactMap { $0["name"] as? String }
        let cover = cdFirstStr(album, "picUrl", "blurPicUrl")
        var coverStr = cover.isEmpty ? cdFirstStr(s, "picUrl", "coverImgUrl") : cover
        // 封面 http 升 https（ATS 默认拦 http；p1.music.126.net 支持 https）。
        if coverStr.hasPrefix("http://") {
            coverStr = "https://" + coverStr.dropFirst("http://".count)
        }
        // 封面规则（SPEC.md）：recommend/search 返回的每首歌必须有真实专辑封面；
        // 拿不到封面的歌不进列表，宁可少一首也不拿没封面的顶。
        guard !coverStr.isEmpty, URL(string: coverStr) != nil else { return nil }
        let dt = cdInt(s, "dt") != 0 ? cdInt(s, "dt") : cdInt(s, "duration")
        return Track(
            sid: String(id), platform: .netease,
            title: cdStr(s, "name"),
            artist: names.joined(separator: " / ").isEmpty ? "未知歌手" : names.joined(separator: " / "),
            album: cdStr(album, "name"),
            coverURL: URL(string: coverStr),
            duration: TimeInterval(dt) / 1000
        )
    }

    // MARK: PlatformService

    func recommend() async throws -> [Track] {
        // 候选池尽量大（发现页每日一批从池里按日期切）：登录态先并
        // 每日推荐（按日期更新），再并新歌速递 limit=100；旧版只拉
        // 默认条数取前 30，天天同一批。
        var pool: [Track] = []
        var seen = Set<String>()
        func merge(_ tracks: [Track]) {
            for tr in tracks where seen.insert(tr.id).inserted { pool.append(tr) }
        }
        if !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty {
            if let data = try? await weapiRequest("/v1/discovery/recommend/songs", [:]) {
                let daily = cdArr(cdDict(data, "data"), "dailySongs")
                merge(daily.compactMap { toTrack($0) })
            }
        }
        if let data = try? await weapiRequest("/personalized/newsong", ["limit": 100]) {
            let items = cdArr(data, "result")
            merge(items.map { cdDict($0, "song").isEmpty ? $0 : cdDict($0, "song") }
                .compactMap { toTrack($0) })
        }
        if !pool.isEmpty { return Array(pool.prefix(100)) }
        return try await search("周杰伦")
    }

    /// 私人漫游（私人 FM）：eapi /v1/radio/get 连取几批去重。
    /// 需登录；未登录/接口空如实抛错，不拿新歌速递冒充漫游。
    func personalFM() async throws -> [Track] {
        guard !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty else {
            throw colderError("网易私人漫游需先登录网易云音乐")
        }
        var pool: [Track] = []; var seen = Set<String>()
        for _ in 0..<6 {
            let data = try await eapiRequest("/v1/radio/get", [:])
            let rows = cdArr(data, "data")
            for tr in rows.compactMap({ toTrack($0) }) where seen.insert(tr.id).inserted {
                pool.append(tr)
            }
            if pool.count >= 30 { break }
        }
        AppLog.info("漫游", "网易私人漫游取到 \(pool.count) 首")
        if pool.isEmpty { throw colderError("网易私人漫游接口返回空（登录可能已失效）") }
        return pool
    }

    func createPlaylist(name: String) async throws {
        let data = try await eapiRequest("/playlist/create",
            ["name": name, "privacy": 0, "type": "NORMAL"])
        guard cdInt(data, "code") == 200 else {
            throw colderError("网易新建歌单失败 code=\(cdInt(data, "code"))")
        }
        AppLog.info("歌单", "网易新建歌单《\(name)》成功")
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        let data = try await eapiRequest("/playlist/remove", ["ids": "[\(playlist.sid)]"])
        guard cdInt(data, "code") == 200 else {
            throw colderError("网易删除歌单失败 code=\(cdInt(data, "code"))")
        }
        AppLog.info("歌单", "网易删除歌单《\(playlist.name)》成功")
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let data = try await eapiRequest("/cloudsearch/pc", ["s": q, "type": 1, "limit": 30, "offset": page * 30, "total": true])
        let result = cdDict(data, "result")
        let tracks = cdArr(result, "songs").compactMap { toTrack($0) }
        AppLog.info("搜索", "网易《\(q)》第\(page + 1)页 \(tracks.count) 首 总数=\(cdInt(result, "songCount"))")
        return tracks
    }

    /// 取链：按档位从高到低重试，返回上游实际给的档位（绝不谎报质量）。
    /// 档位表：lossless / exhigh / higher / standard；encodeType 恒 flac
    ///（lossless/hires 配 mp3 时上游只给 exhigh）。
    /// 未登录时上游降级到 exhigh 320k，level/br 原样透传。
    func streamURL(for track: Track) async throws -> StreamInfo {
        AppLog.info("取链-网易", "开始取链 《\(track.title)》-\(track.artist) sid长度=\(track.sid.count) 请求档位=\(track.quality ?? "未指定") 已登录=\(!(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty) cookie键数=\(cookieKeyCount)")
        guard let id = Int(track.sid) else {
            AppLog.error("取链-网易", "歌曲 id 无效（非数字） sid长度=\(track.sid.count)")
            throw colderError("网易歌曲 id 无效")
        }
        let ladder = ["jymaster", "jyeffect", "hires", "lossless", "exhigh", "higher", "standard"]
        let startIdx: Int
        switch track.quality?.lowercased() {
        case "jymaster", "master", "atmos": startIdx = 0
        case "hires": startIdx = 2
        case "flac", "lossless": startIdx = 3
        case "320k", "exhigh": startIdx = 4
        case "192k", "higher": startIdx = 5
        case "128k", "standard": startIdx = 6
        default: startIdx = 2
        }
        var lastError: Error?
        var abortLadder = false
        // 探活全档失败时的官方候选（最高档那条）：探活 403 不等于
        // 播放 403（探活与播放请求形态不同曾误杀会员官方链转 LX，
        // 2026-12-13 日志：VIP 已识别、四档探活全 403）。官方已给链
        // 就交播放器+音频代理实测，实测失败再由播放层转云盘/LX。
        var probeFailedCandidate: StreamInfo?
        var sawTrial = false
        for i in startIdx..<ladder.count {
            let level = ladder[i]
            AppLog.debug("取链-网易", "尝试档位 \(level)（ladder \(i)/\(ladder.count - 1)）")
            do {
                // encodeType 按规格：standard/higher 配 mp3，其余配 flac
                //（旧版恒 flac，低档回的 mp3 链形态与请求不一致）。
                let encodeType = (level == "standard" || level == "higher") ? "mp3" : "flac"
                let data = try await eapiRequest("/song/enhance/player/url/v1",
                                                 ["ids": "[\(id)]", "level": level, "encodeType": encodeType])
                guard let item = cdArr(data, "data").first else {
                    AppLog.warn("取链-网易", "档位 \(level) 回包无 data 条目 code=\(cdInt(data, "code"))，降档继续")
                    continue
                }
                // 付费歌未购（fee=8 payed=0）：全档直链必 403（真机实测
                // 7 档逐档探活全 403，耗时数秒），首档见此标记直接抛错
                // 转云盘/LX，不逐档探活浪费时间。
                // fee=8 payed=0 不等于不能播：会员账号 payed 也常为 0，
                // 只要给了直链就探活实测，能播就播；无直链才降档。
                if cdInt(item, "fee") == 8 && cdInt(item, "payed") == 0 {
                    AppLog.info("取链-网易", "fee=8 payed=0 档位=\(level) 有直链=\(!((item["url"] as? String) ?? "").isEmpty)，不误判未购，继续探活/降档")
                }
                // 试听链识别：VIP/付费歌无权益时上游照样给 url，
                // 但带 freeTrialInfo（start/end 秒），播出来只有
                // 30 秒。旧版没查这个字段，试听链被当整首接受，
                // 云盘/LX 兜底永不触发（只能试听根因之一）。
                let trialInfo = cdDict(item, "freeTrialInfo")
                let isTrial = !trialInfo.isEmpty
                    || cdInt(cdDict(item, "freeTimeTrialPrivilege"), "resConsumable") > 0
                if isTrial {
                    sawTrial = true
                    AppLog.warn("取链-网易", "档位=\(level) 是试听链 freeTrialInfo=\(trialInfo.isEmpty ? "无" : "有") start=\(cdInt(trialInfo, "start")) end=\(cdInt(trialInfo, "end")) fee=\(cdInt(item, "fee")) 已登录=\(!(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty)，不接受，降档继续找整首")
                    continue
                }
                if let rawURL = item["url"] as? String, !rawURL.isEmpty {
                    // 不再把 http 直链升 https：ATS 已放行任意加载，
                    // LX 回的 http 同系 CDN 链探活 206 能播，官方链升
                    // https 后 VIP 歌全档 403（2026-12-13 日志），疑
                    // authSecret 按原 scheme 签发。探活多形态试，
                    // 哪种通就用哪种地址播放（见 probeStreamURL）。
                    guard let raw = URL(string: rawURL) else { continue }
                    let (probe, url) = await probeStreamURL(raw)
                    let served = cdStr(item, "level")
                    let quality = served.isEmpty ? qualityFromBR(cdInt(item, "br")) : qualityFromLevel(served)
                    AppLog.info("取链-网易", "档位=\(level) 实际level=\(served.isEmpty ? "缺失" : served) br=\(cdInt(item, "br")) fee=\(cdInt(item, "fee")) payed=\(cdInt(item, "payed")) 探活http=\(probe) 地址=\(AppLog.safeURL(url))")
                    if probe == 200 || probe == 206 {
                        return StreamInfo(url: url, quality: quality, fromLX: false)
                    }
                    if probeFailedCandidate == nil {
                        probeFailedCandidate = StreamInfo(url: raw, quality: quality, fromLX: false)
                    }
                    AppLog.warn("取链-网易", "档位 \(level) 直链探活失败 http=\(probe)，降档重取")
                    lastError = colderError("网易直链不可用（http \(probe)）")
                    // 403 不停梯：会员高档被拒时低档可能能播，逐档降到底
                    // 再转云盘/LX（日志已记每档 fee/payed/探活结果）。
                    continue
                }
                AppLog.warn("取链-网易", "档位 \(level) 未给地址 code=\(cdInt(data, "code")) itemLevel=\(cdStr(item, "level")) br=\(cdInt(item, "br")) url为空=\((item["url"] as? String ?? "").isEmpty)，降档继续")
            } catch {
                AppLog.warn("取链-网易", "档位 \(level) 请求失败：\(AppLog.scrub(error.localizedDescription))，降档继续")
                lastError = error
            }
        }
        _ = abortLadder
        if sawTrial {
            AppLog.warn("取链-网易", "全档只有试听链，抛错转云盘/LX 兜底整首")
            throw colderError("网易仅提供试听（会员/付费或登录失效，请确认登录与会员）")
        }
        if let candidate = probeFailedCandidate {
            AppLog.warn("取链-网易", "探活全档失败但官方已给直链（音质=\(candidate.quality)），不误杀转 LX，交播放器/音频代理实测")
            return candidate
        }
        AppLog.error("取链-网易", "全部档位取链失败 《\(track.title)》-\(track.artist)：\(AppLog.scrub(lastError?.localizedDescription ?? "上游未给地址"))")
        throw lastError ?? colderError("网易取链失败")
    }

    /// 直链探活多形态：原址+Referer → 原址无Referer → 换scheme+Referer
    /// → 换scheme无Referer → 原址+整罐Cookie。哪种通返回哪种地址，
    /// 并记为本进程优先形态（后续档位/歌曲先试它，少探几轮）。
    /// 背景：VIP 歌官方链升 https+Referer 全档 403，LX 的 http 同系
    /// 链 206（2026-12-13 日志）；到底卡 scheme 还是 Referer 还是
    /// Cookie，日志逐形态记状态，下次日志能定论。回 (状态, 地址)。
    private static var preferredProbeVariant: String?
    private static let probeVariantLock = NSLock()

    private func probeStreamURL(_ url: URL) async -> (Int, URL) {
        var alt = URLComponents(url: url, resolvingAgainstBaseURL: false)
        alt?.scheme = (url.scheme == "https") ? "http" : "https"
        let altURL = alt?.url ?? url
        var variants: [(name: String, url: URL, referer: Bool, cookie: Bool)] = [
            ("原址+Referer", url, true, false),
            ("原址无Referer", url, false, false),
            ("换scheme+Referer", altURL, true, false),
            ("换scheme无Referer", altURL, false, false),
            ("原址+整罐Cookie", url, true, true),
        ]
        Self.probeVariantLock.lock()
        let preferred = Self.preferredProbeVariant
        Self.probeVariantLock.unlock()
        if let preferred, let idx = variants.firstIndex(where: { $0.name == preferred }), idx > 0 {
            variants.insert(variants.remove(at: idx), at: 0)
        }
        var firstStatus = 0
        for (i, v) in variants.enumerated() {
            var req = URLRequest(url: v.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            if v.referer { req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer") }
            req.setValue(Self.neteaseUA, forHTTPHeaderField: "User-Agent")
            if v.cookie, !cookieHeader.isEmpty {
                req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            var status = 0
            do {
                let (_, resp) = try await ColderHTTP.session.data(for: req)
                status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            } catch {
                status = 0
            }
            if i == 0 { firstStatus = status }
            AppLog.info("取链-网易", "探活形态=\(v.name) scheme=\(v.url.scheme ?? "-") host=\(v.url.host ?? "") http=\(status)")
            if status == 200 || status == 206 {
                Self.probeVariantLock.lock()
                Self.preferredProbeVariant = v.name
                Self.probeVariantLock.unlock()
                return (status, v.url)
            }
            // 网络层失败（0）换形态多半也一样，但仍试完，日志留全貌。
        }
        return (firstStatus, url)
    }

    private func qualityFromLevel(_ level: String) -> String {
        switch level {
        case "lossless", "hires", "jymaster", "jyeffect": return "flac"
        case "exhigh": return "320k"
        case "higher": return "192k"
        default: return "128k"
        }
    }

    private func qualityFromBR(_ br: Int) -> String {
        if br >= 900_000 { return "flac" }
        if br >= 300_000 { return "320k" }
        if br >= 180_000 { return "192k" }
        return "128k"
    }

    func lyrics(for track: Track) async throws -> [LyricLine] {
        guard let id = Int(track.sid) else { return [] }
        do {
            let data = try await weapiRequest("/song/lyric/v1",
                                              ["id": id, "cp": false, "lv": -1, "tv": -1, "rv": -1,
                                               "kv": -1, "yv": -1, "ytv": -1, "yrv": -1])
            // 逐字 yrc 优先（登录后下发），行级 lrc 回落；
            // 翻译 tlyric/ytlyric 对齐并入（没有就不编）。
            let trans = parseLRC(cdStr(cdDict(data, "tlyric"), "lyric"))
            let yrc = cdStr(cdDict(data, "yrc"), "lyric")
            if !yrc.isEmpty {
                let lines = parseYRC(yrc)
                if !lines.isEmpty {
                    AppLog.info("歌词", "网易 yrc 逐字 \(lines.count) 行 翻译=\(trans.count) 行")
                    return mergeLyricTranslation(lines, translation: trans)
                }
            }
            let main = cdStr(cdDict(data, "lrc"), "lyric")
            if !main.isEmpty {
                AppLog.info("歌词", "网易 lrc 行级（无 yrc 逐字）翻译=\(trans.count) 行")
                return mergeLyricTranslation(parseLRC(main), translation: trans)
            }
            return []
        } catch {
            return []
        }
    }

    // MARK: 歌单（端点见 Lizi specs/netease.md §6.5/§6.6/§6.9，只学流程）

    /// 封面 http 升 https（与 toTrack 同款处理）。
    private func playlistCoverURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("//") { s = "https:" + s }
        if s.hasPrefix("http://") { s = "https://" + s.dropFirst("http://".count) }
        guard !s.isEmpty else { return nil }
        return URL(string: s)
    }

    /// 网易歌单行归一化：id / name / coverImgUrl（或 picUrl）/ trackCount /
    /// creator.nickname。没有 id 的行跳过，不编假歌单。
    private func neteasePlaylist(_ p: [String: Any]) -> Playlist? {
        let id = cdInt(p, "id")
        guard id > 0 else { return nil }
        let name = cdStr(p, "name")
        return Playlist(
            sid: String(id), platform: .netease,
            name: name.isEmpty ? "未命名歌单" : name,
            coverURL: playlistCoverURL(cdFirstStr(p, "coverImgUrl", "picUrl", "pic")),
            trackCount: cdInt(p, "trackCount"),
            creator: cdStr(cdDict(p, "creator"), "nickname")
        )
    }

    /// 推荐歌单：weapi /personalized/playlist（匿名可用，规格 §6.9）；
    /// 回包歌单在 playlists / result / recommend 任一键下。
    func recommendedPlaylists() async throws -> [Playlist] {
        do {
            let data = try await weapiRequest("/personalized/playlist",
                                              ["cat": "全部", "order": "hot", "limit": 30,
                                               "offset": 0, "total": true])
            var rows = cdArr(data, "playlists")
            if rows.isEmpty { rows = cdArr(data, "result") }
            if rows.isEmpty { rows = cdArr(data, "recommend") }
            return rows.compactMap { neteasePlaylist($0) }
        } catch {
            return []
        }
    }

    /// 我的歌单：先 weapi /w/nuser/account/get（规格 §5.6 的 login/status
    /// 路径；/user/account 为同一账号信息的另一写法，作兜底）拿
    /// profile.userId，再 weapi /user/playlist（规格 §6.6）。
    /// 未登录（无 MUSIC_U）直接回空，不发请求。
    func myPlaylists() async throws -> [Playlist] {
        guard !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty else { return [] }
        do {
            var userId = 0
            for path in ["/w/nuser/account/get", "/user/account"] {
                if let data = try? await weapiRequest(path, [:]) {
                    userId = cdInt(cdDict(data, "profile"), "userId")
                    if userId > 0 { break }
                }
            }
            guard userId > 0 else { return [] }
            let data = try await weapiRequest("/user/playlist",
                                              ["uid": userId, "limit": 1000, "offset": 0,
                                               "includeVideo": true])
            return cdArr(data, "playlist").compactMap { neteasePlaylist($0) }
        } catch {
            return []
        }
    }

    /// 歌单歌曲：weapi /v6/playlist/detail（规格 §6.5，参数 id/n/s，
    /// 不认 limit/offset）。playlist.tracks 只给前几首试听，完整曲目在
    /// trackIds 里：trackIds 比 tracks 多时按每批 500 个 id 调
    /// weapi /v3/song/detail 补全（c 为 [{id}] 的 JSON 串）。
    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        guard let id = Int(playlist.sid), id > 0 else { return [] }
        do {
            let data = try await weapiRequest("/v6/playlist/detail",
                                              ["id": id, "n": 1000, "s": 8])
            let detail = cdDict(data, "playlist")
            let trackIds = cdArr(detail, "trackIds").map { cdInt($0, "id") }.filter { $0 > 0 }
            let inline = cdArr(detail, "tracks")
            var rows = inline
            if trackIds.count > inline.count {
                var fetched: [[String: Any]] = []
                var start = 0
                while start < trackIds.count {
                    let batch = Array(trackIds[start..<min(start + 500, trackIds.count)])
                    let cJSON = "[" + batch.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
                    if let songData = try? await weapiRequest("/v3/song/detail", ["c": cJSON]) {
                        fetched.append(contentsOf: cdArr(songData, "songs"))
                    }
                    start += batch.count
                }
                if fetched.count > inline.count { rows = fetched }
            }
            return rows.compactMap { toTrack($0) }
        } catch {
            AppLog.warn("网易歌单", "详情失败 id=\(id)：\(error.localizedDescription)，退匿名接口")
            // weapi 失败退匿名 /api/playlist/detail
            if let url = URL(string: "https://music.163.com/api/playlist/detail?id=\(id)"),
               let (data, resp) = try? await ColderHTTP.fetch(url: url, headers: [
                   "Referer": "https://music.163.com/", "User-Agent": "Mozilla/5.0"], timeout: 15),
               resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) {
                let rows = cdArr(cdDict(obj, "result"), "tracks")
                AppLog.info("网易歌单", "匿名接口取到 \(rows.count) 首")
                return rows.compactMap { toTrack($0) }
            }
            return []
        }
    }
}


// MARK: - 网易云盘（我的云盘，网盘功能 2026-12-12）
//
// 流程照 lizikun 网盘做法（NativeBridge 云盘段，只学流程/接口）：
// POST weapi /v1/cloud/get（/api/user/cloud），MUSIC_U 登录；行只有
// songId/songName/artist/album/fileSize/fileName，没有封面/时长，
// 封面/时长靠 /v3/song/detail 按 id 批量补（补不到就留空，界面渐变占位，
// 不丢歌、不编假封面）。取链不用专用接口：云盘 songId 直接走现有
// streamURL(for:) 官方取链（lizikun 同款）。
// 编排/匹配/缓存见 API/CloudDisk.swift；这里只提供单页列表。

extension NeteaseAPIService {
    private var hasMusicU: Bool {
        !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty
    }

    /// 云盘列表一页。未登录直接抛错；上游 code 非 200 也抛错（登录过期等），
    /// 界面如实显示，不回空列表装没歌。
    func cloudSongs(limit: Int = 200, offset: Int = 0) async throws -> [Track] {
        guard hasMusicU else { throw colderError("网易未登录，云盘不可用") }
        let data = try await weapiRequest("/v1/cloud/get",
                                          ["limit": limit, "offset": offset])
        let code = cdInt(data, "code")
        guard code == 200 else {
            AppLog.error("云盘", "网易云盘列表上游 code=\(code)")
            throw colderError("网易云盘加载失败（code=\(code)，登录可能已过期）")
        }
        // 行在 data 数组（个别形状下 data.songs / songs），都认。
        var rows = cdArr(data, "data")
        if rows.isEmpty { rows = cdArr(cdDict(data, "data"), "songs") }
        if rows.isEmpty { rows = cdArr(data, "songs") }
        var tracks: [Track] = []
        for row in rows {
            let id = cdStrOrNum(row, "songId").isEmpty ? cdStrOrNum(row, "id") : cdStrOrNum(row, "songId")
            let name = cdFirstStr(row, "songName", "name")
            guard !id.isEmpty, !name.isEmpty else { continue }
            let artist = cdFirstStr(row, "artist", "artists")
            tracks.append(Track(
                sid: id, platform: .netease,
                title: name,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: cdStr(row, "album")))
        }
        AppLog.info("云盘", "网易云盘列表 offset=\(offset)：上游 \(rows.count) 行，归一化 \(tracks.count) 首")
        return await fillCloudDetail(tracks)
    }

    /// 批量补封面/时长/专辑：/v3/song/detail（c 为 [{id}] 的 JSON 串，
    /// 与 playlistTracks 同款）。detail 行不走 toTrack（它没封面就丢歌，
    /// 云盘歌没封面也要留），只取 al.picUrl / dt / al.name 往回填。
    /// 补全失败原样返回，不拦列表。
    private func fillCloudDetail(_ tracks: [Track]) async -> [Track] {
        let ids = tracks.compactMap { Int($0.sid) }
        guard !ids.isEmpty else { return tracks }
        var detail: [String: (cover: URL?, duration: TimeInterval, album: String)] = [:]
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + 500, ids.count)])
            let cJSON = "[" + batch.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            if let songData = try? await weapiRequest("/v3/song/detail", ["c": cJSON]) {
                for song in cdArr(songData, "songs") {
                    let sid = cdStrOrNum(song, "id")
                    guard !sid.isEmpty else { continue }
                    let album = cdDict(song, "al").isEmpty ? cdDict(song, "album") : cdDict(song, "al")
                    let dt = cdInt(song, "dt") != 0 ? cdInt(song, "dt") : cdInt(song, "duration")
                    detail[sid] = (playlistCoverURL(cdFirstStr(album, "picUrl", "blurPicUrl")),
                                   TimeInterval(dt) / 1000,
                                   cdStr(album, "name"))
                }
            }
            start += batch.count
        }
        guard !detail.isEmpty else { return tracks }
        return tracks.map { track in
            guard let d = detail[track.sid] else { return track }
            var t = track
            if t.coverURL == nil { t.coverURL = d.cover }
            if t.duration == 0 { t.duration = d.duration }
            if t.album.isEmpty { t.album = d.album }
            return t
        }
    }
}


extension NeteaseAPIService {
    func postComment(for track: Track, content: String) async throws {
        guard !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty else {
            throw colderError("网易未登录，登录后才能发评论")
        }
        let data = try await weapiRequest("/resource/comments/add",
            ["threadId": "R_SO_4_\(track.sid)", "content": content])
        let code = cdInt(data, "code")
        AppLog.info("网易", "发评论 code=\(code)")
        guard code == 200 else {
            throw colderError("网易发评论失败（code \(code)）\(cdStr(data, "message"))")
        }
    }

    func reportListening(track: Track, seconds: Int) async throws {
        guard !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty else {
            throw colderError("网易未登录，听歌时长不上报")
        }
        let log: [String: Any] = ["action": "play", "json": [
            "download": 0, "end": "playend", "id": Int(track.sid) ?? 0,
            "sourceId": "", "time": seconds, "type": "song", "wifi": 0,
            "source": "list", "mainsite": "1"] as [String: Any]]
        let logsData = ColderHTTP.jsonData([log]) ?? Data()
        let logs = String(data: logsData, encoding: .utf8) ?? "[]"
        let data = try await weapiRequest("/feedback/weblog", ["logs": logs])
        let code = cdInt(data, "code")
        AppLog.info("网易", "听歌时长上报 \(seconds)s code=\(code)")
        guard code == 200 else { throw colderError("网易听歌时长上报失败（code \(code)）") }
    }



    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        let data = try await weapiRequest("/playlist/manipulate/tracks",
            ["op": "add", "pid": Int(playlist.sid) ?? 0,
             "trackIds": "[\(track.sid)]", "tracks": "[\(track.sid)]"])
        let code = cdInt(data, "code")
        AppLog.info("歌单", "网易加入歌单《\(playlist.name)》code=\(code)")
        guard code == 200 else { throw colderError("网易加入歌单失败 code=\(code) \(cdStr(data, "message"))") }
    }

    func setLiked(track: Track, liked: Bool) async throws {
        guard !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty else {
            throw colderError("网易未登录，喜欢同步不了，先登录")
        }
        // radio/like 同步「我喜欢的音乐」
        let data = try await weapiRequest(
            "/radio/like?alg=itembased&trackId=\(track.sid)&like=\(liked)&time=25",
            ["trackId": Int(track.sid) ?? 0, "like": liked])
        let code = cdInt(data, "code")
        AppLog.info("网易", "喜欢同步 liked=\(liked) code=\(code)")
        guard code == 200 else {
            throw colderError("网易喜欢同步失败（code \(code)）\(cdStr(data, "message"))")
        }
    }
}

// MARK: - 歌手写真（eapi cloudsearch type=100 歌手 picUrl 大图）
extension NeteaseAPIService {
    func artistPhoto(for track: Track) async -> URL? {
        let name = track.artist.components(separatedBy: " / ").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !name.isEmpty, name != "未知歌手" else { return nil }
        guard let data = try? await eapiRequest("/cloudsearch/pc",
              ["s": name, "type": 100, "limit": 5, "offset": 0, "total": true]) else { return nil }
        let result = cdDict(data, "result")
        let artists = cdArr(result, "artists")
        let hit = artists.first { cdStr($0, "name") == name } ?? artists.first
        guard let hit else { return nil }
        var pic = cdFirstStr(hit, "picUrl", "img1v1Url")
        if pic.hasPrefix("http://") { pic = "https://" + pic.dropFirst(7) }
        guard !pic.isEmpty else { return nil }
        // picUrl 带 ?param= 缩略参数时去掉拿原图，背景铺满不糊。
        if let q = pic.firstIndex(of: "?") { pic = String(pic[..<q]) }
        AppLog.info("网易", "歌手写真取到 《\(name)》")
        return URL(string: pic)
    }
}

// MARK: - 评论（官方接口 music.163.com/api/v1/resource/comments，匿名实测通）
extension NeteaseAPIService {
    func comments(for track: Track) async throws -> [SongComment] { try await comments(for: track, page: 0) }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        guard let url = URL(string: "https://music.163.com/api/v1/resource/comments/R_SO_4_\(track.sid)?limit=50&offset=\(page * 50)") else {
            throw colderError("网易评论请求构造失败")
        }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: [
            "Referer": "https://music.163.com", "User-Agent": "Mozilla/5.0",
            "Cookie": cookieHeader,
        ], timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("网易评论 HTTP \(resp.statusCode)")
        }
        func map(_ arr: [[String: Any]], hot: Bool) -> [SongComment] {
            arr.compactMap { c in
                let content = cdStr(c, "content")
                guard !content.isEmpty else { return nil }
                let user = cdDict(c, "user")
                let ms = (c["time"] as? NSNumber)?.doubleValue ?? 0
                return SongComment(
                    id: cdStrOrNum(c, "commentId"),
                    nickname: cdStr(user, "nickname"),
                    avatarURL: URL(string: cdStr(user, "avatarUrl")),
                    content: content,
                    likedCount: cdInt(c, "likedCount"),
                    time: ms > 0 ? ms / 1000 : 0, hot: hot)
            }
        }
        var seen = Set<String>(); var out: [SongComment] = []
        for c in map(cdArr(obj, "hotComments"), hot: true) + map(cdArr(obj, "comments"), hot: false) {
            if seen.insert(c.id + c.content).inserted { out.append(c) }
        }
        AppLog.info("网易", "评论取到 \(out.count) 条 page=\(page) total=\(cdInt(obj, "total"))")
        return out
    }
}
