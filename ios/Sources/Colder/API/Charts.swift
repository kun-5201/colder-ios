import Foundation

/// 排行榜榜单（各平台官方榜单目录，2026-12-12 用户定：
/// tab「最近」换「排行榜」，顶部切平台、列榜单、点榜单卡片式看歌）。
struct ChartBoard: Identifiable, Hashable {
    var id: String { "\(platform.rawValue):\(sid)" }
    var sid: String
    var platform: Platform
    var name: String
    var coverURL: URL?
    var subtitle: String = ""
}

enum Charts {
    /// 榜单目录。没有官方接口的平台抛带说明的错，页面如实显示，不编。
    static func boards(platform: Platform) async throws -> [ChartBoard] {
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
            return try await kugouBoards()
        case .qishui:
            return try await QishuiAPIService().chartBoards()
        case .apple:
            return [ChartBoard(sid: "most-played", platform: .apple,
                               name: "中国区最热歌曲", subtitle: "Apple Music")]
        case .bodian:
            throw colderError("波点暂无官方排行榜接口")
        case .lx:
            throw colderError("落雪自定义源没有排行榜")
        }
    }

    static func tracks(board: ChartBoard) async throws -> [Track] {
        switch board.platform {
        case .netease:
            // 网易榜单 id 即歌单 id，走现有歌单歌曲。
            let pl = Playlist(sid: board.sid, platform: .netease, name: board.name,
                              coverURL: board.coverURL)
            return try await NeteaseAPIService().playlistTracks(pl)
        case .qq:
            return try await QQMusicAPIService().chartTracks(topId: board.sid)
        case .kugou:
            return try await kugouTracks(rankId: board.sid, cover: board.coverURL)
        case .qishui:
            return try await QishuiAPIService().chartTracks(id: board.sid)
        case .apple:
            return try await AppleMusicAPIService().recommend()
        case .bodian, .lx:
            throw colderError("该平台暂无官方排行榜接口")
        }
    }

    // MARK: 酷狗（网页榜单目录+榜单页，Coda 同路线；本地实测可达）

    private static func fetchText(_ url: String) async throws -> String {
        let (data, http) = try await ColderHTTP.fetch(
            url: URL(string: url)!,
            headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"])
        AppLog.debug("排行榜", "酷狗 GET \(url) HTTP \(http.statusCode) \(data.count) 字节")
        return String(decoding: data, as: UTF8.self)
    }

    private static func kugouBoards() async throws -> [ChartBoard] {
        let html = try await fetchText("https://www.kugou.com/yy/html/rank.html")
        // <a title="酷狗TOP500" ... href="https://www.kugou.com/yy/rank/home/1-8888.html?from=rank">
        // 榜单封面在链接内的 span background-image 里，一并解析，
        // 榜单卡和榜内歌曲卡（cover 兜底）都有封面。
        let pattern = #"title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank"[^>]*>\s*<span style="background-image:url\((https://imge\.kugou\.com/[^)]+)\)"#
        var boards: [ChartBoard] = []
        var seen = Set<String>()
        for m in matches(pattern, in: html) where m.count == 4 {
            guard seen.insert(m[2]).inserted else { continue }
            boards.append(ChartBoard(sid: m[2], platform: .kugou, name: m[1], coverURL: Self.kugouHiResCover(m[3])))
        }
        if boards.isEmpty {
            let fallback = #"title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank""#
            for m in matches(fallback, in: html) where m.count == 3 {
                guard seen.insert(m[2]).inserted else { continue }
                boards.append(ChartBoard(sid: m[2], platform: .kugou, name: m[1], coverURL: nil))
            }
        }
        AppLog.info("排行榜", "酷狗榜单目录 \(boards.count) 个，封面已升 480 高清档 v1.0.9")
        if boards.isEmpty { throw colderError("酷狗排行榜目录拉取失败") }
        return boards
    }

    private static func kugouTracks(rankId: String, cover: URL?) async throws -> [Track] {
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
                let full = m[1].replacingOccurrences(of: "&amp;", with: "&")
                let parts = full.components(separatedBy: " - ")
                let artist = parts.first ?? ""
                let title = parts.dropFirst().joined(separator: " - ")
                guard !title.isEmpty else { continue }
                // 榜内卡不用榜单图标当封面（16x16 放大糊，真机实证）：
                // 先无封面出文字，详情页逐首搜索补真实专辑封面，
                // 补不到才用 480 高清榜单封面兜底。
                tracks.append(Track(sid: "", platform: .kugou, title: title,
                                    artist: artist, coverURL: nil))
                pageCount += 1
            }
            AppLog.info("排行榜", "酷狗榜单 \(rankId) 第\(page)页 \(pageCount)首 累计\(tracks.count)/总数\(total == Int.max ? -1 : total)")
            if pageCount == 0 || tracks.count >= total { break }
        }
        if tracks.isEmpty { throw colderError("酷狗榜单歌曲拉取失败") }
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
