import Foundation

// MARK: - 波点音乐（bd-api.kuwo.cn，bodian-music-api 移植）
//
// 路由（Lizi Bodian.swift 校验过的通道，只学流程；这里按接口重写）：
// - 基址 https://bd-api.kuwo.cn；歌词基址 https://mlyric.kuwo.cn；deviceId
//   为 32 位小写 hex（16 字节随机），持久化复用。
// - 签名 signQuery：query = URLSearchParams(params)；seed = "kuwotest" +
//   query 中全部字母数字字符排序拼接；有 body 时 seed += md5(body +
//   "kuwotest")；sign = md5(seed + path)（path 仅路径本身）。
// - 请求头（桌面端）：UA Dart/3.3 (dart:io)，plat: win/channel: W1/ver:
//   1.1.7/svrver: 13/api-ver: application/json/brand: Windows/net: wifi/
//   devid/qimei36（均为 deviceId）；登录时加 uid/token 头。每次调用 query
//   恒带 uid（会话 uid 或 -1）与 token（无会话为空）；signed 时先加
//   timestamp（毫秒）再算 sign。GET 一律不带 body（iOS URLSession 拒绝
//   GET+body，报 -1103；query 里已有全部参数，上游照样回 200）。
// - 响应 code 须为 200，否则 407 地域限制、11012 需登录、20018 不可播、
//   其他 invalid-response；HTTP 401 → auth-required。
// - 搜索：GET /api/search/music/list（keyword/correct:1/pn（0 起）/rn）→
//   data.resultList。
// - 推荐：POST/GET /api/service/music/recommendList（个人 FM）→
//   data.musicList；备选 /api/service/home/aiPlaylistDetail?index=0
//   （「潮趣日推」，data.musicList）。
// - 取链：① checkRight（signed GET，{musicId, freeSign}）→ data.status：
//   3 = 试听（preview.{start,end,https|url}，实际档位未知不编）；7 = 需额外
//   权益；无 status = 不可播；② audioUrl（signed GET，{devId, musicId,
//   format, br, freeSign}）→ audioHttpsUrl/audioUrl。档位映射：
//   standard=mp3/128kmp3、high=mp3/320kmp3、lossless=flac/2000kflac
//   （hires 归一为 lossless；未传默认 high）。ladder：lossless → high →
//   standard；auth-required 与 region-restricted 是门禁，不重试降档。
//   试听不作为正式播放地址（协议无 preview 概念，拿不到整首就抛错走 LX 兜底）。
// - 歌词：GET mlyric /mobi.s?f=bodian&q=<base64>&uid=&token=（未签名），q 明文
//   type=lyric&req=2&lrcx=1&rid={id}&songname=&artist=&corp=kuwo&fromchannel=bodian；
//   响应 data.content（result.data.content 也认）先 base64 解码再
//   bdDecodeLyrics：mainText 去全部 `<-?\d+,-?\d+>` 与全部 `[kuwo:…]` 标签；
//   含逐字时间戳时 wordByWord 按 [kuwo:([0-7]+)] 第一组八进制解析 factors。
//   LyricLine 只需行级：解析 mainText 的 [mm:ss.xx] 行即可（先去 <...> 标签）。
// 凭证（uid/token）只从 ColderCredentials 读。
final class BodianAPIService: PlatformService {
    var platform: Platform { .bodian }

    private static let bdBase = "https://bd-api.kuwo.cn"
    private static let bdLyricBase = "https://mlyric.kuwo.cn"
    private static let maxResponseBytes = 8 * 1024 * 1024

    // MARK: 设备与会话

    private func deviceId() -> String {
        // 与登录共用同一设备 id（唯一落点见 BodianAuth.sharedDeviceId）
        BodianAuth.sharedDeviceId()
    }

    private var session: (uid: String, token: String)? {
        let f = ColderCredentials.fields(for: .bodian)
        guard let uid = f["uid"], !uid.isEmpty, let token = f["token"], !token.isEmpty else { return nil }
        return (uid, token)
    }

    private var isLoggedIn: Bool { session != nil }

    // MARK: 签名与通用请求

    private static func signQuery(path: String, query: String, body: String) -> String {
        let alnum = query.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let seed = "kuwotest" + String(String.UnicodeScalarView(alnum.sorted()))
        var fullSeed = seed
        if !body.isEmpty { fullSeed += ColderCrypto.md5Hex(body + "kuwotest") }
        return ColderCrypto.md5Hex(fullSeed + path)
    }

