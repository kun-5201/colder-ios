import Combine
import Foundation

/// 全局状态：当前平台、推荐、搜索、历史、壁纸。
/// 首页壁纸横幅是平台切换器：手动滑一张换一个平台，推荐跟着换；
/// 歌播完一张、或手动上一首/下一首切歌，壁纸换一个新视频（player.onTrackChanged 接这里）。
@MainActor
final class ColderState: ObservableObject {
    /// 全局单例：手机界面与 CarPlay 模板共用同一份状态/播放系统，
    /// 车机点歌与手机播放器互相同步，不另起一套。
    static let shared = ColderState()

    @Published var currentPlatform: Platform = .netease
    @Published var recommendations: [Platform: [Track]] = [:]
    @Published var searchText = ""
    @Published var searchResults: [Track] = []
    @Published var searchPlatform: Platform = .netease
    @Published var searchHasMore = false
    @Published var searchLoadingMore = false
    private var searchPage = 0
    private var searchQuery = ""
    @Published var history: [Track] = []
    @Published var recommendedPlaylists: [Platform: [Playlist]] = [:]
    @Published var myPlaylists: [Platform: [Playlist]] = [:]
    @Published var wallpaperIndex = UserDefaults.standard.integer(forKey: "colder.wallpaperIndex.v2")
    @Published var wallpapers: [WallpaperVideo] = []
    @Published var showPlayer = false
    /// 开幕动画是否显示（启动 true，约 2.5 秒或点按后淡出）。
    @Published var showSplash = true

    let player = PlaybackStore()
    let auth = AuthStore()
    let platforms = PlatformRegistry()

    private let historyKey = "colder.history.v1"
    private var loadingPlatforms: Set<Platform> = []
    // 发现页每日一批（2026-12-13 用户定）：按日期拉新、跨天自动换，
    // 下拉换批。池子是上游最新拉回的候选（可多于展示的 30 首），
    // 当天顺序由日期+平台种子定死（同一天进页稳定），下拉只推进
    // 批次偏移切下一段；跨天批次归零、旧池丢弃重拉。
    private var recommendationPools: [Platform: [Track]] = [:]
    private var recommendationBatch: [Platform: Int] = [:]
    private var recommendationDay: [Platform: String] = [:]
    private var recommendationTasks: [Platform: (id: UUID, task: Task<Void, Never>)] = [:]
    private var authCancellable: AnyCancellable?

    init() {
        // 登录态变化转发给观察 ColderState 的界面（auth 是嵌套
        // ObservableObject，不转发则登出/续期/失效不刷新“我”页）。
        authCancellable = auth.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        // 接线（总协调）：平台服务注册 + 凭证桥 + 播放器取链/LX 兜底 + QQ 续期循环
        PlatformServices.registerAll(into: platforms)
        ColderCredentials.provider = ColderCredentialBridge.shared
        ColderCredentialBridge.restoreAccounts(into: auth)
        player.bind(registry: platforms)
        ModRuntime.shared.bind(player: player)
        player.lxStreamResolver = { track in try await LXFallback.resolve(track: track) }
        player.lxRetryResolver = { track, excluded in
            try await LXFallback.resolve(track: track, excludingURLs: excluded)
        }
        Task { await LXSourceRegistry.shared.ensureBuiltin(); await LXSourceRegistry.shared.refreshImportedSources() }
        // 网盘兜底腿（官方 → 云盘 → 落雪，编排在 PlaybackStore）：网易/酷狗
        // 云盘匹配取链，未命中抛错接着走落雪。
        player.cloudStreamResolver = { track in try await CloudDiskResolver.resolve(track: track) }
        // 播放记忆恢复（接线后、界面起来前）：暂停待播，
        // 当前平台同步到上次歌曲平台，首页壁纸卡片点播放续播。
        if let restored = player.restorePlaybackMemoryIfNeeded(), restored.isContentPlatform {
            currentPlatform = restored
            searchPlatform = restored
        }
        Task { await QQAuth.startRenewalLoop(auth: auth) }
        Task { _ = await QishuiAuth.refreshIfNeeded() }
        // 网易续期同 QQ 节奏：启动即查 + 每 30 分钟查（内部每日一次闸）
        Task { await NeteaseAuth.startRenewalLoop() }
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let saved = try? JSONDecoder().decode([Track].self, from: data) {
            // 概念版已撤内容平台，旧历史里的概念版曲目不再显示。
            history = saved
        }
        player.onTrackChanged = { [weak self] in
            Task { @MainActor in
                // 切歌换壁纸：歌播完、或手动上一首/下一首切歌，都走这里
                self?.wallpaperIndex += 1
                UserDefaults.standard.set(self?.wallpaperIndex ?? 0,
                                          forKey: "colder.wallpaperIndex.v2")
            }
        }
    }

