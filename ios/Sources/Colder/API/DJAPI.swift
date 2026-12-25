import Foundation

// MARK: - DJ串烧集（app-i-csj.y2002.com，2026-12-24 签名解开并实测）
//
// 签名：canonical = "METHOD path?query\nHost: app-i-csj.y2002.com\n
// timestamp: {毫秒}\nnonce: {12位小写字母数字}"，POST 有 body 再加
// "\nContent-Type: application/json\n\n{body}"；
// sign 头 = md5(key + ":" + md5(canonical))。key 只在本文件拼签名用，
// 不进日志、不外发。公共 query 与头照官方 iOS 版 2.7.1：
// os_type/os_version/app_version/app_code/net/device_name/deviceid/
// sign（常量）/regid；头 uid/token/product=2/timestamp/nonce/sign/UA。
// deviceid（32 位 hex）与 regid（20 位 hex）生成一次持久化复用。
// 接口（实测 retcode=1 为成功）：
// - GET /api/Music/TabList?tabType=1 → result[] 37 分类（id/title/iconurl）
// - GET /api/Music/ListByTab?tabId=&pi=1&pz=200 → result.datalist[]
//   （id/songname/songurl=/audios/..m4a/avatar/nickname/ownerid/duration 毫秒）
// - GET /api/Music/List?flag=1&Pi=1&Pz= → result.datalist[]（推荐流）
// - GET /api/Music/SearchWithWord?keyWords=&Pi=&Pz= → result.datalist[]
//   （匿名实测 datalist 恒空，搜索走分类兜底，见 search）
// 播放 https://fd-djcsj-i-p.y2002.com + songurl（存 Track.extraId）；
// 封面 https://djcsj-img.y2002.com + avatar/iconurl。
// 凭证（uid/token）只从 ColderCredentials 读，未登录 uid=0/token 空。
enum DJClient {
    static let host = "app-i-csj.y2002.com"
    static let playDomain = "https://fd-djcsj-i-p.y2002.com"
    static let hplayDomain = "https://fd-djcsj-i-o.y2002.com"
    /// DJ 独立音质档（用户 2026-12-24 定：只两档，不跟其他平台共用）：
    /// 标准=playdomain 原 m4a；超高HQ=hplaydomain 原文件（路径变换）。
    static var qualityHQ: Bool {
        get { UserDefaults.standard.bool(forKey: "colder.dj.qualityHQ") }
        set { UserDefaults.standard.set(newValue, forKey: "colder.dj.qualityHQ") }
    }
    /// HQ 路径变换（官方 newSongUrlmakePattern quality=1）：
    /// 去扩展名、_[6-9]_→.、_→.（_mp3.m4a→.mp3、_flac.m4a→.flac）。
    static func hqPath(_ songurl: String) -> String {
        var path = songurl.hasPrefix("/") ? songurl : "/" + songurl
        if let dot = path.lastIndex(of: ".") { path = String(path[..<dot]) }
        path = path.replacingOccurrences(of: "_[6-9]_", with: ".",
                                         options: .regularExpression)
        return path.replacingOccurrences(of: "_", with: ".")
    }
    static let imgDomain = "https://djcsj-img.y2002.com"
    private static let signKey = "cYxq1CnqH%AcP#W9cgy4ozSITQ^bJTje"
    /// CDN 防盗链 key：Init 返回值，种子为官方包内默认值（2026-12-24
    /// 逆向 QNProtectUrlGenerator 实测 206）。Init 拉到新值后覆盖缓存。
    private static var protectKey = "de8a88aba6bb499883a839b8c0aad3abefab41ab"
    private static var protectKeyFetched = false

