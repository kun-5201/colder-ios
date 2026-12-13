import Foundation

/// Apple Music（2026-12-13 用户定：落雪页改成 Apple Music）。
/// 走 Apple 官方公开接口：iTunes Search API 搜索/歌手歌曲、
/// Apple Marketing Tools RSS 中国区最热歌曲作推荐与排行榜。
/// 整首播放要 MusicKit 权限（App ID 须开 MusicKit、全能签重签
/// 会剥掉），当前签名拿不到；官方公开接口只给 30 秒试听链，
/// 如实标注「试听30秒」，不假装整首。歌词/评论/喜欢/时长
/// 公开接口没有，抛错如实说明。
final class AppleMusicAPIService: PlatformService {
    var platform: Platform { .apple }

    private func fetchJSON(_ urlString: String) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw colderError("Apple Music 请求构造失败")
        }
        let (data, resp) = try await ColderHTTP.fetch(
            url: url, headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"],
            timeout: 20)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("Apple Music 接口 HTTP \(resp.statusCode)")
        }
        return obj
    }

    private func track(_ it: [String: Any]) -> Track? {
        let sid = cdStrOrNum(it, "trackId")
        let title = cdStr(it, "trackName")
        guard !sid.isEmpty, !title.isEmpty else { return nil }
        var cover = cdStr(it, "artworkUrl100")
        if !cover.isEmpty {
            cover = cover.replacingOccurrences(of: "100x100", with: "600x600")
        }
        return Track(sid: sid, platform: .apple, title: title,
                     artist: cdStr(it, "artistName"),
                     album: cdStr(it, "collectionName"),
                     coverURL: URL(string: cover),
                     duration: TimeInterval(cdInt(it, "trackTimeMillis")) / 1000,
                     quality: "试听30秒")
    }

    func recommend() async throws -> [Track] {
        // 中国区最热歌曲 RSS（官方公开榜）。
        let obj = try await fetchJSON(
            "https://rss.applemarketingtools.com/api/v2/cn/music/most-played/50/songs.json")
        let feed = cdDict(obj, "feed")
        let results = cdArr(feed, "results")
        var tracks: [Track] = []
        for it in results {
            let sid = cdStr(it, "id")
            guard !sid.isEmpty else { continue }
            tracks.append(Track(
                sid: sid, platform: .apple, title: cdStr(it, "name"),
                artist: cdStr(it, "artistName"),
                coverURL: URL(string: cdStr(it, "artworkUrl100")
                    .replacingOccurrences(of: "100x100", with: "600x600")),
                quality: "试听30秒"))
        }
        AppLog.info("AppleMusic", "推荐（中国区最热）取到 \(tracks.count) 首")
        if tracks.isEmpty { throw colderError("Apple Music 推荐返回空") }
        return tracks
    }

    func search(_ query: String) async throws -> [Track] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let obj = try await fetchJSON(
            "https://itunes.apple.com/search?term=\(q)&country=CN&media=music&entity=song&limit=50")
        let tracks = cdArr(obj, "results").compactMap { track($0) }
        AppLog.info("AppleMusic", "搜索取到 \(tracks.count) 首")
        return tracks
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        let obj = try await fetchJSON(
            "https://itunes.apple.com/lookup?id=\(track.sid)&country=CN")
        for it in cdArr(obj, "results") {
            let preview = cdStr(it, "previewUrl")
            if let url = URL(string: preview), !preview.isEmpty {
                AppLog.info("AppleMusic", "试听链取到（整首需 MusicKit 权限签名）")
                return StreamInfo(url: url, quality: "试听30秒", fromLX: false)
            }
        }
        throw colderError("Apple Music 这首歌没有试听链（整首播放需 MusicKit 权限签名）")
    }

    func lyrics(for track: Track) async throws -> [LyricLine] {
        throw colderError("Apple Music 公开接口暂无歌词")
    }

    func artistPhoto(for track: Track) async -> URL? { track.coverURL }
}
