import SwiftUI
import UIKit

/// 歌单页：顶部标题“歌单”+ 平台 chips（6 平台，不含落雪自定义源）；
/// 两个区：“我的歌单”（登录后显示 state.myPlaylists，未登录提示去“我”
/// 登录，登录了但为空显示暂无）和“推荐歌单”（state.recommendedPlaylists）。
/// 进页/切平台时 state.loadPlaylists(for:)；点歌单进 PlaylistDetailView。
/// 界面里不写构建日期、版本号。
struct PlaylistsView: View {
    @EnvironmentObject private var state: ColderState
    /// 本页选中的平台（默认跟随首页当前平台，落雪时回落网易云）。
    @State private var platform: Platform = .netease
    @State private var didSyncPlatform = false
    @State private var isLoading = true
    /// 上次加载的平台+登录态标记：进页重复触发时不重复请求，
    /// 登录态变化（从“我”页登录回来）时标记不同、自动重拉。
    @State private var lastLoadKey = ""
    /// 加载失败的真实原因（带接口+业务码，服务层记进 ColderLoadErrors）；
    /// 有原因时界面显示原因，不再只说「暂无歌单」。
    @State private var myError: String?
    @State private var recommendedError: String?
    @State private var showCreate = false
    @State private var newName = ""
    @State private var deleteTarget: Playlist?
    @State private var crudMessage: String?
    @State private var crudPlatform: Platform?
    @State private var crudBusy = false
    /// 汽水新建/删除需网页登录：记下待重试操作，补登录成功后
    /// 自动重做，不让用户重新输入歌单名/重新长按删除。
    @State private var crudNeedsWebLogin = false
    @State private var pendingCreateName: String?
    @State private var pendingDeletePlaylist: Playlist?
    /// reload 串行化：进页 onAppear + task(id:) + 新建/删除后强制
    /// 刷新曾并发打同一平台，后到的把先到的顶成 cancelled 刷屏；
    /// 在跑时只记一笔待刷新，跑完再补一轮，不并发。
    @State private var reloadInFlight = false
    @State private var reloadPendingForce = false

    private var platforms: [Platform] { Platform.visible([.netease, .qq, .kugou, .qishui, .bodian, .apple, .dj]) }

    private var myPlaylists: [Playlist] {
        var seen = Set<String>()
        // 去重按平台+id：酷狗与概念版同名歌单两边都显示不覆盖。
        return (state.myPlaylists[platform] ?? []).filter {
            seen.insert($0.platform.rawValue + "|" + $0.id).inserted
        }
    }

    private var recommendedPlaylists: [Playlist] {
        state.recommendedPlaylists[platform] ?? []
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("歌单")
                        .font(.custom("Kun2017-Regular", size: 34))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    // 平台 chips（样式照首页 platformChip）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(platforms) { p in
                                platformChip(p)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 16)

                    // 我的歌单 + 新建
                    HStack {
                        sectionTitle("我的歌单")
                        Spacer()
                        if platform == .bodian {
                            // 波点暂无新建歌单接口：如实提示，不给假入口。
                            Text("波点暂无新建歌单接口")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                                .padding(.trailing, 20)
                                .padding(.top, 16)
                        } else {
                        Button { newName = ""; showCreate = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                Text("新建歌单")
                                    .font(.custom("Kun2017-Regular", size: 14))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .colderGlass(cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 20)
                        .padding(.top, 16)
                        }
                    }
                    if let crudMessage, crudPlatform == platform {
                        Text(crudMessage)
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 4)
                    }
                    if platform == .qishui, crudNeedsWebLogin {
                        QishuiWebLoginPrompt(
                            message: "汽水歌单操作需要网页登录补全，登录后会自动重试刚才的操作") {
                            retryPendingCrud()
                        }
                    }
                    myPlaylistsSection

                    // 推荐歌单
                    sectionTitle("推荐歌单")
                    recommendedSection

