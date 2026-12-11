import SwiftUI

/// 排行榜页（2026-12-12 用户定：tab「最近」换「排行榜」）。
/// 点进来直接是各平台音乐排行榜：顶部切平台（网易/QQ/酷狗/汽水/波点），
/// 列该平台榜单（热歌榜/新歌榜/飙升榜等以接口实际为准），点榜单进去
/// 歌曲卡片式排版（竖屏 3 列、横屏 6 列，封面+歌名+歌手+名次），
/// 点歌播放。没有官方接口的平台如实显示，不编数据。
struct ChartsView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var platform: Platform = .netease
    @State private var boards: [ChartBoard] = []
    @State private var isLoading = true
    @State private var loadError: String?

    private let platforms: [Platform] = [.netease, .qq, .kugou, .qishui, .bodian]
    private var columnCount: Int { verticalSizeClass == .compact ? 6 : 3 }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14), count: columnCount)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("排行榜")
                        .font(.system(size: 34, weight: .bold))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(platforms) { p in platformChip(p) }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 16)

                    if isLoading && boards.isEmpty {
                        ProgressView("加载排行榜…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else if let loadError, boards.isEmpty {
                        VStack(spacing: 12) {
                            Text(loadError)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") { Task { await reload() } }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 20)
                        .padding(.top, 60)
                    } else {
                        LazyVGrid(columns: columns, spacing: 20) {
                            ForEach(boards) { board in
                                NavigationLink {
                                    ChartDetailView(board: board)
                                } label: {
                                    boardCard(board)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                    }

                    Spacer().frame(height: verticalSizeClass == .compact ? 110 : 90)
                }
            }
            .task(id: platform) { await reload() }
        }
        .withMiniPlayerBar()
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        do {
            boards = try await Charts.boards(platform: platform)
        } catch {
            boards = []
            loadError = (error as NSError).localizedDescription
            AppLog.warn("排行榜", "\(platform.displayName) 榜单目录失败：\(loadError ?? "")")
        }
        isLoading = false
    }

    private func platformChip(_ p: Platform) -> some View {
        Button { platform = p } label: {
            Text(p.displayName)
                .font(.system(size: 14, weight: platform == p ? .bold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(platform == p ? Color.accentColor.opacity(0.18)
                                           : Color(.secondarySystemBackground),
                            in: Capsule())
                .foregroundStyle(platform == p ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func boardCard(_ board: ChartBoard) -> some View {
        VStack(alignment: .center, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(.secondarySystemBackground))
                    .aspectRatio(1, contentMode: .fit)
                if let url = board.coverURL {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "chart.bar.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    Image(systemName: "chart.bar.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
            }
            Text(board.name)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
            if !board.subtitle.isEmpty {
                Text(board.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// 榜单详情：歌曲卡片式（竖屏 3 列、横屏 6 列，封面+歌名+歌手+名次）。
struct ChartDetailView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let board: ChartBoard
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var loadError: String?

    private var columnCount: Int { verticalSizeClass == .compact ? 6 : 3 }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14), count: columnCount)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if isLoading && tracks.isEmpty {
                    ProgressView("加载歌曲…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if let loadError, tracks.isEmpty {
                    VStack(spacing: 12) {
                        Text(loadError)
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await reload() } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.top, 60)
                } else {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                            Button { play(track) } label: {
                                VStack(alignment: .center, spacing: 0) {
                                    TrackCardView(track: track)
                                }
                                .overlay(alignment: .topLeading) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.black.opacity(0.55), in: Capsule())
                                        .padding(6)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }

                Spacer().frame(height: verticalSizeClass == .compact ? 110 : 90)
            }
        }
        .navigationTitle(board.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .withMiniPlayerBar()
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        do {
            tracks = try await Charts.tracks(board: board)
        } catch {
            tracks = []
            loadError = (error as NSError).localizedDescription
            AppLog.warn("排行榜", "\(board.platform.displayName) 榜单 \(board.name) 歌曲失败：\(loadError ?? "")")
        }
        isLoading = false
    }

    private func play(_ track: Track) {
        // 酷狗网页榜单无 hash：先用酷狗搜索同名同歌手补 hash/封面再播。
        guard track.sid.isEmpty else {
            state.play(track, queue: tracks.filter { !$0.sid.isEmpty })
            return
        }
        Task {
            let found = await state.platforms.search("\(track.title) \(track.artist)",
                                                     platform: track.platform)
            if let hit = found.first {
                AppLog.info("排行榜", "酷狗榜单点歌搜索补 hash：\(track.title) → \(hit.title)")
                state.play(hit, queue: [hit])
            } else {
                AppLog.warn("排行榜", "酷狗榜单点歌搜索无结果：\(track.title)")
                state.play(track, queue: [track])
            }
        }
    }
}
