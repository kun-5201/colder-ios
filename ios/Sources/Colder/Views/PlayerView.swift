import SwiftUI

/// 播放页（Lizi 播放器布局移植，colder 版）：
/// 顶栏（关闭 + 舞台 + 队列）→ 3D 封面流 → 歌名（点按开队列）→ 歌词区
/// （队列面板只盖住歌词区）→ 歌手/平台/音质 → 底部控制坞
/// （进度条 + 两端时间 → 随机/上一曲/播放暂停/下一曲/循环 → 音量）。
/// 舞台在封面/歌词背后（StageView），可切换、可关闭，默认开第一个舞台；
/// 歌词跟着舞台走（StageBridge 订阅 engine 的歌词/行变/播放状态）。
/// 竖屏横屏都支持（横屏左封面右歌词控制）；顶栏舞台名选特效、齿轮调当前舞台参数，两个单独入口。
struct PlayerView: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        PlayerContentView(engine: state.player)
    }
}

/// 播放页本体（直接观察 PlayerEngine，引擎状态变化才推得动界面）。
private struct PlayerContentView: View {
    @ObservedObject var engine: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    @StateObject private var bridge = StageBridge()
    @State private var showQueue = false
    @State private var showStagePicker = false
    @State private var showStageSettings = false
    @State private var stageEnabled = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    private var track: Track? { engine.currentTrack }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let isLandscape = width > geo.size.height
            let itemSize = isLandscape ? min(200, geo.size.height * 0.42) : min(228, width * 0.54)
            ZStack(alignment: .topLeading) {
                // 背景：舞台开时是舞台画面，关时是深色渐变。
                if stageEnabled {
                    StageView(bridge: bridge)
                } else {
                    LinearGradient(
                        colors: [Color(red: 0.12, green: 0.12, blue: 0.18),
                                 Color(red: 0.05, green: 0.05, blue: 0.08)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .ignoresSafeArea()
                }

                // 顶部/底部压暗渐变：舞台只做背景，顶栏和底部控制区落在
                // 干净区域上，不和舞台元素混在一起。
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.45), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 110)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 300)
                }
                .allowsHitTesting(false)

                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 16)
                        .padding(.top, isLandscape ? 6 : 12)

                    if isLandscape {
                        landscapeContent(width: width, height: geo.size.height, itemSize: itemSize)
                    } else {
                    CoverFlowView(engine: engine, itemSize: itemSize)
                        .frame(width: width)
                        .padding(.top, 6)

                    titleBlock
                        .padding(.top, 8)

                    if let error = engine.errorMessage {
                        Button { engine.retry() } label: {
                            Text(error)
                                .font(.system(size: 13))
                                .foregroundStyle(.red)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                        .padding(.top, 4)
                        .accessibilityHint("点按重试播放")
                    }

                    // 歌词区是唯一弹性段；队列面板只盖住它，不遮控制行。
                    ZStack {
                        LyricsPanelView(engine: engine)
                        if showQueue {
                            QueuePanelView(engine: engine) { showQueue = false }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 4)

                    artistBlock
                    bottomDock(width: width - 56)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .background(.black.opacity(0.35),
                                    in: RoundedRectangle(cornerRadius: 24))
                        .overlay(
                            RoundedRectangle(cornerRadius: 24)
                                .stroke(Color.white.opacity(0.12), lineWidth: 1)
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 16)
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .topLeading)

                // 舞台控制器浮层：就地盖在画面上（竖屏横屏同一面板），
                // 点面板外空白关闭；歌不停、不跳页面。
                if showStageSettings {
                    Color.black.opacity(0.25)
                        .ignoresSafeArea()
                        .onTapGesture { showStageSettings = false }
                    StageSettingsPanel(bridge: bridge) { showStageSettings = false }
                        .frame(width: min(340, width - 32))
                        .frame(maxHeight: geo.size.height * (isLandscape ? 0.86 : 0.62))
                        .padding(.top, isLandscape ? 56 : 64)
                        .padding(.trailing, 16)
                        .frame(width: width, height: geo.size.height, alignment: .topTrailing)
                }
            }
            .frame(width: width, height: geo.size.height, alignment: .topLeading)
        }
        .background(Color.black)
        .foregroundStyle(.white)
        .navigationBarHidden(true)
        .onAppear {
            bridge.attach(engine: engine)
            bridge.onSpaceKey = { engine.toggle() }
        }
        .onDisappear {
            bridge.detach()
        }
        .sheet(isPresented: $showStagePicker) {
            stagePickerSheet
        }
    }

    // MARK: - 横屏布局（左封面歌名，右歌词+控制；顶栏与竖屏同一套）

    private func landscapeContent(width: CGFloat, height: CGFloat, itemSize: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                CoverFlowView(engine: engine, itemSize: itemSize)
                    .frame(width: width * 0.44)
                titleBlock
                    .padding(.top, 4)
                artistBlock
                Spacer(minLength: 0)
            }
            .frame(width: width * 0.44)

            VStack(spacing: 0) {
                if let error = engine.errorMessage {
                    Button { engine.retry() } label: {
                        Text(error)
                            .font(.system(size: 13))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    .padding(.top, 4)
                    .accessibilityHint("点按重试播放")
                }
                ZStack {
                    LyricsPanelView(engine: engine)
                    if showQueue {
                        QueuePanelView(engine: engine) { showQueue = false }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomDock(width: width * 0.52 - 56)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.35),
                                in: RoundedRectangle(cornerRadius: 24))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24)
                            .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - 顶栏：关闭 + 舞台特效 + 舞台控制器齿轮 + 队列

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("关闭播放器")
            Spacer()
            Button { showStagePicker = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.grid.2x2")
                    Text(stageEnabled ? bridge.currentForm.name : "舞台：关")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .colderGlass(cornerRadius: 18, dark: true)
            }
            .accessibilityLabel("选择舞台特效")
            // 舞台控制器齿轮：和选舞台特效是两个单独入口，不合并。
            Button { showStageSettings.toggle() } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("舞台控制器")
            Button { showQueue.toggle() } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("播放队列")
        }
    }

    // MARK: - 歌名块（点按开队列）

    private var titleBlock: some View {
        Text(track?.title ?? "未在播放")
            .font(.system(size: 28, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 24)
            .contentShape(Rectangle())
            .onTapGesture { showQueue.toggle() }
            .accessibilityHint("点按打开播放队列")
    }

    // MARK: - 歌手 / 平台 / 音质

    private var artistBlock: some View {
        VStack(spacing: 2) {
            Text(track?.artist.isEmpty == false ? track!.artist : (track?.platform.displayName ?? "—"))
                .font(.system(size: 16))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
            if let track {
                HStack(spacing: 6) {
                    Text(track.platform.displayName)
                    if let quality = engine.streamQuality, !quality.isEmpty {
                        Text("·")
                        Text(quality)
                    }
                    if engine.isFromLX {
                        Text("·")
                        Text("落雪源")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 6)
    }

    // MARK: - 底部控制坞：进度条 + 控制行 + 音量

    private func bottomDock(width: CGFloat) -> some View {
        VStack(spacing: 10) {
            // 进度条 + 两端时间（拖动中显示拖动值，松手才 seek）。
            HStack(spacing: 8) {
                Text(formatTime(sliderValue))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                    .monospacedDigit()
                    .frame(width: 38, alignment: .trailing)
                SlimSlider(
                    value: Binding(
                        get: { sliderValue },
                        set: { scrubValue = $0 }
                    ),
                    range: 0...max(engine.duration, 1),
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if !editing {
                            engine.seek(to: scrubValue)
                        } else {
                            scrubValue = engine.currentTime
                        }
                    }
                )
                .disabled(engine.duration <= 0)
                .accessibilityLabel("播放进度")
                Text(formatTime(engine.duration))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                    .monospacedDigit()
                    .frame(width: 38, alignment: .leading)
            }
            // 控制行：随机 / 上一曲 / 播放暂停 / 下一曲 / 循环。
            HStack(spacing: 0) {
                Button { engine.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 20))
                        .foregroundStyle(engine.isShuffled ? .white : .white.opacity(0.55))
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel(engine.isShuffled ? "关闭随机播放" : "随机播放")
                Spacer()
                Button { engine.previous() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("上一首")
                .disabled(track == nil)
                Spacer()
                Button { engine.toggle() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
                .disabled(track == nil)
                Spacer()
                Button { engine.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("下一首")
                .disabled(track == nil)
                Spacer()
                Button { engine.cycleRepeatMode() } label: {
                    Image(systemName: engine.repeatMode.iconName)
                        .font(.system(size: 20))
                        .foregroundStyle(engine.repeatMode == .off ? .white.opacity(0.55) : .white)
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel("循环模式：\(engine.repeatMode == .off ? "顺序" : engine.repeatMode == .all ? "全部循环" : "单曲循环")")
            }
            // 音量。
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                SlimSlider(value: Binding(
                    get: { engine.volume },
                    set: { engine.volume = $0 }
                ), range: 0...1)
                .accessibilityLabel("音量")
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(width: width)
    }

    private var sliderValue: Double {
        isScrubbing ? scrubValue : engine.currentTime
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: - 舞台选择器

    private var stagePickerSheet: some View {
        NavigationStack {
            List(StageCatalog.all) { form in
                Button {
                    AppLog.info("舞台", "用户选择舞台：\(form.name)（\(form.formId)）")
                    if form.isClassic {
                        stageEnabled = false
                    } else {
                        stageEnabled = true
                        bridge.load(form: form)
                    }
                    showStagePicker = false
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(form.name)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.primary)
                            Text(form.desc)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        if (stageEnabled && bridge.currentForm.id == form.id)
                            || (!stageEnabled && form.isClassic) {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.blue)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
            .navigationTitle("舞台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showStagePicker = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 细滑块（进度 / 音量共用）

/// 自绘细滑块：系统 Slider 在 iOS 26 上滑块是特别大的胶囊（真机截图），
/// 照 lizikun 播放页做细轨道 + 小圆点，拖动/点按都定位，互不重叠。
private struct SlimSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var onEditingChanged: ((Bool) -> Void)? = nil
    @State private var dragging = false

    private var fraction: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(1, max(0, (value - range.lowerBound) / span))
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let knob: CGFloat = 16
            let x = knob / 2 + (width - knob) * CGFloat(fraction)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.28))
                    .frame(height: 4)
                Capsule()
                    .fill(Color.white)
                    .frame(width: max(4, x), height: 4)
                Circle()
                    .fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.3), radius: 3, x: 0, y: 1)
                    .offset(x: x - knob / 2)
            }
            .frame(width: width, height: 28)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !dragging {
                            dragging = true
                            onEditingChanged?(true)
                        }
                        let f = min(1, max(0, gesture.location.x / max(width, 1)))
                        value = range.lowerBound + f * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged?(false)
                    }
            )
        }
        .frame(height: 28)
    }
}
