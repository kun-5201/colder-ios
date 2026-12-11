import SwiftUI

/// 播放页占位：完整实现见 Player/PlayerView.swift（分工：播放器 + 舞台组）。
/// 布局照 Lizi/kun 播放器：封面 3D Cover Flow，歌名 + 控制在底部完整显示；
/// 舞台效果（Folia 舞台、歌词舞台）也移植进来。
struct PlayerView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack {
                if let track = state.player.currentTrack {
                    Text(track.title).font(.title2.bold())
                    Text(track.artist).foregroundStyle(.secondary)
                } else {
                    Text("未在播放").foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 40) {
                    Button { state.player.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                    Button { state.player.toggle() } label: { Image(systemName: state.player.isPlaying ? "pause.fill" : "play.fill").font(.largeTitle) }
                    Button { state.player.next() } label: { Image(systemName: "forward.fill").font(.title) }
                }
                .padding(.bottom, 40)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