    /// 播放 URL 防盗链签名：t=过期时间（现时+1天，小写 hex），
    /// sign=md5(key+path+t)，拼 ?sign=&t=。裸直链 CDN 回 403。
    static func protectedPlayURL(_ raw: String) async -> URL? {
        if !protectKeyFetched {
            protectKeyFetched = true
            if let obj = try? await call(path: "/api/System/Init") {
                let k = cdStr(cdDict(obj, "result"), "key")
                if !k.isEmpty {
                    protectKey = k
                    AppLog.info("DJ串烧", "播放签名 key 已从 Init 更新")
                }
            }
        }
        guard var comps = URLComponents(string: raw) else { return nil }
        let path = comps.path.isEmpty ? "/" : comps.path
        let t = String(Int(Date().timeIntervalSince1970 + 86400), radix: 16)
        let sign = ColderCrypto.md5Hex(protectKey + path + t)
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "sign", value: sign))
        items.append(URLQueryItem(name: "t", value: t))
        comps.queryItems = items
        return comps.url
    }
    private static let querySign = "QUYwM0Y5QUEzQTRGQzUxMDBDNjU3RDFDMTJFNDRFMzc1RTY5NUE5Qw=="

    static var deviceId: String {
        ColderDevice.persistedID(key: "colder.dj.deviceId") {
            (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        }
    }

    static var regId: String {
        ColderDevice.persistedID(key: "colder.dj.regid") {
            (0..<10).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        }
    }

    /// 图片地址归一：相对路径补图片域名，绝对地址原样。
    static func imageURL(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("http://") || s.hasPrefix("https://") { return URL(string: s) }
        return URL(string: imgDomain + (s.hasPrefix("/") ? s : "/" + s))
    }

    private static func percentEncode(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                out.append(Character(UnicodeScalar(byte)))
            default:
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    /// 通用请求：params 按传入顺序拼在公共 query 后（签名覆盖整串
    /// path?query，顺序与编码必须与实际发出的一致）；bodyText 为
    /// 实际发出的 JSON 原文，签名与发送共用同一串。失败记日志并抛错，
    /// 日志只记路径/retcode/retmsg，不记凭证与签名。
    static func call(path: String, params: [(String, String)] = [],
                     method: String = "GET", bodyText: String? = nil,
                     anonymous: Bool = false) async throws -> [String: Any] {
        var query = "os_type=ios&os_version=27.0&app_version=2.7.1&app_code=271&net=0"
            + "&device_name=iPhone18,3&deviceid=\(deviceId)&sign=\(querySign)&regid=\(regId)"
        for (k, v) in params { query += "&\(k)=\(percentEncode(v))" }
        let pathQuery = "\(path)?\(query)"
        let ts = String(Int(Date().timeIntervalSince1970 * 1000))
        let nonce = String((0..<12).map { _ in
            "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()!
        })
        var canonical = "\(method) \(pathQuery)\nHost: \(host)\ntimestamp: \(ts)\nnonce: \(nonce)"
        if let bodyText, !bodyText.isEmpty {
            canonical += "\nContent-Type: application/json\n\n\(bodyText)"
        }
        let sign = ColderCrypto.md5Hex("\(signKey):\(ColderCrypto.md5Hex(canonical))")
        let fields = anonymous ? [:] : ColderCredentials.fields(for: .dj)
        let uid = fields["uid"] ?? ""
        let headers: [String: String] = [
            "uid": uid.isEmpty ? "0" : uid,
            "token": fields["token"] ?? "",
            "product": "2",
            "timestamp": ts,
            "nonce": nonce,
            "sign": sign,
            "Content-Type": "application/json",
            "User-Agent": "chuanShaoJi/2.7.1 (iPhone; iOS 27.0; Scale/3.00)",
        ]
        guard let url = URL(string: "https://\(host)\(pathQuery)") else {
            AppLog.error("DJ串烧", "请求构造失败 \(path)")
            throw colderError("DJ串烧请求构造失败")
        }
        do {
            let (data, resp) = try await ColderHTTP.fetch(
                url: url, headers: headers, method: method,
                body: bodyText.map { Data($0.utf8) }, timeout: 20)
            guard resp.statusCode == 200 else {
                AppLog.warn("DJ串烧", "请求失败 \(path) HTTP \(resp.statusCode)")
                throw colderError("DJ串烧 HTTP \(resp.statusCode)")
            }
            guard let obj = ColderHTTP.jsonObject(data) else {
                AppLog.warn("DJ串烧", "请求失败 \(path) 返回无法解析 \(data.count) 字节")
                throw colderError("DJ串烧返回无法解析")
            }
            let retcode = cdInt(obj, "retcode")
            guard retcode == 1 else {
                let msg = cdStr(obj, "retmsg")
                AppLog.warn("DJ串烧", "请求失败 \(path) retcode=\(retcode) retmsg=\(AppLog.scrub(msg))")
                throw colderError(msg.isEmpty ? "DJ串烧请求被拒（retcode \(retcode)）" : "DJ串烧：\(msg)")
            }
            return obj
        } catch let e as NSError where e.domain == "colder" {
            throw e
        } catch {
            if !(error is CancellationError) {
                AppLog.warn("DJ串烧", "请求失败 \(path)：\(AppLog.scrub(error.localizedDescription))")
            }
            throw error
        }
    }
}


/// DJ 资源缓存（用户 2026-12-24 定：资源一天更新一次）：分类目录与
/// 分类歌曲列表落盘缓存 24 小时，过期才重拉；搜索同词结果短缓存 +
/// 在途去重，防日志里同词连打 11 次、38 分类并发打爆超时。
enum DJResourceCache {
    private struct Entry<T: Codable>: Codable { var ts: Double; var value: T }
    private static var dir: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let d = base.appendingPathComponent("colder-dj-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func load<T: Codable>(_ type: T.Type, key: String, maxAge: TimeInterval = 86400) -> T? {
        let f = dir.appendingPathComponent(key + ".json")
        guard let data = try? Data(contentsOf: f),
              let e = try? JSONDecoder().decode(Entry<T>.self, from: data),
              Date().timeIntervalSince1970 - e.ts < maxAge else { return nil }
        return e.value
    }
    static func save<T: Codable>(_ value: T, key: String) {
        let e = Entry(ts: Date().timeIntervalSince1970, value: value)
        if let data = try? JSONEncoder().encode(e) {
            try? data.write(to: dir.appendingPathComponent(key + ".json"), options: .atomic)
        }
    }
    // 搜索同词去重：在途任务合并 + 结果 5 分钟缓存。
    private static let lock = NSLock()
    private static var inflight: [String: Task<[Track], Error>] = [:]
    private static var recent: [String: (Date, [Track])] = [:]
    static func dedupSearch(key: String, work: @escaping () async throws -> [Track]) async throws -> [Track] {
        lock.lock()
        if let (at, tracks) = recent[key], Date().timeIntervalSince(at) < 300 {
            lock.unlock(); return tracks
        }
        if let task = inflight[key] { lock.unlock(); return try await task.value }
        let task = Task { try await work() }
        inflight[key] = task
        lock.unlock()
        do {
            let tracks = try await task.value
            lock.lock(); inflight[key] = nil; recent[key] = (Date(), tracks); lock.unlock()
            return tracks
        } catch {
            lock.lock(); inflight[key] = nil; lock.unlock()
            throw error
        }
    }
}

final class DJAPIService: PlatformService {
    var platform: Platform { .dj }

    // MARK: 归一化

    private func djTrack(_ it: [String: Any]) -> Track? {
        let id = cdStrOrNum(it, "id")
        let songurl = cdStr(it, "songurl")
        guard !id.isEmpty, !songurl.isEmpty else { return nil }
        let nickname = cdStr(it, "nickname")
        var track = Track(
            sid: id, platform: .dj,
            title: cdStr(it, "songname").isEmpty ? "未知歌曲" : cdStr(it, "songname"),
            artist: nickname.isEmpty ? "DJ串烧" : nickname,
            coverURL: DJClient.imageURL(cdStr(it, "avatar")),
            // duration 单位毫秒（实测），换算成秒。
            duration: TimeInterval(cdInt(it, "duration")) / 1000)
        // 播放相对路径存 extraId，取链时拼播放域名。
        track.extraId = songurl
        return track
    }

    private func datalist(_ obj: [String: Any]) -> [Track] {
        cdArr(cdDict(obj, "result"), "datalist").compactMap { djTrack($0) }
    }

    // MARK: 分类（排行榜卡片）

    /// 37 分类 → 榜单卡（只显榜名，封面用分类 iconurl）。
    func chartBoards() async throws -> [ChartBoard] {
        if let cached = DJResourceCache.load([ChartBoard].self, key: "boards-v1") {
            AppLog.debug("DJ串烧", "分类目录用一天缓存 \(cached.count) 个")
            return cached
        }
        let obj = try await DJClient.call(path: "/api/Music/TabList",
                                          params: [("tabType", "1")])
        let tabs = obj["result"] as? [[String: Any]] ?? []
        var boards = tabs.compactMap { it -> ChartBoard? in
            let sid = cdStrOrNum(it, "id")
            let title = cdStr(it, "title")
            guard !sid.isEmpty, !title.isEmpty else { return nil }
            return ChartBoard(sid: sid, platform: .dj, name: title,
                              coverURL: DJClient.imageURL(cdStr(it, "iconurl")))
        }
        AppLog.info("DJ串烧", "分类目录 \(boards.count) 个 带图标 \(boards.filter { $0.coverURL != nil }.count) 个")
        if boards.isEmpty { throw colderError("DJ串烧分类目录为空") }
        // 17 个分类官方 iconurl 为空（真机截图整片占位）：用该
        // 分类第一首歌的封面补卡面，并发取、拿不到保留占位。
        let missing = boards.indices.filter { boards[$0].coverURL == nil }
        if !missing.isEmpty {
            var filled: [(Int, URL?)] = []
            var idx = 0
            while idx < missing.count {
                let batch = Array(missing[idx..<min(idx + 4, missing.count)])
                idx += batch.count
                let part: [(Int, URL?)] = await withTaskGroup(of: (Int, URL?).self) { group in
                    for i in batch {
                        let tabId = boards[i].sid
                        group.addTask { [weak self] in
                            guard let self else { return (i, nil) }
                            let page = try? await self.listByTabPage(tabId: tabId, size: 5)
                            return (i, page?.tracks.first?.coverURL)
                        }
                    }
                    var out: [(Int, URL?)] = []
                    for await r in group { out.append(r) }
                    return out
                }
                filled += part
            }
            var hit = 0
            for (i, cover) in filled where cover != nil {
                boards[i].coverURL = cover; hit += 1
            }
            AppLog.info("DJ串烧", "分类无图标补封面 \(hit)/\(missing.count) 个（第一首歌封面）")
        }
        // 系统推荐（用户 2026-12-24 定加入）：官方推荐流
        // Music/List flag=1，排分类卡第一张。
        let all = [ChartBoard(sid: "sysrec", platform: .dj, name: "系统推荐",
                           coverURL: boards.first?.coverURL)] + boards
        DJResourceCache.save(all, key: "boards-v1")
        return all
    }

    /// 分类歌曲单页。分页是游标制：pi 恒 1，上一页 result.cursor
    /// 以 Cursor 参数带回（2026-12-24 实测 pi=2 回空、Cursor 推进）。
    func listByTabPage(tabId: String, cursor: String? = nil,
                       size: Int = 200) async throws -> (tracks: [Track], cursor: String?) {
        var params: [(String, String)] = [("tabId", tabId), ("pi", "1"), ("pz", String(size))]
        if let cursor, !cursor.isEmpty { params.append(("Cursor", cursor)) }
        let obj = try await DJClient.call(path: "/api/Music/ListByTab", params: params)
        let tracks = datalist(obj)
        let next = cdStr(cdDict(obj, "result"), "cursor")
        return (tracks, next.isEmpty ? nil : next)
    }

    func listByTab(tabId: String, page: Int = 1, size: Int = 200) async throws -> [Track] {
        let cacheKey = "tab-\(tabId)-\(size)"
        if let cached = DJResourceCache.load([Track].self, key: cacheKey) {
            AppLog.debug("DJ串烧", "分类 \(tabId) 用一天缓存 \(cached.count) 首")
            return cached
        }
        let r = try await listByTabPage(tabId: tabId, size: size)
        if !r.tracks.isEmpty { DJResourceCache.save(r.tracks, key: cacheKey) }
        AppLog.info("DJ串烧", "分类 \(tabId) 第\(page)页 \(r.tracks.count) 首")
        return r.tracks
    }

    /// 分类全部歌曲：游标逐页拉满，去重，无新增或空页停（游标会
    /// 循环回旧页，实测单曲专区 7 页 785 首唯一）。上限 30 页防失控。
    func listByTabAll(tabId: String) async throws -> [Track] {
        var all: [Track] = []
        var seen = Set<String>()
        var cursor: String? = nil
        for page in 1...30 {
            let r = try await listByTabPage(tabId: tabId, cursor: cursor)
            var added = 0
            for t in r.tracks where seen.insert(t.id).inserted {
                all.append(t); added += 1
            }
            AppLog.info("DJ串烧", "分类 \(tabId) 第\(page)页 \(r.tracks.count) 首 新增 \(added) 累计 \(all.count)")
            if r.tracks.isEmpty || added == 0 { break }
            cursor = r.cursor
            if cursor == nil { break }
        }
        AppLog.info("DJ串烧", "分类 \(tabId) 拉满共 \(all.count) 首")
        return all
    }

    // MARK: PlatformService

    func recommend() async throws -> [Track] {
        let obj = try await DJClient.call(
            path: "/api/Music/List",
            params: [("flag", "1"), ("Pi", "1"), ("Pz", "50")])
        let tracks = datalist(obj)
        AppLog.info("DJ串烧", "推荐流 \(tracks.count) 首")
        return tracks
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    /// 官方搜索真参数（2026-12-25 逆官方包调用点 + 实测）：旧版
    /// SearchWithWord 参数 pi/pz=200/SortWay/filter/keyWords；此前用
    /// Pi/Pz/sortWay/filter=0 服务端恒回 0 首。实测 filter=1、
    /// SortWay=1002（人气）搜「林妹妹爱上了贾宝玉」匿名即回 13 首，
    /// 顺序与官方截图一致；SortWay=1001 为最新。官方空/失败才走
    /// 分类兜底（限并发 4、分类一天缓存、分词匹配）。
    func search(_ query: String, page: Int) async throws -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        if page == 0 {
            return try await DJResourceCache.dedupSearch(key: q) { [weak self] in
                guard let self else { return [] }
                return try await self.searchOfficial(q, page: 0)
            }
        }
        return try await searchOfficial(q, page: page)
    }

    private func searchOfficial(_ q: String, page: Int) async throws -> [Track] {
        do {
            let obj = try await DJClient.call(
                path: "/api/Music/SearchWithWord",
                params: [("pi", String(page + 1)), ("pz", "200"),
                         ("SortWay", "1002"), ("filter", "1"),
                         ("keyWords", q)])
            let tracks = datalist(obj)
            AppLog.info("搜索", "DJ串烧《\(q)》官方搜索第\(page + 1)页 \(tracks.count) 首")
            if !tracks.isEmpty || page > 0 { return tracks }
        } catch {
            if page > 0 { throw error }
            AppLog.warn("搜索", "DJ串烧官方搜索失败，改走分类兜底：\(AppLog.scrub(error.localizedDescription))")
        }
        return try await searchByCategories(q)
    }

    private func searchByCategories(_ q: String) async throws -> [Track] {
        let boards = try await chartBoards()
        let matched = boards.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || (q.count >= 2 && q.localizedCaseInsensitiveContains($0.name))
        }
        var targets: [(board: ChartBoard, wholeCategory: Bool)] =
            matched.map { ($0, true) }
        for b in boards where b.sid != "sysrec"
            && !targets.contains(where: { $0.board.sid == b.sid }) {
            targets.append((b, false))
        }
        // 分词匹配：整句标题里很少原样出现，按 2 字以上片段任一命中。
        let segments = q.split(whereSeparator: { " -_·/".contains($0) })
            .map(String.init).filter { $0.count >= 2 }
        let terms = segments.isEmpty ? [q] : segments
        var results: [(Int, [Track])] = []
        var idx = 0
        while idx < targets.count {
            let batch = Array(targets[idx..<min(idx + 4, targets.count)])
            let base = idx
            idx += batch.count
            let part: [(Int, [Track])] = await withTaskGroup(of: (Int, [Track]).self) { group in
                for (off, target) in batch.enumerated() {
                    group.addTask { [weak self] in
                        guard let self else { return (base + off, []) }
                        let tracks = (try? await self.listByTab(tabId: target.board.sid)) ?? []
                        if target.wholeCategory { return (base + off, tracks) }
                        return (base + off, tracks.filter { t in
                            terms.contains {
                                t.title.localizedCaseInsensitiveContains($0)
                                    || t.artist.localizedCaseInsensitiveContains($0)
                            }
                        })
                    }
                }
                var out: [(Int, [Track])] = []
                for await r in group { out.append(r) }
                return out
            }
            results += part
        }
        var seen = Set<String>()
        var merged: [Track] = []
        for (_, tracks) in results.sorted(by: { $0.0 < $1.0 }) {
            for t in tracks where seen.insert(t.id).inserted { merged.append(t) }
        }
        AppLog.info("搜索", "DJ串烧《\(q)》分类兜底：命中分类 \(matched.map(\.name).joined(separator: "、"))，扫描 \(targets.count) 个分类（限并发4+一天缓存），共 \(merged.count) 首")
        return Array(merged.prefix(100))
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        guard let songurl = track.extraId, !songurl.isEmpty else {
            AppLog.warn("DJ串烧", "取链失败 《\(track.title)》无 songurl（sid=\(track.sid)）")
            throw colderError("DJ串烧歌曲无播放地址")
        }
        let hq = DJClient.qualityHQ && !songurl.hasPrefix("http")
        let raw = songurl.hasPrefix("http://") || songurl.hasPrefix("https://")
            ? songurl
            : hq ? DJClient.hplayDomain + DJClient.hqPath(songurl)
                 : DJClient.playDomain + (songurl.hasPrefix("/") ? songurl : "/" + songurl)
        guard let url = await DJClient.protectedPlayURL(raw) else {
            AppLog.warn("DJ串烧", "取链失败 《\(track.title)》播放地址无效")
            throw colderError("DJ串烧播放地址无效")
        }
        // 实际档只按文件后缀如实标：_flac.m4a 为无损，其余 m4a
        // 不冒充码率档。
        let quality = hq ? "超高HQ" : "标准"
        AppLog.info("DJ串烧", "取链成功 《\(track.title)》档位=\(quality) 地址=\(AppLog.safeURL(url))")
        return StreamInfo(url: url, quality: quality, fromLX: false)
    }

    /// DJ 评论（/api/Music/CmtList?musicId=&pi=&pz=20，2026-12-24
    /// 实测 retcode=1；字段名多备选归一，不编假评论）。
    func comments(for track: Track) async throws -> [SongComment] {
        try await comments(for: track, page: 0)
    }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        let obj = try await DJClient.call(
            path: "/api/Music/CmtList",
            params: [("musicId", track.sid), ("pi", String(page + 1)), ("pz", "20")])
        let rows = cdArr(obj, "result")
        let out: [SongComment] = rows.enumerated().compactMap { i, it in
            let content = ["content", "cmtcontent", "comment", "text"]
                .map { cdStr(it, $0) }.first { !$0.isEmpty } ?? ""
            guard !content.isEmpty else { return nil }
            let nick = ["nickname", "nick", "username", "name"]
                .map { cdStr(it, $0) }.first { !$0.isEmpty } ?? "DJ用户"
            let avatar = ["avatar", "headimg", "useravatar"]
                .map { cdStr(it, $0) }.first { !$0.isEmpty } ?? ""
            let liked = ["likecount", "lovecount", "zan", "likes"]
                .map { cdInt(it, $0) }.first { $0 > 0 } ?? 0
            var time = ["addtime", "createtime", "time", "date"]
                .map { Double(cdInt(it, $0)) }.first { $0 > 0 } ?? 0
            if time > 1e12 { time /= 1000 }
            let id = cdStr(it, "id")
            return SongComment(id: id.isEmpty ? "dj-\(track.sid)-\(page)-\(i)" : id,
                               nickname: nick,
                               avatarURL: DJClient.imageURL(avatar),
                               content: content, likedCount: liked, time: time)
        }
        AppLog.info("DJ串烧", "评论 《\(track.title)》第\(page + 1)页 \(out.count)条")
        return out
    }

    /// DJ 喜欢同步（POST /api/Music/Love，须登录；未登录服务端
    /// 回「请先登录后再操作」如实抛错，不假装同步）。
    /// body 照官方包 newloveMusicWithSongID:flag:AndBlock: 调用点
    /// + 2026-12-24 抓包实证五字段：MusicId/Device=3/DeviceId/
    /// Flag/NetWork=0，Flag=1 喜欢、-1 取消（官方各调用点
    /// 未喜欢传 1、已喜欢传 -1）。旧版发 MusicId/IsLove 服务端
    /// retcode=1 但不落库——真机日志 ListByLove 恒 0 首、
    /// Sheet/List 我喜欢 musiccounts=0 就是这个原因
    /// （2026-12-25 日志定位）。
    /// 喜欢操作串行链：快速连点时并发请求可能乱序落服务端
    /// （2026-12-25 真机 3 秒连点 13 次、liked 来回切，最终
    /// 状态被迟到的取消覆盖、我喜欢仍空）。所有 Love 操作
    /// 排队顺序执行，最后一次点击的状态即服务端最终状态。
    private static var loveChain: Task<Void, Never>?
    private static let loveChainLock = NSLock()

    func setLiked(track: Track, liked: Bool) async throws {
        let work: () async throws -> Void = { [weak self] in
            guard let self else { return }
            try await self.loveAndVerify(sid: track.sid, liked: liked)
            AppLog.info("DJ串烧", "喜欢同步 《\(track.title)》liked=\(liked) Flag=\(liked ? 1 : -1) 已验落库")
        }
        DJAPIService.loveChainLock.lock()
        let prev = DJAPIService.loveChain
        let task = Task { () -> Result<Void, Error> in
            _ = await prev?.value
            do { try await work(); return .success(()) }
            catch { return .failure(error) }
        }
        DJAPIService.loveChain = Task { _ = await task.value }
        DJAPIService.loveChainLock.unlock()
        try await task.value.get()
    }

    /// 同步后立刻 ListByLove 验落库：喜欢须能查到、取消须
    /// 查不到；对不上重试一次 Love 再验，仍对不上如实抛错
    /// （界面回滚），不再报假成功。验查失败（网络）不判死，
    /// 只记日志——Love 本身已回 retmsg 成功。
    private func loveAndVerify(sid: String, liked: Bool) async throws {
        try await loveMusic(sid: sid, liked: liked)
        let uid = ColderCredentials.fields(for: .dj)["uid"] ?? ""
        guard !uid.isEmpty, uid != "0" else { return }
        for attempt in 1...2 {
            guard let tracks = try? await likedTracks(candidates: [uid],
                                                      name: "我喜欢的歌曲")
            else {
                AppLog.warn("DJ串烧", "喜欢验落库 ListByLove 失败 sid长度=\(sid.count)，以 Love 回包为准")
                return
            }
            let present = tracks.contains { $0.sid == sid }
            AppLog.info("DJ串烧", "喜欢验落库 第\(attempt)次 liked=\(liked) 歌单\(tracks.count)首 含本首=\(present)")
            if present == liked { return }
            if attempt == 1 {
                try await Task.sleep(nanoseconds: 600_000_000)
                try await loveMusic(sid: sid, liked: liked)
            }
        }
        throw colderError(liked
            ? "DJ串烧喜欢同步后歌单仍无此歌，请重试"
            : "DJ串烧取消喜欢后歌单仍有此歌，请重试")
    }

    private func loveMusic(sid: String, liked: Bool) async throws {
        let fields = ColderCredentials.fields(for: .dj)
        guard !(fields["token"] ?? "").isEmpty else {
            throw colderError("DJ串烧未登录，喜欢同步不了，先登录")
        }
        guard let mid = Int(sid) else {
            throw colderError("DJ串烧歌曲 id 无效，喜欢同步不了")
        }
        let body = "{\"MusicId\":\(mid),\"Device\":3,\"DeviceId\":\"\(DJClient.deviceId)\",\"Flag\":\(liked ? 1 : -1),\"NetWork\":0}"
        let obj = try await DJClient.call(path: "/api/Music/Love",
                                          method: "POST", bodyText: body)
        // retmsg 区分语义（抓包实证 Flag=-1 回「取消喜欢成功」）：
        // 与期望相反说明 Flag 语义对不上，如实抛错不假装成功。
        let msg = cdStr(obj, "retmsg")
        AppLog.info("DJ串烧", "Love回包 Flag=\(liked ? 1 : -1) retmsg=\(AppLog.scrub(msg))")
        if liked && msg.contains("取消") {
            throw colderError("DJ串烧喜欢同步回包异常：\(msg)")
        }
        if !liked && msg.contains("喜欢成功") && !msg.contains("取消") {
            throw colderError("DJ串烧取消喜欢回包异常：\(msg)")
        }
    }

    /// DJ 听歌时长上报（抓包实证 POST /api/Music/CountPlay，
    /// body MusicId/Device=3/Duration=实际收听毫秒/DeviceId/NetWork=0；
    /// 官方每约 15 秒报一次，colder 由听歌账本结算实际秒数入队、
    /// drain 时整段上报，成功才出队防重复；未登录不上报）。
    func reportListening(track: Track, seconds: Int) async throws {
        let fields = ColderCredentials.fields(for: .dj)
        guard !(fields["token"] ?? "").isEmpty else {
            throw colderError("DJ串烧未登录，听歌时长不上报")
        }
        guard seconds > 0, let mid = Int(track.sid) else { return }
        let body = "{\"MusicId\":\(mid),\"Device\":3,\"Duration\":\(seconds * 1000),\"DeviceId\":\"\(DJClient.deviceId)\",\"NetWork\":0}"
        _ = try await DJClient.call(path: "/api/Music/CountPlay",
                                    method: "POST", bodyText: body)
        AppLog.info("DJ串烧", "听歌时长上报 《\(track.title)》\(seconds)s")
    }

    /// DJ串烧无歌词接口：回空，歌词层按优先级跨平台匹配（时长差
    /// 判异版挡串烧长曲误配），不编假歌词。
    func lyrics(for track: Track) async throws -> [LyricLine] {
        AppLog.debug("歌词", "DJ串烧无歌词接口 《\(track.title)》")
        return []
    }

    private func djPlaylist(_ it: [String: Any], fallbackOwner: String = "") -> Playlist? {
        let id = cdStrOrNum(it, "id")
        guard !id.isEmpty else { return nil }
        let owner = cdStrOrNum(it, "userid")
        var pl = Playlist(sid: "sheet:\(id)", platform: .dj,
                          name: cdStr(it, "sheetname").isEmpty ? "歌单" : cdStr(it, "sheetname"),
                          coverURL: DJClient.imageURL(cdStr(it, "cover")))
        pl.trackCount = cdInt(it, "musiccounts")
        pl.creator = cdStr(it, "nickname")
        pl.ownerId = (owner.isEmpty || owner == "0") ? fallbackOwner : owner
        return pl
    }

    /// 推荐歌单：Sheet/Index 的 rec/hot（实测 2026-12-24）。
    func recommendedPlaylists() async throws -> [Playlist] {
        let obj = try await DJClient.call(path: "/api/Sheet/Index")
        let result = cdDict(obj, "result")
        var seen = Set<String>()
        let lists = cdArr(result, "rec") + cdArr(result, "hot")
        let playlists = lists.compactMap { djPlaylist($0) }
            .filter { seen.insert($0.sid).inserted }
        AppLog.info("DJ串烧", "推荐歌单 \(playlists.count) 个")
        return playlists
    }

    /// 我的歌单：Sheet/List?userId=（含 id=-1 我喜欢的歌曲，实测）。
    func myPlaylists() async throws -> [Playlist] {
        let uid = ColderCredentials.fields(for: .dj)["uid"] ?? ""
        guard !uid.isEmpty, uid != "0" else { return [] }
        let obj = try await DJClient.call(
            path: "/api/Sheet/List",
            params: [("pz", "200"), ("userId", uid), ("pi", "1")])
        let playlists = cdArr(obj, "result").compactMap { djPlaylist($0, fallbackOwner: uid) }
        let liked = playlists.first { $0.sid == "sheet:-1" }
        AppLog.info("DJ串烧", "我的歌单 \(playlists.count) 个 我喜欢首数=\(liked?.trackCount ?? -1) owner长度=\(liked?.ownerId.count ?? 0) 凭证uid长度=\(uid.count)")
        return playlists
    }

    /// 系统推荐全部：Music/List flag=1 一次 Pz=200（游标不推进、
    /// Pi>1 非法参数，实测），去重后返回。
    func systemRecommend() async throws -> [Track] {
        let obj = try await DJClient.call(
            path: "/api/Music/List",
            params: [("flag", "1"), ("Pi", "1"), ("Pz", "200")])
        var seen = Set<String>()
        let tracks = datalist(obj).filter { seen.insert($0.id).inserted }
        AppLog.info("DJ串烧", "系统推荐 \(tracks.count) 首")
        return tracks
    }

    /// ListByLove 分页拉满：候选 userId 依次试，每候选先带
    /// 登录态、空了再匿名打一次（匿名实测可回，pz=200 官方同款）。
    private func likedTracks(candidates: [String], name: String) async throws -> [Track] {
        for (idx, uid) in candidates.enumerated() {
            for anonymous in [false, true] {
                var tracks: [Track] = []
                var seen = Set<String>()
                var total = 0
                for page in 1...20 {
                    let obj = try await DJClient.call(
                        path: "/api/Music/ListByLove",
                        params: [("pi", "\(page)"), ("pz", "200"), ("userId", uid)],
                        anonymous: anonymous)
                    let rows = cdArr(obj, "result")
                    if let first = rows.first { total = cdInt(first, "totalcount") }
                    let batch = rows.compactMap { djTrack($0) }
                        .filter { seen.insert($0.id).inserted }
                    tracks += batch
                    if rows.count < 200 { break }
                }
                AppLog.info("DJ串烧", "歌单《\(name)》ListByLove 候选\(idx + 1)/\(candidates.count) uid长度=\(uid.count) 匿名=\(anonymous) \(tracks.count) 首 totalcount=\(total)")
                if !tracks.isEmpty { return tracks }
            }
        }
        return []
    }

    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        if playlist.sid == "sysrec" { return try await systemRecommend() }
        if playlist.sid == "sheet:-1" || playlist.name.contains("我喜欢") {
            // 「我喜欢的歌曲」是虚拟歌单（Sheet/List id=-1），
            // Sheet/MusicList sheetId=-1 实测恒 0 首；官方走
            // Music/ListByLove?pi=&pz=&userId=（官方
            // getLovedMusicListWithUserid:pi:AndBlock: 调用点
            // 实证 pi/pz=200/userId）。2026-12-25 真机 v1.0.91
            // 日志仍 0 首、候选只有 1 个（owner 与凭证 uid
            // 同值）、我喜欢 musiccounts=0：真因不在 userId，
            // 是旧版喜欢同步 body 字段错从未落库（见 setLiked）。
            // 候选依次试歌单行 ownerId、凭证 uid，全程记
            // 行数/totalcount 便于日志定位，不记 uid 值。
            let credUid = ColderCredentials.fields(for: .dj)["uid"] ?? ""
            var candidates: [String] = []
            for c in [playlist.ownerId, credUid]
            where !c.isEmpty && c != "0" && !candidates.contains(c) {
                candidates.append(c)
            }
            guard !candidates.isEmpty else {
                AppLog.warn("DJ串烧", "歌单《\(playlist.name)》无可用 userId（未登录？）")
                return []
            }
            let fetched = try await likedTracks(candidates: candidates, name: playlist.name)
            // 本地已喜欢但服务端歌单缺失的逐首补同步（旧版
            // IsLove 未落库、连点乱序被取消覆盖等），不只在
            // 服务端 0 首时补；只补本地明确喜欢的，不编数据。
            let localIds = (UserDefaults.standard.string(forKey: "colder.player.liked") ?? "")
                .split(separator: ",").map(String.init)
                .filter { $0.hasPrefix("dj:") }
                .map { String($0.dropFirst(3)) }
                .filter { Int($0) != nil }
            let fetchedIds = Set(fetched.map(\.sid))
            let missing = localIds.filter { !fetchedIds.contains($0) }
            AppLog.info("DJ串烧", "我喜欢 服务端\(fetched.count)首 本地喜欢\(localIds.count)首 缺失\(missing.count)首")
            guard !missing.isEmpty else { return fetched }
            var ok = 0
            for sid in missing {
                do { try await loveMusic(sid: sid, liked: true); ok += 1 }
                catch {
                    AppLog.warn("DJ串烧", "我喜欢补同步失败 sid长度=\(sid.count)：\(AppLog.scrub(error.localizedDescription))")
                }
            }
            AppLog.info("DJ串烧", "我喜欢补同步 缺失\(missing.count)首 成功\(ok)首")
            guard ok > 0 else { return fetched }
            try await Task.sleep(nanoseconds: 600_000_000)
            let refetched = try await likedTracks(candidates: candidates, name: playlist.name)
            return refetched.isEmpty ? fetched : refetched
        }
        if playlist.sid.hasPrefix("sheet:") {
            let sheetId = String(playlist.sid.dropFirst(6))
            let owner = playlist.ownerId.isEmpty
                ? (ColderCredentials.fields(for: .dj)["uid"] ?? "") : playlist.ownerId
            var tracks: [Track] = []
            var seen = Set<String>()
            for page in 1...20 {
                let obj = try await DJClient.call(
                    path: "/api/Sheet/MusicList",
                    params: [("userId", owner), ("sheetId", sheetId),
                             ("pi", "\(page)"), ("pz", "200")])
                let batch = cdArr(obj, "result").compactMap { djTrack($0) }
                    .filter { seen.insert($0.id).inserted }
                tracks += batch
                if batch.count < 200 { break }
            }
            AppLog.info("DJ串烧", "歌单《\(playlist.name)》\(tracks.count) 首")
            return tracks
        }
        return try await listByTabAll(tabId: playlist.sid)
    }
}
