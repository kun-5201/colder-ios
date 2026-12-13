import Foundation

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
    func recommend(for platform: Platform) async -> [Track] {
        (try? await service(for: platform).recommend()) ?? []
    }

    func search(_ query: String, platform: Platform) async -> [Track] {
        await search(query, platform: platform, page: 0)
    }

    func search(_ query: String, platform: Platform, page: Int) async -> [Track] {
        let tracks = (try? await service(for: platform).search(query, page: page)) ?? []
        AppLog.info("搜索", "\(platform.displayName)《\(query)》第\(page + 1)页取到 \(tracks.count) 首")
        return tracks
    }

    func recommendedPlaylists(for platform: Platform) async -> [Playlist] {
        (try? await service(for: platform).recommendedPlaylists()) ?? []
    }

    func myPlaylists(for platform: Platform) async -> [Playlist] {
        (try? await service(for: platform).myPlaylists()) ?? []
    }

    /// 最近一次歌单取曲失败原因（界面显示真实原因，不假装暂无歌曲）。
    private(set) var lastPlaylistError: String?

    func playlistTracks(_ playlist: Playlist) async -> [Track] {
        do {
            let tracks = try await service(for: playlist.platform).playlistTracks(playlist)
            AppLog.info("歌单", "\(playlist.platform.displayName)《\(playlist.name)》取到 \(tracks.count) 首 sid长度=\(playlist.sid.count)")
            lastPlaylistError = tracks.isEmpty && playlist.trackCount > 0
                ? "\(playlist.platform.displayName)歌单接口回空（应有 \(playlist.trackCount) 首），点重试"
                : nil
            return tracks
        } catch {
            AppLog.warn("歌单", "\(playlist.platform.displayName)《\(playlist.name)》取曲失败：\(error.localizedDescription)")
            lastPlaylistError = error.localizedDescription
            return []
        }
    }

    /// 歌词来源（用户定选平台跨平台取词）：跟随当前平台，或指定
    /// 平台按歌名+歌手+时长匹配同一首取其官方歌词；匹配不到/
    /// 无词回当前平台并记日志说明。
    func lyrics(for track: Track) async throws -> [LyricLine] {
        let raw = LyricsSettings.sourceRaw
        guard raw != "follow",
              let source = Platform.allCases.first(where: { $0.rawValue == raw }),
              source != track.platform else {
            let lines = try await service(for: track.platform).lyrics(for: track)
            AppLog.info("歌词", "来源=跟随当前平台 \(track.platform.displayName) \(lines.count) 行 逐字=\(lines.contains { !$0.words.isEmpty })")
            return lines
        }
        let results = await search("\(track.title) \(track.artist)", platform: source)
        func norm(_ t: String) -> String {
            t.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let match = results.first { r in
            norm(r.title) == norm(track.title)
                && (norm(r.artist).contains(norm(track.artist))
                    || norm(track.artist).contains(norm(r.artist))
                    || track.artist.isEmpty)
                && (track.duration <= 0 || r.duration <= 0
                    || abs(r.duration - track.duration) <= 8)
        } ?? results.first { norm($0.title) == norm(track.title) }
        if let match {
            let lines = (try? await service(for: source).lyrics(for: match)) ?? []
            if !lines.isEmpty {
                AppLog.info("歌词", "来源=\(source.displayName) 跨平台匹配《\(match.title)》-\(match.artist) \(lines.count) 行 逐字=\(lines.contains { !$0.words.isEmpty })")
                return lines
            }
            AppLog.warn("歌词", "来源=\(source.displayName) 匹配到歌但无歌词，回当前平台")
        } else {
            AppLog.warn("歌词", "来源=\(source.displayName) 未匹配到《\(track.title)》，回当前平台")
        }
        let lines = try await service(for: track.platform).lyrics(for: track)
        AppLog.info("歌词", "回落当前平台 \(track.platform.displayName) \(lines.count) 行")
        return lines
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
