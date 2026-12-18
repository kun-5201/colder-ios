import SwiftUI

/// 开幕动画（用户 2026-12-12 定：不要 colder 字母，只全屏播
/// 每次启动换的动态壁纸视频；2026-12-18 报「启动页视频一直
/// 显示不出来」后重修）。
///
/// 旧版显示不出来的根源（代码+实测）：
/// - 缓存池只存原片 URL（24–58MB 4K），预览片/海报的 CNB
///   地址被 isWallpaperHost 过滤丢掉，开幕直接流原片，3 秒
///   淡出前首帧还没到；海报恒 nil，只剩渐变。
/// - 没缓存时等池子只有 1.5 秒，而 CNB 清单联网实测拉取
///   4.5 秒，预算内恒拿不到视频。
/// - videoReady 选池时就置 true，视频层透明盖住渐变，
///   看起来就是一直没画面。
///
/// 新版：缓存池存完整条目（预览片+海报+尺寸），启动立即
/// 海报先显示、预览片就绪淡入；时长从视频真正开始播算起
/// 约 2.2 秒淡出，硬上限 6 秒绝不卡启动；视频失败海报
/// 完整显示不黑屏；点按跳过保留；每一步记日志。
struct SplashView: View {
    @EnvironmentObject private var state: ColderState
    @State private var video: WallpaperVideo?
    @State private var videoReady = false
    @State private var videoFailed = false
    @State private var dismissed = false
    @State private var opacity: Double = 1
    @State private var startedAt = Date()
    @State private var readyAt: Date?
    @State private var triedAlternate = false

    /// 缓存池 v2：完整条目 JSON（预览片+海报+原图尺寸）。
    private static let poolKey = "colder.splash.poolV2"
    private static let lastKey = "colder.splash.lastVideoURL"
    /// 轮换袋（用户 2026-12-18 定每次启动换一个视频）：
    /// 池子打乱成袋逐个播，播完一轮再重新打乱；记住上次
    /// 播的，袋首与上次相同就换位，绝不连续重复。
    private static let bagKey = "colder.splash.bag"

