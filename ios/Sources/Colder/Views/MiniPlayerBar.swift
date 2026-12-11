import SwiftUI

/// 迷你播放条：有正在播的歌时显示在 tab 栏上方。
/// 封面小图 + 歌名 + 播放/暂停，点一下进播放器页（state.openPlayer()）。
struct MiniPlayerBar: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        if let track = state.player.currentTrack {
            HStack(spacing: 10) {
                CoverImageView(track: track, cornerRadius: 6)
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    state.player.toggle()
                } label: {
                    Image(systemName: state.player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.12), radius: 8, x: 0, y: 2)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .onTapGesture { state.openPlayer() }
        }
    }
}

extension View {
    /// 在页面底部叠一层迷你播放条（无正在播的歌时不占地方）。
    /// RootView 不在本组手里，所以首页/搜索/历史/“我”各页自己挂这一层；
    /// 总协调如把 MiniPlayerBar 收到 RootView 里全局挂一次，这四处可删。
    func withMiniPlayerBar() -> some View {
        overlay(alignment: .bottom) { MiniPlayerBar() }
    }
}