    private func desktopHeaders(loggedIn: Bool) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": "Dart/3.3 (dart:io)", "plat": "win", "channel": "W1", "ver": "1.1.7",
            "svrver": "13", "api-ver": "application/json", "brand": "Windows", "net": "wifi",
            "devid": deviceId(), "qimei36": deviceId(),
            "Content-Type": "application/json", "Accept-Encoding": "gzip",
        ]
        if loggedIn, let s = session {
            h["uid"] = s.uid
            h["token"] = s.token
        }
        return h
    }

    /// call：path 以 / 开头；query 恒带 uid（会话 uid 或 -1）与 token（无会话为空）；
    /// signed 时先加 timestamp（毫秒）再算 sign；GET 一律不带 body；
    /// 响应 code 须为 200，否则 407 地域限制、11012 需登录、20018 不可播、
    /// 其他 invalid-response；HTTP 401 → auth-required。
    private func call(path: String, params: [(String, String)] = [], body: [String: Any]? = nil,
                     signed: Bool = false, base: String = bdBase, method: String = "GET", allowNon200: Bool = false) async throws -> [String: Any] {
        guard path.hasPrefix("/"), !path.contains("..") else {
            throw colderError("非法波点路径")
        }
        let sess = session
        var pairs: [(String, String)] = [
            ("uid", sess == nil ? "-1" : sess!.uid),
            ("token", sess == nil ? "" : sess!.token),
        ]
        pairs.append(contentsOf: params)
        let effectiveBody: [String: Any]? = (method.uppercased() == "GET") ? nil : body
        let bodyText: String
        if let effectiveBody = effectiveBody {
            guard let data = ColderHTTP.jsonData(effectiveBody),
                  let s = String(data: data, encoding: .utf8) else {
                throw colderError("波点请求体构造失败")
            }
            bodyText = s
        } else { bodyText = "" }
        if signed { pairs.append(("timestamp", String(Int(Date().timeIntervalSince1970 * 1000)))) }
        var query = colderFormEncodePairs(pairs)
        if signed {
            let sign = Self.signQuery(path: path, query: query, body: bodyText)
            query += "&sign=\(sign)"
        }
        guard let url = URL(string: "\(base)\(path)?\(query)") else {
            throw colderError("波点请求构造失败")
        }
        var headers = desktopHeaders(loggedIn: sess != nil)
        if effectiveBody != nil { headers["Content-Type"] = "application/json" }
        let (rawData, resp) = try await ColderHTTP.fetch(url: url, headers: headers, method: method,
                                                         body: effectiveBody == nil ? nil : Data(bodyText.utf8),
                                                         timeout: 15)
        if resp.statusCode == 401 { throw colderError("波点登录已失效，请重新登录") }
        guard (200...299).contains(resp.statusCode) else { throw colderError("波点 HTTP \(resp.statusCode)") }
        guard rawData.count <= Self.maxResponseBytes else { throw colderError("波点响应超过 8 MiB") }
        guard let obj = ColderHTTP.jsonObject(rawData) else { throw colderError("波点返回无法解析") }
        let code = cdInt(obj, "code")
        if allowNon200 { return obj }
        guard code == 200 else {
            let msg = cdStr(obj, "msg").isEmpty ? cdStr(obj, "message") : cdStr(obj, "msg")
            switch code {
            case 407: throw colderError(msg.isEmpty ? "由于版权保护，该资源仅限中国大陆地区使用" : msg)
            case 11012: throw colderError(msg.isEmpty ? "需要登录波点" : msg)
            case 20018: throw colderError(msg.isEmpty ? "波点歌曲不可播" : msg)
            default: throw colderError(msg.isEmpty ? "波点请求被拒（code \(code)）" : msg)
            }
        }
        return obj
    }

    private func dataOf(path: String, params: [(String, String)] = [], body: [String: Any]? = nil,
                        signed: Bool = false, method: String = "GET") async throws -> [String: Any] {
        let obj = try await call(path: path, params: params, body: body, signed: signed, method: method)
        return cdDict(obj, "data")
    }

    // MARK: 福利会员领取（2026-12-19 反编译波点 6.0.8 找到）
    // advert/free/config 免费状态；activity/v4/new_user/vip/receive/v2
    // 新人90天每日登录领；popup/login/welfare + activity/welfare/receive
    // 登录福利。看广告换VIP须官方App内TME广告SDK的verifyContent，
    // colder接不了，按用户定删除该入口，不跳转官方。
    func bodianFreeStatus() async throws -> (isFree: Bool, expire: String, msg: String) {
        let obj = try await call(path: "/api/advert/free/config", signed: true, allowNon200: true)
        let data = cdDict(obj, "data")
        let free = cdDict(data, "freeInfo"); let ad = cdDict(data, "freeAdInfo")
        let isFree = cdInt(free, "isFree") == 1 || cdInt(ad, "freeAdIsFree") == 1
        let expire = cdStr(free, "freeExpireDate").isEmpty ? cdStr(ad, "freeAdExpireDate") : cdStr(free, "freeExpireDate")
        AppLog.info("自动领取", "波点 advert/free/config code=\(cdInt(obj, "code")) isFree=\(isFree) expire=\(expire) 键=\(data.keys.sorted().joined(separator: ","))")
        return (isFree, expire, cdStr(obj, "msg"))
    }

    func claimBodianWelfare() async throws -> String {
        guard isLoggedIn else { throw colderError("波点未登录，登录后点领取") }
        var notes: [String] = []
        // 新人90天每日领
        let r1 = try await call(path: "/api/activity/v4/new_user/vip/receive/v2", body: [:], signed: true, method: "POST", allowNon200: true)
        notes.append("新人每日领 code=\(cdInt(r1, "code")) \(cdStr(r1, "msg"))")
        AppLog.info("自动领取", "波点 receive/v2 code=\(cdInt(r1, "code")) msg=\(cdStr(r1, "msg")) 键=\(r1.keys.sorted().joined(separator: ","))")
        // 登录福利弹窗取 welfareId 再领
        let pop = try await call(path: "/api/popup/login/welfare", signed: true, allowNon200: true)
        AppLog.info("自动领取", "波点 popup/login/welfare code=\(cdInt(pop, "code")) msg=\(cdStr(pop, "msg")) 键=\(cdDict(pop, "data").keys.sorted().joined(separator: ","))")
        var welfareId = ""
        func findId(_ v: Any) {
            if !welfareId.isEmpty { return }
            if let d = v as? [String: Any] {
                for k in ["welfareId", "welfare_id", "id"] {
                    let val = cdStrOrNum(d, k)
                    if !val.isEmpty && val != "0" { welfareId = val; return }
                }
                for c in d.values { findId(c) }
            } else if let a = v as? [Any] { for c in a { findId(c) } }
        }
        findId(cdDict(pop, "data"))
        if !welfareId.isEmpty {
            let r2 = try await call(path: "/api/activity/welfare/receive", body: ["welfareId": welfareId], signed: true, method: "POST", allowNon200: true)
            notes.append("登录福利 code=\(cdInt(r2, "code")) \(cdStr(r2, "msg"))")
            AppLog.info("自动领取", "波点 welfare/receive code=\(cdInt(r2, "code")) msg=\(cdStr(r2, "msg"))")
        }
        let st = try await bodianFreeStatus()
        if st.isFree { return "波点福利会员已生效\(st.expire.isEmpty ? "" : "，到期 \(st.expire)")" }
        return "波点领取结果：\(notes.joined(separator: "；"))"
    }

    // MARK: 归一化

    private func bodianTrack(_ it: [String: Any]) -> Track? {
        // id 是数字（228908），cdStr 读不到；musicRid 是 "MUSIC_228908"
        // 带前缀，拿它当 sid 时 checkRight/audioUrl 回 400（musicId 须
        // Long）、歌词 rid 也查不到——取链与歌词全灭。sid 必须是纯数字
        // id，musicRid 只作兜底且要剥掉 MUSIC_ 前缀（2026-12-11 实测）。
        var id = cdStrOrNum(it, "id")
        if id.isEmpty {
            id = cdStr(it, "musicRid")
            if id.hasPrefix("MUSIC_") { id = String(id.dropFirst("MUSIC_".count)) }
        }
        guard !id.isEmpty else { return nil }
        let cover = cdStr(it, "albumPic").isEmpty ? cdStr(it, "albumPic120") : cdStr(it, "albumPic")
        // 封面规则（SPEC.md）：无真实封面的歌不进 recommend/search 列表。
        guard !cover.isEmpty, URL(string: cover) != nil else { return nil }
        let artists: [String]
        if let a = it["artist"] as? String, !a.isEmpty { artists = [a] }
        else {
            let names = cdArr(it, "artists").compactMap { cdStr($0, "name") }
            artists = names.isEmpty ? ["未知歌手"] : names
        }
        let name = cdStr(it, "name").isEmpty
            ? (cdStr(it, "songName").isEmpty ? cdStr(it, "FSONGNAME") : cdStr(it, "songName"))
            : cdStr(it, "name")
        // 上游 duration 单位是秒（搜索/推荐/歌单行实测 63~299），不是
        // 毫秒；此前按毫秒除 1000，时长全变成 0.2 秒。个别行若给毫秒
        // （>10000）再换算回秒。
        let durationRaw = cdInt(it, "duration")
        let durationSec = durationRaw > 10000 ? durationRaw / 1000 : durationRaw
        return Track(
            sid: id, platform: .bodian,
            title: name.isEmpty ? "未知歌曲" : name,
            artist: artists.joined(separator: " / "),
            album: cdStr(it, "album"),
            coverURL: URL(string: cover),
            duration: TimeInterval(durationSec)
        )
    }

    // MARK: PlatformService

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, q.count <= 500 else { return [] }
        let data = try await dataOf(path: "/api/search/music/list",
                                    params: [("keyword", q), ("correct", "1"), ("pn", String(page)), ("rn", "30")])
        let tracks = cdArr(data, "resultList").compactMap { bodianTrack($0) }
        AppLog.info("搜索", "波点《\(q)》第\(page + 1)页 \(tracks.count) 首 总数=\(cdInt(data, "total"))")
        return tracks
    }

    func recommend() async throws -> [Track] {
        // 个人 FM + 潮趣日推多 index 并池，旧版首路成功取前 30 不换。
        var pool: [Track] = []
        var seen = Set<String>()
        func merge(_ tracks: [Track]) {
            for tr in tracks where seen.insert(tr.id).inserted { pool.append(tr) }
        }
        if let data = try? await dataOf(path: "/api/service/music/recommendList") {
            merge(cdArr(data, "musicList").compactMap { bodianTrack($0) })
        }
        for idx in 0..<3 where pool.count < 60 {
            if let data = try? await dataOf(path: "/api/service/home/aiPlaylistDetail",
                                            params: [("index", String(idx))]) {
                merge(cdArr(data, "musicList").compactMap { bodianTrack($0) })
            }
        }
        if !pool.isEmpty { return Array(pool.prefix(100)) }
        return try await search("周杰伦")
    }

    // MARK: 取链

    private static func bdValidateAudioURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw),
              url.scheme == "http" || url.scheme == "https",
              url.user == nil, url.password == nil else { return false }
        return true
    }

    /// audioOp：① checkRight → ② audioUrl。status 3（试听）与 7（需额外权益）
    /// 时抛错，不把试听当正片交出去；返回实际档位（lossless→"flac"、
    /// high→"320k"、standard→"128k"）。
    private func audioOp(id: String, quality req: String, freeSign: String = "") async throws -> (url: String, quality: String) {
        let map: [String: (format: String, br: String)] = ["standard": ("mp3", "128kmp3"),
                                                           "high": ("mp3", "320kmp3"),
                                                           "lossless": ("flac", "2000kflac")]
        let q: String
        if req == "hires" { q = "lossless" }
        else if map[req] != nil { q = req }
        else if req.isEmpty { q = "high" }
        else { throw colderError("不支持的波点音质") }
        let (format, br) = map[q]!
        AppLog.debug("取链-波点", "checkRight 请求 档位=\(q) format=\(format) br=\(br) 已登录=\(isLoggedIn)")
        let checkData = try await dataOf(path: "/api/play/music/v2/checkRight",
                                         params: [("musicId", id), ("freeSign", freeSign)], signed: true)
        guard checkData["status"] != nil else {
            // 无 status 但有 audition：该歌仅提供试听（不是登录失效）。
            AppLog.warn("取链-波点", "checkRight 无 status 有audition=\(checkData["audition"] != nil) 档位=\(q)")
            if checkData["audition"] != nil {
                throw colderError("波点仅提供试听（登录失效或需会员，请确认登录）")
            }
            throw colderError(isLoggedIn ? "波点歌曲不可播" : "波点登录已失效，请重新登录")
        }
        let st = cdInt(checkData, "status")
        AppLog.debug("取链-波点", "checkRight status=\(st) 档位=\(q)")
        if st == 3 {
            // 试听：协议无 preview 概念，拿不到整首就抛错走 LX 兜底。
            AppLog.warn("取链-波点", "checkRight status=3 仅试听，抛错不交试听")
            throw colderError("波点仅提供试听（登录失效或需会员，请确认登录）")
        }
        if st == 7 {
            AppLog.warn("取链-波点", "checkRight status=7 需额外权益 已登录=\(isLoggedIn)")
            throw colderError(isLoggedIn ? "波点需要额外播放权益" : "波点登录已失效，请重新登录")
        }
        let audioData = try await dataOf(path: "/api/play/music/v2/audioUrl",
                                         params: [("devId", deviceId()), ("musicId", id), ("format", format),
                                                  ("br", br), ("freeSign", freeSign)], signed: true)
        guard let url = (audioData["audioHttpsUrl"] as? String) ?? (audioData["audioUrl"] as? String),
              !url.isEmpty, Self.bdValidateAudioURL(url) else {
            AppLog.warn("取链-波点", "audioUrl 地址无效/为空 档位=\(q) 有audioHttpsUrl=\(audioData["audioHttpsUrl"] != nil) 有audioUrl=\(audioData["audioUrl"] != nil)")
            throw colderError("波点音频地址无效")
        }
        AppLog.info("取链-波点", "取链成功 档位=\(q) 地址=\(AppLog.safeURLString(url)) 长度=\(url.count)")
        let label: String
        switch q {
        case "lossless": label = "flac"
        case "high": label = "320k"
        default: label = "128k"
        }
        return (url, label)
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        AppLog.info("取链-波点", "开始取链 《\(track.title)》-\(track.artist) sid长度=\(track.sid.count) 请求档位=\(track.quality ?? "未指定") 已登录=\(isLoggedIn)")
        let ladder = ["lossless", "high", "standard"]
        let startIdx: Int
        switch track.quality?.lowercased() {
        case "flac", "lossless", "hires": startIdx = 0
        case "320k", "high": startIdx = 1
        case "128k", "standard": startIdx = 2
        default: startIdx = 0
        }
        var lastError: Error?
        for i in startIdx..<ladder.count {
            AppLog.debug("取链-波点", "尝试档位 \(ladder[i])（ladder \(i)/\(ladder.count - 1)）")
            do {
                let r = try await audioOp(id: track.sid, quality: ladder[i])
                AppLog.info("取链-波点", "取链完成 归一档位=\(r.quality)")
                return StreamInfo(url: URL(string: r.url)!, quality: r.quality, fromLX: false)
            } catch let e as NSError where e.domain == "colder" {
                lastError = e
                // 门禁（登录失效/地域限制）不重试降档，直接停。
                if e.localizedDescription.contains("登录已失效") || e.localizedDescription.contains("版权保护") {
                    AppLog.error("取链-波点", "档位 \(ladder[i]) 门禁停链：\(AppLog.scrub(e.localizedDescription))")
                    throw e
                }
                AppLog.warn("取链-波点", "档位 \(ladder[i]) 失败：\(AppLog.scrub(e.localizedDescription))，降档继续")
                continue
            } catch {
                AppLog.error("取链-波点", "档位 \(ladder[i]) 非业务错误直接抛出：\(AppLog.scrub(error.localizedDescription))")
                throw error
            }
        }
        AppLog.error("取链-波点", "全部档位取链失败 《\(track.title)》-\(track.artist)：\(AppLog.scrub(lastError?.localizedDescription ?? "无具体错误"))")
        throw lastError ?? colderError("波点取链失败")
    }

    // MARK: 歌词

    /// decodeLyrics：mainText 去全部 `<-?\d+,-?\d+>` 与全部 `[kuwo:…]` 标签。
    private static func bdDecodeLyrics(_ content: String) -> String {
        content.replacingOccurrences(of: "<-?\\d+,-?\\d+>|\\[kuwo:[^\\]]*\\]",
                                     with: "", options: .regularExpression)
    }

    /// 波点逐字：行 [mm:ss.xx]<off,dur>字<off,dur>字（off 相对行首 ms）。
    private static func bdWordLyrics(_ text: String) -> [LyricLine] {
        var out: [LyricLine] = []
        let tagRe = try? NSRegularExpression(pattern: #"<(-?\d+),(-?\d+)>"#)
        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(
                of: #"\[kuwo:[^\]]*\]"#, with: "", options: .regularExpression)
            guard let close = line.firstIndex(of: "]"),
                  line.hasPrefix("[") else { continue }
            let stamp = String(line[line.index(after: line.startIndex)..<close])
            let parts = stamp.split(separator: ":").map(String.init)
            guard parts.count == 2, let mm = Double(parts[0]),
                  let ss = Double(parts[1]) else { continue }
            let lineStart = mm * 60 + ss
            let content = String(line[line.index(after: close)...])
            guard let tagRe else { continue }
            let cns = content as NSString
            let matches = tagRe.matches(in: content, range: NSRange(location: 0, length: cns.length))
            guard !matches.isEmpty else { continue }
            var words: [LyricWord] = []
            for (i, m) in matches.enumerated() {
                guard m.numberOfRanges == 3,
                      let off = Double(cns.substring(with: m.range(at: 1))),
                      let dur = Double(cns.substring(with: m.range(at: 2))) else { continue }
                let ts = m.range.location + m.range.length
                let te = i + 1 < matches.count ? matches[i + 1].range.location : cns.length
                guard te > ts else { continue }
                let w = cns.substring(with: NSRange(location: ts, length: te - ts))
                if w.isEmpty { continue }
                words.append(LyricWord(text: w, start: lineStart + off / 1000,
                                       duration: max(0.05, dur / 1000)))
            }
            let joined = words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            if !joined.isEmpty {
                out.append(LyricLine(time: lineStart, text: joined, words: words))
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    func lyrics(for track: Track) async throws -> [LyricLine] {
        do {
            let plain = "type=lyric&req=2&lrcx=1&rid=\(track.sid)&songname=&artist=&corp=kuwo&fromchannel=bodian"
            let q = Data(plain.utf8).base64EncodedString()
            let obj = try await call(path: "/mobi.s",
                                     params: [("f", "bodian"), ("q", q),
                                              ("uid", session == nil ? "-1" : session!.uid),
                                              ("token", session == nil ? "" : session!.token)],
                                     base: Self.bdLyricBase)
            let content = (cdDict(obj, "data")["content"] as? String)
                ?? (cdDict(cdDict(obj, "result"), "data")["content"] as? String)
            guard let content,
                  let decoded = Data(base64Encoded: content),
                  let text = String(data: decoded, encoding: .utf8) else { return [] }
            // 逐字：<offsetMs,durMs> 标签在行内，保留解析；
            // 无标签退行级。翻译波点无接口，不编。
            let wordLines = Self.bdWordLyrics(text)
            if !wordLines.isEmpty {
                AppLog.info("歌词", "波点逐字 \(wordLines.count) 行")
                return wordLines
            }
            let mainText = Self.bdDecodeLyrics(text)
            return parseLRC(mainText)
        } catch {
            return []
        }
    }

    // MARK: 歌单（端点见 Lizi Bodian.swift recommendationsOp/
    // userPlaylistsOp/playlistTracksOp，只学流程）

    /// 波点歌单行归一化：id/playlistId/fid、name/title/playlistName、
    /// pic/cover/img/coverUrl（http 升 https）、
    /// musicCount/songCount/total/count/songNum、
    /// creatorName/nickname/userName。没有 id 的行跳过。
    private func bodianPlaylist(_ it: [String: Any]) -> Playlist? {
        var sid = cdStrOrNum(it, "id")
        if sid.isEmpty { sid = cdStrOrNum(it, "playlistId") }
        if sid.isEmpty { sid = cdStrOrNum(it, "fid") }
        guard !sid.isEmpty else { return nil }
        var cover = cdFirstStr(it, "pic", "cover", "img", "coverUrl")
        if cover.hasPrefix("//") { cover = "https:" + cover }
        if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst("http://".count) }
        // img*.kwcdn.kuwo.cn 证书无效（真机歌单封面整片失败）：
        // 源头换 kuwo.cn 直域（证书正常），不绕过证书校验；
        // 封面加载器另有同 host 熔断兜底。
        cover = cover.replacingOccurrences(of: ".kwcdn.kuwo.cn", with: ".kuwo.cn")
        let name = cdFirstStr(it, "name", "title", "playlistName")
        var trackCount = cdInt(it, "musicCount")
        if trackCount == 0 { trackCount = cdInt(it, "songCount") }
        if trackCount == 0 { trackCount = cdInt(it, "total") }
        if trackCount == 0 { trackCount = cdInt(it, "count") }
        if trackCount == 0 { trackCount = cdInt(it, "songNum") }
        // sourceType 存进 ownerId：歌单取曲必须带 source 参数（推荐
        // 歌单行 sourceType=4），不带回 code -10 参数错误、一首歌都
        // 没有（2026-12-11 实测）。
        let sourceType = cdInt(it, "sourceType")
        return Playlist(
            sid: sid, platform: .bodian,
            name: name.isEmpty ? "未命名歌单" : name,
            coverURL: cover.isEmpty ? nil : URL(string: cover),
            trackCount: trackCount,
            creator: cdFirstStr(it, "creatorName", "nickname", "userName"),
            ownerId: sourceType > 0 ? String(sourceType) : ""
        )
    }

    /// 波点暂无新建/删除歌单接口（已查接口面只有列表/取曲/
    /// 收藏）：如实抛错不编假成功，界面不给新建/删除入口。
    func createPlaylist(name: String) async throws {
        throw colderError("波点音乐暂无新建歌单接口，请在波点 App 内新建")
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        throw colderError("波点音乐暂无删除歌单接口，请在波点 App 内删除")
    }

    /// 推荐歌单：dataOf /api/service/finds/playlist；回包 data.lists 是
    /// 分组数组，每组 playLists/list 里是歌单行，展平去重。
    func recommendedPlaylists() async throws -> [Playlist] {
        do {
            let data = try await dataOf(path: "/api/service/finds/playlist")
            var playlists: [Playlist] = []
            var seen = Set<String>()
            for group in cdArr(data, "lists") {
                for key in ["playLists", "list"] {
                    for row in cdArr(group, key) {
                        if let p = bodianPlaylist(row), !seen.contains(p.sid) {
                            seen.insert(p.sid)
                            playlists.append(p)
                        }
                    }
                }
            }
            return playlists
        } catch {
            return []
        }
    }

    /// 我的歌单：dataOf /api/service/playlist/userCreate（自建，
    /// data.playLists）+ /api/service/playlist/fond（「我喜欢」，
    /// data 本身就是一张歌单），params 带 userId/fromUid（会话 uid）；
    /// 两路各自兜底、按 id 去重。未登录回空。
    func myPlaylists() async throws -> [Playlist] {
        guard let sess = session else { return [] }
        let params: [(String, String)] = [("userId", sess.uid), ("fromUid", sess.uid)]
        var playlists: [Playlist] = []
        var seen = Set<String>()
        func add(_ p: Playlist?) {
            guard let p, !seen.contains(p.sid) else { return }
            seen.insert(p.sid)
            playlists.append(p)
        }
        do {
            let owned = try await dataOf(path: "/api/service/playlist/userCreate", params: params)
            for row in cdArr(owned, "playLists") { add(bodianPlaylist(row)) }
        } catch { /* 自建取不到不拖垮喜欢表 */ }
        do {
            let fond = try await dataOf(path: "/api/service/playlist/fond", params: params)
            if var liked = bodianPlaylist(fond) {
                if liked.name == "未命名歌单" { liked.name = "我喜欢的音乐" }
                // 「我喜欢」取曲的 source 是 5（行里没带 sourceType 时补上）。
                if liked.ownerId.isEmpty { liked.ownerId = "5" }
                add(liked)
            }
        } catch { /* 喜欢表取不到不拖垮自建 */ }
        return playlists
    }

    /// 歌单歌曲：dataOf /api/service/playlist/{id}/musicList，
    /// params 带 source（歌单行 sourceType，存 ownerId）+ pn（1 起）/
    /// rn 100 分页（最多 20 页），data.list 歌曲行走 bodianTrack。
    /// 不带 source 上游回 code -10 参数错误（2026-12-11 实测：推荐
    /// 歌单 source=4 回 100 首/页，source=5 回空，缺省/1/0 全 -10）；
    /// ownerId 没带 source 时依次试 4（发现页歌单）、5（我喜欢）。
    /// id 只放行字母数字与 -_，防路径注入。
    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        let sid = playlist.sid
        guard !sid.isEmpty,
              sid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return [] }
        var sources: [String] = []
        for s in [playlist.ownerId, "4", "5"] where !s.isEmpty && !sources.contains(s) {
            sources.append(s)
        }
        for source in sources {
            var tracks: [Track] = []
            var seen = Set<String>()
            for pn in 1...20 {
                do {
                    let data = try await dataOf(path: "/api/service/playlist/\(sid)/musicList",
                                                params: [("source", source),
                                                         ("pn", String(pn)), ("rn", "100")])
                    let rows = cdArr(data, "list")
                    if rows.isEmpty { break }
                    for row in rows {
                        if let track = bodianTrack(row), !seen.contains(track.id) {
                            seen.insert(track.id)
                            tracks.append(track)
                        }
                    }
                    if rows.count < 100 { break }
                } catch {
                    break
                }
            }
            if !tracks.isEmpty { return tracks }
        }
        return []
    }
}

