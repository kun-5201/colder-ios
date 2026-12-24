import Foundation

/// 排行榜榜单（各平台官方榜单目录，2026-12-12 用户定：
/// tab「最近」换「排行榜」，顶部切平台、列榜单、点榜单卡片式看歌）。
struct ChartBoard: Identifiable, Hashable, Codable {
    var id: String { "\(platform.rawValue):\(sid)" }
    var sid: String
    var platform: Platform
    var name: String
    var coverURL: URL?
    var subtitle: String = ""
}

enum Charts {
    /// 私人漫游/等价推荐流卡（2026-12-15 用户定：各平台都加进
    /// 排行榜、卡片式）。sid=roam，点卡进列表点歌播放。
    static func roamBoard(platform: Platform) -> ChartBoard {
        let name: String
        switch platform {
        case .netease: name = "私人漫游"
        case .qq: name = "私人漫游"
        case .kugou: name = "猜你喜欢"
        case .kugouLite: name = "猜你喜欢"
        case .qishui: name = "算法推荐"
        case .bodian: name = "为你推荐"
        case .apple: name = "为你推荐"
        case .lx: name = "推荐"
        case .dj: name = "为你推荐"
        }
        // 2026-12-15 用户定：漫游卡下不要副标题（「根据你的口味
        // 漫游」等），全部平台都是，只留卡片名。
        return ChartBoard(sid: "roam", platform: platform, name: name,
                          coverURL: nil, subtitle: "")
    }

    /// 榜单目录：漫游卡置顶 + 官方榜单。榜单目录拉不到时只留
    /// 漫游卡（漫游本身点开再拉，失败在详情页如实显示），不编榜单。
    static func boards(platform: Platform) async throws -> [ChartBoard] {
        if platform == .lx { throw colderError("落雪自定义源没有排行榜") }
        // DJ串烧：37 分类直接作排行榜卡片（只显榜名），不加漫游卡。
        if platform == .dj { return try await DJAPIService().chartBoards() }
        do {
            return [roamBoard(platform: platform)] + (try await chartBoardsOnly(platform: platform))
        } catch {
            // 汽水榜单目录内置不发请求、不弹网页登录；其余平台
            // 目录失败只留漫游卡。
            AppLog.warn("排行榜", "\(platform.displayName) 榜单目录失败，只留漫游卡：\((error as NSError).localizedDescription)")
            return [roamBoard(platform: platform)]
        }
    }

