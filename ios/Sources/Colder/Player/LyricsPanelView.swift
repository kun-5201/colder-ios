import SwiftUI

/// 歌词区（Lizi LyricsZoneView 流程移植，colder 版）：
/// - 多行歌词，当前行贴底、最大最清晰；往上的行按距离逐行变淡；
///   顶部罩一层渐隐遮罩；随播放向上滚动（当前行始终贴底）；
/// - 点一行跳到该句（seek 到行起点）；点空白处什么都不做；
/// - 无歌词显示「暂无歌词」，不编假歌词，不用 ♪。
/// colder 的 LyricLine 只有起点（秒）+ 文本，无逐字/翻译，按整行显示。
struct LyricsPanelView: View {
    @ObservedObject var engine: PlaybackStore

    private var lyrics: [LyricLine] { engine.lyrics }

    /// 有效当前行：还没开唱（-1）时从第一行起；越界时夹到末行。
    private var effectiveCurrent: Int {
        guard !lyrics.isEmpty else { return 0 }
        if engine.currentLyricIndex < 0 { return 0 }
        return min(engine.currentLyricIndex, lyrics.count - 1)
    }

    private var visibleIndices: [Int] {
        guard !lyrics.isEmpty else { return [] }
        return Array(0...effectiveCurrent)
    }

    var body: some View {
        GeometryReader { geo in
            content(zoneWidth: geo.size.width, zoneHeight: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func content(zoneWidth: CGFloat, zoneHeight: CGFloat) -> some View {
        if lyrics.isEmpty {
            Text("暂无歌词")
                .font(.system(size: 16))
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else {
            ZStack(alignment: .top) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 2) {
                            ForEach(visibleIndices, id: \.self) { index in
                                let line = lyrics[index]
                                lyricRow(line: line, distance: effectiveCurrent - index)
                                    .id(index)
                                    .highPriorityGesture(
                                        TapGesture().onEnded {
                                            engine.seek(to: line.time)
                                        }
                                    )
                            }
                        }
                        .frame(minWidth: zoneWidth, maxWidth: zoneWidth,
                               minHeight: zoneHeight, alignment: .bottom)
                    }
                    .scrollDisabled(true)
                    .mask(topFadeMask)
                    .onAppear { scrollToCurrent(proxy: proxy, animated: false) }
                    .onChange(of: engine.currentLyricIndex) { _ in
                        scrollToCurrent(proxy: proxy, animated: true)
                    }
                    .onChange(of: engine.lyrics) { _ in
                        scrollToCurrent(proxy: proxy, animated: false)
                    }
                }
            }
        }
    }

    /// 顶部渐隐：0 → 30% 从透明到不透明，下方全不透明。
    private var topFadeMask: some View {
        LinearGradient(
            gradient: Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.3),
                .init(color: .black, location: 1),
            ]),
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func scrollToCurrent(proxy: ScrollViewProxy, animated: Bool) {
        guard !lyrics.isEmpty, lyrics.indices.contains(effectiveCurrent) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo(effectiveCurrent, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(effectiveCurrent, anchor: .bottom)
        }
    }

    // MARK: - 一行

    @ViewBuilder
    private func lyricRow(line: LyricLine, distance: Int) -> some View {
        let isCurrent = distance == 0
        // 透明度：当前行 1；上一行 0.55，之后每行 ×0.65。
        let opacity: Double = distance == 0 ? 1 : 0.55 * pow(0.65, Double(distance - 1))
        // 模糊：当前行 0；上一行 0.6，之后每行 +1.2。
        let blur: CGFloat = distance == 0 ? 0 : 0.6 + 1.2 * CGFloat(distance - 1)
        Text(line.text)
            .font(.system(size: isCurrent ? 22 : 16, weight: isCurrent ? .semibold : .regular))
            .foregroundStyle(isCurrent ? .white : .white.opacity(0.6))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 4)
            .opacity(opacity)
            .blur(radius: blur)
            .accessibilityLabel("歌词：\(line.text)，点按跳转到该句")
            .accessibilityAddTraits(.isButton)
    }
}
