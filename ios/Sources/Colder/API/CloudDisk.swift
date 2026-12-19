import Foundation

// MARK: - 网盘（个人云盘，用户 2026-12-12 定）
//
// 照 lizikun 网盘做法（NativeBridge 云盘段 + PlaybackStore 编排，只学
// 流程/接口）。两台有可用接口：
// - 网易：weapi /v1/cloud/get（/api/user/cloud）列表，取链走云盘 songId
//   的官方取链（NeteaseAPIService.cloudSongs / streamURL）。
// - 酷狗：mcloudservice.kugou.com /v1/get_list 列表 + 云盘专用取链
//   query_musicclound_url（KugouAPIService.cloudSongs / cloudStreamURL）。
// QQ 云盘 music.cloud.CloudSvr/GetCloudSongList（用户 2026-12-12 纠正有接口，
// 本地实测未登录回 500003/510000 需登录）；汽水/波点没有网盘接口，
// 入口直接删除不显示（用户定），resolve 对这两台直接抛错。
//
// 两条用途：
// 1) “我的”页网盘列表（cloudTracks，登录后看、点歌走 state.play）。
// 2) 取链兜底腿（resolve，ColderState 接到 player.cloudStreamResolver，
//    编排官方 → 云盘 → 落雪在 PlaybackStore）。
//
// 匹配规则（两台共用，照 lizikun findCloudSong）：
// 1) id/hash 精确匹配优先（大小写不敏感）。
// 2) 否则歌名归一化相等是硬门槛，再按歌手（互含 2 分）/专辑（相等 1 分）
//    打分，>= 1 分才命中取最高分；只有歌名对上不播，宁可不播也不播错。
// 3) 「未知歌手」按缺失算。归一化删括号后缀（Live/翻唱/feat. 不参与）、
//    去空白标点；歌手只比第一位。
//
// 缓存：列表按平台 + 登录身份指纹缓存 10 分钟（换账号/登出自动失效）；
// 网易最多 10 页 x 200、酷狗最多 10 页 x 50。未登录不拉列表。
// 日志分类「云盘」，只记条数/命中/结果，不记凭证。
enum CloudDiskResolver {

    // MARK: 平台与登录态

    static func supports(_ platform: Platform) -> Bool {
        platform == .netease || platform == .kugou || platform == .kugouLite || platform == .qq
    }

    /// 登录态只看凭证在不在（与各服务取链同款判断）；凭证值不外泄、不进日志。
    static func isLoggedIn(_ platform: Platform) -> Bool {
        switch platform {
        case .netease:
            return !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty
        case .kugou, .kugouLite:
            return !(ColderCredentials.fields(for: platform)["token"] ?? "").isEmpty
        case .qq:
            return !(ColderCredentials.fields(for: .qq)["musickey"] ?? "").isEmpty
        default:
            return false
        }
    }

    /// 登录身份指纹：凭证的 MD5（只用来判缓存是不是同一个账号，不记日志）。
    private static func identityFingerprint(_ platform: Platform) -> String {
        let raw: String
        switch platform {
        case .netease: raw = ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? ""
        case .kugou, .kugouLite: raw = ColderCredentials.fields(for: platform)["token"] ?? ""
        case .qq: raw = ColderCredentials.fields(for: .qq)["musickey"] ?? ""
        default: raw = ""
        }
        return raw.isEmpty ? "" : ColderCrypto.md5Hex(raw)
    }

    // MARK: 列表（入口页 + 匹配共用同一份缓存）

    private struct CacheEntry {
        var fingerprint: String
        var fetchedAt: Date
        var tracks: [Track]
        /// 酷狗云盘取链要的 album_audio_id / audio_id，key 是 hash 大写。
        var kugouIDs: [String: (albumAudioId: Int, audioId: Int)] = [:]
    }

    private static let cacheLock = NSLock()
    private static var cache: [Platform: CacheEntry] = [:]
    private static let cacheTTL: TimeInterval = 600

