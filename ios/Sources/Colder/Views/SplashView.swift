import SwiftUI

/// 开幕（v1.0.74 静态图）：不要 colder 字母，只全屏填满
/// 显示每次启动换的静态壁纸图（CNB 竖屏静态池洗牌袋
/// 逐张不重复、填满无模糊边）。图显示约 2.2 秒淡出，
/// 硬上限 6 秒不卡启动；拿不到图渐变展示；点按跳过。
struct SplashView: View {
    @EnvironmentObject private var state: ColderState
    @State private var image: WallpaperImage?
    @State private var dismissed = false
    @State private var opacity: Double = 1
    @State private var startedAt = Date()
    @State private var shownAt: Date?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.10, green: 0.12, blue: 0.22),
                             Color(red: 0.35, green: 0.20, blue: 0.38)],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()

                if let image {
                    CachedCoverImage(url: image.url, maxPixel: 1600,
                                     logResult: true, fitWhole: false)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .ignoresSafeArea()
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                AppLog.info("开幕", "点按跳过开幕")
                dismiss(reason: "点按跳过")
            }
            .task { await run() }
        }
        .ignoresSafeArea()
        .opacity(opacity)
        .statusBar(hidden: true)
    }

    private func run() async {
        startedAt = Date()
        AppLog.info("开幕", "开幕静态图开始 来源=CNB静态池")
        let picked = await WallpaperService.shared.fetchSplashImage()
        if let picked, !dismissed {
            withAnimation(.easeInOut(duration: 0.35)) { image = picked }
            shownAt = Date()
            let elapsed = Date().timeIntervalSince(startedAt)
            AppLog.info("开幕", "开幕静态图已显示（启动后\(String(format: "%.1f", elapsed))秒）像素=\(picked.width)x\(picked.height) 全屏填满无字母")
        }
        while !dismissed {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let elapsed = Date().timeIntervalSince(startedAt)
            if let shownAt, Date().timeIntervalSince(shownAt) >= 2.2 {
                dismiss(reason: "静态图展示满2.2秒")
                break
            }
            if image == nil, elapsed >= 2.5 {
                dismiss(reason: "2.5秒没拿到静态图")
                break
            }
            if elapsed >= 6.0 {
                dismiss(reason: "硬上限6秒")
                break
            }
        }
    }

    private func dismiss(reason: String) {
        guard !dismissed else { return }
        dismissed = true
        let elapsed = Date().timeIntervalSince(startedAt)
        AppLog.info("开幕", "开幕淡出进首页 原因=\(reason) 总时长=\(String(format: "%.1f", elapsed))秒 静态图已显示=\(image != nil)")
        withAnimation(.easeOut(duration: 0.45)) {
            opacity = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            state.showSplash = false
        }
    }
}
