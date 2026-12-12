import SwiftUI
import AVFoundation
import CoreImage

/// 播放页（酷狗截图规格）：封面全屏铺满；左上酷狗式下箭头返回，
/// 右上只留舞台入口图标、无文字；中间两行歌词（当前行专辑色逐字、
/// 下一行灰）；歌名一个、紧挨歌手正上方；下载/喜欢/评论一排；
/// 细进度条下左时间、中蓝牙设备、右总时长；模式/上一首/播放/
/// 下一首/队列。无广告、无会员条，不多加。
struct PlayerView: View {
    @EnvironmentObject private var state: ColderState
    var body: some View { PlayerContentView(engine: state.player) }
}

private struct PlayerContentView: View {
    @ObservedObject var engine: PlaybackStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var bridge = StageBridge()
    @State private var showQueue = false
    @State private var showStagePage = false
    @State private var showComments = false
    @State private var stageEnabled = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var albumColor = Color(red: 1, green: 0.92, blue: 0.45)
    @State private var routeName = ""
    @State private var routeIsBluetooth = false
    @State private var downloadState = 0 // 0 未下 1 下载中 2 已下载
    @AppStorage("colder.player.liked") private var likedIDs = ""

    private var track: Track? { engine.currentTrack }
    private var liked: Bool {
        guard let track else { return false }
        return likedIDs.split(separator: ",").contains(Substring(track.id))
    }

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            ZStack {
                coverBackground
                VStack(spacing: 0) {
                    topRow
                    Spacer(minLength: landscape ? 4 : 24)
                    lyricBlock(compact: landscape)
                    Spacer(minLength: landscape ? 6 : 28)
                    bottomBlock(compact: landscape)
                }
                .padding(.horizontal, landscape ? 36 : 24)
                .padding(.top, landscape ? 10 : 14)
                .padding(.bottom, landscape ? 12 : 30)
                if showQueue {
                    QueuePanelView(engine: engine) { showQueue = false }
                        .padding(.horizontal, 16)
                        .frame(maxHeight: geo.size.height * 0.62)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, landscape ? 76 : 118)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .foregroundStyle(.white)
        .navigationBarHidden(true)
        .statusBarHidden(true)
        .onAppear {
            bridge.attach(engine: engine)
            bridge.onSpaceKey = { engine.toggle() }
            updateRoute()
            loadAlbumColor()
        }
        .onDisappear { bridge.detach() }
        .onChange(of: track?.id) { _ in
            downloadState = 0
            loadAlbumColor()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in updateRoute() }
        .fullScreenCover(isPresented: $showStagePage) {
            StagePageView(engine: engine, bridge: bridge, stageEnabled: $stageEnabled)
        }
        .sheet(isPresented: $showComments) {
            VStack(spacing: 10) {
                Text("评论").font(.custom("Kun2017-Regular", size: 18))
                Text("暂无评论接口").font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .presentationDetents([.medium])
        }
    }

    // MARK: - 背景：封面全屏

    private var coverBackground: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.08, green: 0.16, blue: 0.32),
                                    Color(red: 0.02, green: 0.04, blue: 0.10)],
                           startPoint: .top, endPoint: .bottom)
            if let url = track?.coverURL {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else { Color.clear }
                }
            }
            LinearGradient(stops: [
                .init(color: .black.opacity(0.28), location: 0),
                .init(color: .clear, location: 0.30),
                .init(color: .black.opacity(0.35), location: 0.58),
                .init(color: .black.opacity(0.88), location: 0.84),
                .init(color: .black.opacity(0.96), location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }

    // MARK: - 顶栏：左酷狗返回，右只舞台图标无文字

    private var topRow: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
            }
            .accessibilityLabel("返回")
            Spacer()
            Button { showStagePage = true } label: {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 21))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
            }
            .accessibilityLabel("打开舞台页")
        }
    }

    // MARK: - 两行歌词：当前专辑色逐字，下一行灰

    private func lyricBlock(compact: Bool) -> some View {
        let current = engine.lyrics.isEmpty ? -1
            : min(max(engine.currentLyricIndex, 0), engine.lyrics.count - 1)
        return VStack(spacing: compact ? 4 : 10) {
            if current >= 0 {
                Text(karaokeText(index: current))
                    .font(.custom("Kun2017-Regular", size: compact ? 21 : 24))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                Text(current + 1 < engine.lyrics.count
                     ? engine.lyrics[current + 1].text : " ")
                    .font(.custom("Kun2017-Regular", size: compact ? 15 : 17))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
            } else {
                Text("暂无歌词")
                    .font(.custom("Kun2017-Regular", size: compact ? 19 : 22))
                    .foregroundStyle(Color.white.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity)
        .onTapGesture {
            if current >= 0 { engine.seek(to: engine.lyrics[current].time) }
        }
    }

    /// 无逐字时间数据时按本行时长比例逐字染色（已唱专辑色、未唱灰白）。
    private func karaokeText(index: Int) -> AttributedString {
        let line = engine.lyrics[index]
        let end = index + 1 < engine.lyrics.count
            ? engine.lyrics[index + 1].time : line.time + 6
        let span = max(end - line.time, 0.1)
        let fraction = min(1, max(0, (engine.currentTime - line.time) / span))
        let chars = Array(line.text)
        let sung = Int((Double(chars.count) * fraction).rounded())
        var result = AttributedString()
        for (i, ch) in chars.enumerated() {
            var piece = AttributedString(String(ch))
            piece.foregroundColor = i < sung ? albumColor : Color.white.opacity(0.55)
            result += piece
        }
        return result
    }

    // MARK: - 下半：歌名紧挨歌手、下载喜欢评论、进度、控制

    private func bottomBlock(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.title ?? "未在播放")
                    .font(.custom("Kun2017-Regular", size: compact ? 24 : 29))
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text(track?.artist.isEmpty == false ? track!.artist : "—")
                    .font(.custom("Kun2017-Regular", size: compact ? 15 : 17))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
            }
            if let error = engine.errorMessage {
                Button { engine.retry() } label: {
                    Text(error)
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.red).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            actionRow
            progressBlock
            controlRow(compact: compact)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            Button {
                guard downloadState == 0 else { return }
                downloadState = 1
                engine.downloadCurrent { ok in downloadState = ok ? 2 : 0 }
            } label: {
                Image(systemName: downloadState == 2 ? "checkmark.circle"
                      : downloadState == 1 ? "arrow.down.circle"
                      : "arrow.down.to.line")
                    .font(.system(size: 23, weight: .light))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel("下载")
            .disabled(track == nil)
            Button { toggleLike() } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(liked ? Color(red: 1, green: 0.3, blue: 0.38)
                                           : .white.opacity(0.9))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            .disabled(track == nil)
            Button { showComments = true } label: {
                Image(systemName: "text.bubble")
                    .font(.system(size: 23, weight: .light))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel("评论")
            .disabled(track == nil)
        }
    }

    private func toggleLike() {
        guard let track else { return }
        var ids = likedIDs.split(separator: ",").map(String.init)
        if let i = ids.firstIndex(of: track.id) { ids.remove(at: i) }
        else { ids.append(track.id) }
        likedIDs = ids.joined(separator: ",")
    }

    private var progressBlock: some View {
        VStack(spacing: 2) {
            SlimSlider(value: Binding(get: { sliderValue },
                                      set: { scrubValue = $0 }),
                       range: 0...max(engine.duration, 1),
                       onEditingChanged: { editing in
                           isScrubbing = editing
                           if editing { scrubValue = engine.currentTime }
                           else { engine.seek(to: scrubValue) }
                       })
                .disabled(engine.duration <= 0)
                .accessibilityLabel("播放进度")
            HStack(spacing: 8) {
                Text(formatTime(sliderValue))
                    .frame(width: 52, alignment: .leading)
                Spacer()
                if !routeName.isEmpty {
                    HStack(spacing: 4) {
                        if routeIsBluetooth { BluetoothGlyph() }
                        Text(routeName).lineLimit(1)
                    }
                }
                Spacer()
                Text(formatTime(engine.duration))
                    .frame(width: 52, alignment: .trailing)
            }
            .font(.custom("Kun2017-Regular", size: 13))
            .foregroundStyle(Color.white.opacity(0.65))
            .monospacedDigit()
        }
    }

    private func controlRow(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Button { cycleMode() } label: {
                Image(systemName: engine.isShuffled ? "shuffle"
                      : engine.repeatMode.iconName)
                    .font(.system(size: 21, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .accessibilityLabel("播放模式")
            Button { engine.previous() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: compact ? 26 : 30))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .accessibilityLabel("上一首").disabled(track == nil)
            Button { engine.toggle() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: compact ? 38 : 46))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
            .disabled(track == nil)
            Button { engine.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: compact ? 26 : 30))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .accessibilityLabel("下一首").disabled(track == nil)
            Button { showQueue.toggle() } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 21, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, minHeight: 52)
            }
            .accessibilityLabel("播放队列")
        }
    }

    private func cycleMode() {
        if engine.isShuffled {
            engine.setShuffled(false)
            if engine.repeatMode == .one {
                engine.cycleRepeatMode(); engine.cycleRepeatMode()
            } else if engine.repeatMode == .off {
                engine.cycleRepeatMode()
            }
        } else if engine.repeatMode == .one {
            engine.setShuffled(true)
        } else {
            engine.cycleRepeatMode()
        }
    }

    // MARK: - 专辑色 / 输出设备

    private func loadAlbumColor() {
        guard let url = track?.coverURL else { return }
        let trackID = track?.id
        Task.detached(priority: .utility) {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data),
                  let ci = CIImage(image: image) else { return }
            let filter = CIFilter(name: "CIAreaAverage",
                                  parameters: [kCIInputImageKey: ci,
                                               kCIInputExtentKey: CIVector(cgRect: ci.extent)])
            guard let out = filter?.outputImage else { return }
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(out, toBitmap: &pixel, rowBytes: 4,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                               format: .RGBA8, colorSpace: nil)
            var r = Double(pixel[0]) / 255, g = Double(pixel[1]) / 255
            var b = Double(pixel[2]) / 255
            // 提亮保可读：太暗的专辑色往亮里拉，色相不动。
            let peak = max(r, g, b)
            if peak > 0.01 && peak < 0.75 {
                let k = 0.85 / peak
                r = min(1, r * k); g = min(1, g * k); b = min(1, b * k)
            }
            await MainActor.run {
                if track?.id == trackID {
                    albumColor = Color(red: r, green: g, blue: b)
                }
            }
        }
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let port = outputs.first else { routeName = ""; return }
        routeName = port.portName
        routeIsBluetooth = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
            .contains(port.portType)
    }

    private var sliderValue: Double {
        isScrubbing ? scrubValue : engine.currentTime
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 细滑块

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
            let knob: CGFloat = 11
            let x = knob / 2 + (width - knob) * CGFloat(fraction)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.28)).frame(height: 2)
                Capsule().fill(Color.white).frame(width: max(2, x), height: 2)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .offset(x: x - knob / 2)
            }
            .frame(width: width, height: 26)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !dragging {
                            dragging = true
                            onEditingChanged?(true)
                        }
                        let f = min(1, max(0, gesture.location.x / max(width, 1)))
                        value = range.lowerBound
                            + f * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged?(false)
                    }
            )
        }
        .frame(height: 26)
    }
}

/// 蓝牙符号（SF Symbols 无此图标，自绘酷狗同款笔画）。
private struct BluetoothGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.30, y: h * 0.22))
            path.addLine(to: CGPoint(x: w * 0.72, y: h * 0.38))
            path.addLine(to: CGPoint(x: w * 0.42, y: h * 0.50))
            path.addLine(to: CGPoint(x: w * 0.72, y: h * 0.62))
            path.addLine(to: CGPoint(x: w * 0.30, y: h * 0.78))
            path.addLine(to: CGPoint(x: w * 0.30, y: h * 0.22))
            path.move(to: CGPoint(x: w * 0.30, y: h * 0.50))
            path.addLine(to: CGPoint(x: w * 0.42, y: h * 0.50))
            ctx.stroke(path, with: .color(.white.opacity(0.65)), lineWidth: 1.4)
        }
        .frame(width: 11, height: 15)
    }
}
