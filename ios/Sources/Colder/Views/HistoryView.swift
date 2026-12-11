import SwiftUI

/// 历史页占位：完整实现见 Views/HistoryView.swift（分工：UI 组）。
/// 本地播放历史（UserDefaults 持久化），点一行直接播。
struct HistoryView: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        NavigationStack {
            List {
                ForEach(state.history) { track in
                    Button {
                        state.play(track, queue: state.history)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(track.title)
                            Text(track.artist).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("历史")
        }
    }
}