    /// 切平台（壁纸横幅手动滑动时调）：推荐跟着换
    func selectPlatform(_ platform: Platform) {
        guard platform.isContentPlatform else { return }
        currentPlatform = platform
        Task { await loadRecommendations(for: platform) }
    }

    /// 本地日期键（yyyy-MM-dd）：发现页每日一批的种子与跨天判据。
    static func recommendationDayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// 当天顺序：日期+平台种子洗牌（同一天稳定、跨天自动换序，
    /// 上游回同一份榜单也不会天天同序同批）。
    private static func dailyOrder(_ pool: [Track], platform: Platform, day: String) -> [Track] {
        var seed: UInt64 = 0xcbf29ce484222325
        for byte in "\(day)|\(platform.rawValue)".utf8 {
            seed ^= UInt64(byte)
            seed &*= 0x100000001b3
        }
        var rngState = seed
        func nextRandom() -> UInt64 {
            rngState &+= 0x9e3779b97f4a7c15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        var out = pool
        guard out.count > 1 else { return out }
        for i in stride(from: out.count - 1, through: 1, by: -1) {
            let j = Int(nextRandom() % UInt64(i + 1))
            out.swapAt(i, j)
        }
        return out
    }

    /// 从当天顺序里切一批：池子大于展示数时整批不重叠轮换；
    /// 池子只有一批时按首屏 9 首步进旋转，下拉首屏必换。
    private static func dailyBatch(pool: [Track], platform: Platform, day: String, batch: Int) -> [Track] {
        let ordered = dailyOrder(pool, platform: platform, day: day)
        guard !ordered.isEmpty else { return [] }
        let count = min(30, ordered.count)
        let step = ordered.count > count ? count : min(9, ordered.count)
        let offset = (batch * step) % ordered.count
        let rotated = Array(ordered[offset...]) + Array(ordered[..<offset])
        return Array(rotated.prefix(count))
    }

    /// 拉推荐。force = 进页/切平台拿最新（重拉池子、批次不变）；
    /// nextBatch = 下拉换批（重拉池子并推进批次）；跨天自动归零重拉。
    /// 在飞请求：普通调用等它完成，force/nextBatch 排在它后面再拉一轮，
    /// 不再像旧版那样撞上 loading 标记直接返回旧数据。
    func loadRecommendations(for platform: Platform, force: Bool = false, nextBatch: Bool = false) async {
        let today = Self.recommendationDayKey()
        let dayChanged = recommendationDay[platform] != nil && recommendationDay[platform] != today
        if !force && !nextBatch && !dayChanged, let existing = recommendationTasks[platform] {
            await existing.task.value
            return
        }
        if !force && !nextBatch && !dayChanged && recommendationDay[platform] == today
            && !(recommendationPools[platform] ?? []).isEmpty {
            return
        }
        let previous = recommendationTasks[platform]?.task
        let id = UUID()
        let task = Task { @MainActor in
            await previous?.value
            let day = Self.recommendationDayKey()
            let crossedDay = self.recommendationDay[platform] != day
            if crossedDay {
                self.recommendationDay[platform] = day
                self.recommendationBatch[platform] = 0
                self.recommendationPools[platform] = []
            }
            if nextBatch {
                self.recommendationBatch[platform] = (self.recommendationBatch[platform] ?? 0) + 1
            }
            // 先显示本地缓存，后台拉新数据替换（不是永不更新）。
            if (self.recommendationPools[platform] ?? []).isEmpty {
                let cached = self.platforms.cachedRecommend(for: platform)
                if !cached.isEmpty {
                    self.recommendationPools[platform] = cached
                    self.recommendations[platform] = Self.dailyBatch(
                        pool: cached, platform: platform, day: day,
                        batch: self.recommendationBatch[platform] ?? 0)
                }
            }
            let fetched = await self.platforms.recommend(for: platform)
            var pool = self.recommendationPools[platform] ?? []
            if !fetched.isEmpty {
                // 新拉的排前面并入池子去重：下拉多次池子越攒越大，
                // 批次轮换才有新歌可换；跨天上面已清旧池。
                var seen = Set<String>()
                pool = (fetched + pool).filter { seen.insert($0.id).inserted }
                if pool.count > 200 { pool = Array(pool.prefix(200)) }
                self.recommendationPools[platform] = pool
            }
            let batch = self.recommendationBatch[platform] ?? 0
            if !pool.isEmpty {
                self.recommendations[platform] = Self.dailyBatch(
                    pool: pool, platform: platform, day: day, batch: batch)
            }
            AppLog.info("推荐", "\(platform.displayName) 日期=\(day) 批次=\(batch) 拉回=\(fetched.count) 池=\(pool.count) 展示=\(self.recommendations[platform]?.count ?? 0) 首首=\(self.recommendations[platform]?.first?.title ?? "无") 更新时间=\(ISO8601DateFormatter().string(from: Date())) 强制=\(force)")
        }
        recommendationTasks[platform] = (id: id, task: task)
        await task.value
        if recommendationTasks[platform]?.id == id {
            recommendationTasks.removeValue(forKey: platform)
        }
    }

    /// 首页下滑加载更多：先从当天池子里补没展示过的歌，
    /// 池子补完再拉一轮新池合并后补。返回实际新增条数。
    @discardableResult
    func loadMoreRecommendations(for platform: Platform) async -> Int {
        guard !loadingPlatforms.contains(platform) else { return 0 }
        loadingPlatforms.insert(platform)
        defer { loadingPlatforms.remove(platform) }
        let today = Self.recommendationDayKey()
        func unseen() -> [Track] {
            let shown = Set((recommendations[platform] ?? []).map(\.id))
            return Self.dailyOrder(recommendationPools[platform] ?? [], platform: platform, day: today)
                .filter { !shown.contains($0.id) }
        }
        var fresh = unseen()
        if fresh.isEmpty {
            let fetched = await platforms.recommend(for: platform)
            if !fetched.isEmpty {
                var seen = Set<String>()
                var pool = (fetched + (recommendationPools[platform] ?? []))
                    .filter { seen.insert($0.id).inserted }
                if pool.count > 200 { pool = Array(pool.prefix(200)) }
                recommendationPools[platform] = pool
                if recommendationDay[platform] == nil { recommendationDay[platform] = today }
                fresh = unseen()
            }
        }
        let add = Array(fresh.prefix(30))
        if !add.isEmpty {
            recommendations[platform] = (recommendations[platform] ?? []) + add
        }
        return add.count
    }

    /// 歌单页：推荐歌单 + 我的歌单（未登录我的歌单为空，界面提示去“我”登录）。
    func loadPlaylists(for platform: Platform) async {
        // 先显示本地缓存，后台拉新替换。
        let cachedRec = platforms.cachedRecommendedPlaylists(for: platform)
        if !cachedRec.isEmpty { recommendedPlaylists[platform] = cachedRec }
        let cachedMine = platforms.cachedMyPlaylists(for: platform)
        if !cachedMine.isEmpty { myPlaylists[platform] = cachedMine }
        async let rec = platforms.recommendedPlaylists(for: platform)
        async let mine = platforms.myPlaylists(for: platform)
        let (r, m) = await (rec, mine)
        if !r.isEmpty { recommendedPlaylists[platform] = r }
        if platform == .kugou {
            // 酷狗概念版歌单合并到酷狗音乐（2026-12-19 用户定）：
            // 概念版歌单接在酷狗歌单后面合并显示，行副标题标
            // 「酷狗概念版」；同名不覆盖、两边都显示（去重按
            // 平台+id，界面侧同口径）。概念版未登录只显示酷狗
            // 歌单不报错；概念版拉取失败也不挡酷狗歌单。
            var merged = m
            if (ColderCredentials.fields(for: .kugouLite)["token"] ?? "").isEmpty {
                AppLog.info("歌单", "概念版未登录，酷狗歌单不合并概念版歌单（酷狗 \(m.count) 个）")
            } else {
                let lite = await platforms.myPlaylists(for: .kugouLite)
                var seen = Set(merged.map { "\($0.platform.rawValue)|\($0.id)" })
                for pl in lite where seen.insert("\(pl.platform.rawValue)|\(pl.id)").inserted {
                    merged.append(pl)
                }
                AppLog.info("歌单", "酷狗歌单合并概念版：酷狗 \(m.count) 个 + 概念版 \(lite.count) 个 = 显示 \(merged.count) 个")
            }
            myPlaylists[platform] = merged
        } else {
            myPlaylists[platform] = m
        }
    }

    var playlistError: String? { platforms.lastPlaylistError }

    func playlistTracks(_ playlist: Playlist) async -> [Track] {
        await platforms.playlistTracks(playlist)
    }

    func cachedPlaylistTracks(_ playlist: Playlist) -> [Track] {
        platforms.cachedPlaylistTracks(playlist)
    }

    func search(_ query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { searchResults = []; searchHasMore = false; return }
        searchQuery = q
        searchPage = 0
        let first = await platforms.search(q, platform: searchPlatform, page: 0)
        guard searchQuery == q else { return }
        searchResults = first
        searchHasMore = first.count >= 10
        AppLog.info("搜索", "\(searchPlatform.displayName)《\(q)》首屏 \(first.count) 首 还有更多=\(searchHasMore)")
    }

    /// 下拉加载更多搜索结果，直到接口回空/全重复到底。
    func loadMoreSearch() async {
        guard searchHasMore, !searchLoadingMore, !searchQuery.isEmpty else { return }
        searchLoadingMore = true
        defer { searchLoadingMore = false }
        let q = searchQuery
        let platform = searchPlatform
        let next = searchPage + 1
        let more = await platforms.search(q, platform: platform, page: next)
        guard searchQuery == q, searchPlatform == platform else { return }
        let known = Set(searchResults.map { $0.id })
        let fresh = more.filter { !known.contains($0.id) }
        searchResults += fresh
        searchPage = next
        searchHasMore = !fresh.isEmpty && more.count >= 10
        AppLog.info("搜索", "\(platform.displayName)《\(q)》加载第\(next + 1)页 新增\(fresh.count)首 累计\(searchResults.count)首 还有更多=\(searchHasMore)")
    }

    func play(_ track: Track, queue: [Track]? = nil, roam: Platform? = nil) {
        let q = queue ?? recommendations[currentPlatform] ?? [track]
        addToHistory(track)
        player.play(track, queue: q, roam: roam)
    }

    /// 进播放器页：只有点顶部动态壁纸才调（卡片点一下只播歌，不进播放器页）
    func openPlayer() {
        showPlayer = true
    }

    func addToHistory(_ track: Track) {
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 200 { history = Array(history.prefix(200)) }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    func clearHistory() {
        history = []
        UserDefaults.standard.removeObject(forKey: historyKey)
    }
}
