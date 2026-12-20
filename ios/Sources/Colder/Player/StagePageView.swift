import SwiftUI

/// 单独舞台页（用户 2026-12-12 定：像 lizikun 那样，照搬 lizikun
/// StageView / StagePickerView / StageSettingsView / StageFloatPanel
/// 那套布局，只适配 colder 接口：PlaybackStore、10 个舞台、状态栏隐藏）。
///
/// - 全屏舞台特效画面（StageWebView 复用播放页同一个 bridge，歌词跟着走，
///   两处选舞台状态同步）。
/// - 顶行：左返回圆钮；中间播放胶囊（封面+歌名/歌手+上一首/播放暂停/
///   下一首+进度）；右两个单独圆钮——齿轮（舞台控制器，调当前舞台参数）
///   和九宫格（选舞台特效）。两个面板互斥，点外面收起，再点按钮收起。
/// - 横屏顶行照 lizikun：返回胶囊贴左、播放胶囊居中、设置/形态胶囊贴右。
/// - 左下角当前歌词小行 + 歌手名（照 lizikun）。
/// - HUD 默认保持可见，闲置 8 秒才藏（旧 2.6 秒藏太快、真机看不见），点屏唤醒；面板开着不藏。顶行/左下歌词带深色实底玻璃，浅色舞台（504 白底）也读得清。
/// - 返回回播放页，歌不停。
struct StagePageView: View {
    @ObservedObject var engine: PlaybackStore
    @ObservedObject var bridge: StageBridge
    @Binding var stageEnabled: Bool
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var modStore = ModStore.shared

    @State private var showPicker = false
    @State private var showSettings = false
    @State private var hudVisible = true
    @State private var hudTask: Task<Void, Never>?
    @State private var isDraggingProgress = false
    @State private var dragProgress: Double = 0
    /// 控制器壁纸（用户定：控制器里面的壁纸调取哲风壁纸）：
    /// 打开齿轮控制器/选舞台面板时全屏垫哲风动态壁纸（静音），
    /// 切歌/旋转换新一条不重复；哲风失败才兜底（日志如实记）。
    @State private var controllerWallpaper: WallpaperVideo?
    @State private var usedControllerWallpapers: Set<URL> = []

    private func closePanels() {
        showPicker = false
        showSettings = false
    }

    private func togglePicker() {
        wakeHUD()
        showSettings = false
        showPicker.toggle()
    }

    private func toggleSettings() {
        wakeHUD()
        showPicker = false
        showSettings.toggle()
    }

