import Foundation

/// 列表本地缓存（先显示缓存、后台拉新替换）：首页推荐/发现/
/// 歌单列表与详情/排行榜落盘 Application Support，重启先读
/// 立即显示，服务器有新数据再替换并更新缓存，不是永不更新。
enum ListDiskCache {
    private struct Wrapper<T: Codable>: Codable { var savedAt: Double; var items: [T] }
    private static var dir: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("colder/list-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func file(_ key: String) -> URL? {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return dir?.appendingPathComponent(String(safe) + ".json")
    }
    static func load<T: Codable>(_ key: String, as type: T.Type) -> [T] {
        guard let f = file(key), let data = try? Data(contentsOf: f),
              let w = try? JSONDecoder().decode(Wrapper<T>.self, from: data) else { return [] }
        if !w.items.isEmpty {
            AppLog.info("缓存", "命中 \(key) \(w.items.count) 条（后台刷新中）")
        }
        return w.items
    }
    static func save<T: Codable>(_ key: String, _ items: [T]) {
        guard !items.isEmpty, let f = file(key),
              let data = try? JSONEncoder().encode(
                Wrapper(savedAt: Date().timeIntervalSince1970, items: items)) else { return }
        try? data.write(to: f, options: .atomic)
        AppLog.info("缓存", "已更新 \(key) \(items.count) 条")
    }
    static func invalidate(prefix: String) {
        guard let dir, let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files where f.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: f)
        }
        AppLog.info("缓存", "已失效 \(prefix)*（登录态变化）")
    }
}

/// 平台服务注册表：各平台实现在 API/ 里注册进来；
/// 未注册的平台走占位服务（返回空推荐，取链抛错后由播放器走 LX 兜底）。
@MainActor
final class PlatformRegistry {
    private var services: [Platform: PlatformService] = [:]

    func register(_ service: PlatformService) {
        services[service.platform] = service
    }

    func service(for platform: Platform) -> PlatformService {
        services[platform] ?? PlaceholderService(platform: platform)
    }

    /// 首页推荐：先读缓存，失败返回空（界面先显示文字，封面后渲染）
    func cachedRecommend(for platform: Platform) -> [Track] {
        ListDiskCache.load("recommend-\(platform.rawValue)", as: Track.self)
    }

    func recommend(for platform: Platform) async -> [Track] {
        let fresh = (try? await service(for: platform).recommend()) ?? []
        if !fresh.isEmpty {
            ListDiskCache.save("recommend-\(platform.rawValue)", fresh)
            return fresh
        }
        return cachedRecommend(for: platform)
    }

    func search(_ query: String, platform: Platform) async -> [Track] {
        await search(query, platform: platform, page: 0)
    }

    func search(_ query: String, platform: Platform, page: Int) async -> [Track] {
        let tracks = (try? await service(for: platform).search(query, page: page)) ?? []
        AppLog.info("搜索", "\(platform.displayName)《\(query)》第\(page + 1)页取到 \(tracks.count) 首")
        return tracks
    }

    func cachedRecommendedPlaylists(for platform: Platform) -> [Playlist] {
        ListDiskCache.load("rec-playlists-\(platform.rawValue)", as: Playlist.self)
    }
    func cachedMyPlaylists(for platform: Platform) -> [Playlist] {
        ListDiskCache.load("my-playlists-\(platform.rawValue)", as: Playlist.self)
    }

    func recommendedPlaylists(for platform: Platform) async -> [Playlist] {
        let fresh = (try? await service(for: platform).recommendedPlaylists()) ?? []
        if !fresh.isEmpty {
            ListDiskCache.save("rec-playlists-\(platform.rawValue)", fresh)
            return fresh
        }
        return cachedRecommendedPlaylists(for: platform)
    }

    func myPlaylists(for platform: Platform) async -> [Playlist] {
        let fresh = (try? await service(for: platform).myPlaylists()) ?? []
        if !fresh.isEmpty {
            ListDiskCache.save("my-playlists-\(platform.rawValue)", fresh)
            return fresh
        }
        return cachedMyPlaylists(for: platform)
    }

    /// 最近一次歌单取曲失败原因（界面显示真实原因，不假装暂无歌曲）。
    private(set) var lastPlaylistError: String?

    func cachedPlaylistTracks(_ playlist: Playlist) -> [Track] {
        ListDiskCache.load("playlist-\(playlist.platform.rawValue)-\(playlist.sid)", as: Track.self)
    }

    func playlistTracks(_ playlist: Playlist) async -> [Track] {
        do {
            let tracks = try await service(for: playlist.platform).playlistTracks(playlist)
            AppLog.info("歌单", "\(playlist.platform.displayName)《\(playlist.name)》取到 \(tracks.count) 首 sid长度=\(playlist.sid.count)")
            lastPlaylistError = tracks.isEmpty && playlist.trackCount > 0
                ? "\(playlist.platform.displayName)歌单接口回空（应有 \(playlist.trackCount) 首），点重试"
                : nil
            if !tracks.isEmpty {
                ListDiskCache.save("playlist-\(playlist.platform.rawValue)-\(playlist.sid)", tracks)
                return tracks
            }
            return cachedPlaylistTracks(playlist)
        } catch {
            AppLog.warn("歌单", "\(playlist.platform.displayName)《\(playlist.name)》取曲失败：\(error.localizedDescription)")
            lastPlaylistError = error.localizedDescription
            return cachedPlaylistTracks(playlist)
        }
    }