    private static func chartBoardsOnly(platform: Platform) async throws -> [ChartBoard] {
        switch platform {
        case .netease:
            // 网易公开榜单目录（2026-12-12 本地实测 code=200，list[]
            // 含飙升榜/新歌榜/热歌榜等，id 即歌单 id）。
            let (data, _) = try await ColderHTTP.fetch(
                url: URL(string: "https://music.163.com/api/toplist")!,
                headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"])
            guard let obj = ColderHTTP.jsonObject(data),
                  let list = obj["list"] as? [[String: Any]] else {
                throw colderError("网易排行榜目录返回无法解析")
            }
            let boards = list.compactMap { it -> ChartBoard? in
                let sid = cdStrOrNum(it, "id")
                let name = cdStr(it, "name")
                guard !sid.isEmpty, !name.isEmpty else { return nil }
                return ChartBoard(sid: sid, platform: .netease, name: name,
                                  coverURL: URL(string: cdStr(it, "coverImgUrl")),
                                  subtitle: cdStr(it, "updateFrequency"))
            }
            AppLog.info("排行榜", "网易榜单目录 \(boards.count) 个")
            return boards
        case .qq:
            return try await QQMusicAPIService().chartBoards()
        case .kugou:
            return try await kugouBoards(platform: platform)
        case .kugouLite:
            throw colderError("酷狗概念版只保留登录领会员，没有排行榜")
        case .qishui:
            return try await QishuiAPIService().chartBoards()
        case .apple:
            return try await AppleMusicAPIService().chartBoards()
        case .bodian:
            throw colderError("波点暂无官方排行榜接口（只有为你推荐）")
        case .lx:
            throw colderError("落雪自定义源没有排行榜")
        case .dj:
            return try await DJAPIService().chartBoards()
        }
    }

    static func tracks(board: ChartBoard) async throws -> [Track] {
        if board.sid == "roam" { return try await roamTracks(platform: board.platform) }
        switch board.platform {
        case .netease:
            // 网易榜单 id 即歌单 id，走现有歌单歌曲。
            let pl = Playlist(sid: board.sid, platform: .netease, name: board.name,
                              coverURL: board.coverURL)
            return try await NeteaseAPIService().playlistTracks(pl)
        case .qq:
            return try await QQMusicAPIService().chartTracks(topId: board.sid)
        case .kugou:
            return try await kugouTracks(rankId: board.sid, cover: board.coverURL, platform: board.platform)
        case .kugouLite:
            throw colderError("酷狗概念版只保留登录领会员，没有排行榜")
        case .qishui:
            return try await QishuiAPIService().chartTracks(id: board.sid)
        case .apple:
            return try await AppleMusicAPIService().chartTracks(boardId: board.sid)
        case .dj:
            if board.sid == "sysrec" { return try await DJAPIService().systemRecommend() }
            return try await DJAPIService().listByTabAll(tabId: board.sid)
        case .bodian, .lx:
            throw colderError("该平台暂无官方排行榜接口")
        }
    }

    /// 漫游/推荐流歌曲：各平台真实推荐接口，无接口/需登录如实抛错。
    static func roamTracks(platform: Platform) async throws -> [Track] {
        let tracks: [Track]
        switch platform {
        case .netease: tracks = try await NeteaseAPIService().personalFM()
        case .qq: tracks = try await QQMusicAPIService().roamTracks()
        case .kugou: tracks = try await KugouAPIService(platform: platform).roamTracks()
        case .kugouLite: throw colderError("酷狗概念版只保留登录领会员，没有漫游")
        case .qishui: tracks = try await QishuiAPIService().recommend()
        case .bodian: tracks = try await BodianAPIService().recommend()
        case .apple: tracks = try await AppleMusicAPIService().recommend()
        case .lx: throw colderError("落雪自定义源没有私人漫游")
        case .dj: tracks = try await DJAPIService().recommend()
        }
        AppLog.info("漫游", "\(platform.displayName) 漫游/推荐流 \(tracks.count) 首")
        if tracks.isEmpty { throw colderError("\(platform.displayName) 漫游接口返回空") }
        return tracks
    }

    /// 榜单卡封面=该榜第一名歌曲的专辑图（2026-12-19 用户定，
    /// 酷狗点名、全平台同步）。QQ 目录 song.first.cover、Apple
    /// songs/albums/playlists.first 本来就是第一名图，不走这里；
    /// 酷狗目录是榜单图标、网易是榜单封面图、汽水无图，这三家
    /// 后台逐榜取第一名专辑图换上，拿不到保留原封面/占位。
    /// 返回 (第一名歌名, 专辑图)，任一为空即没拿到。
    static func firstTrackCover(board: ChartBoard) async -> (String, URL?) {
        switch board.platform {
        case .kugou:
            guard let html = try? await fetchText(
                "https://www.kugou.com/yy/rank/home/1-\(board.sid).html?from=rank"),
                  let m = matches(#"pc_temp_songname"[^>]*title="([^"]+)""#, in: html).first,
                  m.count == 2 else { return ("", nil) }
            let full = decodeHTMLEntities(m[1])
            let parts = full.components(separatedBy: " - ")
            let artist = parts.first ?? ""
            let title = parts.dropFirst().joined(separator: " - ")
            guard !title.isEmpty else { return ("", nil) }
            let found = await KugouAPIService(platform: board.platform).searchForChartCover("\(title) \(artist)")
            let hit = bestMatch(found, title: title, artist: artist)
            AppLog.info("排行榜", "酷狗榜单 \(board.name) 第一名《\(title)》-\(artist) 搜索命中\(found.count)条 匹配=\(hit != nil) 封面=\(hit?.coverURL != nil)")
            return (title, hit.flatMap { kugouCover240($0.coverURL) })
        case .netease:
            guard let url = URL(string: "https://music.163.com/api/playlist/detail?id=\(board.sid)"),
                  let (data, resp) = try? await ColderHTTP.fetch(url: url, headers: [
                      "Referer": "https://music.163.com/", "User-Agent": "Mozilla/5.0"], timeout: 15),
                  resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data),
                  let first = cdArr(cdDict(obj, "result"), "tracks").first else {
                return ("", nil)
            }
            let album = cdDict(first, "al").isEmpty ? cdDict(first, "album") : cdDict(first, "al")
            var cover = cdFirstStr(album, "picUrl", "blurPicUrl")
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            return (cdStr(first, "name"), URL(string: cover))
        case .qishui:
            let tracks = (try? await QishuiAPIService().chartTracks(id: board.sid)) ?? []
            return (tracks.first?.title ?? "", tracks.first?.coverURL)
        case .qq, .apple, .bodian, .lx, .kugouLite, .dj:
            return ("", nil)
        }
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func bestMatch(_ found: [Track], title: String, artist: String) -> Track? {
        let t = norm(title), a = norm(artist)
        guard !t.isEmpty else { return nil }
        func titleHit(_ x: Track) -> Bool {
            let xt = norm(x.title)
            return !xt.isEmpty && (xt == t || xt.contains(t) || t.contains(xt))
        }
        func artistHit(_ x: Track) -> Bool {
            let xa = norm(x.artist)
            return a.isEmpty || (!xa.isEmpty && (xa.contains(a) || a.contains(xa)))
        }
        return found.first { norm($0.title) == t && artistHit($0) }
            ?? found.first { norm($0.title) == t }
            ?? found.first { titleHit($0) && artistHit($0) }
            ?? found.first { titleHit($0) && $0.coverURL != nil }
            ?? found.first { artistHit($0) && !a.isEmpty && $0.coverURL != nil }
    }

    /// HTML 实体解码（&#039; &#x27; &quot; &amp; 等）：酷狗榜单页
    /// title 属性带实体，旧版只解 &amp;，歌名带 &#039; 搜索必不中。
    static func decodeHTMLEntities(_ s: String) -> String {
        var out = s
        for (ent, ch) in [("&quot;", "\""), ("&apos;", "'"), ("&#039;", "'"),
                          ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"),
                          ("&nbsp;", " "), ("&amp;", "&")] {
            out = out.replacingOccurrences(of: ent, with: ch)
        }
        // 数值实体 &#123; / &#x1F600;
        while let r = out.range(of: #"&#(x[0-9A-Fa-f]+|\d+);"#, options: .regularExpression) {
            let body = String(out[r]).dropFirst(2).dropLast()
            let value: UInt32? = body.hasPrefix("x")
                ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            guard let value, let scalar = UnicodeScalar(value) else { break }
            out.replaceSubrange(r, with: String(Character(scalar)))
        }
        return out
    }

    // MARK: 酷狗（网页榜单目录+榜单页，Coda 同路线；本地实测可达）
    // 概念版 2026-12-19 起只保留登录领会员，不再有榜单/漫游。
    // 封面同口径：第一名专辑图（firstTrackCover）。

    private static func fetchText(_ url: String) async throws -> String {
        let (data, http) = try await ColderHTTP.fetch(
            url: URL(string: url)!,
            headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"])
        AppLog.debug("排行榜", "酷狗 GET \(url) HTTP \(http.statusCode) \(data.count) 字节")
        return String(decoding: data, as: UTF8.self)
    }

    private static func kugouBoards(platform: Platform) async throws -> [ChartBoard] {
        let html = try await fetchText("https://www.kugou.com/yy/html/rank.html")
        // <a title="酷狗TOP500" ... href="https://www.kugou.com/yy/rank/home/1-8888.html?from=rank">
        // 榜单封面在链接内的 span background-image 里，一并解析，
        // 榜单卡和榜内歌曲卡（cover 兜底）都有封面。
        let pattern = #"title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank"[^>]*>\s*<span style="background-image:url\((https://imge\.kugou\.com/[^)]+)\)"#
        var boards: [ChartBoard] = []
        var seen = Set<String>()
        for m in matches(pattern, in: html) where m.count == 4 {
            guard seen.insert(m[2]).inserted else { continue }
            boards.append(ChartBoard(sid: m[2], platform: platform, name: decodeHTMLEntities(m[1]), coverURL: Self.kugouHiResCover(m[3])))
        }
        if boards.isEmpty {
            let fallback = #"title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank""#
            for m in matches(fallback, in: html) where m.count == 3 {
                guard seen.insert(m[2]).inserted else { continue }
                boards.append(ChartBoard(sid: m[2], platform: platform, name: decodeHTMLEntities(m[1]), coverURL: nil))
            }
        }
        AppLog.info("排行榜", "\(platform.displayName)榜单目录 \(boards.count) 个，封面已升 480 高清档")
        if boards.isEmpty { throw colderError("\(platform.displayName)排行榜目录拉取失败") }
        return boards
    }

    private static func kugouTracks(rankId: String, cover: URL?, platform: Platform) async throws -> [Track] {
        // 网页榜单每页 22 首、总数可达 500（TOP500 真机只出 22 首根因）：
        // 逐页拉 rank/home/{page}-{rankId}.html 直到空页/达到总数，
        // 日志记每页条数与总数。单曲封面详情页逐首补（见 ChartDetailView）。
        var tracks: [Track] = []
        var total = Int.max
        for page in 1...23 {
            let html = try await fetchText("https://www.kugou.com/yy/rank/home/\(page)-\(rankId).html?from=rank")
            if page == 1, let m = matches(#"total: '(\d+)'"#, in: html).first, m.count == 2 {
                total = Int(m[1]) ?? Int.max
            }
            let pattern = #"pc_temp_songname"[^>]*title="([^"]+)""#
            var pageCount = 0
            for m in matches(pattern, in: html) where m.count == 2 {
                let full = decodeHTMLEntities(m[1])
                let parts = full.components(separatedBy: " - ")
                let artist = parts.first ?? ""
                let title = parts.dropFirst().joined(separator: " - ")
                guard !title.isEmpty else { continue }
                // 榜内卡不用榜单图标当封面（16x16 放大糊，真机实证）：
                // 先无封面出文字，详情页逐首搜索补真实专辑封面，
                // 补不到才用 480 高清榜单封面兜底。
                tracks.append(Track(sid: "", platform: platform, title: title,
                                    artist: artist, coverURL: nil))
                pageCount += 1
            }
            AppLog.info("排行榜", "\(platform.displayName)榜单 \(rankId) 第\(page)页 \(pageCount)首 累计\(tracks.count)/总数\(total == Int.max ? -1 : total)")
            if pageCount == 0 || tracks.count >= total { break }
        }
        if tracks.isEmpty { throw colderError("\(platform.displayName)榜单歌曲拉取失败") }
        return tracks
    }

    /// 酷狗目录封面原图是 16x16 小图标（本地实测 1578B），直接放大必糊；
    /// imge.kugou.com/stdmusic|temppic/{date}/... 插入尺寸段即高清档
    /// （实测 /480/ 回 480x480、/240/ 回 240x240）。
    static func kugouHiResCover(_ raw: String, size: Int = 480) -> URL? {
        var u = raw.trimmingCharacters(in: .whitespaces)
        if u.hasPrefix("//") { u = "https:" + u }
        if u.hasPrefix("http://") { u = "https://" + u.dropFirst("http://".count) }
        for seg in ["stdmusic/", "temppic/"] {
            if let r = u.range(of: "imge.kugou.com/\(seg)") {
                let rest = u[r.upperBound...]
                let first = rest.split(separator: "/").first.map(String.init) ?? ""
                if Int(first) == nil { // 下一段是日期不是尺寸档才插入
                    u = String(u[..<r.upperBound]) + "\(size)/" + String(rest)
                } else {
                    u = u.replacingOccurrences(of: "imge.kugou.com/\(seg)\(first)/",
                                               with: "imge.kugou.com/\(seg)\(size)/")
                }
                break
            }
        }
        return URL(string: u)
    }

    /// 搜索补到的专辑封面降到 240 档（卡片够用、加载快）。
    static func kugouCover240(_ url: URL?) -> URL? {
        guard let url else { return nil }
        let s = url.absoluteString
            .replacingOccurrences(of: "/640/", with: "/240/")
            .replacingOccurrences(of: "/480/", with: "/240/")
        return URL(string: s) ?? url
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in
                m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i))
            }
        }
    }
}