    private func wakeHUD() {
        hudVisible = true
        hudTask?.cancel()
        hudTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            if !showPicker && !showSettings {
                hudVisible = false
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                if stageEnabled && !modStore.stageModId.isEmpty {
                    ModStageView(modId: modStore.stageModId)
                        .ignoresSafeArea()
                } else if stageEnabled && !bridge.currentForm.isClassic {
                    StageWebView(bridge: bridge)
                        .ignoresSafeArea()
                }

                if !hudVisible {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { wakeHUD() }
                }

                if showPicker || showSettings {
                    if let controllerWallpaper {
                        // 全屏填满无模糊边：海报与视频都填满。
                        if let posterURL = controllerWallpaper.posterURL {
                            CachedCoverImage(url: posterURL, maxPixel: 1280,
                                             fitWhole: false)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }
                        LoopingVideoView(url: controllerWallpaper.url, onFailed: {
                            AppLog.warn("壁纸", "控制器哲风壁纸播放失败，换下一条")
                            usedControllerWallpapers.insert(controllerWallpaper.url)
                            loadControllerWallpaper(landscape: isLandscape, surfaceAspect: Double(geo.size.width / max(geo.size.height, 1)))
                        }, fillCard: true)
                        .id(controllerWallpaper.url)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        Color.black.opacity(0.45).ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { closePanels() }
                }

                VStack(spacing: 0) {
                    if hudVisible {
                        topRow(geo: geo, isLandscape: isLandscape)
                    }
                    Spacer()
                    // 504 气泡本身就是歌词，左下再显示一遍重复且白底看不见，
                    // 504 时隐藏左下歌词（其余舞台保留深色底可读版）。
                    if hudVisible && bridge.currentForm.formId != "504" {
                        bottomCaption(geo: geo)
                        Spacer().frame(height: geo.size.height * 0.18)
                    }
                }
                .ignoresSafeArea()
            }
            .overlay(alignment: .topTrailing) {
                if showPicker || showSettings {
                    floatingPanel(geo: geo, isLandscape: isLandscape)
                }
            }
            .animation(.easeOut(duration: 0.18), value: showPicker)
            .animation(.easeOut(duration: 0.18), value: showSettings)
            .animation(.easeOut(duration: 0.25), value: hudVisible)
            .onChange(of: showSettings) { open in
                if open { loadControllerWallpaper(landscape: isLandscape, surfaceAspect: Double(geo.size.width / max(geo.size.height, 1))) }
            }
            .onChange(of: showPicker) { open in
                if open { loadControllerWallpaper(landscape: isLandscape, surfaceAspect: Double(geo.size.width / max(geo.size.height, 1))) }
            }
            .onChange(of: engine.currentTrack?.id) { _ in
                if showSettings || showPicker {
                    loadControllerWallpaper(landscape: isLandscape, surfaceAspect: Double(geo.size.width / max(geo.size.height, 1)))
                }
            }
            .onChange(of: isLandscape) { landscape in
                if showSettings || showPicker {
                    loadControllerWallpaper(landscape: landscape, surfaceAspect: Double(geo.size.width / max(geo.size.height, 1)))
                }
            }
        }
        .background(Color.black)
        .navigationBarHidden(true)
        .statusBar(hidden: true)
        .onAppear {
            AppLog.info("舞台", "进入舞台页：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）")
            wakeHUD()
        }
        .onDisappear {
            AppLog.info("舞台", "离开舞台页回播放页")
            hudTask?.cancel()
        }
        .onChange(of: showPicker) { _ in wakeHUD() }
        .onChange(of: showSettings) { _ in wakeHUD() }
    }

    /// 打开控制器/切歌/旋转时换一条新的哲风壁纸（按设备型号
    /// 屏幕像素与横竖屏适配选规格，静音不引入第二个音频）。
    private func loadControllerWallpaper(landscape: Bool, surfaceAspect: Double) {
        Task { @MainActor in
            let picked = await WallpaperService.shared.fetchControllerWallpaper(
                landscape: landscape, excluding: usedControllerWallpapers,
                surfaceAspect: surfaceAspect)
            if let picked {
                usedControllerWallpapers.insert(picked.url)
                if usedControllerWallpapers.count > 24 { usedControllerWallpapers = [picked.url] }
                controllerWallpaper = picked
                AppLog.info("壁纸", "控制器壁纸已换 来源=\(picked.url.host ?? "-") 分辨率=\(picked.width)x\(picked.height) 横屏=\(landscape)")
            } else {
                AppLog.warn("壁纸", "控制器壁纸哲风与兜底都拿不到，保持舞台画面")
            }
        }
    }

    // MARK: - 浮层（九宫格选舞台 / 齿轮调节，同一外壳，互斥）

    @ViewBuilder
    private func floatingPanel(geo: GeometryProxy, isLandscape: Bool) -> some View {
        let panelTop: CGFloat = isLandscape ? 72 : 118
        let horizontalSpace = geo.size.width - 32
        Group {
            if showPicker {
                pickerPanel
                    .frame(width: min(420, horizontalSpace))
                    .frame(maxHeight: min(geo.size.height * 0.58, 520))
            } else {
                StageSettingsPanel(bridge: bridge) { closePanels() }
                    .frame(width: min(340, horizontalSpace))
                    .frame(maxHeight: min(geo.size.height * (isLandscape ? 0.8 : 0.62), 560))
            }
        }
        .transition(.scale(scale: 0.98, anchor: .topTrailing).combined(with: .opacity))
        .padding(.top, panelTop)
        .padding(.trailing, 16)
    }

