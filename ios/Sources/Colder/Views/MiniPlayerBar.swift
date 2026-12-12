import SwiftUI

/// 迷你播放条：有正在播的歌时显示在 tab 栏上方。
/// 封面小图 + 歌名 + 上一首/播放暂停/下一首，点条本身进播放器页
/// （state.openPlayer()）；按钮点按不进播放器（Button 优先于条的手势）。
struct MiniPlayerBar: View {
    var compact: Bool = false
    @EnvironmentObject private var state: ColderState

    var body: some View {
        if let track = state.player.currentTrack {
            HStack(spacing: 10) {
                CoverImageView(track: track, cornerRadius: 6)
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.custom("Kun2017-Regular", size: 14))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                // 上一首 / 播放暂停 / 下一首（切歌走 engine 原有逻辑，
                // 动态壁纸跟着换）。
                Button { state.player.previous() } label: {
                    Image(systemName: "backward.fill")
                        .font(.custom("Kun2017-Regular", size: 16))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一首")
                Button {
                    state.player.toggle()
                } label: {
                    Image(systemName: state.player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.custom("Kun2017-Regular", size: 18))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .overlay(Circle().stroke(Color.primary.opacity(0.35), lineWidth: 1.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(state.player.isPlaying ? "暂停" : "播放")
                Button { state.player.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.custom("Kun2017-Regular", size: 16))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("下一首")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            // 底改实：iOS 26 glassEffect 太透，后面列表的歌名/歌手会透出来
            // 和播放器文字叠在一起。玻璃下垫一层足够不透明的系统背景色
            // （深色模式自动变黑底），圆角仍 14，布局/尺寸/按钮不动。
            .background(Color(.systemBackground),
                        in: RoundedRectangle(cornerRadius: 18))
            // 液态玻璃（iOS 26+）：实底在下防透字，玻璃在上做质感；
            // 低版本 colderGlass 回退材质/实底。封面不加玻璃。
            .colderGlass(cornerRadius: 18)
            .overlay(RoundedRectangle(cornerRadius: 18)
                .stroke(Color(.separator), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 8, x: 0, y: 2)
            // 整条都是点击区域：点任意空白/封面/歌名处进播放器页，
            // 不只点前面一小块（Spacer/玻璃背景默认不吃点击）。
            // 上一首/播放暂停/下一首是 Button，优先于条的手势，
            // 各自独立点击，不被整条点击吞掉。
            .contentShape(RoundedRectangle(cornerRadius: 18))
            .onTapGesture { state.openPlayer() }
            .padding(.horizontal, compact ? 0 : 16)
            .padding(.bottom, compact ? 0 : 8)
        }
    }
}

/// 迷你播放条挂载：用 safeAreaInset 在页面底部留出它的位置，
/// 内容区滑到底不被迷你条和 tab 栏压住（overlay 压内容是旧 bug，
/// 首页截图歌名和 tab 文字重叠）。无正在播的歌时不占地方。
private struct MiniPlayerBarModifier: ViewModifier {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if state.player.currentTrack != nil && verticalSizeClass != .compact {
                // 竖屏单独一条在 tab 栏上方；横屏由 RootView 底部栏同排显示。
                MiniPlayerBar()
            }
        }
    }
}

extension View {
    func withMiniPlayerBar() -> some View {
        modifier(MiniPlayerBarModifier())
    }
}