    func createPlaylist(name: String, platform: Platform) async throws {
        try await service(for: platform).createPlaylist(name: name)
        ListDiskCache.invalidate(prefix: "my-playlists-\(platform.rawValue)")
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        try await service(for: playlist.platform).deletePlaylist(playlist)
        ListDiskCache.invalidate(prefix: "my-playlists-\(playlist.platform.rawValue)")
        ListDiskCache.invalidate(prefix: "playlist-\(playlist.platform.rawValue)-\(playlist.sid)")
    }

    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        try await service(for: playlist.platform).addTrack(track, to: playlist)
        ListDiskCache.invalidate(prefix: "playlist-\(playlist.platform.rawValue)-\(playlist.sid)")
    }

    /// 歌词来源（用户定选平台跨平台取词）：跟随当前平台，或指定
    /// 平台按歌名+歌手+时长匹配同一首取其官方歌词；匹配不到/
    /// 无词回当前平台并记日志说明。
    func lyrics(for track: Track) async throws -> [LyricLine] {
        // 歌词来源优先级（设置可排序）：当前平台优先开关开时
        // 当前平台排第一，其余按优先级依次跨平台匹配调取，
        // 优先逐字歌词；指定来源时该平台排第一。
        var order: [Platform] = LyricsSettings.priority.compactMap { raw in
            Platform.allCases.first(where: { $0.rawValue == raw })
        }
        let raw = LyricsSettings.sourceRaw
        if raw != "follow", let specified = Platform.allCases.first(where: { $0.rawValue == raw }) {
            order.removeAll { $0 == specified }
            order.insert(specified, at: 0)
        } else if LyricsSettings.currentFirst {
            order.removeAll { $0 == track.platform }
            order.insert(track.platform, at: 0)
        }
        func norm(_ t: String) -> String {
            t.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        var best: [LyricLine] = []
        for source in order {
            let lines: [LyricLine]
            if source == track.platform {
                lines = (try? await service(for: source).lyrics(for: track)) ?? []
            } else {
                let results = await search("\(track.title) \(track.artist)", platform: source)
                let match = results.first { r in
                    norm(r.title) == norm(track.title)
                        && (norm(r.artist).contains(norm(track.artist))
                            || norm(track.artist).contains(norm(r.artist))
                            || track.artist.isEmpty)
                        && (track.duration <= 0 || r.duration <= 0
                            || abs(r.duration - track.duration) <= 8)
                } ?? results.first { norm($0.title) == norm(track.title) }
                guard let match else { continue }
                lines = (try? await service(for: source).lyrics(for: match)) ?? []
            }
            guard !lines.isEmpty else { continue }
            let hasWords = lines.contains { !$0.words.isEmpty }
            AppLog.info("歌词", "来源尝试=\(source.displayName) \(lines.count) 行 逐字=\(hasWords)")
            if hasWords || !LyricsSettings.wordEnabled {
                AppLog.info("歌词", "来源=\(source.displayName) 采用 \(lines.count) 行 逐字=\(hasWords)")
                return lines
            }
            if best.isEmpty { best = lines }
        }
        if !best.isEmpty {
            AppLog.info("歌词", "全源无逐字，用行级歌词 \(best.count) 行")
            return best
        }
        return try await service(for: track.platform).lyrics(for: track)
    }

    /// 取链：本平台取不到时抛错，播放器再走 LX 自定义源兜底
    func comments(for track: Track) async throws -> [SongComment] {
        try await service(for: track.platform).comments(for: track)
    }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        try await service(for: track.platform).comments(for: track, page: page)
    }
    func postComment(for track: Track, content: String) async throws {
        try await service(for: track.platform).postComment(for: track, content: content)
    }
    func reportListening(track: Track, seconds: Int) async throws {
        try await service(for: track.platform).reportListening(track: track, seconds: seconds)
    }
    func setLiked(track: Track, liked: Bool) async throws {
        try await service(for: track.platform).setLiked(track: track, liked: liked)
    }

    /// 歌手写真：先本平台，拿不到按歌手名去网易歌手库查（写真是歌手
    /// 本人的图，跨平台同一人）；再没有界面拿哲风壁纸补。
    func artistPhoto(for track: Track) async -> URL? {
        if let u = await service(for: track.platform).artistPhoto(for: track) { return u }
        if track.platform != .netease {
            return await service(for: .netease).artistPhoto(for: track)
        }
        return nil
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        try await service(for: track.platform).streamURL(for: track)
    }
}

private struct PlaceholderService: PlatformService {
    var platform: Platform
    func recommend() async throws -> [Track] { [] }
    func search(_ query: String) async throws -> [Track] { [] }
    func streamURL(for track: Track) async throws -> StreamInfo {
        throw NSError(domain: "colder", code: 404, userInfo: [NSLocalizedDescriptionKey: "该平台服务未接入"])
    }
    func lyrics(for track: Track) async throws -> [LyricLine] { [] }
}
