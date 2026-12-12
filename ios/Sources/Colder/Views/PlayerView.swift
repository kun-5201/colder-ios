import SwiftUI

/// 播放页（Lizi 播放器布局移植，colder 版）：
/// 顶栏（关闭 + 舞台 + 队列）→ 3D 封面流 → 歌名（点按开队列）→ 歌词区
/// （队列面板只盖住歌词区）→ 歌手/平台/音质 → 底部控制坞
/// （进度条 + 两端时间 → 随机/上一曲/播放暂停/下一曲/循环 → 音量）。
/// 舞台在封面/歌词背后（StageView），可切换、可关闭，默认开第一个舞台；
/// 歌词跟着舞台走（StageBridge 订阅 engine 的歌词/行变/播放状态）。
/// 竖屏横屏都支持；竖屏顶栏舞台名选特效、舞台页单独入口。横屏照
/// Apple Music 横屏样式（左大封面+歌名歌手+…菜单，右歌词+进度+控制+
/// 音量+输出/队列/歌词行，模糊封面背景；舞台开时舞台层仍在背景）。
struct PlayerView: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        PlayerContentView(engine: state.player)
    }
}

/// 播放页本体（直接观察 PlaybackStore，引擎状态变化才推得动界面）。
private struct PlayerContentView: View {
    @ObservedObject var engine: PlaybackStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var bridge = StageBridge()
    @State private var showQueue = false
    /// 横屏歌词区开关（底部歌词图标切换；竖屏歌词区不受影响）。
    @State private var landscapeShowLyrics = true
    @State private var showStagePicker = false
    @State private var showStagePage = false
    @State private var stageMountID = 0
    @State private var stageEnabled = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    /// 所选音质档（与“我的-默认音质”同一 UserDefaults，默认高品质；
    /// 实际播出的档看 engine.streamQuality，歌手行下小字显示）。
    @State private var audioQuality = AudioQuality.current
    /// 播放器样式：traditional=传统播放器（封面流+舞台背景），
    /// new=新播放页（全屏封面）。两者独立保留、入口切换、音乐不中断；
    /// 舞台独立（舞台页单独全屏，传统页舞台作背景，新页不叠舞台）。
    @AppStorage("colder.playerStyle") private var playerStyle = "new"
    private var isNewStyle: Bool { playerStyle == "new" } // traditional=截图全屏封面款, new=封面流款

