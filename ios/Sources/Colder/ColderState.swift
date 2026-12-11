import Foundation

/// 全局状态：当前平台、推荐、搜索、历史、壁纸。
/// 首页壁纸横幅是平台切换器：手动滑一张换一个平台，推荐跟着换；
/// 歌播完一张、或手动上一首/下一首切歌，壁纸换一个新视频（player.onTrackChanged 接这里）。
@MainActor
final class ColderState: ObservableObject {
    @Published var currentPlatform: Platform = .netease
    @Published var recommendations: [Platform: [Track]] = [:]
    @Published var searchText = ""
    @Published var searchResults: [Track] = []
    @Published var searchPlatform: Platform = .netease
    @Published var history: [Track] = []
    @Published var wallpaperIndex = 0
    @Published var wallpapers: [WallpaperVideo] = []
    @Published var showPlayer = false

    let player = PlayerEngine()
    let auth = AuthStore()
    let platforms = PlatformRegistry()

    private let historyKey = "colder.history.v1"
    private var loadingPlatforms: Set<Platform> = []

    init() {
        // 接线（总协调）：平台服务注册 + 凭证桥 + 播放器取链/LX 兜底 + QQ 续期循环
        PlatformServices.registerAll(into: platforms)
        ColderCredentials.provider = ColderCredentialBridge.shared
        ColderCredentialBridge.restoreAccounts(into: auth)
        player.bind(registry: platforms)
        player.lxStreamResolver = { track in try await LXFallback.resolve(track: track) }
        Task { await QQAuth.startRenewalLoop(auth: auth) }
        Task { _ = await QishuiAuth.refreshIfNeeded() }
        NeteaseAuth().restoreSession()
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

    /// 进播放器页：只有点顶部哲风视频壁纸才调（卡片点一下只播歌，不进播放器页）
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
