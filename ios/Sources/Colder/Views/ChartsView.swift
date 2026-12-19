import SwiftUI

/// 排行榜页（2026-12-12 用户定：tab「最近」换「排行榜」）。
/// 点进来直接是各平台音乐排行榜：顶部切平台（六平台全进，
/// 2026-12-15 用户定各平台私人漫游/推荐流卡置顶，汽水/波点
/// 无官方榜单只有推荐卡），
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
    @State private var roamLoading = false
    @State private var roamError: String?
    /// 汽水榜单目录需网页登录：就地弹补登录入口，登录后自动重试。
    @State private var needsWebLogin = false

    private let platforms: [Platform] = [.netease, .qq, .kugou, .kugouLite, .qishui, .bodian, .apple]
    // 列数按可用宽度自适应（SongCardGrid 共用逻辑）：私人漫游卡
    // 与榜单卡同尺寸、恒排第一个，iPad 加列数不撑大。

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("排行榜")
                        .font(.custom("Kun2017-Regular", size: 34))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(platforms) { p in platformChip(p) }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 16)

                    if platform == .qishui, needsWebLogin {
                        QishuiWebLoginPrompt(
                            message: loadError ?? "汽水榜单需要网页登录补全后才能看") {
                            Task { await reload() }
                        }
                        .padding(.top, 8)
                    }

                    if isLoading && boards.isEmpty {
                        ProgressView("加载排行榜…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else if let loadError, boards.isEmpty {
                        VStack(spacing: 12) {
                            Text(loadError)
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") { Task { await reload() } }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 20)
                        .padding(.top, 60)
                    } else {
                        SongCardGrid {
                            ForEach(boards) { board in
                                if board.sid == "roam" {
                                    // 私人漫游点击就播放（2026-12-15 用户定，
                                    // 全部平台都是）：直接拉推荐流整列作队列
                                    // 开始播放，不进列表页。
                                    Button { playRoam(board) } label: {
                                        boardCard(board)
                                            .overlay {
                                                if roamLoading {
                                                    ProgressView().tint(.white)
                                                        .padding(10)
                                                        .background(Color.black.opacity(0.45), in: Circle())
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(roamLoading)
                                } else {
                                    NavigationLink {
                                        ChartDetailView(board: board)
                                    } label: {
                                        boardCard(board)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                    }

                    Spacer().frame(height: verticalSizeClass == .compact ? 130 : 170)
                }
            }
            .task(id: platform) { await reload() }
            .alert("私人漫游", isPresented: Binding(
                get: { roamError != nil },
                set: { if !$0 { roamError = nil } })) {
                Button("好", role: .cancel) { roamError = nil }
            } message: {
                Text(roamError ?? "")
            }
        }
        .withMiniPlayerBar()
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        let cached = ListDiskCache.load("charts-\(platform.rawValue)", as: ChartBoard.self)
        if !cached.isEmpty { boards = Self.roamFirst(cached, platform: platform); isLoading = false }
        do {
            boards = Self.roamFirst(try await Charts.boards(platform: platform), platform: platform)
            needsWebLogin = false
            ListDiskCache.save("charts-\(platform.rawValue)", boards)
        } catch {
            loadError = (error as NSError).localizedDescription
            needsWebLogin = platform == .qishui
                && QishuiAPIService.isWebLoginRequired(error)
            // 需网页登录时保留漫游卡（漫游不靠网页 cookie），
            // 上方补登录入口登录后自动重试目录。
            boards = needsWebLogin ? [Charts.roamBoard(platform: platform)] : []
            AppLog.warn("排行榜", "\(platform.displayName) 榜单目录失败 需网页登录=\(needsWebLogin)：\(loadError ?? "")")
        }
        isLoading = false
        await enrichFirstCovers()
    }

    /// 榜单卡封面换第一名专辑图（2026-12-19 用户定）：文字与
    /// 原封面先上屏，后台 4 并发逐榜取第一名图换上；QQ/Apple
    /// 本来就是第一名图跳过，私人漫游卡不动。拿不到保留原样。
    private func enrichFirstCovers() async {
        let targets = boards.filter {
            $0.sid != "roam" && [.kugou, .kugouLite, .netease, .qishui].contains($0.platform)
        }
        guard !targets.isEmpty else { return }
        let forPlatform = platform
        var idx = 0, hits = 0
        while idx < targets.count && !Task.isCancelled && platform == forPlatform {
            let batch = Array(targets[idx..<min(idx + 4, targets.count)])
            let results = await withTaskGroup(of: (String, String, URL?).self) { group in
                for b in batch {
                    group.addTask {
                        let (title, cover) = await Charts.firstTrackCover(board: b)
                        return (b.id, title, cover)
                    }
                }
                var out: [(String, String, URL?)] = []
                for await r in group { out.append(r) }
                return out
            }
            if platform != forPlatform { return }
            for (id, title, cover) in results {
                guard let i = boards.firstIndex(where: { $0.id == id }) else { continue }
                if let cover {
                    boards[i].coverURL = cover
                    hits += 1
                    AppLog.info("排行榜", "\(boards[i].platform.displayName) 榜单 \(boards[i].name) 封面=第一名《\(title)》专辑图 已拿到")
                } else {
                    AppLog.warn("排行榜", "\(boards[i].platform.displayName) 榜单 \(boards[i].name) 第一名《\(title)》专辑图没拿到，保留原封面")
                }
            }
            idx += 4
        }
        if platform == forPlatform && hits > 0 {
            ListDiskCache.save("charts-\(platform.rawValue)", boards)
        }
        AppLog.info("排行榜", "\(forPlatform.displayName) 榜单第一名封面补图完成 \(hits)/\(targets.count)")
    }

    /// 私人漫游点击就播放：拉推荐流整列作队列直接播，不进列表页；
    /// 播放中队列快播完由 PlaybackStore 自动拉新一批续上。
    private func playRoam(_ board: ChartBoard) {
        guard !roamLoading else { return }
        roamLoading = true
        AppLog.info("漫游", "\(board.platform.displayName) 点击私人漫游，直接拉流播放")
        Task {
            do {
                let tracks = try await Charts.roamTracks(platform: board.platform)
                    .filter { !$0.sid.isEmpty }
                guard let first = tracks.first else {
                    throw colderError("\(board.platform.displayName) 漫游没有可播放歌曲")
                }
                AppLog.info("漫游", "\(board.platform.displayName) 点击播放 \(tracks.count) 首，第一首《\(first.title)》")
                state.play(first, queue: tracks, roam: board.platform)
            } catch {
                roamError = error.localizedDescription
                AppLog.warn("漫游", "\(board.platform.displayName) 点击播放失败：\(error.localizedDescription)")
            }
            roamLoading = false
        }
    }

    /// 私人漫游卡恒为网格第一个（同尺寸方形卡，不是大横幅）。
    private static func roamFirst(_ boards: [ChartBoard], platform: Platform) -> [ChartBoard] {
        [Charts.roamBoard(platform: platform)] + boards.filter { $0.sid != "roam" }
    }

    private func platformChip(_ p: Platform) -> some View {
        Button { platform = p } label: {
            HStack(spacing: 6) {
                Circle().fill(platformColor(p)).frame(width: 8, height: 8)
                Text(p.displayName)
            }
                .font(.custom("Kun2017-Regular", size: 14))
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
                    .fill(board.sid == "roam"
                          ? AnyShapeStyle(LinearGradient(
                              colors: [platformColor(board.platform), platformColor(board.platform).opacity(0.55)],
                              startPoint: .topLeading, endPoint: .bottomTrailing))
                          : AnyShapeStyle(Color(.secondarySystemBackground)))
                    .aspectRatio(1, contentMode: .fit)
                if let url = board.coverURL {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: board.sid == "roam" ? "wave.3.right.circle.fill" : "chart.bar.fill")
                            .font(.custom("Kun2017-Regular", size: 28))
                            .foregroundStyle(.secondary)
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                } else if board.sid == "roam" {
                    VStack(spacing: 6) {
                        Image(systemName: "wave.3.right.circle.fill")
                            .font(.system(size: 34))
                        Text(board.name)
                            .font(.custom("Kun2017-Regular", size: 16))
                    }
                    .foregroundStyle(.white)
                } else {
                    Image(systemName: "chart.bar.fill")
                        .font(.custom("Kun2017-Regular", size: 28))
                        .foregroundStyle(.secondary)
                }
            }
            Text(board.name)
                .font(.custom("Kun2017-Regular", size: 14))
                .lineLimit(1)
            if board.sid != "roam", !board.subtitle.isEmpty {
                Text(board.subtitle)
                    .font(.custom("Kun2017-Regular", size: 12))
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
    @State private var needsWebLogin = false

    // 列数按可用宽度自适应（SongCardGrid 共用逻辑），与首页同比例。
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if board.platform == .qishui, needsWebLogin {
                    QishuiWebLoginPrompt(
                        message: loadError ?? "汽水榜单需要网页登录补全后才能看") {
                        Task { await reload() }
                    }
                    .padding(.top, 12)
                }
                if isLoading && tracks.isEmpty {
                    ProgressView("加载歌曲…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if let loadError, tracks.isEmpty, !needsWebLogin {
                    VStack(spacing: 12) {
                        Text(loadError)
                            .font(.custom("Kun2017-Regular", size: 15))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await reload() } }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.top, 60)
                } else {
                    SongCardGrid {
                        ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                            Button { play(track) } label: {
                                VStack(alignment: .center, spacing: 0) {
                                    TrackCardView(track: track)
                                }
                                .overlay(alignment: .topLeading) {
                                    if board.sid != "roam" { Text("\(index + 1)")
                                        .font(.custom("Kun2017-Regular", size: 13))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.black.opacity(0.55), in: Capsule())
                                        .padding(6) }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                }

                Spacer().frame(height: verticalSizeClass == .compact ? 130 : 170)
            }
        }
        .navigationTitle(board.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if board.sid == "roam" {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await reload() } } label: {
                        Label("换一批", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
        }
        .task { await reload() }
        .withMiniPlayerBar()
    }

    private func reload() async {
        isLoading = true
        loadError = nil
        if board.sid != "roam" {
            let cached = ListDiskCache.load("chart-\(board.platform.rawValue)-\(board.sid)", as: Track.self)
            if !cached.isEmpty { tracks = cached; isLoading = false }
        }
        do {
            tracks = try await Charts.tracks(board: board)
            needsWebLogin = false
            if board.sid != "roam" {
                ListDiskCache.save("chart-\(board.platform.rawValue)-\(board.sid)", tracks)
            }
            isLoading = false
            if (board.platform == .kugou || board.platform == .kugouLite) && board.sid != "roam" { await enrichKugouCovers() }
            return
        } catch {
            tracks = []
            loadError = (error as NSError).localizedDescription
            needsWebLogin = board.platform == .qishui
                && QishuiAPIService.isWebLoginRequired(error)
            AppLog.warn("排行榜", "\(board.platform.displayName) 榜单 \(board.name) 歌曲失败 需网页登录=\(needsWebLogin)：\(loadError ?? "")")
        }
        isLoading = false
    }

    /// 酷狗榜内逐首补真实封面：文字先显示（tracks 已上屏），
    /// 后台 6 并发匿名搜索同名同歌手，命中换 240 档专辑封面+hash，
    /// 补不到才用 480 高清榜单封面兜底（不再放大 16x16 图标）。
    private func enrichKugouCovers() async {
        let total = tracks.count
        guard total > 0 else { return }
        var hits = 0, misses = 0, done = 0
        let svc = KugouAPIService(platform: board.platform)
        var idx = 0
        while idx < total && !Task.isCancelled {
            let batch = Array(idx..<min(idx + 6, total))
            let results = await withTaskGroup(of: (Int, Track?).self) { group in
                for i in batch {
                    let t = tracks[i]
                    group.addTask {
                        let found = await svc.searchForChartCover("\(t.title) \(t.artist)")
                        return (i, Self.bestMatch(found, for: t))
                    }
                }
                var out: [(Int, Track?)] = []
                for await r in group { out.append(r) }
                return out
            }
            if Task.isCancelled { break }
            for (i, hit) in results where i < tracks.count {
                done += 1
                if let hit, let cover = Charts.kugouCover240(hit.coverURL) {
                    tracks[i].coverURL = cover
                    if tracks[i].sid.isEmpty { tracks[i].sid = hit.sid }
                    if tracks[i].album.isEmpty { tracks[i].album = hit.album }
                    if tracks[i].duration == 0 { tracks[i].duration = hit.duration }
                    hits += 1
                } else {
                    tracks[i].coverURL = board.coverURL
                    misses += 1
                }
            }
            if done % 60 < 6 || done == total {
                AppLog.info("排行榜", "\(board.platform.displayName)榜单 \(board.name) 补封面进度 \(done)/\(total) 命中\(hits) 未中\(misses)")
            }
            idx += 6
        }
        AppLog.info("排行榜", "\(board.platform.displayName)榜单 \(board.name) 补封面完成 命中\(hits)/\(total) 未中\(misses)（未中用480榜单图兜底）")
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func bestMatch(_ found: [Track], for t: Track) -> Track? {
        let title = norm(t.title), artist = norm(t.artist)
        return found.first { norm($0.title) == title && norm($0.artist).contains(artist) }
            ?? found.first { norm($0.title) == title }
            ?? found.first { norm($0.title).contains(title) && norm($0.artist).contains(artist) }
    }

    private func play(_ track: Track) {
        // Apple Music 热门专辑/热门歌单榜卡是专辑/歌单本身：点开取其
        // 歌曲整列作队列播放（系统引擎整首），不把专辑 id 当歌播。
        if track.platform == .apple,
           track.sid.hasPrefix("album:") || track.sid.hasPrefix("playlist:") {
            Task {
                do {
                    let list: [Track]
                    if track.sid.hasPrefix("album:") {
                        list = try await AppleMusicAPIService()
                            .albumTracks(albumId: String(track.sid.dropFirst(6)))
                    } else {
                        list = try await AppleMusicAPIService().playlistTracks(
                            Playlist(sid: String(track.sid.dropFirst(9)),
                                     platform: .apple, name: track.title))
                    }
                    if let first = list.first {
                        AppLog.info("排行榜", "Apple Music 榜卡《\(track.title)》取到 \(list.count) 首，整列播放")
                        state.play(first, queue: list)
                    } else {
                        AppLog.warn("排行榜", "Apple Music 榜卡《\(track.title)》无歌曲")
                    }
                } catch {
                    AppLog.warn("排行榜", "Apple Music 榜卡《\(track.title)》取歌失败：\(error.localizedDescription)")
                }
            }
            return
        }
        // 酷狗网页榜单无 hash：先用酷狗搜索同名同歌手补 hash/封面再播。
        guard track.sid.isEmpty else {
            state.play(track, queue: tracks.filter { !$0.sid.isEmpty })
            return
        }
        Task {
            let found = await state.platforms.search("\(track.title) \(track.artist)",
                                                     platform: track.platform)
            if let hit = found.first {
                AppLog.info("排行榜", "\(track.platform.displayName)榜单点歌搜索补 hash：\(track.title) → \(hit.title)")
                state.play(hit, queue: [hit])
            } else {
                AppLog.warn("排行榜", "\(track.platform.displayName)榜单点歌搜索无结果：\(track.title)")
                state.play(track, queue: [track])
            }
        }
    }
}