    private var track: Track? { engine.currentTrack }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let isLandscape = width > geo.size.height
            let itemSize = isLandscape ? min(200, geo.size.height * 0.42) : min(228, width * 0.54)
            ZStack(alignment: .topLeading) {
                // 背景：舞台开时是舞台画面，关时是深色渐变。
                if !isLandscape && !isNewStyle {
                    portraitCoverBackground
                } else if isLandscape && stageEnabled {
                    StageView(bridge: bridge).id(stageMountID)
                } else if isLandscape {
                    // 无舞台/经典时横屏用当前封面高斯模糊铺满+暗化。
                    landscapeBlurredBackground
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
                if !isLandscape {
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
                }

                VStack(spacing: 0) {
                    if isLandscape {
                        landscapeContent(width: width, height: geo.size.height)
                    } else {
                    topBar
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    if isNewStyle {
                        traditionalPortrait(width: width, itemSize: itemSize)
                    } else {
                    Spacer()
                    // 中间当前歌词两行（当前行大、下一行小）
                    VStack(spacing: 8) {
                        Text(currentLyricText)
                            .font(.custom("Kun2017-Regular", size: 24))
                            .foregroundStyle(.white.opacity(0.95))
                            .multilineTextAlignment(.center).lineLimit(2)
                        Text(nextLyricText)
                            .font(.custom("Kun2017-Regular", size: 17))
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center).lineLimit(1)
                    }
                    .padding(.horizontal, 28)
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
                    Spacer().frame(height: 34)
                    if let error = engine.errorMessage {
                        Button { engine.retry() } label: {
                            Text(error).font(.custom("Kun2017-Regular", size: 13)).foregroundStyle(.red)
                                .lineLimit(2).multilineTextAlignment(.center)
                        }.padding(.horizontal, 24).padding(.bottom, 6)
                    }
                    if showQueue {
                        QueuePanelView(engine: engine) { showQueue = false }
                            .padding(.horizontal, 12).frame(height: 220)
                    }
                    // 左下歌名大字 + 歌手 + 真实标签（平台/实际音质/落雪源）
                    VStack(alignment: .leading, spacing: 8) {
                        Text(track?.title ?? "未在播放")
                            .font(.custom("Kun2017-Regular", size: 32)).lineLimit(1)
                            .minimumScaleFactor(0.5)
                        HStack(spacing: 8) {
                            Text(track?.artist.isEmpty == false ? track!.artist : "—")
                                .font(.custom("Kun2017-Regular", size: 17)).foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                            if let track { tagChip(track.platform.displayName) }
                            if let q = qualityBadgeText { tagChip(q) }
                            if engine.isFromLX { tagChip("落雪源") }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    // 功能图标行（只放真功能）
                    HStack(spacing: 0) {
                        Menu {
                            Picker("音质", selection: Binding(get: { audioQuality }, set: { selectQuality($0) })) {
                                ForEach(AudioQuality.allCases) { Text($0.displayName).tag($0) }
                            }
                        } label: { iconLabel("waveform", "音质") }
                        Spacer()
                        Button { showStagePicker = true } label: { iconLabel("square.grid.2x2", stageEnabled ? bridge.currentForm.name : "舞台") }
                        Spacer()
                        Button { showStagePage = true } label: { iconLabel("arrow.up.left.and.arrow.down.right", "舞台页") }
                        Spacer()
                        Button { engine.cycleRepeatMode() } label: {
                            iconLabel(engine.repeatMode.iconName, engine.repeatMode == .off ? "顺序" : engine.repeatMode == .all ? "循环" : "单曲")
                        }
                        Spacer()
                        Button { showQueue.toggle() } label: { iconLabel("list.bullet", "队列") }
                    }
                    .padding(.horizontal, 26).padding(.top, 18)
                    // 波形进度条 + 时间
                    SlimSlider(value: Binding(get: { sliderValue }, set: { scrubValue = $0 }),
                               range: 0...max(engine.duration, 1),
                               onEditingChanged: { editing in
                                   isScrubbing = editing
                                   if !editing { engine.seek(to: scrubValue) } else { scrubValue = engine.currentTime }
                               })
                    .disabled(engine.duration <= 0)
                    .padding(.horizontal, 22).padding(.top, 14)
                    HStack {
                        Text(formatTime(sliderValue))
                        Spacer()
                        Text(formatTime(engine.duration))
                    }
                    .font(.custom("Kun2017-Regular", size: 12)).foregroundStyle(.white.opacity(0.75)).monospacedDigit()
                    .padding(.horizontal, 22).padding(.top, 4)
                    // 底部随机/上一首/大播放钮/下一首/队列
                    HStack(spacing: 0) {
                        Button { engine.toggleShuffle() } label: {
                            Image(systemName: "shuffle").font(.custom("Kun2017-Regular", size: 22))
                                .foregroundStyle(engine.isShuffled ? .white : .white.opacity(0.6))
                                .frame(width: 54, height: 54)
                        }.accessibilityLabel("随机播放")
                        Spacer()
                        Button { engine.previous() } label: {
                            Image(systemName: "backward.fill").font(.custom("Kun2017-Regular", size: 30))
                                .frame(width: 56, height: 56)
                        }.disabled(track == nil).accessibilityLabel("上一首")
                        Spacer()
                        Button { engine.toggle() } label: {
                            Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                .font(.custom("Kun2017-Regular", size: 34)).frame(width: 84, height: 84)
                                .background(.white.opacity(0.18), in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                        }.disabled(track == nil).accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
                        Spacer()
                        Button { engine.next() } label: {
                            Image(systemName: "forward.fill").font(.custom("Kun2017-Regular", size: 30))
                                .frame(width: 56, height: 56)
                        }.disabled(track == nil).accessibilityLabel("下一首")
                        Spacer()
                        Button { showQueue.toggle() } label: {
                            Image(systemName: "list.bullet").font(.custom("Kun2017-Regular", size: 22))
                                .foregroundStyle(showQueue ? .white : .white.opacity(0.75))
                                .frame(width: 54, height: 54)
                        }.accessibilityLabel("播放队列")
                    }
                    .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 26)
                    }
                    }
                }
                .frame(width: width, height: geo.size.height, alignment: .topLeading)

            }
            .frame(width: width, height: geo.size.height, alignment: .topLeading)
        }
        .background(Color.black)
        .foregroundStyle(.white)
        .navigationBarHidden(true)
        .onAppear {
            // 音质可能刚在“我的”里改过，进播放页同步当前档。
            audioQuality = AudioQuality.current
            bridge.attach(engine: engine)
            bridge.onSpaceKey = { engine.toggle() }
        }
        .onDisappear {
            bridge.detach()
        }
        .sheet(isPresented: $showStagePicker) {
            stagePickerSheet
        }
        .fullScreenCover(isPresented: $showStagePage, onDismiss: {
            // 舞台页的 WKWebView 已解绑；重挂播放页舞台层让新 webView
            // 接管 bridge 并按当前形态重新加载，歌不停、选择同步。
            stageMountID += 1
        }) {
            StagePageView(engine: engine, bridge: bridge, stageEnabled: $stageEnabled)
        }
    }

