import SwiftUI

/// 播放队列面板（Lizi QueuePanelView 流程移植，colder 版）：
/// 点行切歌（按队列下标定位，同一首歌出现多次时点第几行就播第几行）；
/// 当前在播的行高亮 + 「正在播放」标记；
/// 左滑删除单行 + 头部「清空」按钮（二次确认后清空并停止）。
struct QueuePanelView: View {
    @ObservedObject var engine: PlaybackStore

    /// 关闭回调（不传时不显示关闭按钮）。
    var onClose: (() -> Void)? = nil

    @State private var showClearConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            headerRow
            if engine.queue.isEmpty {
                VStack {
                    Spacer()
                    Text("队列是空的")
                        .font(.custom("Kun2017-Regular", size: 16))
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(engine.queue.enumerated()), id: \.element.id) { index, track in
                        VStack(spacing: 0) {
                            queueRow(track: track, isCurrent: index == engine.queueIndex)
                                .onTapGesture { engine.playAt(index: index) }
                            Divider()
                                .background(Color.white.opacity(0.08))
                                .padding(.leading, 56)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                engine.removeFromQueue(at: index)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .accessibilityLabel("从队列删除 \(track.title)")
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        .alert("清空队列", isPresented: $showClearConfirm) {
            Button("清空", role: .destructive) {
                engine.clearQueue()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空队列并停止播放，此操作无法撤销。")
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("播放队列 · 共 \(engine.queue.count) 首")
                .font(.custom("Kun2017-Regular", size: 14))
                .foregroundStyle(.white)
            Spacer()
            if !engine.queue.isEmpty {
                Button {
                    showClearConfirm = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.custom("Kun2017-Regular", size: 12))
                        Text("清空")
                            .font(.custom("Kun2017-Regular", size: 12))
                    }
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .accessibilityLabel("清空队列")
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .accessibilityLabel("关闭队列")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func queueRow(track: Track, isCurrent: Bool) -> some View {
        HStack(spacing: 12) {
            coverThumb(for: track)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(isCurrent ? .white : .white.opacity(0.9))
                    .lineLimit(1)
                Text(track.artist.isEmpty ? track.platform.displayName : track.artist)
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer()
            if isCurrent {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.custom("Kun2017-Regular", size: 12))
                    Text("正在播放")
                        .font(.custom("Kun2017-Regular", size: 12))
                }
                .foregroundStyle(.white)
            } else if track.duration > 0 {
                Text(formatDuration(track.duration))
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.white.opacity(0.5))
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func coverThumb(for track: Track) -> some View {
        if let url = track.coverURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    thumbPlaceholder(title: track.title)
                }
            }
        } else {
            thumbPlaceholder(title: track.title)
        }
    }

    @ViewBuilder
    private func thumbPlaceholder(title: String) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.24), Color(white: 0.10)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            Text(String(title.prefix(1)))
                .font(.custom("Kun2017-Regular", size: 18))
                .foregroundStyle(.white)
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