    private struct SplashEntry: Codable {
        var url: String
        var preview: String?
        var poster: String?
        var width: Int
        var height: Int
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.10, green: 0.12, blue: 0.22),
                             Color(red: 0.35, green: 0.20, blue: 0.38)],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()

                // 海报先显示（全屏填满无模糊边），
                // 视频就绪淡入盖住；视频失败海报就是开幕画面。
                if let posterURL = video?.posterURL {
                    CachedCoverImage(url: posterURL, maxPixel: 1280,
                                     logResult: true, fitWhole: false)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .ignoresSafeArea()
                }

                if let video, !videoFailed {
                    LoopingVideoView(url: playURL(for: video), onFailed: {
                        let elapsed = Date().timeIntervalSince(startedAt)
                        AppLog.warn("开幕", "开幕视频播放失败（启动后\(String(format: "%.1f", elapsed))秒），退海报完整显示 \(AppLog.safeURL(playURL(for: video)))")
                        videoFailed = true
                        tryAlternate()
                    }, onReady: {
                        if readyAt == nil {
                            readyAt = Date()
                            let elapsed = Date().timeIntervalSince(startedAt)
                            AppLog.info("开幕", "开幕视频开始播放（启动后\(String(format: "%.1f", elapsed))秒）\(AppLog.safeURL(playURL(for: video)))")
                        }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            videoReady = true
                        }
                    }, fillCard: true)
                    .opacity(videoReady ? 1 : 0)
                    .id(playURL(for: video))
                    .frame(width: geo.size.width, height: geo.size.height)
                    .ignoresSafeArea()
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                AppLog.info("开幕", "点按跳过开幕动画")
                dismiss(reason: "点按跳过")
            }
            .task {
                await run(isLandscape: isLandscape,
                          surfaceAspect: Double(geo.size.width / max(geo.size.height, 1)))
            }
        }
        .ignoresSafeArea()
        .opacity(opacity)
        .statusBar(hidden: true)
    }

    static func isWallpaperHost(_ host: String?) -> Bool {
        host?.hasSuffix("looksets.com") == true
            || host?.hasSuffix("haowallpaper.com") == true
            || host?.hasSuffix("moewalls.com") == true
            || host?.hasSuffix("mylivewallpapers.com") == true
            || host?.hasSuffix("cnb.cool") == true
    }

    private func run(isLandscape: Bool, surfaceAspect: Double) async {
        startedAt = Date()
        AppLog.info("开幕", "启动页开始 横屏=\(isLandscape) 表面比例=\(String(format: "%.3f", surfaceAspect))")
        // 1) 缓存池立即出画面：换一条与上次不同的，海报先显。
        if let picked = pickFromPool() {
            setVideo(picked, source: "缓存池轮换")
        } else {
            AppLog.info("开幕", "缓存池为空，等待拉池（上限4秒）")
        }
        // 2) 后台拉新池更新缓存；本次还没视频时拉到就换上。
        let fetchTask = Task {
            await WallpaperService.shared.fetchSplashVideos(
                landscape: isLandscape, surfaceAspect: surfaceAspect)
        }
        Task { @MainActor in
            let videos = await fetchTask.value
            guard !videos.isEmpty else {
                AppLog.warn("开幕", "拉池为空（全源失败），本次靠缓存/海报/渐变")
                return
            }
            savePool(videos)
            if video == nil, !dismissed {
                let last = UserDefaults.standard.string(forKey: Self.lastKey)
                let fresh = videos.filter { $0.url.absoluteString != last }
                if let picked = WallpaperService.pickSplashVideo(
                    from: fresh.isEmpty ? videos : fresh,
                    landscape: isLandscape, surfaceAspect: surfaceAspect) {
                    setVideo(picked, source: "新拉池选用")
                }
            }
        }
        // 3) 淡出时机：视频真正开始播后约 2.2 秒；没视频/
        // 失败时至少展示海报约 2.5 秒；硬上限 6 秒不卡启动。
        while !dismissed {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let elapsed = Date().timeIntervalSince(startedAt)
            if let readyAt, Date().timeIntervalSince(readyAt) >= 2.2 {
                dismiss(reason: "视频播满2.2秒")
                break
            }
            if videoFailed, elapsed >= 2.5 {
                dismiss(reason: "视频失败海报展示满2.5秒")
                break
            }
            if video == nil, elapsed >= 4.0 {
                dismiss(reason: "4秒没拉到视频")
                break
            }
            if elapsed >= 6.0 {
                dismiss(reason: "硬上限6秒")
                break
            }
        }
    }

    private func setVideo(_ picked: WallpaperVideo, source: String) {
        video = picked
        videoReady = false
        videoFailed = false
        readyAt = nil
        UserDefaults.standard.set(picked.url.absoluteString, forKey: Self.lastKey)
        let local = localCacheFile(for: picked)
        let localHit = local.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        AppLog.info("开幕", "开幕视频选用（\(source)）原图=\(picked.width)x\(picked.height) 预览片=\(picked.previewURL.map { AppLog.safeURL($0) } ?? "无（播原片）") 海报=\(picked.posterURL != nil ? "有" : "无") 本地缓存=\(localHit ? "命中秒开" : "未命中走加速直链")")
        prefetchNext()
    }

    // MARK: - 本地视频缓存 + 预取下一条（加速秒开）

    private func splashCacheDir() -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("colder/splash-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func localCacheFile(for video: WallpaperVideo) -> URL? {
        guard let preview = video.previewURL, let dir = splashCacheDir() else { return nil }
        let name = preview.pathComponents.suffix(2).joined(separator: "-")
            .replacingOccurrences(of: "/", with: "-")
        return dir.appendingPathComponent(name)
    }

    /// 播放地址：本地已下载缓存优先（冷启动秒开），否则
    /// CNB 加速直链流式播放。
    private func playURL(for video: WallpaperVideo) -> URL {
        if let local = localCacheFile(for: video),
           FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        return video.previewURL ?? video.url
    }

    /// 预取轮换袋下一条到本地缓存，下次冷启动秒开；
    /// 缓存最多留 8 条，超了删最旧。
    private func prefetchNext() {
        let entries = loadPool()
        let bag = UserDefaults.standard.stringArray(forKey: Self.bagKey) ?? []
        guard let nextURL = bag.first,
              let entry = entries.first(where: { $0.url == nextURL }),
              let preview = entry.preview.flatMap({ URL(string: $0) })
        else { return }
        let probe = WallpaperVideo(url: URL(string: entry.url) ?? preview,
                                   previewURL: preview, title: "",
                                   platform: .netease)
        guard let dest = localCacheFile(for: probe),
              !FileManager.default.fileExists(atPath: dest.path) else { return }
        Task.detached(priority: .utility) {
            var req = URLRequest(url: preview, timeoutInterval: 60)
            guard let (tmp, resp) = try? await URLSession.shared.download(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else {
                AppLog.warn("开幕", "预取下一条开幕视频失败，下次启动走加速直链")
                return
            }
            let tmpBytes = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
            guard tmpBytes > 100_000, tmpBytes < 30_000_000 else {
                AppLog.warn("开幕", "预取开幕视频大小异常 \(tmpBytes / 1024)KB，丢弃不落缓存")
                return
            }
            try? FileManager.default.removeItem(at: dest)
            guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else { return }
            let bytes = (try? FileManager.default.attributesOfItem(
                atPath: dest.path)[.size] as? Int) ?? 0
            AppLog.info("开幕", "预取下一条开幕视频完成 大小=\(bytes / 1024)KB，下次冷启动本地秒开")
            //  prune: keep newest 8
            if let dir = dest.deletingLastPathComponent() as URL?,
               let files = try? FileManager.default.contentsOfDirectory(
                   at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
               files.count > 8 {
                let sorted = files.sorted {
                    let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    return d0 < d1
                }
                for f in sorted.prefix(files.count - 8) {
                    try? FileManager.default.removeItem(at: f)
                }
            }
        }
    }

    /// 首选视频失败时从缓存池换一条再试一次（只换一次，
    /// 不无限重试卡启动）；换不到就海报展示到淡出。
    private func tryAlternate() {
        guard !triedAlternate, !dismissed else { return }
        triedAlternate = true
        if let alt = pickFromPool(excluding: video?.url) {
            AppLog.info("开幕", "开幕视频换一条重试")
            setVideo(alt, source: "失败换条")
        } else {
            AppLog.warn("开幕", "无可换条目，海报完整显示到淡出")
        }
    }

    private func dismiss(reason: String) {
        guard !dismissed else { return }
        dismissed = true
        let elapsed = Date().timeIntervalSince(startedAt)
        AppLog.info("开幕", "开幕淡出进首页 原因=\(reason) 总时长=\(String(format: "%.1f", elapsed))秒 视频就绪=\(readyAt != nil)")
        withAnimation(.easeOut(duration: 0.45)) {
            opacity = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            state.showSplash = false
        }
    }

    private func loadPool() -> [SplashEntry] {
        guard let raw = UserDefaults.standard.string(forKey: Self.poolKey),
              let data = raw.data(using: .utf8),
              let entries = try? JSONDecoder().decode([SplashEntry].self, from: data)
        else { return [] }
        return entries.filter {
            Self.isWallpaperHost(URL(string: $0.preview ?? $0.url)?.host)
        }
    }

    /// 轮换袋挑一条：袋子打乱逐个播，播完一轮重新打乱；
    /// 袋首与上次相同换位防连续重复。只选带预览片或海报的
    /// 条目（只有原片没预览没海报流原片必迟到，不选）。
    private func pickFromPool(excluding: URL? = nil) -> WallpaperVideo? {
        let entries = loadPool().filter { $0.preview != nil || $0.poster != nil }
        guard !entries.isEmpty else { return nil }
        let byURL = Dictionary(entries.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first }) // 池里重复 URL 不能崩（闪退加固）
        var bag = (UserDefaults.standard.stringArray(forKey: Self.bagKey) ?? [])
            .filter { byURL[$0] != nil }
        if bag.isEmpty {
            // 轮换优先 4K 加速池条目（CNB 直链），池不足才全池。
            let accelerated = entries.filter {
                $0.preview?.contains("wallpaper-splash-v1") == true
            }
            let source = accelerated.count >= 6 ? accelerated : entries
            bag = source.map { $0.url }.shuffled()
            AppLog.info("开幕", "轮换袋重新打乱 池=\(source.count)条\(accelerated.count >= 6 ? "（4K加速池）" : "")")
        }
        let last = UserDefaults.standard.string(forKey: Self.lastKey)
        // 袋首是上次播的且还有别的，换到袋尾防连续重复。
        if bag.count > 1, bag.first == last {
            bag.append(bag.removeFirst())
        }
        var pickURL: String?
        while !bag.isEmpty {
            let candidate = bag.removeFirst()
            if URL(string: candidate) == excluding { continue }
            pickURL = candidate
            break
        }
        UserDefaults.standard.set(bag, forKey: Self.bagKey)
        AppLog.info("开幕", "轮换袋剩余 \(bag.count)条（播完重新打乱，不连续重复）")
        guard let pickURL, let pick = byURL[pickURL],
              let url = URL(string: pick.url) else { return nil }
        return WallpaperVideo(
            url: url,
            posterURL: pick.poster.flatMap { URL(string: $0) },
            previewURL: pick.preview.flatMap { URL(string: $0) },
            title: "", platform: .netease,
            width: pick.width, height: pick.height)
    }

    private func savePool(_ videos: [WallpaperVideo]) {
        let entries = videos.compactMap { v -> SplashEntry? in
            guard Self.isWallpaperHost((v.previewURL ?? v.url).host) else { return nil }
            return SplashEntry(
                url: v.url.absoluteString,
                preview: v.previewURL?.absoluteString,
                poster: v.posterURL?.absoluteString,
                width: v.width, height: v.height)
        }
        var seen = Set<String>()
        let deduped = entries.filter { seen.insert($0.url).inserted }
        if let data = try? JSONEncoder().encode(Array(deduped.prefix(120))),
           let raw = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(raw, forKey: Self.poolKey)
            AppLog.info("开幕", "开幕视频池已缓存 \(deduped.count) 条完整条目（预览片+海报），下次启动轮换")
        }
    }
}
