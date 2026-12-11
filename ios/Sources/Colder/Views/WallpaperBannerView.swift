import AVFoundation
import SwiftUI
import UIKit

// MARK: - 动态壁纸视频服务（只用 2K/4K/8K）
actor WallpaperService {
    static let shared = WallpaperService()
    private var cached: [WallpaperVideo] = []

    func fetchVideos(forceRefresh: Bool = false) async -> [WallpaperVideo] {
        let look = await looksetsVideos(landscape: true)
        if !look.isEmpty {
            let merged = look + Self.seedVideos(landscape: true).filter { seed in !look.contains { $0.url == seed.url } }
            cached = merged
            AppLog.info("壁纸", "宽屏池 在线\(look.count)条+种子合并共\(merged.count)条，最高 \(merged.map { max($0.width, $0.height) }.max() ?? 0)px")
            return merged
        }
        AppLog.warn("壁纸", "壁纸池拉取失败，退缓存 \(cached.count) 条")
        if !cached.isEmpty { return cached }
        AppLog.warn("壁纸", "缓存为空，用内置种子池 \(Self.seedVideos(landscape: true).count) 条兜底")
        return Self.seedVideos(landscape: true)
    }

    func fetchSplashVideos(landscape: Bool) async -> [WallpaperVideo] {
        let look = await looksetsVideos(landscape: landscape)
        AppLog.info("开幕", "\(landscape ? "横屏" : "竖屏")池 \(look.count) 条")
        if !look.isEmpty { return look }
        AppLog.warn("开幕", "拉取失败，用内置种子池兜底")
        return Self.seedVideos(landscape: landscape)
    }

    /// 内置种子池：2026-12-12 本地实测可播的直链（横屏 3840x2160、
    /// 竖屏 phone live），在线池拉取失败时兜底，横幅/开幕永不空。
    static func seedVideos(landscape: Bool) -> [WallpaperVideo] {
        let wide: [(String, Int, Int)] = [
            ("/media/dh/files/1669906255-1669906255-mitsuri-kanroji-sakura-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906247-1669906247-yelan-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906490-1669906490-tengen-uzui-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669907041-1669907041-puss-in-boots-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669905946-1669905946-viper-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906899-1669906899-obanai-iguro-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906912-1669906912-cat-robot-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906839-1669906839-forger-4k-live-wallpaper.mp4", 3840, 2160),
        ]
        let tall: [(String, Int, Int)] = [
            ("/media/dh/files/1689936883-1689936883-star-guardian-live-wallpaper-for-phone.mp4", 2160, 3840),
            ("/media/dh/files/1674102511-1674102511-silence-short-1130x2000.mp4", 2160, 3840),
            ("/media/dh/files/tn2JIcPRys-wallpaper.mp4", 2160, 3840),
        ]
        let platforms = Platform.allCases
        return (landscape ? wide : tall).enumerated().compactMap { i, item in
            guard let url = URL(string: "https://www.looksets.com" + item.0) else { return nil }
            return WallpaperVideo(url: url, posterURL: nil, title: "seed",
                                  platform: platforms[i % platforms.count],
                                  width: item.1, height: item.2, rlevel: 4)
        }
    }

    nonisolated static func pickSplashVideo(from videos: [WallpaperVideo], landscape: Bool) -> WallpaperVideo? {
        let oriented = videos.filter { v in
            v.width == 0 || (landscape ? v.width >= v.height : v.height >= v.width)
        }
        return (oriented.isEmpty ? videos : oriented).max { $0.rlevel < $1.rlevel }
    }

    /// Looksets（looksets.com）4K 动态壁纸：feed 卡片给 slug/宽高，
    /// 详情页给 /media/dh/files/*.mp4 真直链（实测 3840x2160，Range 206；
    /// preview 只有 960x540 不用）。竖屏 phone 列表里 live 条目详情同法。
    /// 只收长边 >=2560（2K/4K/8K），低于 2K 不选。
    func looksetsVideos(landscape: Bool) async -> [WallpaperVideo] {
        var slugs: [(slug: String, w: Int, h: Int, poster: String?)] = []
        if landscape {
            guard let raw = await Self.fetchText("https://www.looksets.com/api/feed?device=desktop")
            else { return [] }
            // feed 回的是 JSON（{"html":"<div class=\"card\" ... https:\/\/..."})，
            // 斜杠全转义，直接拿原文匹配 /wallpaper/ 永远匹配不到 slug，
            // 池子恒空（2026-12-12 真机日志壁纸池拉取失败退缓存 0 条根因）。
            // 先解 JSON 取 html 字段，解不出再退回反转义原文。
            let html: String
            if let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let field = obj["html"] as? String {
                html = field
            } else {
                html = raw.replacingOccurrences(of: "\\/", with: "/")
                    .replacingOccurrences(of: "\\\"", with: "\"")
            }
            var seenSlugs = Set<String>()
            for card in html.components(separatedBy: "class=\"card\"") {
                guard card.contains("data-preview"),
                      let w = Self.intAttr(card, "data-w"), let h = Self.intAttr(card, "data-h"),
                      max(w, h) >= 2560,
                      let slug = Self.firstMatch(card, #"/wallpaper/([a-z0-9-]+)"#)
                else { continue }
                guard seenSlugs.insert(slug).inserted else { continue }
                slugs.append((slug, w, h, Self.firstMatch(card, #"src="(/media/w/[^"]+\.webp)""#)))
                if slugs.count >= 24 { break }
            }
        } else {
            guard let html = await Self.fetchText("https://www.looksets.com/phone-wallpapers")
            else { return [] }
            var seen = Set<String>()
            for slug in Self.allMatches(html, #"/wallpaper/([a-z0-9-]*live[a-z0-9-]*)"#)
            where seen.insert(slug).inserted {
                slugs.append((slug, 2160, 3840, nil))
                if slugs.count >= 24 { break }
            }
            if slugs.isEmpty {
                // 竖屏 live 池空：宽屏 aspectFill 裁切铺满。
                return await looksetsVideos(landscape: true)
            }
        }
        // 详情页 6 并发拉直链，池扩到 24 条在线+种子合并去重，
        // 平台页/切歌轮换不重复同一条。
        let platforms = Platform.allCases
        let fetched = await withTaskGroup(of: (Int, WallpaperVideo?).self) { group in
            for (i, item) in slugs.enumerated() {
                group.addTask {
                    guard let detail = await Self.fetchText("https://www.looksets.com/wallpaper/\(item.slug)"),
                          let path = Self.firstMatch(detail, #"(/media/dh/files/[^"]+\.mp4)"#),
                          let url = URL(string: "https://www.looksets.com" + path)
                    else { return (i, nil) }
                    return (i, WallpaperVideo(
                        url: url, posterURL: item.poster.flatMap { URL(string: "https://www.looksets.com" + $0) }, title: item.slug,
                        platform: platforms[i % platforms.count],
                        width: item.w, height: item.h,
                        rlevel: max(item.w, item.h) >= 7680 ? 8 : (max(item.w, item.h) >= 3840 ? 4 : 3)))
                }
            }
            var out: [(Int, WallpaperVideo?)] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }.compactMap { $0.1 }
        }
        var seenURLs = Set<URL>()
        let videos = fetched.filter { seenURLs.insert($0.url).inserted }
        AppLog.info("壁纸", "在线池拉取 slug\(slugs.count)条 直链命中\(videos.count)条（去重后）")
        return videos
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://www.looksets.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                AppLog.warn("壁纸", "拉取失败 http=\(code) \(AppLog.safeURL(url))")
                return nil
            }
            AppLog.debug("壁纸", "拉取成功 字节=\(data.count) \(AppLog.safeURL(url))")
            return String(data: data, encoding: .utf8)
        } catch {
            AppLog.warn("壁纸", "拉取失败 \(error.localizedDescription) \(AppLog.safeURL(url))")
            return nil
        }
    }

    private static func intAttr(_ text: String, _ name: String) -> Int? {
        firstMatch(text, name + #"=\\"(\d+)\\""#).flatMap(Int.init)
            ?? firstMatch(text, name + #"="(\d+)""#).flatMap(Int.init)
    }

    private static func firstMatch(_ text: String, _ pattern: String) -> String? {
        allMatches(text, pattern).first
    }

    private static func allMatches(_ text: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

}

// MARK: - 循环静音视频播放器（AVPlayerLayer，播完自动回到开头）

/// 承载 AVPlayerLayer 的 UIView：layoutSubviews 里同步 layer 尺寸。
/// 旧写法在 makeUIView/updateUIView 里给 layer.frame = view.bounds，
/// TabView 分页里那时 bounds 还是零，之后没人再改，视频层一直零尺寸，
/// 横幅只剩黑底（真机截图实证）。改成 layout 时同步，尺寸一到就铺满。
final class PlayerLayerView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var loggedNonZeroBounds = false
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
        if !loggedNonZeroBounds && bounds.width > 0 && bounds.height > 0 {
            loggedNonZeroBounds = true
            AppLog.info("壁纸", "视频层 bounds 非零 \(Int(bounds.width))x\(Int(bounds.height))")
        }
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL
    /// 视频确认失败时回调（横幅退回封面图，不黑屏）。
    var onFailed: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PlayerLayerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        load(url: url, into: view, coordinator: context.coordinator)
        return view
    }

    private func load(url: URL, into view: PlayerLayerView, coordinator: Coordinator) {
        // 带 Referer/UA 请求头建 asset（CDN 防盗链时裸 AVPlayer(url:) 会被拒）；
        // 静音 + 不等缓冲攒够就播，ready 后再 play 一次确保真播放。
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://www.looksets.com/",
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            ],
        ])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false
        item.preferredForwardBufferDuration = 2
        AppLog.info("壁纸", "视频层加载 url=\(AppLog.safeURL(url)) bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
        view.playerLayer.player = player
        coordinator.player = player
        coordinator.onFailed = onFailed
        let videoURL = url
        coordinator.statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    AppLog.info("壁纸", "壁纸视频开始播放 \(AppLog.safeURL(videoURL))")
                    player.play()
                case .failed:
                    let reason = item.error.map { AppLog.scrub("\($0)") } ?? "未知错误"
                    AppLog.error("壁纸", "壁纸视频播放失败 \(AppLog.safeURL(videoURL))：\(reason)，退回封面")
                    coordinator.onFailed?()
                default:
                    break
                }
            }
        }
        coordinator.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            player.seek(to: .zero)
            player.play()
        }
        player.play()
        coordinator.currentURL = url
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak coordinator] in
            guard let coordinator, coordinator.currentURL == videoURL,
                  coordinator.player?.currentItem?.status != .readyToPlay else { return }
            AppLog.error("壁纸", "视频10秒未就绪 status=\(String(describing: coordinator.player?.currentItem?.status)) 错误=\(coordinator.player?.currentItem?.error.map { AppLog.scrub("\($0)") } ?? "无") url=\(AppLog.safeURL(videoURL))，换下一条")
            coordinator.onFailed?()
        }
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        context.coordinator.onFailed = onFailed
        if context.coordinator.currentURL != url {
            // 切歌换壁纸：新 URL 必须真的换 item，不能只对旧 player 调 play()。
            AppLog.info("壁纸", "壁纸视频切换 \(AppLog.safeURL(context.coordinator.currentURL ?? url)) -> \(AppLog.safeURL(url))")
            context.coordinator.cleanup()
            load(url: url, into: uiView, coordinator: context.coordinator)
            return
        }
        if context.coordinator.player?.timeControlStatus != .playing {
            context.coordinator.player?.play()
        }
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: Coordinator) {
        coordinator.cleanup()
    }

    final class Coordinator {
        var currentURL: URL?
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var statusObservation: NSKeyValueObservation?
        var onFailed: (() -> Void)?

        func cleanup() {
            if let observer = endObserver {
                NotificationCenter.default.removeObserver(observer)
                endObserver = nil
            }
            statusObservation?.invalidate()
            statusObservation = nil
            player?.pause()
            player = nil
            currentURL = nil
        }
    }
}

