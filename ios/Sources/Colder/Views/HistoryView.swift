import SwiftUI

/// 历史页：本地播放历史列表（state.history），点一行播歌，右上角“清空”。
struct HistoryView: View {
    @EnvironmentObject private var state: ColderState
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            Group {
                if state.history.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("还没有播放历史")
                            .foregroundStyle(.secondary)
                        Text("播过的歌会出现在这里")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(state.history) { track in
                            Button { state.play(track, queue: state.history) } label: {
                                TrackRowView(track: track)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("历史")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !state.history.isEmpty {
                        Button("清空") { showClearConfirm = true }
                    }
                }
            }
            .confirmationDialog(
                "清空播放历史？",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("清空", role: .destructive) { state.clearHistory() }
                Button("取消", role: .cancel) {}
            }
        }
        .withMiniPlayerBar()
    }
}