    private static func cachedEntry(_ platform: Platform) -> CacheEntry? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = cache[platform],
              entry.fingerprint == identityFingerprint(platform),
              Date().timeIntervalSince(entry.fetchedAt) <= cacheTTL else { return nil }
        return entry
    }

    private static func storeCache(_ platform: Platform, _ entry: CacheEntry) {
        cacheLock.lock()
        cache[platform] = entry
        cacheLock.unlock()
    }

    /// 云盘歌曲列表（全量翻页，带缓存；forceRefresh 跳过缓存重拉）。
    /// 不支持的平台 / 未登录 / 上游失败都抛错，界面如实显示原因。
    static func cloudTracks(for platform: Platform, forceRefresh: Bool = false) async throws -> [Track] {
        guard supports(platform) else {
            throw colderError("\(platform.displayName)没有可用的网盘接口")
        }
        guard isLoggedIn(platform) else {
            AppLog.warn("云盘", "\(platform.displayName)未登录，云盘列表不可用")
            throw colderError("\(platform.displayName)未登录，登录后才能看云盘")
        }
        if !forceRefresh, let entry = cachedEntry(platform) {
            AppLog.info("云盘", "\(platform.displayName)云盘列表走缓存 \(entry.tracks.count) 首")
            return entry.tracks
        }
        AppLog.info("云盘", "开始加载\(platform.displayName)云盘列表")
        let entry: CacheEntry
        switch platform {
        case .netease: entry = try await loadNetease()
        case .kugou, .kugouLite: entry = try await loadKugou(platform: platform)
        case .qq: entry = try await loadQQ()
        default: throw colderError("\(platform.displayName)没有可用的网盘接口")
        }
        storeCache(platform, entry)
        AppLog.info("云盘", "\(platform.displayName)云盘列表加载完成 \(entry.tracks.count) 首")
        return entry.tracks
    }

    private static func loadNetease() async throws -> CacheEntry {
        let service = NeteaseAPIService()
        var tracks: [Track] = []
        var seen = Set<String>()
        for page in 0..<10 {
            do {
                let batch = try await service.cloudSongs(limit: 200, offset: page * 200)
                for track in batch where !seen.contains(track.id) {
                    seen.insert(track.id)
                    tracks.append(track)
                }
                if batch.count < 200 { break }
            } catch {
                // 已拉到的先显示/缓存，第二页取消或失败不整单丢弃
                // （真机第一页 200 首后报 cancelled 就是这么丢的）。
                if tracks.isEmpty { throw error }
                AppLog.warn("云盘", "网易云盘第\(page + 1)页失败，保留已拉 \(tracks.count) 首：\(error.localizedDescription)")
                break
            }
        }
        return CacheEntry(fingerprint: identityFingerprint(.netease),
                          fetchedAt: Date(), tracks: tracks)
    }

    private static func loadKugou(platform: Platform) async throws -> CacheEntry {
        let service = KugouAPIService(platform: platform)
        var tracks: [Track] = []
        var kugouIDs: [String: (albumAudioId: Int, audioId: Int)] = [:]
        var seen = Set<String>()
        for page in 1...10 {
            let batch: [KugouCloudSong]
            do {
                batch = try await service.cloudSongs(page: page, pagesize: 50)
            } catch {
                // 已拉到的保留（照网易）：切歌取消/中途失败不整单丢弃
                // 重拉，云盘腿先拿已拉部分匹配。
                if tracks.isEmpty { throw error }
                AppLog.warn("云盘", "\(platform.displayName)云盘第\(page)页失败，保留已拉 \(tracks.count) 首：\(error.localizedDescription)")
                break
            }
            for song in batch {
                kugouIDs[song.track.sid.uppercased()] = (song.albumAudioId, song.audioId)
                if !seen.contains(song.track.id) {
                    seen.insert(song.track.id)
                    tracks.append(song.track)
                }
            }
            if batch.count < 50 { break }
        }
        return CacheEntry(fingerprint: identityFingerprint(platform),
                          fetchedAt: Date(), tracks: tracks, kugouIDs: kugouIDs)
    }

    private static func loadQQ() async throws -> CacheEntry {
        let service = QQMusicAPIService()
        var tracks: [Track] = []
        var seen = Set<String>()
        for page in 1...10 {
            let batch = try await service.cloudSongs(page: page, pageSize: 100)
            for track in batch where !seen.contains(track.id) {
                seen.insert(track.id)
                tracks.append(track)
            }
            if batch.count < 100 { break }
        }
        return CacheEntry(fingerprint: identityFingerprint(.qq),
                          fetchedAt: Date(), tracks: tracks)
    }

    // MARK: 取链兜底腿

    /// 官方取链失败后的云盘腿：按 track.platform 查对应云盘，
    /// id/hash 精确优先，其次歌名+歌手/专辑匹配；命中返回云盘取链地址，
    /// 未命中/未登录/不支持的平台抛错（PlaybackStore 接着走落雪）。
    static func resolve(track: Track) async throws -> (url: URL, quality: String) {
        let platform = track.platform
        guard supports(platform) else {
            AppLog.info("云盘", "\(platform.displayName)没有网盘接口，跳过云盘腿《\(track.title)》")
            throw colderError("\(platform.displayName)没有可用的网盘接口")
        }
        guard isLoggedIn(platform) else {
            AppLog.info("云盘", "\(platform.displayName)未登录，跳过云盘腿《\(track.title)》")
            throw colderError("\(platform.displayName)未登录，云盘不可用")
        }
        let tracks = try await cloudTracks(for: platform)
        guard !tracks.isEmpty else {
            AppLog.warn("云盘", "\(platform.displayName)云盘是空的，未命中《\(track.title)》-\(track.artist)")
            throw colderError("\(platform.displayName)云盘里没有这首歌")
        }
        guard let hit = findCloudSong(track, in: tracks) else {
            AppLog.warn("云盘", "云盘未命中《\(track.title)》-\(track.artist)（云盘 \(tracks.count) 首）")
            throw colderError("\(platform.displayName)云盘里没有这首歌")
        }
        let exact = hit.sid.uppercased() == track.sid.uppercased()
        AppLog.info("云盘", "云盘命中（\(exact ? "id/hash 精确" : "歌名+歌手/专辑匹配")）《\(hit.title)》-\(hit.artist)，开始取链")
        switch platform {
        case .netease:
            // 云盘 songId 走官方取链，档位如实透传。
            var cloudTrack = hit
            cloudTrack.quality = track.quality
            let info = try await NeteaseAPIService().streamURL(for: cloudTrack)
            AppLog.info("云盘", "网易云盘取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url))")
            return (info.url, info.quality)
        case .qq:
            var cloudTrack = hit
            cloudTrack.quality = track.quality
            let info = try await QQMusicAPIService().streamURL(for: cloudTrack)
            AppLog.info("云盘", "QQ 云盘取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url))")
            return (info.url, info.quality)
        case .kugou, .kugouLite:
            let ids = cachedEntry(platform)?.kugouIDs[hit.sid.uppercased()]
            let url = try await KugouAPIService(platform: platform).cloudStreamURL(
                hash: hit.sid, name: hit.title,
                albumAudioId: ids?.albumAudioId ?? 0, audioId: ids?.audioId ?? 0)
            // 云盘文件实际档位未知，quality 回空串，不硬编 flac。
            AppLog.info("云盘", "\(platform.displayName)云盘取链成功 地址=\(AppLog.safeURL(url))")
            return (url, "")
        default:
            throw colderError("\(platform.displayName)没有可用的网盘接口")
        }
    }

    // MARK: 匹配（照 lizikun findCloudSong 规则）

    /// 归一化：去大小写；整段删括号后缀；再去空白/标点/连字符。
    /// 方括号用 unicode 转义写，避免字面量在工具链里被吞。
    static func normCloudKey(_ s: String) -> String {
        var t = s.lowercased()
        let pairs: [(Character, Character)] = [
            ("(", ")"), ("（", "）"), ("[", "]"),
            ("\u{3010}", "\u{3011}"), ("{", "}"),
        ]
        for (open, close) in pairs {
            while let o = t.firstIndex(of: open), let c = t[o...].firstIndex(of: close), c > o {
                t.removeSubrange(o...c)
            }
        }
        return t.components(separatedBy: CharacterSet(charactersIn: " \n-_·•'\"“”‘’.,，。、!！?？:：;；|/\\")).joined()
    }

    /// 歌手归一化键：只比第一位（按 / 切）；空、「未知歌手」按缺失。
    static func cloudArtistKey(_ s: String) -> String {
        let first = (s.components(separatedBy: "/").first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if first.isEmpty || first == "未知歌手" { return "" }
        return normCloudKey(first)
    }

    static func findCloudSong(_ track: Track, in candidates: [Track]) -> Track? {
        if let byId = candidates.first(where: { $0.sid.uppercased() == track.sid.uppercased() }) {
            return byId
        }
        let nameKey = normCloudKey(track.title)
        guard !nameKey.isEmpty else { return nil }
        let artistKey = cloudArtistKey(track.artist)
        let albumKey = normCloudKey(track.album)
        var best: Track?
        var bestScore = 0
        for c in candidates {
            guard normCloudKey(c.title) == nameKey else { continue }
            var score = 0
            let ca = cloudArtistKey(c.artist)
            if !artistKey.isEmpty, !ca.isEmpty, (ca.contains(artistKey) || artistKey.contains(ca)) {
                score += 2
            }
            let calbum = normCloudKey(c.album)
            if !albumKey.isEmpty, !calbum.isEmpty, calbum == albumKey { score += 1 }
            if score > bestScore { bestScore = score; best = c }
        }
        return bestScore >= 1 ? best : nil
    }
}