// MARK: - 视频壁纸横幅（平台切换器）
// TabView 横向分页，一页一个平台（网易 / QQ / 酷狗 / 汽水 / 波点 / 落雪共 6 页）。
// 手动滑一张就切换一个平台（调 state.selectPlatform），下面的推荐跟着换。
// 点横幅本身就进播放器页（调 state.openPlayer()）。
// 切歌时 state.wallpaperIndex +1（歌播完、或手动上一首/下一首），当前页的视频换成下一个。
struct WallpaperBannerView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var pageIndex = 0
    /// 播放失败的视频地址（退回封面图，不再重试建播放器）。
    @State private var failedVideoURLs: Set<URL> = []
    @State private var retryOffset = 0
    /// 音乐播放状态（player 是嵌套 ObservableObject，单独订阅刷新按钮图标）。
    @State private var musicPlaying = false
    @State private var lastWallpaperIndex = 0

    private var platforms: [Platform] { Platform.allCases }

    /// 当前页显示的视频：切歌时 wallpaperIndex 变化，切到下一个视频。
    private func video(for page: Int) -> WallpaperVideo? {
        guard !state.wallpapers.isEmpty else { return nil }
        for step in 0..<state.wallpapers.count {
            let v = state.wallpapers[(page + state.wallpaperIndex + retryOffset + step) % state.wallpapers.count]
            if !failedVideoURLs.contains(v.url) { return v }
        }
        return nil
    }

    var body: some View {
        TabView(selection: $pageIndex) {
            ForEach(platforms.indices, id: \.self) { idx in
                bannerPage(index: idx)
                    .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .frame(height: verticalSizeClass == .compact ? 150 : 190)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onAppear {
            pageIndex = platforms.firstIndex(of: state.currentPlatform) ?? 0
        }
        .onChange(of: pageIndex) { newIndex in
            state.selectPlatform(platforms[newIndex])
            AppLog.info("壁纸", "滑切换平台到 \(platforms[newIndex].displayName)（第 \(newIndex + 1) 页）池\(state.wallpapers.count)条 选中序号\(state.wallpapers.isEmpty ? -1 : (newIndex + state.wallpaperIndex) % state.wallpapers.count)")
        }
        .onChange(of: state.currentPlatform) { newPlatform in
            let idx = platforms.firstIndex(of: newPlatform) ?? 0
            if idx != pageIndex { pageIndex = idx }
        }
        .onChange(of: state.wallpaperIndex) { newIndex in
            // 切歌换视频：记旧/新序号和当前页换上的视频域名路径。
            if let current = video(for: pageIndex) {
                AppLog.info("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex) \(AppLog.safeURL(current.url))")
            } else {
                AppLog.debug("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex)，当前无可用视频走封面/渐变")
            }
            lastWallpaperIndex = newIndex
        }
        .onReceive(state.player.$isPlaying) { musicPlaying = $0 }
        .task {
            let videos = await WallpaperService.shared.fetchVideos()
            if !videos.isEmpty {
                var seen = Set<URL>()
                state.wallpapers = videos.filter { seen.insert($0.url).inserted }.shuffled()
                AppLog.info("壁纸", "横幅池就绪 条数=\(videos.count) 首选=\(videos.first.map { AppLog.safeURL($0.url) } ?? "无")")
            } else {
                AppLog.warn("壁纸", "壁纸列表为空，横幅走封面/渐变兜底")
            }
        }
    }

    @ViewBuilder
    private func bannerPage(index: Int) -> some View {
        let pageVideo = video(for: index)
        ZStack {
            // 底：封面图（有就显示）或渐变；视频只在当前页建播放器，
            // 盖在封面上面真播放；视频失败退回封面，横幅永不黑屏。
            if let posterURL = pageVideo?.posterURL {
                AsyncImage(url: posterURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        LinearGradient(
                            colors: wallpaperGradient(for: index),
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
                .clipped()
            } else {
                LinearGradient(
                    colors: wallpaperGradient(for: index),
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            if let pageVideo, index == pageIndex, !failedVideoURLs.contains(pageVideo.url) {
                GeometryReader { geo in
                    LoopingVideoView(url: pageVideo.url) {
                        AppLog.warn("壁纸", "壁纸视频失败换下一条 \(AppLog.safeURL(pageVideo.url)) 已失败=\(failedVideoURLs.count + 1)/\(state.wallpapers.count)")
                        failedVideoURLs.insert(pageVideo.url)
                        retryOffset += 1
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .id("\(index)-\(state.wallpaperIndex)-\(pageVideo.url.absoluteString)")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .center) {
            // 中央播放/暂停按钮：控制音乐播放/暂停（不是壁纸视频，
            // 视频保持自动播放循环）；图标跟音乐状态同步。
            // 点它只切音乐，不进播放器；点壁纸其他地方才进播放器。
            Button {
                AppLog.info("播放", "壁纸按钮\(musicPlaying ? "暂停" : "继续")音乐")
                state.player.toggle()
            } label: {
                Image(systemName: musicPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(white: 0.13))
                    .frame(width: 48, height: 48)
                    .colderGlassCircle()
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(musicPlaying ? "暂停音乐" : "播放音乐")
        }
        // 壁纸画面还是视频，只叠加正在播放的歌名+歌手（切歌跟着换）；
        // 标签/壁纸标题/平台名都不显示，没在播的歌时不显示任何字。
        .overlay(alignment: .bottomLeading) {
            if let track = state.player.currentTrack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 13))
                        .opacity(0.85)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1)
                .padding(.leading, 16)
                .padding(.bottom, 14)
                .padding(.trailing, 90)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 5) {
                ForEach(platforms.indices, id: \.self) { idx in
                    Circle()
                        .fill(idx == pageIndex ? Color.white : Color.white.opacity(0.55))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.trailing, 14)
            .padding(.bottom, 14)
        }
        .onTapGesture { state.openPlayer() }
    }

    /// 渐变兜底：第一页照确认图的蓝天粉霞，其余页各一色。
    private func wallpaperGradient(for index: Int) -> [Color] {
        let gradients: [[Color]] = [
            [Color(red: 0.49, green: 0.78, blue: 0.89),
             Color(red: 0.66, green: 0.85, blue: 0.92),
             Color(red: 0.97, green: 0.78, blue: 0.85),
             Color(red: 0.98, green: 0.66, blue: 0.75)],
            [Color(red: 0.40, green: 0.49, blue: 0.93),
             Color(red: 0.46, green: 0.29, blue: 0.64)],
            [Color(red: 0.07, green: 0.60, blue: 0.56),
             Color(red: 0.22, green: 0.94, blue: 0.49)],
            [Color(red: 0.97, green: 0.59, blue: 0.12),
             Color(red: 1.0, green: 0.82, blue: 0.0)],
            [Color(red: 0.99, green: 0.27, blue: 0.42),
             Color(red: 0.25, green: 0.37, blue: 0.98)],
            [Color(red: 0.66, green: 0.93, blue: 0.92),
             Color(red: 0.99, green: 0.84, blue: 0.89)],
        ]
        return gradients[index % gradients.count]
    }
}
