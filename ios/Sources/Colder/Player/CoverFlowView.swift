import SwiftUI

/// 3D 封面流（Lizi CoverFlowView 流程移植，colder 版）：
/// - 透视 1100 近似（rotation3DEffect perspective 0.5 + 按透视公式算缩放）；
/// - 当前张居中放大 1.04；两侧按单张边长等比偏移、rotateY ±40°/±50°、
///   透明度 0.88/0.5，共显示 5 张；
/// - 滑动切歌：左滑上一首、右滑下一首，阈值 0.3×单张边长，跟手插值，
///   松手动画时长按实际滑距走（大封面不突兀）；
/// - 点两侧封面切歌；点当前封面 = 播放/暂停；
/// - 封面未加载先显示歌名文字占位（深色渐变底，不许白底），图一到占位消失。
struct CoverFlowView: View {
    @ObservedObject var engine: PlaybackStore

    /// 单张边长（调用方按屏宽给，如 min(240, 宽×0.55)）。
    var itemSize: CGFloat = 220

    private static let perspective3D: CGFloat = 0.5
    private static let swipeThresholdFraction: CGFloat = 0.3

    @State private var dragProgress: CGFloat = 0
    @State private var snapDuration: Double = 0.38
    @State private var holdReleaseDuration = false

    private var trackHeight: CGFloat { itemSize * 1.32 }

    private var swipeThreshold: CGFloat { itemSize * Self.swipeThresholdFraction }
    private var stepDuration: Double { 0.38 * Double(itemSize) / 188 }
    private func releaseDuration(travelSteps: CGFloat) -> Double {
        max(0.12, stepDuration * Double(max(0, min(1, travelSteps))))
    }

    private var visibleOffsets: [Int] {
        guard engine.queueIndex >= 0, !engine.queue.isEmpty else { return [0] }
        return (-2...2).filter { engine.queue.indices.contains(engine.queueIndex + $0) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            ForEach(visibleOffsets, id: \.self) { offset in
                coverItem(offset: offset)
                    .zIndex(zIndex(for: offset))
            }
        }
        .frame(width: itemSize, height: trackHeight)
        .contentShape(Rectangle())
        .gesture(swipeGesture)
        .onAppear { snapDuration = stepDuration }
        .onChange(of: engine.queueIndex) { _ in
            dragProgress = 0
            if holdReleaseDuration {
                holdReleaseDuration = false
            } else {
                snapDuration = stepDuration
            }
        }
    }

    // MARK: - 单张封面

