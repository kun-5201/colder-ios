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
            // 任务取消（离页/切平台）不是取曲失败：不记 warn、
            // 不污染界面错误文案，静默回缓存。
            if error is CancellationError
                || (error as? URLError)?.code == .cancelled
                || (error as NSError).code == NSURLErrorCancelled {
                AppLog.debug("歌单", "\(playlist.platform.displayName)《\(playlist.name)》取曲已取消，不报失败")
                return cachedPlaylistTracks(playlist)
            }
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
    ///
    /// 2026-12-14 真机日志修三处：
    /// 1) 旧匹配要求标题归一后全等，长标题歌（如网易
    ///    《EYES, NOSE, LIPS (眼，鼻，嘴) (KR Ver._BIGBANG
    ///    WORLD TOUR…)》）在 QQ 搜到 1 首、酷狗 24 首、汽水
    ///    20 首、波点 30 首、Apple 50 首，却一首都不算匹配，
    ///    逐字歌词根本没去取，且无日志说明。改核心标题（剥
    ///    括号后缀）+ 歌手 + 时长打分匹配，搜索词也用核心
    ///    标题+主歌手，不再拿整串长标题去搜。
    /// 2) 旧版逐源串行搜索（汽水约 8 秒、Apple 约 5.6 秒），
    ///    全源走完约 16 秒歌词才落定。改：第一优先源先试，
    ///    拿到逐字（或逐字开关关）立刻用；只有行级时其余源
    ///    并行找逐字，每源 8 秒超时封顶，按优先级选结果。
    /// 3) 每源结果逐条记日志（搜到几首、最佳候选、分数、
    ///    未匹配/超时/报错原因、歌词行数与逐字与否），
    ///    不再静默 continue / try? 吞错。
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
        AppLog.info("歌词", "取词顺序=\(order.map { $0.displayName }.joined(separator: ">")) 逐字开关=\(LyricsSettings.wordEnabled) 《\(track.title)》- \(track.artist) 时长=\(Int(track.duration))s")

        // 第一优先源先试：逐字到手（或不要求逐字）直接采用，
        // 不为找逐字把其余五源全搜一遍。
        var best: [LyricLine] = []
        var bestSource: Platform?
        if let first = order.first {
            let lines = await lyricAttempt(source: first, track: track)
            if !lines.isEmpty {
                let hasWords = lines.contains { !$0.words.isEmpty }
                if hasWords || !LyricsSettings.wordEnabled {
                    AppLog.info("歌词", "来源=\(first.displayName) 采用 \(lines.count) 行 逐字=\(hasWords)")
                    return lines
                }
                best = lines
                bestSource = first
            }
        }
        let rest = Array(order.dropFirst())
        guard !rest.isEmpty else {
            if !best.isEmpty { return best }
            return try await service(for: track.platform).lyrics(for: track)
        }
        // 其余源并行找逐字（每源内部 8 秒封顶）：结果按
        // 优先级序收集，第一个有逐字的胜出；都没有逐字时
        // 用优先级最高的行级（第一优先源的行级优先保留，
        // 它是当前/指定平台的官方词，翻译也齐）。
        let results: [(Int, Platform, [LyricLine])] = await withTaskGroup(
            of: (Int, Platform, [LyricLine]).self
        ) { group in
            for (idx, source) in rest.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (idx, source, []) }
                    let lines = await self.lyricAttempt(source: source, track: track)
                    return (idx, source, lines)
                }
            }
            var out: [(Int, Platform, [LyricLine])] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }
        }
        for (_, source, lines) in results where !lines.isEmpty {
            let hasWords = lines.contains { !$0.words.isEmpty }
            if hasWords {
                AppLog.info("歌词", "来源=\(source.displayName) 采用 \(lines.count) 行 逐字=true（跨平台逐字）")
                return lines
            }
            if best.isEmpty {
                best = lines
                bestSource = source
            }
        }
        if !best.isEmpty {
            AppLog.info("歌词", "全源无逐字，用行级歌词 \(best.count) 行 来源=\(bestSource?.displayName ?? "-")")
            return best
        }
        AppLog.warn("歌词", "全源无歌词，回当前平台接口再试 《\(track.title)》")
        return try await service(for: track.platform).lyrics(for: track)
    }

    /// 单源尝试（8 秒封顶）：本平台直取；跨平台先核心标题
    /// 搜索+打分匹配，匹配上才取其歌词。每步结果记日志。
    private func lyricAttempt(source: Platform, track: Track) async -> [LyricLine] {
        let started = Date()
        let lines: [LyricLine]? = await Self.withTimeout(seconds: 8) { [weak self] in
            guard let self else { return [] }
            if source == track.platform {
                do {
                    return try await self.service(for: source).lyrics(for: track)
                } catch {
                    AppLog.warn("歌词", "来源=\(source.displayName) 本平台取词失败：\(error.localizedDescription)")
                    return []
                }
            }
            return await self.crossPlatformLyrics(source: source, track: track)
        }
        let cost = String(format: "%.1f", Date().timeIntervalSince(started))
        guard let lines else {
            AppLog.warn("歌词", "来源=\(source.displayName) 超时（>8s）放弃 耗时=\(cost)s")
            return []
        }
        let hasWords = lines.contains { !$0.words.isEmpty }
        AppLog.info("歌词", "来源尝试=\(source.displayName) \(lines.count) 行 逐字=\(hasWords) 耗时=\(cost)s")
        return lines
    }

    /// 跨平台：核心标题+主歌手搜索，打分匹配；无候选达标时
    /// 再用核心标题单搜一次（歌手写法差异大时救回）。
    private func crossPlatformLyrics(source: Platform, track: Track) async -> [LyricLine] {
        let core = Self.coreTitle(track.title)
        let artist = Self.primaryArtist(track.artist)
        var queries = ["\(core) \(artist)".trimmingCharacters(in: .whitespaces)]
        if !artist.isEmpty, core != queries[0] { queries.append(core) }
        var match: (track: Track, score: Int)?
        for (qi, query) in queries.enumerated() {
            if Task.isCancelled { return [] }
            let results = await search(query, platform: source)
            let scored = results
                .map { (track: $0, score: Self.matchScore(candidate: $0, target: track)) }
                .sorted { $0.score > $1.score }
            if let top = scored.first {
                AppLog.info("歌词", "来源=\(source.displayName) 第\(qi + 1)搜《\(query)》\(results.count) 首 最佳=《\(top.track.title)》- \(top.track.artist) 时长=\(Int(top.track.duration))s 分数=\(top.score)（阈值65）")
                if top.score >= 65 { match = top; break }
            } else {
                AppLog.info("歌词", "来源=\(source.displayName) 第\(qi + 1)搜《\(query)》0 首")
            }
        }
        guard let match else {
            AppLog.info("歌词", "来源=\(source.displayName) 无匹配候选，不取词 《\(track.title)》")
            return []
        }
        do {
            let lines = try await service(for: source).lyrics(for: match.track)
            AppLog.info("歌词", "来源=\(source.displayName) 匹配《\(match.track.title)》分数=\(match.score) 取词 \(lines.count) 行 逐字=\(lines.contains { !$0.words.isEmpty })")
            return lines
        } catch {
            AppLog.warn("歌词", "来源=\(source.displayName) 匹配上但取词失败：\(error.localizedDescription)")
            return []
        }
    }

    /// 核心标题：剥掉括号段（现场版/巡演/语言版本等后缀各
    /// 平台写法不一，全等匹配必死）、feat 尾巴，留歌名本体。
    static func coreTitle(_ title: String) -> String {
        var t = title
        for pair in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let open = t.range(of: pair.0),
                  let close = t.range(of: pair.1, range: open.upperBound..<t.endIndex) {
                t.removeSubrange(open.lowerBound..<close.upperBound)
            }
        }
        for marker in [" feat.", " feat ", " featuring ", " - "] {
            if let r = t.lowercased().range(of: marker) {
                t = String(t[..<r.lowerBound])
            }
        }
        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? title : trimmed
    }

    /// 主歌手：多歌手分隔符取第一位（跨平台合唱写法不一）。
    static func primaryArtist(_ artist: String) -> String {
        let separators = [" / ", "/", "、", " & ", " feat.", " feat ", ","]
        var a = artist
        for sep in separators {
            if let r = a.range(of: sep) { a = String(a[..<r.lowerBound]) }
        }
        return a.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func norm(_ t: String) -> String {
        t.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 跨平台同曲打分（满分 100，阈值 65）：
    /// 标题 60（全等 60 / 核心全等 55 / 核心包含按比例至多 45）、
    /// 歌手 30（包含 30 / 主歌手包含 22 / 未知 10）、
    /// 时长 10（差≤3s 10 / ≤8s 6 / ≤15s 2 / >20s 直接判异版 -40）。
    /// 现场版与录音室版同名同歌手靠时长差挡掉，逐字时间轴
    /// 对不上比没有逐字更糟。
    static func matchScore(candidate: Track, target: Track) -> Int {
        let candTitle = norm(candidate.title)
        let targetTitle = norm(target.title)
        let candCore = norm(coreTitle(candidate.title))
        let targetCore = norm(coreTitle(target.title))
        guard !candCore.isEmpty, !targetCore.isEmpty else { return 0 }
        var score = 0
        if candTitle == targetTitle {
            score += 60
        } else if candCore == targetCore {
            score += 55
        } else if candCore.contains(targetCore) || targetCore.contains(candCore) {
            let shorter = Double(min(candCore.count, targetCore.count))
            let longer = Double(max(candCore.count, targetCore.count))
            guard shorter >= 2 else { return 0 }
            score += Int(45 * shorter / longer)
        } else {
            return 0
        }
        let candArtist = norm(candidate.artist)
        let targetArtist = norm(target.artist)
        let candPrimary = norm(primaryArtist(candidate.artist))
        let targetPrimary = norm(primaryArtist(target.artist))
        if targetArtist.isEmpty || candArtist.isEmpty
            || candArtist == "未知歌手" || targetArtist == "未知歌手" {
            score += 10
        } else if candArtist.contains(targetArtist) || targetArtist.contains(candArtist) {
            score += 30
        } else if !candPrimary.isEmpty, !targetPrimary.isEmpty,
                  candPrimary.contains(targetPrimary) || targetPrimary.contains(candPrimary) {
            score += 22
        }
        if target.duration > 0, candidate.duration > 0 {
            let diff = abs(candidate.duration - target.duration)
            if diff <= 3 { score += 10 }
            else if diff <= 8 { score += 6 }
            else if diff <= 15 { score += 2 }
            else if diff > 20 { score -= 40 }
        } else {
            score += 4
        }
        return score
    }

    /// 超时封顶：超时回 nil 并取消在飞任务；任务先完成回
    /// 其结果。不能用 TaskGroup 竞速（group 等所有子任务，
    /// 不响应取消的源会把超时拖没），用 resume-once 竞速，
    /// 迟到结果丢弃（取词无副作用，最多多几条日志）。
    private static func withTimeout<T>(
        seconds: Double,
        operation: @escaping () async -> T
    ) async -> T? {
        // 外层取消（切歌）也要传到在飞任务：非结构化 Task
        // 不继承父取消，不接 cancellationHandler 旧歌的
        // 搜索会继续跑满 8 秒与新歌抢网络。
        let holder = TimeoutWorkHolder<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let race = TimeoutRace(cont)
                let work = Task { _ = race.finish(await operation()) }
                holder.attach(work: work, race: race)
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    if race.finish(nil) { work.cancel() }
                }
            }
        } onCancel: {
            holder.cancel()
        }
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

    /// 歌手写真缓存（平台+主歌手名 → 图址）：同一歌手多首歌
    /// 复用不重复取；只缓存成功，失败下首歌可重试。
    private var artistPhotoCache: [String: URL] = [:]

    /// 歌手写真（播放页背景优先，用户 2026-12-18 定「显示歌手
    /// 写真」）：先本平台按歌手 ID/精确名取，拿不到按主歌手名
    /// 去网易歌手库精确匹配兜底（防同名错人，只认同名/别名）；
    /// 再没有返回 nil，播放页回落现有壁纸完整显示。
    func artistPhoto(for track: Track) async -> URL? {
        let name = track.firstArtistName
        guard !name.isEmpty, name != "未知歌手" else {
            AppLog.info("写真", "无主歌手名，播放页背景回落壁纸 《\(track.title)》")
            return nil
        }
        let key = "\(track.platform.rawValue)|\(name)"
        if let cached = artistPhotoCache[key] {
            AppLog.info("写真", "歌手写真缓存命中 《\(name)》 平台=\(track.platform.displayName)，不重复取")
            return cached
        }
        if let u = await service(for: track.platform).artistPhoto(for: track) {
            artistPhotoCache[key] = u
            AppLog.info("写真", "歌手写真取到（本平台）《\(name)》 平台=\(track.platform.displayName) 图=\(AppLog.safeURL(u))")
            return u
        }
        if track.platform != .netease,
           let u = await service(for: .netease).artistPhoto(for: track) {
            artistPhotoCache[key] = u
            AppLog.info("写真", "歌手写真取到（跨平台网易精确名兜底）《\(name)》 原平台=\(track.platform.displayName) 图=\(AppLog.safeURL(u))")
            return u
        }
        AppLog.warn("写真", "歌手写真全平台拿不到 《\(name)》 平台=\(track.platform.displayName)，播放页背景回落壁纸")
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

/// 超时竞速 resume-once 盒（finish 返回是否抢到首位）。
private final class TimeoutRace<T> {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T?, Never>?
    init(_ cont: CheckedContinuation<T?, Never>) { self.cont = cont }
    @discardableResult
    func finish(_ value: T?) -> Bool {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        guard let c else { return false }
        c.resume(returning: value)
        return true
    }
}

/// withTimeout 的取消传递盒：onCancel 可能先于 work 建好，
/// 先记 cancelled，attach 时立刻取消并以 nil 结束竞速。
private final class TimeoutWorkHolder<T> {
    private let lock = NSLock()
    private var work: Task<Void, Never>?
    private var race: TimeoutRace<T>?
    private var cancelled = false
    func attach(work: Task<Void, Never>, race: TimeoutRace<T>) {
        lock.lock()
        self.work = work
        self.race = race
        let wasCancelled = cancelled
        lock.unlock()
        if wasCancelled {
            race.finish(nil)
            work.cancel()
        }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let w = work
        let r = race
        lock.unlock()
        r?.finish(nil)
        w?.cancel()
    }
}