    // MARK: - 横屏布局（Apple Music 横屏样式）
    //
    // 左栏：大方形封面 → 歌名（大）/歌手（小半透明）+ …更多菜单
    // （音质选择、舞台特效、舞台页入口都在 … 里；colder 没有收藏歌曲
    // 功能，不放星标假按钮）。右栏：歌词（上一行淡、当前行大字高亮、
    // 随播放滚动）→ 进度条+已播/实际音质徽标/剩余负数 → 随机/上一首/
    // 播放暂停/下一首/循环 → 音量条 → 输出设备 iPhone + 队列/歌词图标
    // （colder 没有评论，不放评论图标）。返回是左上小按钮。
    // 横竖切换共用同一 engine/状态，播放进度歌词天然同步不中断。

    private func landscapeContent(width: CGFloat, height: CGFloat) -> some View {
        let coverSize = min(width * 0.34, height * 0.60)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .colderGlassCircle(dark: true)
                }
                .accessibilityLabel("关闭播放器")
                Spacer()
            }

            HStack(alignment: .top, spacing: 32) {
                // 左栏：封面 + 歌名/歌手 + …菜单。
                VStack(alignment: .leading, spacing: 14) {
                    Group {
                        if let track {
                            CoverImageView(track: track, cornerRadius: 12)
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.white.opacity(0.08))
                                .overlay {
                                    Image(systemName: "music.note")
                                        .font(.custom("Kun2017-Regular", size: 40))
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                        }
                    }
                    .frame(width: coverSize, height: coverSize)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 24, x: 0, y: 12)

                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track?.title ?? "未在播放")
                                .font(.custom("Kun2017-Regular", size: 20))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(track?.artist.isEmpty == false ? track!.artist : (track?.platform.displayName ?? "—"))
                                .font(.custom("Kun2017-Regular", size: 16))
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        landscapeMoreMenu
                    }
                    .frame(width: coverSize)
                }

                // 右栏：歌词 + 进度 + 控制 + 音量 + 底部行。
                VStack(spacing: 10) {
                    if let error = engine.errorMessage {
                        Button { engine.retry() } label: {
                            Text(error)
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.red)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityHint("点按重试播放")
                    }

                    // 歌词区是唯一弹性段；队列面板只盖住它，不遮控制行。
                    ZStack {
                        if landscapeShowLyrics {
                            landscapeLyrics
                        } else {
                            Color.clear
                        }
                        if showQueue {
                            QueuePanelView(engine: engine) { showQueue = false }
                                .padding(.vertical, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    landscapeProgress
                    landscapeControls
                    landscapeVolume
                    landscapeBottomRow
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(width: width, height: height)
    }

    /// 横屏背景：当前封面高斯模糊铺满 + 暗化（无封面退深色渐变）。
    /// 只在无舞台/经典时用；舞台开启时背景仍是 StageView。
    private var landscapeBlurredBackground: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.12, green: 0.12, blue: 0.18),
                         Color(red: 0.05, green: 0.05, blue: 0.08)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
            if let url = track?.coverURL {
                Color.clear
                    .overlay {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                            default:
                                Color.clear
                            }
                        }
                        .blur(radius: 55)
                        .scaleEffect(1.3)
                    }
                    .clipped()
                    .ignoresSafeArea()
            }
            Color.black.opacity(0.38)
                .ignoresSafeArea()
        }
    }

    /// …更多菜单：音质选择（四档打勾，选档重新取链）+ 舞台特效 + 舞台页。
    private var landscapeMoreMenu: some View {
        Menu {
            Picker("音质", selection: Binding(
                get: { audioQuality },
                set: { selectQuality($0) }
            )) {
                ForEach(AudioQuality.allCases) { quality in
                    Text(quality.displayName).tag(quality)
                }
            }
            Divider()
            Button { showStagePicker = true } label: {
                Label(stageEnabled ? "舞台特效：\(bridge.currentForm.name)" : "舞台特效：关",
                      systemImage: "square.grid.2x2")
            }
            Button { showStagePage = true } label: {
                Label("打开舞台页", systemImage: "arrow.up.left.and.arrow.down.right")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.custom("Kun2017-Regular", size: 20))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多：音质（当前\(audioQuality.displayName)）、舞台特效、舞台页")
    }

    /// 横屏歌词：左对齐大字，当前行高亮贴底、上一行淡、再往上更淡，
    /// 随播放滚动；点一行跳到该句。无歌词显示「暂无歌词」，不编假歌词。
    @ViewBuilder
    private var landscapeLyrics: some View {
        if engine.lyrics.isEmpty {
            Text("暂无歌词")
                .font(.custom("Kun2017-Regular", size: 16))
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else {
            GeometryReader { geo in
                let current = engine.currentLyricIndex < 0
                    ? 0
                    : min(engine.currentLyricIndex, engine.lyrics.count - 1)
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(0...current), id: \.self) { index in
                                let distance = current - index
                                Text(engine.lyrics[index].text)
                                    .font(.custom("Kun2017-Regular", size: distance == 0 ? 30 : 26))
                                    .foregroundStyle(.white.opacity(
                                        distance == 0 ? 1 : distance == 1 ? 0.38 : 0.18))
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                                    .highPriorityGesture(
                                        TapGesture().onEnded {
                                            engine.seek(to: engine.lyrics[index].time)
                                        }
                                    )
                                    .accessibilityLabel("歌词：\(engine.lyrics[index].text)，点按跳转到该句")
                                    .accessibilityAddTraits(.isButton)
                            }
                        }
                        .frame(minWidth: geo.size.width, maxWidth: geo.size.width,
                               minHeight: geo.size.height, alignment: .bottomLeading)
                    }
                    .scrollDisabled(true)
                    .onAppear { proxy.scrollTo(current, anchor: .bottom) }
                    .onChange(of: engine.currentLyricIndex) { _ in
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(current, anchor: .bottom)
                        }
                    }
                    .onChange(of: engine.lyrics) { _ in
                        proxy.scrollTo(current, anchor: .bottom)
                    }
                }
            }
        }
    }

    /// 进度条 + 左已播 / 中间实际音质徽标 / 右剩余（负数）。
    private var landscapeProgress: some View {
        VStack(spacing: 2) {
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
            ZStack {
                HStack(spacing: 0) {
                    Text(formatTime(sliderValue))
                    Spacer()
                    Text("-\(formatTime(max(engine.duration - sliderValue, 0)))")
                }
                .font(.custom("Kun2017-Regular", size: 13))
                .foregroundStyle(.white.opacity(0.75))
                .monospacedDigit()
                if let badge = qualityBadgeText {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                            .font(.custom("Kun2017-Regular", size: 11))
                        Text(badge)
                            .font(.custom("Kun2017-Regular", size: 12))
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .overlay(
                        Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1)
                    )
                    .accessibilityLabel("实际音质 \(badge)")
                }
            }
            .frame(height: 22)
        }
    }

    /// 实际音质徽标文字：streamQuality 是源声明的实际档
    /// （flac/320k/128k 等），只把认得的档换成徽标写法，
    /// 不拿所选档冒充；没有实际档就不显示徽标。
    private var qualityBadgeText: String? {
        guard let quality = engine.streamQuality?
            .trimmingCharacters(in: .whitespaces), !quality.isEmpty else {
            return nil
        }
        switch quality.lowercased() {
        case "hires", "hi-res":
            return "Hi-Res"
        case "flac", "lossless", "alac":
            return "无损"
        default:
            return quality
        }
    }

    /// 控制行：随机 / 上一首 / 播放暂停 / 下一首 / 循环（无圆形底，照截图）。
    private var landscapeControls: some View {
        HStack(spacing: 0) {
            Button { engine.toggleShuffle() } label: {
                Image(systemName: "shuffle")
                    .font(.custom("Kun2017-Regular", size: 20))
                    .foregroundStyle(engine.isShuffled ? .white : .white.opacity(0.55))
                    .frame(width: 52, height: 52)
            }
            .accessibilityLabel(engine.isShuffled ? "关闭随机播放" : "随机播放")
            Spacer()
            Button { engine.previous() } label: {
                Image(systemName: "backward.fill")
                    .font(.custom("Kun2017-Regular", size: 34))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 52)
            }
            .accessibilityLabel("上一首")
            .disabled(track == nil)
            Spacer()
            Button { engine.toggle() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.custom("Kun2017-Regular", size: 42))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 52)
            }
            .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
            .disabled(track == nil)
            Spacer()
            Button { engine.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.custom("Kun2017-Regular", size: 34))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 52)
            }
            .accessibilityLabel("下一首")
            .disabled(track == nil)
            Spacer()
            Button { engine.cycleRepeatMode() } label: {
                Image(systemName: engine.repeatMode.iconName)
                    .font(.custom("Kun2017-Regular", size: 20))
                    .foregroundStyle(engine.repeatMode == .off ? .white.opacity(0.55) : .white)
                    .frame(width: 52, height: 52)
            }
            .accessibilityLabel("循环模式：\(engine.repeatMode == .off ? "顺序" : engine.repeatMode == .all ? "全部循环" : "单曲循环")")
        }
    }

    /// 音量条：小喇叭 - 滑杆 - 大喇叭。
    private var landscapeVolume: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.custom("Kun2017-Regular", size: 12))
                .foregroundStyle(.white.opacity(0.7))
            SlimSlider(value: Binding(
                get: { engine.volume },
                set: { engine.setVolume($0) }
            ), range: 0...1)
            .accessibilityLabel("音量")
            Image(systemName: "speaker.wave.3.fill")
                .font(.custom("Kun2017-Regular", size: 14))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    /// 底部行：输出设备 iPhone（colder 没有输出切换，只显示不做假按钮）
    /// + 队列图标 + 歌词图标（开关横屏歌词区）。
    private var landscapeBottomRow: some View {
        HStack(spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: "iphone")
                    .font(.custom("Kun2017-Regular", size: 17))
                Text("iPhone")
                    .font(.custom("Kun2017-Regular", size: 15))
            }
            .foregroundStyle(.white.opacity(0.9))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("输出设备 iPhone")
            Spacer()
            Button { showQueue.toggle() } label: {
                Image(systemName: "list.bullet")
                    .font(.custom("Kun2017-Regular", size: 19))
                    .foregroundStyle(showQueue ? .white : .white.opacity(0.85))
                    .frame(width: 42, height: 38)
                    .background(showQueue ? Color.white.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel("播放队列")
            Button {
                landscapeShowLyrics.toggle()
                if landscapeShowLyrics { showQueue = false }
            } label: {
                Image(systemName: landscapeShowLyrics ? "quote.bubble.fill" : "quote.bubble")
                    .font(.custom("Kun2017-Regular", size: 19))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 38)
                    .background(landscapeShowLyrics ? Color.white.opacity(0.18) : .clear,
                                in: RoundedRectangle(cornerRadius: 9))
            }
            .accessibilityLabel(landscapeShowLyrics ? "隐藏歌词" : "显示歌词")
        }
    }

    // MARK: - 顶栏：关闭 + 舞台特效 + 舞台控制器齿轮 + 队列

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.custom("Kun2017-Regular", size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("关闭播放器")
            Spacer()
            Button {
                playerStyle = isNewStyle ? "traditional" : "new"
                AppLog.info("播放器", "切换播放器样式=\(playerStyle)")
            } label: {
                Text(isNewStyle ? "传统" : "新版").font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.white).padding(.horizontal, 12).frame(height: 36)
                    .colderGlass(cornerRadius: 18, dark: true)
            }.accessibilityLabel("切换传统/新版播放器")
            Button { showStagePage = true } label: {
                Image(systemName: "gearshape")
                    .font(.custom("Kun2017-Regular", size: 18))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("控制舞台")
            // 单独舞台页入口（照 lizikun 舞台页：齿轮控制器+九宫格选特效
            // 都在舞台页顶行；这里静雪按钮选特效、这个按钮进舞台页，
            // 两个单独入口）。竖屏横屏顶栏同一套，都有入口。
            Button { showStagePage = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.custom("Kun2017-Regular", size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("打开舞台页")
            // 音质菜单：队列按钮旁的圆形按钮（竖横屏顶栏同一套，不挤封面）；
            // 菜单里四档，当前档打勾，选档存同一 UserDefaults 并让当前歌
            // 按新档重新取链（selectQuality）。
            Menu {
                Picker("音质", selection: Binding(
                    get: { audioQuality },
                    set: { selectQuality($0) }
                )) {
                    ForEach(AudioQuality.allCases) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
            } label: {
                Image(systemName: "waveform")
                    .font(.custom("Kun2017-Regular", size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .colderGlassCircle(dark: true)
            }
            .accessibilityLabel("选择音质，当前\(audioQuality.displayName)")
            Button { showQueue.toggle() } label: {
                Image(systemName: "list.bullet")
                    .font(.custom("Kun2017-Regular", size: 16))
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
            .font(.custom("Kun2017-Regular", size: 28))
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
                .font(.custom("Kun2017-Regular", size: 16))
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
                .font(.custom("Kun2017-Regular", size: 12))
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
                    .font(.custom("Kun2017-Regular", size: 12))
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
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                    .monospacedDigit()
                    .frame(width: 38, alignment: .leading)
            }
            // 控制行：随机 / 上一曲 / 播放暂停 / 下一曲 / 循环。
            HStack(spacing: 0) {
                Button { engine.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .font(.custom("Kun2017-Regular", size: 20))
                        .foregroundStyle(engine.isShuffled ? .white : .white.opacity(0.55))
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel(engine.isShuffled ? "关闭随机播放" : "随机播放")
                Spacer()
                Button { engine.previous() } label: {
                    Image(systemName: "backward.fill")
                        .font(.custom("Kun2017-Regular", size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("上一首")
                .disabled(track == nil)
                Spacer()
                Button { engine.toggle() } label: {
                    Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.custom("Kun2017-Regular", size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
                .disabled(track == nil)
                Spacer()
                Button { engine.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.custom("Kun2017-Regular", size: 26))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("下一首")
                .disabled(track == nil)
                Spacer()
                Button { engine.cycleRepeatMode() } label: {
                    Image(systemName: engine.repeatMode.iconName)
                        .font(.custom("Kun2017-Regular", size: 20))
                        .foregroundStyle(engine.repeatMode == .off ? .white.opacity(0.55) : .white)
                        .frame(width: 52, height: 52)
                }
                .accessibilityLabel("循环模式：\(engine.repeatMode == .off ? "顺序" : engine.repeatMode == .all ? "全部循环" : "单曲循环")")
            }
            // 音量。
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                SlimSlider(value: Binding(
                    get: { engine.volume },
                    set: { engine.volume = $0 }
                ), range: 0...1)
                .accessibilityLabel("音量")
                Image(systemName: "speaker.wave.3.fill")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(width: width)
    }

    /// 播放器里选音质：写同一 UserDefaults（日志分类“音质”在
    /// AudioQuality.select 里记），再让当前歌按新档重新取链。
    /// engine 就是 state.player（PlayerView 传入的同一个 PlaybackStore）；
    /// reloadCurrentForQualityChange 由取链那一路在 PlaybackStore 里加。
    private func selectQuality(_ quality: AudioQuality) {
        audioQuality = quality
        AudioQuality.select(quality, source: "播放器菜单")
        engine.reloadCurrentForQualityChange()
    }

    private var sliderValue: Double {
        isScrubbing ? scrubValue : engine.currentTime
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }



    private func traditionalPortrait(width: CGFloat, itemSize: CGFloat) -> some View {
        VStack(spacing: 0) {
            CoverFlowView(engine: engine, itemSize: itemSize)
                .frame(width: width).padding(.top, 6)
            titleBlock.padding(.top, 8)
            if let error = engine.errorMessage {
                Button { engine.retry() } label: {
                    Text(error).font(.custom("Kun2017-Regular", size: 13)).foregroundStyle(.red)
                        .lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 24)
                }.padding(.top, 4)
            }
            ZStack {
                LyricsPanelView(engine: engine)
                if showQueue {
                    QueuePanelView(engine: engine) { showQueue = false }
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(.top, 4)
            artistBlock
            bottomDock(width: width - 56)
                .padding(.horizontal, 12).padding(.vertical, 12)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 24))
                .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.12), lineWidth: 1))
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 16)
        }
    }
    private var portraitCoverBackground: some View {
        ZStack {
            Color.black
            if let url = track?.coverURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else { Color.black }
                }
            }
            LinearGradient(colors: [.black.opacity(0.35), .clear, .black.opacity(0.55)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
    private var currentLyricText: String {
        let i = engine.currentLyricIndex
        return engine.lyrics.indices.contains(i) ? engine.lyrics[i].text : ""
    }
    private var nextLyricText: String {
        let i = engine.currentLyricIndex + 1
        return engine.lyrics.indices.contains(i) ? engine.lyrics[i].text : ""
    }
    private func tagChip(_ text: String) -> some View {
        Text(text).font(.custom("Kun2017-Regular", size: 12)).foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
    }
    private func iconLabel(_ system: String, _ title: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: system).font(.custom("Kun2017-Regular", size: 24))
            Text(title).font(.custom("Kun2017-Regular", size: 11)).lineLimit(1)
        }.foregroundStyle(.white).frame(width: 56, height: 52)
    }
    private var waveformProgress: some View {
        GeometryReader { geo in
            let bars = 72
            let frac = engine.duration > 0 ? min(1, max(0, sliderValue / engine.duration)) : 0
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<bars, id: \.self) { i in
                    let h = 6 + 22 * abs(sin(Double(i) * 0.55)) * (0.45 + 0.55 * abs(sin(Double(i) * 0.13)))
                    Capsule()
                        .fill(Double(i) / Double(bars) <= frac ? Color(red: 0.55, green: 0.95, blue: 0.85) : Color.white.opacity(0.45))
                        .frame(width: max(1, (geo.size.width - CGFloat(bars - 1) * 2) / CGFloat(bars)), height: h)
                }
            }
            .frame(width: geo.size.width, height: 36)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard engine.duration > 0 else { return }
                isScrubbing = true
                scrubValue = min(engine.duration, max(0, g.location.x / max(geo.size.width, 1) * engine.duration))
            }.onEnded { _ in isScrubbing = false; engine.seek(to: scrubValue) })
        }.frame(height: 36)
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
                                .font(.custom("Kun2017-Regular", size: 16))
                                .foregroundStyle(.primary)
                            Text(form.desc)
                                .font(.custom("Kun2017-Regular", size: 13))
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