    /// 选舞台特效浮层：两列网格，10 个舞台 + 关闭舞台，当前高亮打勾，
    /// 点一个立即切换并收起（照 lizikun StagePickerView）。
    private var pickerPanel: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)],
                spacing: 2
            ) {
                ForEach(StageCatalog.all) { form in
                    let isCurrent = form.isClassic
                        ? !stageEnabled
                        : (stageEnabled && modStore.stageModId.isEmpty && bridge.currentForm.formId == form.formId)
                    Button {
                        AppLog.info("舞台", "舞台页选择舞台：\(form.name)（\(form.formId)）")
                        closePanels()
                        if form.isClassic {
                            stageEnabled = false
                            modStore.stageModId = ""
                            dismiss()
                        } else {
                            stageEnabled = true
                            modStore.stageModId = ""
                            bridge.load(form: form)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(form.name)
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(isCurrent ? .white : .white.opacity(0.78))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.custom("Kun2017-Regular", size: 13))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(height: 44)
                        .padding(.horizontal, 9)
                        .background(
                            isCurrent ? Color.white.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 9)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(form.name + (isCurrent ? "，当前舞台" : ""))
                }
                ForEach(modStore.stageMods) { mod in
                    let isCurrent = stageEnabled && modStore.stageModId == mod.id
                    Button {
                        AppLog.info("模组", "舞台页选择模组舞台：\(mod.manifest.name)（\(mod.id)）")
                        closePanels()
                        stageEnabled = true
                        modStore.stageModId = mod.id
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "puzzlepiece.extension")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.purple)
                            Text(mod.manifest.name)
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(isCurrent ? .white : .white.opacity(0.78))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.custom("Kun2017-Regular", size: 13))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(height: 44)
                        .padding(.horizontal, 9)
                        .background(
                            isCurrent ? Color.white.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 9)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mod.manifest.name + (isCurrent ? "，当前舞台" : ""))
                }
            }
            .padding(8)
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.08).opacity(0.85))
            }
        )
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 26, x: 0, y: 12)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - 顶行

    @ViewBuilder
    private func topRow(geo: GeometryProxy, isLandscape: Bool) -> some View {
        if isLandscape {
            landscapeTopRow(geo: geo)
        } else {
            portraitTopRow(geo: geo)
        }
    }

    private func circleButton(systemName: String, label: String,
                              weight: Font.Weight = .medium,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.black.opacity(0.72), in: Circle())
                .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
        }
        .accessibilityLabel(label)
    }

    /// 竖屏顶行：返回圆钮 + 紧凑播放胶囊填中间 + 齿轮 + 九宫格。
    private func portraitTopRow(geo: GeometryProxy) -> some View {
        HStack(spacing: 10) {
            circleButton(systemName: "chevron.left", label: "返回播放页", weight: .semibold) {
                dismiss()
            }
            playerCapsule(width: nil, compact: true)
                .frame(maxWidth: .infinity)
            circleButton(systemName: "gearshape", label: "舞台控制器") {
                toggleSettings()
            }
            circleButton(systemName: "square.grid.2x2", label: "选择舞台特效") {
                togglePicker()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 52)
    }

    /// 横屏顶行：返回胶囊贴左、播放胶囊居中、设置/形态胶囊贴右。
    private func landscapeTopRow(geo: GeometryProxy) -> some View {
        ZStack {
            playerCapsule(width: min(360, geo.size.width * 0.42), compact: false)
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.custom("Kun2017-Regular", size: 14))
                        Text("返回")
                            .font(.custom("Kun2017-Regular", size: 14))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 76, height: 40)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
                }
                .accessibilityLabel("返回播放页")
                Spacer(minLength: 0)
                Button { toggleSettings() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gearshape")
                            .font(.custom("Kun2017-Regular", size: 14))
                        Text("设置")
                            .font(.custom("Kun2017-Regular", size: 14))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 84, height: 40)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
                }
                .accessibilityLabel("舞台控制器")
                Button { togglePicker() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.grid.2x2")
                            .font(.custom("Kun2017-Regular", size: 14))
                        Text("形态")
                            .font(.custom("Kun2017-Regular", size: 14))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 84, height: 40)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
                    .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 1))
                }
                .accessibilityLabel("选择舞台特效")
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 20)
    }

    // MARK: - 播放胶囊

    private func playerCapsule(width: CGFloat?, compact: Bool) -> some View {
        let track = engine.currentTrack
        return HStack(spacing: compact ? 8 : 10) {
            if let track {
                CoverImageView(track: track, cornerRadius: 10)
                    .frame(width: compact ? 36 : 44, height: compact ? 36 : 44)
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.white.opacity(0.15))
                    .frame(width: compact ? 36 : 44, height: compact ? 36 : 44)
                    .overlay(Image(systemName: "music.note").foregroundStyle(.white.opacity(0.7)))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track?.title ?? "未播放")
                            .font(.custom("Kun2017-Regular", size: compact ? 14 : 15))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(track?.artist.isEmpty == false ? track!.artist : "—")
                            .font(.custom("Kun2017-Regular", size: compact ? 11 : 12))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    .frame(minWidth: 20, alignment: .leading)
                    Spacer(minLength: 6)
                    transportButton(systemName: "backward.fill", label: "上一首") { engine.previous() }
                    Button {
                        wakeHUD()
                        engine.toggle()
                    } label: {
                        Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                            .font(.custom("Kun2017-Regular", size: compact ? 18 : 20))
                            .foregroundStyle(.white)
                            .frame(width: compact ? 32 : 36, height: compact ? 32 : 36)
                    }
                    .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
                    .disabled(track == nil)
                    transportButton(systemName: "forward.fill", label: "下一首") { engine.next() }
                }
                if compact {
                    progressScrubber()
                } else {
                    HStack(spacing: 6) {
                        Text(formatTime(sliderValue))
                            .font(.custom("Kun2017-Regular", size: 11))
                            .foregroundStyle(.white.opacity(0.85))
                            .monospacedDigit()
                        progressScrubber()
                        Text(formatTime(engine.duration))
                            .font(.custom("Kun2017-Regular", size: 11))
                            .foregroundStyle(.white.opacity(0.85))
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 20))
        .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 3)
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.28), lineWidth: 1))
        .frame(width: width)
    }

    private func transportButton(systemName: String, label: String,
                                 action: @escaping () -> Void) -> some View {
        Button {
            wakeHUD()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.custom("Kun2017-Regular", size: 16))
                .foregroundStyle(.white)
                .frame(width: 30, height: 32)
        }
        .accessibilityLabel(label)
        .disabled(engine.currentTrack == nil)
    }

    private var sliderValue: Double {
        isDraggingProgress ? dragProgress : engine.currentTime
    }

    private func progressScrubber() -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let ratio = engine.duration > 0 ? sliderValue / max(engine.duration, 1) : 0
            let clamped = min(1, max(0, ratio))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.35)).frame(height: 3)
                Capsule().fill(.white).frame(width: max(0, width * clamped), height: 3)
                Circle()
                    .fill(.white)
                    .frame(width: 10, height: 10)
                    .offset(x: max(0, min(width - 10, width * clamped - 5)))
            }
            .frame(height: 16)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard engine.duration > 0 else { return }
                        if !isDraggingProgress {
                            isDraggingProgress = true
                            dragProgress = engine.currentTime
                        }
                        let r = min(1, max(0, value.location.x / max(width, 1)))
                        dragProgress = r * engine.duration
                        wakeHUD()
                    }
                    .onEnded { _ in
                        guard isDraggingProgress else { return }
                        isDraggingProgress = false
                        engine.seek(to: dragProgress)
                        wakeHUD()
                    }
            )
            .disabled(engine.duration <= 0)
            .accessibilityLabel("播放进度")
        }
        .frame(height: 16)
    }

    // MARK: - 左下角歌词小行 + 歌手

    private func bottomCaption(geo: GeometryProxy) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(currentLyricText)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.6), radius: 4, x: 0, y: 1)
                Rectangle()
                    .fill(LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: 46, height: 1)
                Text(engine.currentTrack?.artist.isEmpty == false ? engine.currentTrack!.artist : "—")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 2)
            .frame(maxWidth: geo.size.width * 0.62, alignment: .leading)
            Spacer()
        }
        .padding(.leading, 20)
        .padding(.trailing, 20)
    }

    private var currentLyricText: String {
        if engine.currentLyricIndex >= 0,
           engine.lyrics.indices.contains(engine.currentLyricIndex) {
            let text = engine.lyrics[engine.currentLyricIndex].text
            if !text.isEmpty { return text }
        }
        return engine.currentTrack?.title ?? "未播放"
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
