import SwiftUI

/// 开幕动画（用户 2026-12-12 定：再做一个开幕动画，接入的也是动态壁纸视频；
/// 按屏幕比例选视频比例，都要 4K 或 2K）。
///
/// - 启动全屏播一条动态壁纸视频（和首页壁纸同一批源，静音自动播放、
///   resizeAspectFill 铺满不拉伸），约 2.5 秒淡出进首页，点任意处跳过。
/// - 视频没拉到/加载慢：1.5 秒还没画面就退封面图或渐变底 + colder 名字，
///   照常进首页，绝不白屏黑屏卡死。
/// - 状态栏保持隐藏；开幕播放器独立，淡出后释放，不和首页壁纸抢。
/// - 上次选用的视频地址存 UserDefaults，下次启动立即有画面；
///   同时后台刷新列表更新缓存。
struct SplashView: View {
    @EnvironmentObject private var state: ColderState
    @State private var video: WallpaperVideo?
    @State private var videoReady = false
    @State private var videoFailed = false
    @State private var dismissed = false
    @State private var opacity: Double = 1
    @State private var lettersShown = false

    private static let cacheKey = "colder.splash.videoURL"
    private static let posterKey = "colder.splash.posterURL"
    /// 缓存视频池（多条 URL JSON）+ 上次选用：每次启动换一条不同的
    /// （用户 2026-12-12 定），网络慢先用池里另一条，不卡启动。
    private static let poolKey = "colder.splash.videoPool"
    private static let lastKey = "colder.splash.lastVideoURL"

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

                if let posterURL = video?.posterURL {
                    AsyncImage(url: posterURL) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .ignoresSafeArea()
                }

                if let video, !videoFailed {
                    LoopingVideoView(url: video.url) {
                        AppLog.warn("开幕", "开幕视频播放失败，退封面/渐变")
                        videoFailed = true
                    }
                    .id(video.url)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .ignoresSafeArea()
                    .onAppear {
                        AppLog.info("开幕", "开幕视频加载 \(AppLog.safeURL(video.url)) 横屏=\(isLandscape)")
                    }
                }