                    Spacer()
                        .frame(height: 96)
                }
            }
            .refreshable {
                await reload(force: true)
            }
            .navigationBarHidden(true)
        }
        .withMiniPlayerBar()
        .onAppear {
            if !didSyncPlatform {
                didSyncPlatform = true
                if state.currentPlatform.isContentPlatform {
                    platform = state.currentPlatform
                }
            }
            // 从“我”页登录回来时重新拉一次（登录态变化本页收不到通知，
            // 靠进页刷新；task(id:) 只在切平台时触发）。
            Task { await reload() }
        }
        .task(id: platform) {
            await reload()
        }
        .alert("新建歌单", isPresented: $showCreate) {
            TextField("歌单名称", text: $newName)
            Button("取消", role: .cancel) {}
            Button("创建") { Task { await createPlaylist() } }
        } message: {
            Text("在\(platform.displayName)新建一个歌单")
        }
        .alert("删除歌单", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } })) {
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) {
                if let target = deleteTarget { Task { await deletePlaylist(target) } }
                deleteTarget = nil
            }
        } message: {
            Text("确定删除《\(deleteTarget?.name ?? "")》？删了不能恢复")
        }
    }

    /// 能不能删：波点暂无删除接口；Apple 只有资料库歌单（lib:）
    /// 给入口（官方 API 实际不支持删、恒 401，点了刷新授权重试
    /// 后如实提示去 Apple Music App 删），资料库歌曲/最近播放/
    /// 目录歌单不给入口；酷狗/汽水「我喜欢」
    /// 是系统歌单不能删。不给假入口，点了必然失败的菜单不出现。
    private func canDelete(_ playlist: Playlist) -> Bool {
        switch playlist.platform {
        case .bodian:
            return false
        case .apple:
            return playlist.sid.hasPrefix("lib:")
        case .kugou, .kugouLite:
            return !playlist.name.contains("我喜欢")
                && !playlist.name.contains("默认收藏")
        case .qishui:
            return playlist.qishuiType != 1
        default:
            return true
        }
    }

    /// 网页登录补全成功后自动重试被挡下的新建/删除。
    private func retryPendingCrud() {
        crudNeedsWebLogin = false
        if let name = pendingCreateName {
            pendingCreateName = nil
            AppLog.info("歌单", "网页登录补全成功，自动重试新建歌单《\(name)》")
            Task { await createPlaylist(nameOverride: name) }
        } else if let playlist = pendingDeletePlaylist {
            pendingDeletePlaylist = nil
            AppLog.info("歌单", "网页登录补全成功，自动重试删除歌单《\(playlist.name)》")
            Task { await deletePlaylist(playlist) }
        } else {
            Task { await reload(force: true) }
        }
    }

    private func createPlaylist(nameOverride: String? = nil) async {
        let name = (nameOverride ?? newName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !crudBusy else { return }
        guard state.auth.isLoggedIn(platform) else {
            crudPlatform = platform; crudMessage = "先登录\(platform.displayName)再新建歌单，去“我”页登录"
            return
        }
        crudBusy = true
        defer { crudBusy = false }
        do {
            try await state.platforms.createPlaylist(name: name, platform: platform)
            crudPlatform = platform; crudMessage = "已新建歌单《\(name)》"
            crudNeedsWebLogin = false; pendingCreateName = nil
            await reload(force: true)
        } catch {
            crudPlatform = platform; crudMessage = error.localizedDescription
            crudNeedsWebLogin = platform == .qishui
                && QishuiAPIService.isWebLoginRequired(error)
            pendingCreateName = crudNeedsWebLogin ? name : nil
            AppLog.warn("歌单", "新建失败 \(platform.displayName) 需网页登录=\(crudNeedsWebLogin) \(error.localizedDescription)")
        }
    }

    private func deletePlaylist(_ playlist: Playlist) async {
        guard !crudBusy else { return }
        crudBusy = true
        defer { crudBusy = false }
        do {
            try await state.platforms.deletePlaylist(playlist)
            crudPlatform = playlist.platform; crudMessage = "已删除歌单《\(playlist.name)》"
            crudNeedsWebLogin = false; pendingDeletePlaylist = nil
            await reload(force: true)
        } catch {
            crudPlatform = playlist.platform; crudMessage = error.localizedDescription
            crudNeedsWebLogin = playlist.platform == .qishui
                && QishuiAPIService.isWebLoginRequired(error)
            pendingDeletePlaylist = crudNeedsWebLogin ? playlist : nil
            AppLog.warn("歌单", "删除失败 \(playlist.platform.displayName) 需网页登录=\(crudNeedsWebLogin) \(error.localizedDescription)")
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.custom("Kun2017-Regular", size: 19))
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 8)
    }

    @ViewBuilder
    private var myPlaylistsSection: some View {
        // 酷狗页合并概念版歌单：酷狗未登录但概念版已登录时也显示。
        let anyLoggedIn = state.auth.isLoggedIn(platform)
            || (platform == .kugou && state.auth.isLoggedIn(.kugouLite))
        if !anyLoggedIn {
            hintRow(icon: "person.crop.circle",
                    text: "登录\(platform.displayName)后查看我的歌单，去“我”页登录")
        } else if isLoading && myPlaylists.isEmpty {
            loadingRow("正在加载我的歌单…")
        } else if myPlaylists.isEmpty, let myError {
            VStack(alignment: .leading, spacing: 0) {
                errorRow(myError)
                if platform == .qishui, myError.contains("需网页登录") {
                    QishuiWebLoginPrompt(message: "补全网页登录后会自动重新加载我的歌单") {
                        Task { await reload(force: true) }
                    }
                }
            }
        } else if myPlaylists.isEmpty {
            hintRow(icon: "music.note.list", text: "暂无歌单")
        } else {
            playlistRows(myPlaylists, deletable: true)
        }
    }

    @ViewBuilder
    private var recommendedSection: some View {
        if platform == .qishui && recommendedPlaylists.isEmpty {
            // 汽水无推荐歌单接口：如实显示，不一直转加载。
            hintRow(icon: "music.note.list", text: "汽水暂无推荐歌单接口")
        } else if isLoading && recommendedPlaylists.isEmpty {
            loadingRow("正在加载推荐歌单…")
        } else if recommendedPlaylists.isEmpty {
            VStack(spacing: 10) {
                Text(recommendedError ?? "暂无推荐歌单")
                    .font(.custom("Kun2017-Regular", size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                Button { Task { await reload(force: true) } } label: {
                    Text("点一下重试")
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .colderGlass(cornerRadius: 20)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            playlistRows(recommendedPlaylists)
        }
    }

    private func playlistRows(_ playlists: [Playlist], deletable: Bool = false) -> some View {
        VStack(spacing: 0) {
            ForEach(playlists) { playlist in
                NavigationLink {
                    PlaylistDetailView(playlist: playlist)
                } label: {
                    PlaylistRowView(playlist: playlist)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .contextMenu {
                    if deletable && canDelete(playlist) {
                        Button(role: .destructive) { deleteTarget = playlist } label: {
                            Label("删除歌单", systemImage: "trash")
                        }
                    }
                }
                Divider().padding(.leading, 88)
            }
        }
    }

    /// 失败原因行：真实原因（带业务码）+ 重试，不装「暂无」。
    private func errorRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.custom("Kun2017-Regular", size: 14))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Button { Task { await reload(force: true) } } label: {
                Text("点一下重试")
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .colderGlass(cornerRadius: 20)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private func hintRow(icon: String, text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.custom("Kun2017-Regular", size: 14))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(text)
                .font(.custom("Kun2017-Regular", size: 14))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    /// 平台切换 chip（照首页 platformChip：圆点 + 平台名，选中态 accent）。
    private func platformChip(_ p: Platform) -> some View {
        Button { platform = p } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(platformColor(p))
                    .frame(width: 8, height: 8)
                Text(p.displayName)
                    .font(.custom("Kun2017-Regular", size: 14))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                platform == p
                    ? Color.accentColor.opacity(0.12)
                    : Color(.secondarySystemBackground)
            )
            .foregroundStyle(
                platform == p ? Color.accentColor : Color.primary
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func reload(force: Bool = false) async {
        let key = "\(platform.rawValue):\(state.auth.isLoggedIn(platform)):\(platform == .kugou && state.auth.isLoggedIn(.kugouLite))"
        if !force && key == lastLoadKey { return }
        if reloadInFlight {
            // 已有一轮在跑：只记待刷新（切平台/强制刷新都要补一轮），
            // 不并发打同一平台把先到请求顶成 cancelled。
            if force || key != lastLoadKey { reloadPendingForce = true }
            return
        }
        reloadInFlight = true
        defer { reloadInFlight = false }
        var force = force
        while true {
            let key = "\(platform.rawValue):\(state.auth.isLoggedIn(platform)):\(platform == .kugou && state.auth.isLoggedIn(.kugouLite))"
            if force || key != lastLoadKey {
                lastLoadKey = key
                isLoading = true
                myError = nil
                recommendedError = nil
                await state.loadPlaylists(for: platform)
                myError = ColderLoadErrors.message(platform: platform, kind: .myPlaylists)
                recommendedError = ColderLoadErrors.message(platform: platform, kind: .recommendedPlaylists)
                isLoading = false
            }
            if reloadPendingForce {
                reloadPendingForce = false
                force = true
                continue
            }
            break
        }
    }
}

// MARK: - 歌单行（封面 + 歌单名 + 创建者 · 歌曲数）

private struct PlaylistRowView: View {
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            PlaylistCoverView(playlist: playlist, cornerRadius: 10)
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 3) {
                // 文字先显示：歌单名/创建者是 Text，封面还在加载时也已可见。
                Text(playlist.name)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.custom("Kun2017-Regular", size: 13))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        var parts: [String] = []
        if !playlist.creator.isEmpty { parts.append(playlist.creator) }
        if playlist.trackCount > 0 { parts.append("\(playlist.trackCount) 首") }
        parts.append(playlist.platform.displayName)
        return parts.joined(separator: " · ")
    }
}

/// 歌单封面：自带加载器（内存缓存 + 失败重试 3 次 + 备用封面），
/// 不用 AsyncImage——它失败不重试、列表滑动取消后常驻占位，
/// 真机推荐歌单大片蓝占位就是这么来的（封面 URL 本地实测全 200）。
/// 加载前/全失败显示渐变底 + 歌单图标。
private struct PlaylistCoverView: View {
    let playlist: Playlist
    var cornerRadius: CGFloat = 10
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [platformColor(playlist.platform).opacity(0.75),
                         platformColor(playlist.platform).opacity(0.35)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note.list")
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: playlist.id) { await load() }
    }

    private func load() async {
        for url in [playlist.coverURL, playlist.coverFallbackURL].compactMap({ $0 }) {
            if let img = await PlaylistCoverLoader.shared.image(for: url) {
                image = img
                return
            }
        }
    }
}

/// 歌单封面加载器：NSCache 内存缓存 + 磁盘缓存；候选址顺序与
/// 证书熔断共用 Components 的 coverCandidateURLs/CoverHostBreaker
/// （kwcdn 证书无效先走 kuwo.cn 直域，坏 host 熔断 30 分钟只记
/// 一次日志，不逐张重试刷屏）；失败 URL 负缓存 10 分钟；滑动
/// 取消静默停。只记失败域名，不记完整 URL 参数。
private actor PlaylistCoverLoader {
    static let shared = PlaylistCoverLoader()
    private let cache = NSCache<NSURL, UIImage>()
    private var failedUntil: [URL: Date] = [:]

    func image(for url: URL) async -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        let key = ColderDiskCache.coverKey(for: url)
        if ColderDiskCache.isEnabled,
           let data = ColderDiskCache.data(kind: .cover, key: key),
           let img = UIImage(data: data) {
            cache.setObject(img, forKey: url as NSURL)
            AppLog.debug("缓存", "歌单封面缓存命中 \(AppLog.safeURL(url))")
            return img
        }
        if let until = failedUntil[url], until > Date() { return nil }
        for candidate in coverCandidateURLs(for: url) {
            let scheme = candidate.scheme ?? "https"
            let host = candidate.host ?? "?"
            if CoverHostBreaker.isBroken(scheme: scheme, host: host) { continue }
            for attempt in 0..<2 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
                do {
                    var req = URLRequest(url: candidate)
                    req.timeoutInterval = 15
                    let (data, response) = try await URLSession.shared.data(for: req)
                    let http = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if http == 200, let img = UIImage(data: data) {
                        cache.setObject(img, forKey: url as NSURL)
                        ColderDiskCache.store(data, kind: .cover, key: key)
                        failedUntil.removeValue(forKey: url)
                        return img
                    }
                    // 只有 429/5xx 同址重试一次；其余换候选址，不刷日志。
                    if (http == 429 || http >= 500), attempt == 0 { continue }
                    AppLog.debug("封面", "歌单封面加载失败 host=\(host) http=\(http)，换候选址")
                    break
                } catch {
                    if isCoverCancelled(error) { return nil }
                    if isCoverCertError(error) {
                        if CoverHostBreaker.markCertFailed(scheme: scheme, host: host) {
                            AppLog.warn("封面", "歌单封面 host=\(host) 证书校验失败，熔断 30 分钟改走备用域名（不绕过证书校验）")
                        }
                    } else {
                        AppLog.debug("封面", "歌单封面请求失败 host=\(host)：\(error.localizedDescription)，换候选址")
                    }
                    break
                }
            }
        }
        failedUntil[url] = Date().addingTimeInterval(10 * 60)
        return nil
    }
}

