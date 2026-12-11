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
    @Published var history: [Track] = []
    @Published var recommendedPlaylists: [Platform: [Playlist]] = [:]
    @Published var myPlaylists: [Platform: [Playlist]] = [:]
    @Published var wallpaperIndex = 0
    @Published var wallpapers: [WallpaperVideo] = []
    @Published var showPlayer = false
    /// 开幕动画是否显示（启动 true，约 2.5 秒或点按后淡出）。
    @Published var showSplash = true

    let player = PlaybackStore()
    let auth = AuthStore()
    let platforms = PlatformRegistry()

    private let historyKey = "colder.history.v1"
    private var loadingPlatforms: Set<Platform> = []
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
        player.lxStreamResolver = { track in try await LXFallback.resolve(track: track) }
        // 网盘兜底腿（官方 → 云盘 → 落雪，编排在 PlaybackStore）：网易/酷狗
        // 云盘匹配取链，未命中抛错接着走落雪。
        player.cloudStreamResolver = { track in try await CloudDiskResolver.resolve(track: track) }
        Task { await QQAuth.startRenewalLoop(auth: auth) }
        Task { _ = await QishuiAuth.refreshIfNeeded() }
        // 网易续期同 QQ 节奏：启动即查 + 每 30 分钟查（内部每日一次闸）
        Task { await NeteaseAuth.startRenewalLoop() }
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let saved = try? JSONDecoder().decode([Track].self, from: data) {
            history = saved
        }
        player.onTrackChanged = { [weak self] in
            Task { @MainActor in
                // 切歌换壁纸：歌播完、或手动上一首/下一首切歌，都走这里
                self?.wallpaperIndex += 1
            }
        }
    }

    /// 切平台（壁纸横幅手动滑动时调）：推荐跟着换
    func selectPlatform(_ platform: Platform) {
        currentPlatform = platform
        Task { await loadRecommendations(for: platform) }
    }

    func loadRecommendations(for platform: Platform) async {
        guard !loadingPlatforms.contains(platform) else { return }
        loadingPlatforms.insert(platform)
        defer { loadingPlatforms.remove(platform) }
        let tracks = await platforms.recommend(for: platform)
        if !tracks.isEmpty { recommendations[platform] = tracks }
    }

    /// 首页下滑加载更多推荐歌曲：再拉一批推荐，去重后追加。
    /// 返回实际新增条数（0 = 上游没有新歌了，界面停在现有列表）。
    @discardableResult
    func loadMoreRecommendations(for platform: Platform) async -> Int {
        guard !loadingPlatforms.contains(platform) else { return 0 }
        loadingPlatforms.insert(platform)
        defer { loadingPlatforms.remove(platform) }
        let more = await platforms.recommend(for: platform)
        var current = recommendations[platform] ?? []
        let seen = Set(current.map(\.id))
        let fresh = more.filter { !seen.contains($0.id) }
        if !fresh.isEmpty {
            current.append(contentsOf: fresh)
            recommendations[platform] = current
        }
        return fresh.count
    }

    /// 歌单页：推荐歌单 + 我的歌单（未登录我的歌单为空，界面提示去“我”登录）。
    func loadPlaylists(for platform: Platform) async {
        async let rec = platforms.recommendedPlaylists(for: platform)
        async let mine = platforms.myPlaylists(for: platform)
        let (r, m) = await (rec, mine)
        if !r.isEmpty { recommendedPlaylists[platform] = r }
        myPlaylists[platform] = m
    }

    func playlistTracks(_ playlist: Playlist) async -> [Track] {
        await platforms.playlistTracks(playlist)
    }

    func search(_ query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { searchResults = []; return }
        searchResults = await platforms.search(q, platform: searchPlatform)
    }

    func play(_ track: Track, queue: [Track]? = nil) {
        let q = queue ?? recommendations[currentPlatform] ?? [track]
        addToHistory(track)
        player.play(track, queue: q)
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
