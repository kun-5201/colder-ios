import SwiftUI

/// 下载列表（我的页入口）：显式下载的歌，点播本地、左滑删除、
/// 单首导出、批量多选/全部导出 zip。自动缓存不在这里。
struct DownloadsView: View {
    @EnvironmentObject private var state: ColderState
    @ObservedObject private var store = DownloadStore.shared
    @State private var selection: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @State private var message: String?
    @State private var packing = false

    var body: some View {
        Group {
            if store.records.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("暂无下载")
                        .font(.custom("Kun2017-Regular", size: 16))
                    Text("在播放页点「下载」的歌会出现在这里，可以导出到文件。Apple Music 整首是 DRM，不能下载。")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    Section {
                        ForEach(store.records) { record in
                            row(record)
                                .tag(record.id)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        store.remove(record)
                                        selection.remove(record.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    Button {
                                        exportOne(record)
                                    } label: {
                                        Label("导出", systemImage: "square.and.arrow.up")
                                    }
                                    .tint(.teal)
                                }
                                .contextMenu {
                                    Button {
                                        exportOne(record)
                                    } label: {
                                        Label("导出这首", systemImage: "square.and.arrow.up")
                                    }
                                    Button {
                                        AppLog.info("下载", "重新下载（最高可得）《\(record.track.title)》")
                                        state.player.downloadTrack(record.track, quality: nil) { ok in
                                            if !ok { message = "重新下载失败，已记日志" }
                                        }
                                    } label: {
                                        Label("重新下载最高可得", systemImage: "arrow.down.circle")
                                    }
                                    Button(role: .destructive) {
                                        store.remove(record)
                                        selection.remove(record.id)
                                    } label: {
                                        Label("删除下载", systemImage: "trash")
                                    }
                                }
                        }
                    } header: {
                        Text("\(store.records.count) 首 · \(ColderDiskCache.formatBytes(store.totalBytes))")
                    } footer: {
                        Text("点歌播本地文件；左滑删除或导出。清理缓存不会删这里的下载。")
                    }
                }
                .environment(\.editMode, $editMode)
            }
        }
        .navigationTitle("下载")
        .toolbar {
            if !store.records.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(editMode == .active ? "完成" : "多选") {
                        withAnimation {
                            editMode = editMode == .active ? .inactive : .active
                            if editMode == .inactive { selection = [] }
                        }
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    HStack {
                        Button {
                            exportBatch(store.records)
                        } label: {
                            Label("全部导出", systemImage: "archivebox")
                        }
                        .disabled(packing)
                        Spacer()
                        if packing {
                            ProgressView()
                            Text("打包中…").foregroundStyle(.secondary)
                            Spacer()
                        }
                        Button {
                            let chosen = store.records.filter { selection.contains($0.id) }
                            exportBatch(chosen)
                        } label: {
                            Label("导出所选（\(selection.count)）", systemImage: "square.and.arrow.up")
                        }
                        .disabled(packing || selection.isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: $showShare) {
            ActivityShareSheet(items: shareItems)
        }
        .alert("导出", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
        .withMiniPlayerBar()
    }

    private func row(_ record: DownloadRecord) -> some View {
        Group {
            HStack(spacing: 12) {
                CoverImageView(track: record.track, cornerRadius: 8)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.track.title)
                        .font(.custom("Kun2017-Regular", size: 15))
                        .lineLimit(1)
                    Text(record.track.artist.isEmpty ? "—" : record.track.artist)
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("\(record.track.platform.displayName)\(record.fromLX ? " · 落雪兜底" : "") · \(record.quality) · \(record.format.uppercased()) · \(ColderDiskCache.formatBytes(record.size)) · \(Self.dateText(record.date))")
                        .font(.custom("Kun2017-Regular", size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if state.player.currentTrack?.id == record.track.id, state.player.isPlaying {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundStyle(.teal)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard editMode == .inactive else { return }
            let tracks = store.records.map(\.track)
            AppLog.info("下载", "点播下载 《\(record.track.title)》 队列 \(tracks.count) 首（本地文件优先）")
            state.player.play(record.track, queue: tracks)
            state.showPlayer = true
        }
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    private func exportOne(_ record: DownloadRecord) {
        if let url = store.exportURL(for: record) {
            shareItems = [url]
            showShare = true
        } else {
            message = "导出失败：文件不存在或已损坏，已记日志。重新下载这首再导出。"
        }
    }

    private func exportBatch(_ chosen: [DownloadRecord]) {
        guard !chosen.isEmpty, !packing else { return }
        packing = true
        Task { @MainActor in
            do {
                let zip = try await store.makeZip(chosen)
                shareItems = [zip]
                showShare = true
            } catch {
                AppLog.error("导出", "批量打包失败：\(error.localizedDescription)")
                message = "打包失败：\(error.localizedDescription)"
            }
            packing = false
        }
    }
}

/// 下载音质选择：最高可得 + 全部 7 档，与播放音质分开存。
/// 在播放页点下载时选一档立即下；在我的页选则存为默认。
struct DownloadQualityPickerView: View {
    var onPick: (AudioQuality?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Button {
                DownloadQualitySettings.select(nil)
                onPick(nil)
                dismiss()
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("最高可得（默认）").foregroundStyle(.primary)
                        Text("从全景声逐档往下试，官方→云盘→落雪源，实际档如实显示")
                            .font(.custom("Kun2017-Regular", size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if DownloadQualitySettings.selected == nil {
                        Image(systemName: "checkmark").foregroundStyle(.blue)
                    }
                }
                .contentShape(Rectangle())
            }
            ForEach(AudioQuality.allCases.reversed()) { quality in
                Button {
                    DownloadQualitySettings.select(quality)
                    onPick(quality)
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(quality.displayName).foregroundStyle(.primary)
                            Text("\(quality.detail)；拿不到自动逐档往下并报实际档")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if DownloadQualitySettings.selected == quality {
                            Image(systemName: "checkmark").foregroundStyle(.blue)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
        }
        .navigationTitle("下载音质")
        .navigationBarTitleDisplayMode(.inline)
    }
}
