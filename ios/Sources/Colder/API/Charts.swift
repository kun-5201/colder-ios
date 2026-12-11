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
        let pattern = #"title="([^"]+)"[^>]*href="https://www\.kugou\.com/yy/rank/home/1-(\d+)\.html\?from=rank""#
        var boards: [ChartBoard] = []
        var seen = Set<String>()
        for m in matches(pattern, in: html) where m.count == 3 {
            guard seen.insert(m[2]).inserted else { continue }
            boards.append(ChartBoard(sid: m[2], platform: .kugou, name: m[1], coverURL: nil))
        }
        AppLog.info("排行榜", "酷狗榜单目录 \(boards.count) 个")
        if boards.isEmpty { throw colderError("酷狗排行榜目录拉取失败") }
        return boards
    }

    private static func kugouTracks(rankId: String, cover: URL?) async throws -> [Track] {
        let html = try await fetchText("https://www.kugou.com/yy/rank/home/1-\(rankId).html?from=rank")
        // pc_temp_songname title="歌手 - 歌名"；网页无 hash/封面，
        // sid 留空，点歌时页面先用酷狗搜索补 hash 再播。
        let pattern = #"pc_temp_songname"[^>]*title="([^"]+)""#
        var tracks: [Track] = []
        for m in matches(pattern, in: html) where m.count == 2 {
            let full = m[1].replacingOccurrences(of: "&amp;", with: "&")
            let parts = full.components(separatedBy: " - ")
            let artist = parts.first ?? ""
            let title = parts.dropFirst().joined(separator: " - ")
            guard !title.isEmpty else { continue }
            tracks.append(Track(sid: "", platform: .kugou, title: title,
                                artist: artist, coverURL: cover))
        }
        AppLog.info("排行榜", "酷狗榜单 \(rankId) 歌曲 \(tracks.count) 首（网页目录，点歌搜索补 hash）")
        if tracks.isEmpty { throw colderError("酷狗榜单歌曲拉取失败") }
        return tracks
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
