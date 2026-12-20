import SwiftUI
import UIKit

// MARK: - 静态壁纸服务（v1.0.74：视频全删，只用静态图）
// 全部表面只用 CNB 竖屏静态池（3340 张，人物优先、
// 洗牌袋逐张不重复、填满无模糊边），见 WallpaperSources。
actor WallpaperService {
    static let shared = WallpaperService()

    var supportDir: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("colder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 当前歌曲已取的播放页静态图（同歌复用，切歌换新）。
    private var playerStaticByTrack: [String: WallpaperImage] = [:]
    private var playerStaticInFlight: [String: Task<WallpaperImage?, Never>] = [:]

    /// 首页顶部横幅池：静态池全量人物优先交织洗牌，
    /// 滑切换平台、切歌换图靠序号推进，逐张不重复。
    func fetchImages() async -> [WallpaperImage] {
        let pool = await portraitPool()
        guard !pool.isEmpty else {
            AppLog.warn("壁纸", "首页顶部静态池为空，横幅走渐变兜底")
            return []
        }
        let ordered = Self.shuffledBannerPool(pool)
        AppLog.info("壁纸", "首页顶部静态池就绪 \(ordered.count)张 来源=CNB静态池 人物优先交织")
        return ordered
    }

    /// 开幕静态图：洗牌袋逐张取，每次启动换一张不重复。
    func fetchSplashImage() async -> WallpaperImage? {
        let got = await fetchPortraitStatic(excluding: [], surfaceAspect: 0.46)
        AppLog.info("开幕", got == nil
            ? "开幕静态图拿不到，渐变展示后进首页"
            : "开幕静态图已取 像素=\(got!.width)x\(got!.height) 来源=CNB静态池 全屏填满无字母")
        return got
    }

    /// 舞台控制器背景静态图：打开面板/切歌/旋转换新一张不重复。
    func fetchControllerWallpaper(landscape: Bool,
                                  excluding: Set<URL> = [],
                                  surfaceAspect: Double? = nil) async -> WallpaperImage? {
        let got = await fetchPortraitStatic(
            excluding: excluding,
            surfaceAspect: surfaceAspect ?? (landscape ? 2.17 : 0.46))
        AppLog.info("壁纸", got == nil
            ? "舞台控制器静态图拿不到，保持舞台画面"
            : "舞台控制器静态图已取 像素=\(got!.width)x\(got!.height) 来源=CNB静态池")
        return got
    }

    /// 播放页背景静态图：同歌只取一次复用，切歌换新一张不重复。
    func fetchPlayerStaticWallpaper(landscape: Bool,
                                    excluding: Set<URL> = [],
                                    trackKey: String = "",
                                    surfaceAspect: Double? = nil) async -> WallpaperImage? {
        let aspect = surfaceAspect ?? (landscape ? 2.17 : 0.46)
        if !trackKey.isEmpty {
            if let cached = playerStaticByTrack[trackKey] {
                AppLog.info("壁纸", "播放页静态图复用当前歌曲已取那张 像素=\(cached.width)x\(cached.height) 来源=CNB静态池，不重新调取")
                return cached
            }
            if let inFlight = playerStaticInFlight[trackKey] {
                return await inFlight.value
            }
            for (key, old) in playerStaticInFlight where key != trackKey {
                old.cancel()
                playerStaticInFlight[key] = nil
            }
            let task = Task {
                await self.fetchPortraitStatic(excluding: excluding, surfaceAspect: aspect)
            }
            playerStaticInFlight[trackKey] = task
            let result = await task.value
            if playerStaticInFlight[trackKey] != nil {
                playerStaticInFlight[trackKey] = nil
            }
            if let result, !task.isCancelled {
                playerStaticByTrack = [trackKey: result]
            }
            return result
        }
        return await fetchPortraitStatic(excluding: excluding, surfaceAspect: aspect)
    }
}

// MARK: - 静态壁纸横幅（平台切换器）
// TabView 横向分页，一页一个平台。手动滑一张切换一个平台
// （调 state.selectPlatform），下面的推荐跟着换。点横幅进
// 播放器页。切歌时 state.wallpaperIndex +1，当前页换下一张
// 静态图。静态图填满卡片无模糊边，失败退渐变不黑屏。
struct WallpaperBannerView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var pageIndex = 0
    @State private var musicPlaying = false
    @State private var lastWallpaperIndex = 0
    @State private var bannerWidth: CGFloat = UIScreen.main.bounds.width - 40

    /// 横幅高度：卡片按 16:9 算，静态图填满卡片不留模糊边；
    /// iPad/大宽度封顶 420，iPhone 横屏 200。
    private var bannerHeight: CGFloat {
        if verticalSizeClass == .compact { return 200 }
        return min(max(bannerWidth * 9 / 16, 140), 420)
    }

    private var platforms: [Platform] { Platform.contentPlatforms }

    /// 当前页显示的静态图：切歌 wallpaperIndex 变化换下一张。
    private func image(for page: Int) -> WallpaperImage? {
        guard !state.wallpapers.isEmpty else { return nil }
        let idx = (page + state.wallpaperIndex) % state.wallpapers.count
        return state.wallpapers[idx >= 0 ? idx : idx + state.wallpapers.count]
    }

    var body: some View {
        TabView(selection: $pageIndex) {
            ForEach(platforms.indices, id: \.self) { idx in
                bannerPage(index: idx)
                    .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .frame(height: bannerHeight)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { bannerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { bannerWidth = $0 }
            }
        )
        .onChange(of: bannerHeight) { height in
            AppLog.info("壁纸", "横幅尺寸 宽\(Int(bannerWidth.rounded())) 高\(Int(height.rounded())) 显示=静态图填满卡片")
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onAppear {
            pageIndex = platforms.firstIndex(of: state.currentPlatform) ?? 0
        }
        .onChange(of: pageIndex) { newIndex in
            state.selectPlatform(platforms[newIndex])
            let file = image(for: newIndex)?.url.lastPathComponent ?? "无"
            AppLog.info("壁纸", "滑切换平台到 \(platforms[newIndex].displayName)（第 \(newIndex + 1) 页）静态图=\(file) 池\(state.wallpapers.count)张")
            prefetchNext(afterPage: newIndex)
        }
        .onChange(of: state.currentPlatform) { newPlatform in
            let idx = platforms.firstIndex(of: newPlatform) ?? 0
            if idx != pageIndex { pageIndex = idx }
        }
        .onChange(of: state.wallpaperIndex) { newIndex in
            if let current = image(for: pageIndex) {
                AppLog.info("壁纸", "切歌换静态图 序号 \(lastWallpaperIndex)->\(newIndex) 编号=\(current.url.lastPathComponent) 来源=CNB静态池")
            } else {
                AppLog.debug("壁纸", "切歌换静态图 序号 \(lastWallpaperIndex)->\(newIndex)，当前无静态图走渐变")
            }
            lastWallpaperIndex = newIndex
            prefetchNext(afterPage: pageIndex)
        }
        .onReceive(state.player.$isPlaying) { musicPlaying = $0 }
        .task {
            let images = await WallpaperService.shared.fetchImages()
            if !images.isEmpty {
                var seen = Set<URL>()
                state.wallpapers = images.filter { seen.insert($0.url).inserted }
                AppLog.info("壁纸", "横幅静态池就绪 张数=\(state.wallpapers.count) 来源=CNB静态池")
                prefetchNext(afterPage: pageIndex)
            } else {
                AppLog.warn("壁纸", "静态图列表为空，横幅走渐变兜底")
            }
        }
    }

    /// 预取下一张静态图进图片缓存，滑页/切歌直接显示不等待。
    private func prefetchNext(afterPage page: Int) {
        guard !state.wallpapers.isEmpty else { return }
        let next = state.wallpapers[(page + state.wallpaperIndex + 1) % state.wallpapers.count]
        Task.detached(priority: .utility) {
            _ = await CoverCacheLoader.shared.image(for: next.url, maxPixel: 1280)
        }
    }

    @ViewBuilder
    private func bannerPage(index: Int) -> some View {
        let pageImage = image(for: index)
        ZStack {
            LinearGradient(
                colors: wallpaperGradient(for: index),
                startPoint: .top,
                endPoint: .bottom
            )
            if let pageImage {
                CachedCoverImage(url: pageImage.url, maxPixel: 1280,
                                 logResult: index == pageIndex, fitWhole: false)
                    .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .center) {
            Button {
                AppLog.info("播放", "壁纸按钮\(musicPlaying ? "暂停" : "继续")音乐")
                state.player.toggle()
            } label: {
                Image(systemName: musicPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 5, y: 1)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(musicPlaying ? "暂停音乐" : "播放音乐")
        }
        .overlay(alignment: .bottomLeading) {
            if let track = state.player.currentTrack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.custom("Kun2017-Regular", size: 16))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.custom("Kun2017-Regular", size: 13))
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