    @ViewBuilder
    private func coverItem(offset: Int) -> some View {
        let index = engine.queueIndex + offset
        let track = engine.queue.indices.contains(index) ? engine.queue[index] : nil
        let metrics = metrics(for: offset)

        VStack(spacing: 8) {
            coverImage(for: track)
                .frame(width: itemSize, height: itemSize)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.5), radius: 18, x: 0, y: 18)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white.opacity(0.14), lineWidth: offset == 0 ? 1 : 0)
                )
            // 下方倒影：封面图垂直翻转 + 渐隐（无图时只留占位色块）。
            coverReflection(for: track)
                .frame(width: itemSize, height: itemSize * 0.3)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(width: itemSize)
        .opacity(metrics.opacity)
        .scaleEffect(metrics.scale)
        .rotation3DEffect(
            .degrees(metrics.rotateY),
            axis: (x: 0, y: 1, z: 0),
            perspective: Self.perspective3D
        )
        .offset(x: metrics.offsetX)
        .onTapGesture {
            if offset == 0 {
                engine.toggle()
            } else if engine.queue.indices.contains(index) {
                snapDuration = stepDuration
                withAnimation(.easeOut(duration: stepDuration)) {
                    engine.playAt(index: index)
                }
            }
        }
        .animation(.easeOut(duration: snapDuration), value: engine.queueIndex)
    }

    @ViewBuilder
    private func coverImage(for track: Track?) -> some View {
        if let url = track?.coverURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    coverTitlePlaceholder(title: track?.title)
                }
            }
        } else {
            coverTitlePlaceholder(title: track?.title)
        }
    }

    @ViewBuilder
    private func coverReflection(for track: Track?) -> some View {
        if let url = track?.coverURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                        .scaleEffect(y: -1)
                        .opacity(0.35)
                        .mask(LinearGradient(colors: [.black, .clear],
                                             startPoint: .top, endPoint: .bottom))
                default:
                    Color.white.opacity(0.06)
                }
            }
        } else {
            Color.white.opacity(0.06)
        }
    }

    /// 歌名文字占位：深色渐变底 + 当前歌名居中；最多 3 行，不溢出。
    @ViewBuilder
    private func coverTitlePlaceholder(title: String?) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.24), Color(white: 0.10)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Text(title ?? "")
                .font(.custom("Kun2017-Regular", size: itemSize * 0.09))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 12)
        }
    }

    // MARK: - 变换表（照抄壳版 .cf 一套，偏移按边长等比）

    private struct Metrics {
        var offsetX: CGFloat
        var scale: CGFloat
        var rotateY: Double
        var opacity: Double
    }

    private func metrics(for offset: Int) -> Metrics {
        metrics(forEffectiveOffset: Double(offset) - Double(dragProgress))
    }

    private func metrics(forEffectiveOffset effective: Double) -> Metrics {
        let clamped = min(2, max(-2, effective))
        let lo = Int(floor(clamped))
        let hi = min(2, lo + 1)
        let f = clamped - Double(lo)
        let a = baseMetrics(for: lo)
        let b = baseMetrics(for: hi)
        return Metrics(
            offsetX: a.offsetX + (b.offsetX - a.offsetX) * CGFloat(f),
            scale: a.scale + (b.scale - a.scale) * CGFloat(f),
            rotateY: a.rotateY + (b.rotateY - a.rotateY) * f,
            opacity: a.opacity + (b.opacity - a.opacity) * f
        )
    }

    private func baseMetrics(for offset: Int) -> Metrics {
        // 卡片间距拉开（用户 2026-12-11 定：太挤）：两侧偏移加大、缩放更小、
        // 转角更大，中间卡完整显示，两边只露头不贴紧。
        let step1: CGFloat = itemSize * 152 / 188
        let step2: CGFloat = itemSize * 252 / 188
        let z1: CGFloat = 170
        let z2: CGFloat = 270
        switch offset {
        case 0:
            return Metrics(offsetX: 0, scale: 1.04, rotateY: 0, opacity: 1)
        case -1:
            return Metrics(offsetX: -step1, scale: 1100 / (1100 + z1), rotateY: 45, opacity: 0.85)
        case 1:
            return Metrics(offsetX: step1, scale: 1100 / (1100 + z1), rotateY: -45, opacity: 0.85)
        case -2:
            return Metrics(offsetX: -step2, scale: 1100 / (1100 + z2), rotateY: 55, opacity: 0.45)
        case 2:
            return Metrics(offsetX: step2, scale: 1100 / (1100 + z2), rotateY: -55, opacity: 0.45)
        default:
            return Metrics(offsetX: 0, scale: 1, rotateY: 0, opacity: 0)
        }
    }

    private func zIndex(for offset: Int) -> Double {
        switch abs(offset) {
        case 0: return 5
        case 1: return 4
        default: return 3
        }
    }

    // MARK: - 手势（滑动切歌）

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                dragProgress = max(-1, min(1, value.translation.width / itemSize))
            }
            .onEnded { value in
                let dx = value.translation.width
                let progress = dx / itemSize
                guard engine.queue.count >= 2 else {
                    let duration = releaseDuration(travelSteps: abs(progress))
                    snapDuration = duration
                    withAnimation(.easeOut(duration: duration)) { dragProgress = 0 }
                    return
                }
                if abs(dx) > swipeThreshold {
                    let duration = releaseDuration(travelSteps: 1 - min(1, abs(progress)))
                    snapDuration = duration
                    withAnimation(.easeOut(duration: duration)) {
                        dragProgress = 0
                        if dx < 0 {
                            // 左滑上一首：直接按队列下标（不走 previous() 的回开头分支）。
                            let prev = (engine.queueIndex - 1 + engine.queue.count) % engine.queue.count
                            engine.playAt(index: prev)
                        } else {
                            // 右滑下一首：走 next()，和按钮一致。
                            engine.next()
                        }
                        holdReleaseDuration = true
                    }
                } else {
                    let duration = releaseDuration(travelSteps: abs(progress))
                    snapDuration = duration
                    withAnimation(.easeOut(duration: duration)) { dragProgress = 0 }
                }
            }
    }
}