// MARK: - 评论（酷我 comment.kuwo.cn，波点 sid 即酷我 rid）
extension BodianAPIService {
    func comments(for track: Track) async throws -> [SongComment] { try await comments(for: track, page: 0) }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        var comps = URLComponents(string: "https://ncomment.kuwo.cn/com.s")!
        comps.queryItems = [
            // aapiver=1 + prod 10.5.2.0 + uid=0 是通的口径（2026-12-13
            // 本地实测 code=200 有热评）；旧口径真机回 code=600 评论失败。
            ("f", "web"), ("type", "get_rec_comment"), ("aapiver", "1"),
            ("prod", "kwplayer_ar_10.5.2.0"), ("digest", "15"),
            ("sid", track.sid), ("start", String(page * 50)), ("msgflag", "1"),
            ("count", "50"), ("newver", "3"), ("uid", session?.uid ?? "0"),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps.url else { throw colderError("波点评论请求构造失败") }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: [
            "Referer": "https://www.kuwo.cn/", "User-Agent": "Mozilla/5.0",
        ], timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("波点评论 HTTP \(resp.statusCode)")
        }
        func map(_ arr: [[String: Any]], hot: Bool) -> [SongComment] {
            arr.compactMap { c in
                let content = cdFirstStr(c, "msg", "content", "comment")
                guard !content.isEmpty else { return nil }
                return SongComment(
                    id: cdFirstStr(c, "id", "comment_id").isEmpty
                        ? cdFirstStr(c, "u_name", "nick") + content
                        : cdFirstStr(c, "id", "comment_id"),
                    nickname: cdFirstStr(c, "u_name", "nick", "nickname", "user_name"),
                    avatarURL: URL(string: cdFirstStr(c, "u_pic", "avatar", "pic")),
                    content: content,
                    likedCount: cdFirstInt(c, "like_count", "praise_count", "count"),
                    time: TimeInterval(cdFirstInt(c, "time", "addtime")),
                    hot: hot)
            }
        }
        var seen = Set<String>(); var out: [SongComment] = []
        for c in map(cdArr(obj, "hot_comments"), hot: true)
            + map(cdArr(obj, "comments"), hot: false) {
            if seen.insert(c.id + c.content).inserted { out.append(c) }
        }
        AppLog.info("波点", "评论取到 \(out.count) 条 code=\(cdStrOrNum(obj, "code"))")
        if out.isEmpty {
            let msg = cdStr(obj, "msg")
            throw colderError(msg.isEmpty
                ? "波点评论接口没回数据（code \(cdStrOrNum(obj, "code"))）"
                : "波点评论：\(msg)（code \(cdStrOrNum(obj, "code"))）")
        }
        return out
    }

    func postComment(for track: Track, content: String) async throws {
        guard let sess = session else { throw colderError("波点未登录，登录后才能发评论") }
        var comps = URLComponents(string: "https://ncomment.kuwo.cn/com.s")!
        comps.queryItems = [
            ("f", "web"), ("type", "add_comment"), ("aapiver", "1"),
            ("prod", "kwplayer_ar_10.5.2.0"), ("digest", "15"),
            ("sid", track.sid), ("uid", sess.uid), ("token", sess.token),
            ("msg", content), ("newver", "3"),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps.url else { throw colderError("波点发评论请求构造失败") }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: [
            "Referer": "https://www.kuwo.cn/", "User-Agent": "Mozilla/5.0",
            "uid": sess.uid, "token": sess.token,
        ], timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("波点发评论 HTTP \(resp.statusCode)")
        }
        let code = cdStrOrNum(obj, "code")
        AppLog.info("波点", "发评论 code=\(code) msg=\(cdStr(obj, "msg"))")
        guard code == "200" else {
            throw colderError("波点发评论失败（code \(code)）\(cdStr(obj, "msg"))")
        }
    }

    func reportListening(track: Track, seconds: Int) async throws {
        guard session != nil else { throw colderError("波点未登录，听歌时长不上报") }
        // 旧 /api/play/report 路径不存在恒 404（真机日志），已删。
        // 真通道是 log.kuwo.cn/music.yl 管道串 XOR+Base64 整首结算
        // + /api/playlist/history/add 最近播放，本版未接通，
        // 如实标注不假装成功；秒数留在待同步队列退避重试，不丢。
        AppLog.info("波点", "听歌时长上报通道未接通（log.kuwo.cn 结算待接入，旧 /api/play/report 404 已删）\(seconds)s 保留待同步")
        throw colderError("波点听歌时长通道未接通（log.kuwo.cn 结算待接入）")
    }

    func setLiked(track: Track, liked: Bool) async throws {
        guard session != nil else { throw colderError("波点未登录，喜欢同步不了，先登录") }
        // 旧路径 /api/favorite/add 真机 HTTP 404（2026-12-13 日志），
        // 多候选路径依次试、逐路记码。
        // 旧五路猜测全 404（真机日志）。本地探活：/api/service/
        // music/fond 与 /api/service/music/collect 存在（未签名
        // 回 402 而非 404），按签名 POST 多构造依次试、逐路记码，
        // 成功回读 fond 歌单首数核对。
        var lastError: Error?
        let attempts: [(String, [(String, String)], [String: Any]?)] = [
            ("/api/service/music/fond", [("musicId", track.sid), ("rid", track.sid),
                                         ("fond", liked ? "1" : "0")], nil),
            ("/api/service/music/collect", [("musicId", track.sid), ("rid", track.sid),
                                            ("collect", liked ? "1" : "0"),
                                            ("type", liked ? "add" : "delete")], nil),
            ("/api/service/music/fond", [], ["musicId": track.sid, "rid": track.sid,
                                             "fond": liked ? 1 : 0]),
            ("/api/service/music/collect", [], ["musicId": track.sid,
                                                "action": liked ? "add" : "delete"]),
        ]
        for (path, params, body) in attempts {
            do {
                let obj = try await call(path: path, params: params, body: body,
                                         signed: true,
                                         method: body == nil ? "GET" : "POST")
                AppLog.info("波点", "喜欢同步 liked=\(liked) \(path) code=\(cdInt(obj, "code"))")
                if cdInt(obj, "code") == 200 {
                    if let mine = try? await myPlaylists(),
                       let fav = mine.first(where: { $0.name.contains("喜欢") }) {
                        AppLog.info("波点", "喜欢同步后喜欢歌单首数=\(fav.trackCount)")
                    }
                    return
                }
                lastError = colderError("波点喜欢同步失败（code \(cdInt(obj, "code"))）")
            } catch {
                lastError = error
                AppLog.warn("波点", "喜欢同步 \(path) 失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? colderError("波点喜欢同步失败")
    }
}