// MARK: - 歌单详情（标题歌单名 + 歌曲列表，点歌播放）

struct PlaylistDetailView: View {
    @EnvironmentObject private var state: ColderState
    let playlist: Playlist
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    /// 取曲失败的真实原因（带接口+业务码），空列表时显示它。
    @State private var loadError: String?

    var body: some View {
        Group {
            if isLoading && tracks.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载歌单歌曲…")
                        .font(.custom("Kun2017-Regular", size: 14))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tracks.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(loadError ?? "歌单里暂无歌曲")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    if playlist.platform == .qishui,
                       (loadError ?? "").contains("需网页登录") {
                        // 就地补登录，成功后自动重试本歌单详情。
                        QishuiWebLoginPrompt(
                            message: "自建/私有歌单需要网页登录补全，登录后会自动重新加载") {
                            Task { await reload() }
                        }
                    } else {
                        Button { Task { await reload() } } label: {
                            Text("点一下重试")
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 歌单详情歌曲全卡片（用户 2026-12-12 定：点击进去也改成
                // 卡片式的）：3 个一排卡片网格，顶部歌单头保留。
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                        SongCardGrid {
                            ForEach(tracks) { track in
                                Button { state.play(track, queue: tracks) } label: {
                                    TrackCardView(track: track)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 20)
                        Spacer().frame(height: 96)
                    }
                }
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await reload()
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            PlaylistCoverView(playlist: playlist, cornerRadius: 14)
                .frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 6) {
                Text(playlist.name)
                    .font(.custom("Kun2017-Regular", size: 18))
                    .lineLimit(2)
                Text(headerSubtitle)
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button {
                    if let first = tracks.first {
                        state.play(first, queue: tracks)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.custom("Kun2017-Regular", size: 12))
                        Text("播放全部")
                            .font(.custom("Kun2017-Regular", size: 14))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .colderGlass(cornerRadius: 18)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if !playlist.creator.isEmpty { parts.append(playlist.creator) }
        let count = tracks.isEmpty ? playlist.trackCount : tracks.count
        if count > 0 { parts.append("\(count) 首") }
        parts.append(playlist.platform.displayName)
        return parts.joined(separator: " · ")
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        let cached = state.cachedPlaylistTracks(playlist)
        if !cached.isEmpty { tracks = cached; isLoading = false }
        tracks = await state.playlistTracks(playlist)
        loadError = ColderLoadErrors.message(platform: playlist.platform, kind: .playlistTracks) ?? state.playlistError
        isLoading = false
    }
}