                // colder 六字母逐个浮现升起叠加在开幕视频上（原生叠加层，
                // 每字间隔约0.09s、单个约0.55s、白字斜体粗体、暗影压底，
                // 不要斜线/雪粒）。开幕视频照旧每次启动轮换 Looksets。
                HStack(spacing: 1) {
                    ForEach(Array("colder".enumerated()), id: \.offset) { i, ch in
                        Text(String(ch))
                            .font(.system(size: 56, weight: .bold, design: .default).italic())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.55), radius: 6, x: 0, y: 2)
                            .opacity(lettersShown ? 1 : 0)
                            .offset(y: lettersShown ? 0 : 22)
                            .animation(.easeOut(duration: 0.55).delay(Double(i) * 0.09),
                                       value: lettersShown)
                    }
                }
                .onAppear {
                    lettersShown = true
                    AppLog.info("开幕", "colder 字母逐个浮现叠加（间隔0.09s/单个0.55s）")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                AppLog.info("开幕", "点按跳过开幕动画")
                dismiss()
            }
            .task {
                await run(isLandscape: isLandscape)
            }
        }
        // GeometryReader 默认避开安全区，geo 高度少一截，视频层底部
        // 露出渐变紫块（2026-12-12 真机截图）；整页忽略安全区，
        // 视频/poster/渐变都按全屏尺寸铺满。
        .ignoresSafeArea()
        .opacity(opacity)
        .statusBar(hidden: true)
    }

    /// 旧源缓存清理：只认 looksets.com 的视频，旧缓存里残留的
    /// 其他源 URL（播放无权限失败）一律清掉不用。
    private func purgeStaleCache() {
        let defaults = UserDefaults.standard
        for key in [Self.cacheKey, Self.lastKey] {
            if let v = defaults.string(forKey: key),
               URL(string: v)?.host?.hasSuffix("looksets.com") != true {
                defaults.removeObject(forKey: key)
                AppLog.info("开幕", "清掉旧源缓存 \(key)")
            }
        }
        if let raw = defaults.string(forKey: Self.poolKey),
           let data = raw.data(using: .utf8),
           let urls = try? JSONDecoder().decode([String].self, from: data) {
            let kept = urls.filter { URL(string: $0)?.host?.hasSuffix("looksets.com") == true }
            if kept.count != urls.count {
                AppLog.info("开幕", "缓存池清掉旧源 \(urls.count - kept.count) 条，剩 \(kept.count) 条")
                if kept.isEmpty {
                    defaults.removeObject(forKey: Self.poolKey)
                } else if let d = try? JSONEncoder().encode(kept),
                          let r = String(data: d, encoding: .utf8) {
                    defaults.set(r, forKey: Self.poolKey)
                }
            }
        }
        if let poster = defaults.string(forKey: Self.posterKey),
           URL(string: poster)?.host?.hasSuffix("looksets.com") != true {
            defaults.removeObject(forKey: Self.posterKey)
        }
    }

    private func run(isLandscape: Bool) async {
        purgeStaleCache()
        // 每次启动从缓存池里换一条与上次不同的立即出画面；
        // 池为空才退单条缓存。后台拉新池只更新缓存，不中途换画面。
        if let picked = pickFromPool() {
            video = picked
            videoReady = true
            UserDefaults.standard.set(picked.url.absoluteString, forKey: Self.lastKey)
            AppLog.info("开幕", "开幕换视频（缓存池轮换）\(AppLog.safeURL(picked.url))")
        } else if let cached = cachedVideo() {
            video = cached
            videoReady = true
            UserDefaults.standard.set(cached.url.absoluteString, forKey: Self.lastKey)
            AppLog.info("开幕", "开幕用缓存视频 \(AppLog.safeURL(cached.url))")
        }
        // 后台拉最新列表（按比例+清晰度选，见 WallpaperService），
        // 1.5 秒内回来且还没画面就换上；超时不卡启动。
        let fetchTask = Task { await WallpaperService.shared.fetchSplashVideos(landscape: isLandscape) }
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return [WallpaperVideo]()
        }
        let videos = await withTaskGroup(of: [WallpaperVideo].self) { group in
            group.addTask { await fetchTask.value }
            group.addTask { await timeoutTask.value }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        if !videos.isEmpty {
            // 新池整池缓存供下次启动轮换；本次没画面时从池里挑一条
            // 与上次不同的（比例优先），有画面不中途换。
            savePool(videos)
            let last = UserDefaults.standard.string(forKey: Self.lastKey)
            let fresh = videos.filter { $0.url.absoluteString != last }
            let picked = WallpaperService.pickSplashVideo(
                from: fresh.isEmpty ? videos : fresh, landscape: isLandscape)
            if let picked {
                saveCache(picked)
                if !videoReady {
                    video = picked
                    videoReady = true
                    UserDefaults.standard.set(picked.url.absoluteString, forKey: Self.lastKey)
                    AppLog.info("开幕", "开幕视频选用 \(AppLog.safeURL(picked.url)) 原图=\(picked.width)x\(picked.height)（匿名播放文件以日志实际分辨率为准）")
                }
            }
        } else if !videoReady {
            AppLog.warn("开幕", "开幕视频 1.5 秒内没拉到，退封面/渐变+名字")
        }
        // 总时长约 3 秒淡出进首页。
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        dismiss()
    }

    private func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        withAnimation(.easeOut(duration: 0.45)) {
            opacity = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            state.showSplash = false
        }
    }

    private func cachedVideo() -> WallpaperVideo? {
        guard let s = UserDefaults.standard.string(forKey: Self.cacheKey),
              let url = URL(string: s) else { return nil }
        let poster = UserDefaults.standard.string(forKey: Self.posterKey)
            .flatMap { URL(string: $0) }
        return WallpaperVideo(url: url, posterURL: poster, title: "",
                              platform: .netease)
    }

    /// 从缓存池随机挑一条与上次不同的；池里只剩上次那条时回 nil
    /// 走单条缓存/新拉池。
    private func pickFromPool() -> WallpaperVideo? {
        guard let raw = UserDefaults.standard.string(forKey: Self.poolKey),
              let data = raw.data(using: .utf8),
              let urls = try? JSONDecoder().decode([String].self, from: data),
              urls.count > 1 else { return nil }
        let last = UserDefaults.standard.string(forKey: Self.lastKey)
        let candidates = urls.filter { $0 != last }
        guard let pick = candidates.randomElement(),
              let url = URL(string: pick) else { return nil }
        return WallpaperVideo(url: url, posterURL: nil, title: "",
                              platform: .netease)
    }

    private func savePool(_ videos: [WallpaperVideo]) {
        let urls = videos.map { $0.url.absoluteString }
            .filter { URL(string: $0)?.host?.hasSuffix("looksets.com") == true }
        if let data = try? JSONEncoder().encode(urls),
           let raw = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(raw, forKey: Self.poolKey)
            AppLog.info("开幕", "开幕视频池已缓存 \(urls.count) 条，下次启动轮换")
        }
    }

    private func saveCache(_ video: WallpaperVideo) {
        UserDefaults.standard.set(video.url.absoluteString, forKey: Self.cacheKey)
        UserDefaults.standard.set(video.posterURL?.absoluteString, forKey: Self.posterKey)
    }
}
