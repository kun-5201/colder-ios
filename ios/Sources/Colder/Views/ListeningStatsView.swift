import SwiftUI

/// 听歌足迹（照网易云村听歌足迹结构，用户 2026-12-20 定）：
/// 顶部总听歌时长，周/月/年切换，周期收听时长 + 已听天数 +
/// 每日柱状图。网易走官方 listen/data 接口（总时长+周月年报告）；
/// 其他平台官方无此接口，用 colder 真实累计与每日账本
/// （每日明细自 v1.0.75 起记录），来源如实标注不编。
struct ListeningStatsView: View {
    /// nil = 全部平台整合（colder 内各平台真实播放本地整合统计，
    /// 用户 2026-12-20 09:45 定）；非 nil = 单平台。
    let platform: Platform?

    @ObservedObject private var membership = MembershipStore.shared
    @State private var period: Period = .week
    @State private var officialTotal: Int?
    @State private var officialReport: NeteaseListen.Report?
    @State private var loading = false
    @State private var posterImage: UIImage?
    @State private var showPoster = false

    enum Period: String, CaseIterable {
        case week = "周", month = "月", year = "年"
        var apiType: String {
            switch self {
            case .week: return "week"
            case .month: return "month"
            case .year: return "year"
            }
        }
    }

    private var colderTotal: Int {
        if let platform { return ListeningSyncStore.totalSeconds(platform) }
        return Platform.accountPlatforms.reduce(0) {
            $0 + ListeningSyncStore.totalSeconds($1)
        }
    }
    private var totalSeconds: Int {
        // 整合视图以 colder 全平台累计为准，网易官方总时长单列对照
        // （官方含 colder 外播放，并入会重复计算）。
        if platform == nil { return colderTotal }
        return officialTotal ?? colderTotal
    }
    private var daily: [String: Int] {
        var d: [String: Int] = [:]
        if let platform {
            d = ListeningSyncStore.daily(platform)
        } else {
            for p in Platform.accountPlatforms {
                for (day, sec) in ListeningSyncStore.daily(p) {
                    d[day, default: 0] += sec
                }
            }
        }
        // 网易官方每日明细有则覆盖同日 colder 记录（官方为准）
        if platform == .netease, let official = officialReport?.daily {
            for (k, v) in official { d[k] = v }
        }
        return d
    }

    /// 周期内每日（年为每月聚合）柱子：(标签, 秒)
    private var bars: [(label: String, seconds: Int)] {
        let cal = Calendar.current
        let now = Date()
        switch period {
        case .week:
            let weekday = cal.component(.weekday, from: now) // 1=周日
            let mondayOffset = (weekday + 5) % 7
            let monday = cal.date(byAdding: .day, value: -mondayOffset, to: cal.startOfDay(for: now))!
            let names = ["一", "二", "三", "四", "五", "六", "日"]
            return (0..<7).map { i in
                let day = cal.date(byAdding: .day, value: i, to: monday)!
                return (names[i], daily[ListeningSyncStore.dayString(day)] ?? 0)
            }
        case .month:
            let range = cal.range(of: .day, in: .month, for: now)!
            let comps = cal.dateComponents([.year, .month], from: now)
            return range.map { d in
                var c = comps; c.day = d
                let date = cal.date(from: c)!
                return ("\(d)", daily[ListeningSyncStore.dayString(date)] ?? 0)
            }
        case .year:
            let year = cal.component(.year, from: now)
            return (1...12).map { m in
                let prefix = String(format: "%04d-%02d-", year, m)
                let sum = daily.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +)
                return ("\(m)月", sum)
            }
        }
    }

    private var periodSeconds: Int {
        if platform == .netease, let s = officialReport?.periodSeconds { return s }
        return bars.reduce(0) { $0 + $1.seconds }
    }

    private var listenedDays: Int { bars.filter { $0.seconds > 0 }.count }
    private var periodDays: Int { bars.count }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(platform?.displayName ?? "全部平台整合") · 总听歌时长")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                    Text(ListeningSyncStore.formatDuration(totalSeconds))
                        .font(.custom("Kun2017-Regular", size: 34))
                    if let platform, let today = membership.snapshots[platform]?.todaySeconds, today > 0 {
                        Text("今日官方听歌 \(ListeningSyncStore.formatDuration(today))")
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                    }
                    if platform == nil, let officialTotal {
                        Text("网易官方总时长 \(ListeningSyncStore.formatDuration(officialTotal))（含 colder 外播放，仅对照不并入）")
                            .font(.custom("Kun2017-Regular", size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    Text(platform != nil && officialTotal != nil
                         ? "官方总时长（网易 listen/data 接口）"
                         : "colder 内真实播放累计（本地整合，重启保留）")
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            }

            Section {
                Picker("周期", selection: $period) {
                    ForEach(Period.allCases, id: \.self) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: period) { _ in Task { await loadOfficial() } }

                VStack(alignment: .leading, spacing: 6) {
                    Text("本\(period.rawValue)收听时长")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(ListeningSyncStore.formatDuration(periodSeconds))
                            .font(.custom("Kun2017-Regular", size: 28))
                        Text("已听 \(listenedDays)/\(periodDays) \(period == .year ? "月" : "天")")
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                        if loading { ProgressView() }
                    }
                    if let title = officialReport?.achievementTitle, !title.isEmpty {
                        Text(title)
                            .font(.custom("Kun2017-Regular", size: 15))
                    }
                    if let ratio = officialReport?.nightRatio {
                        Text("夜猫子占比 \(Int((ratio * 100).rounded()))%")
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)

                barChart
                    .frame(height: 140)
                    .padding(.vertical, 4)

            // 照网易云村足迹全页卡片（用户 2026-12-20 截图）：
            // 曲风/年代/语言歌曲模型无真实字段，如实标注不编；
            // 单曲/音乐人 TOP 与唱片墙走 colder 播放历史账本。
            Section("本\(period.rawValue)曲风占比") {
                if let items = officialReport?.styles, !items.isEmpty {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack {
                            Text(item.0)
                            Spacer()
                            Text("\(Int(item.1.rounded()))%").foregroundStyle(.secondary)
                        }
                    }
                    Text("网易官方报告").font(.custom("Kun2017-Regular", size: 11)).foregroundStyle(.tertiary)
                } else {
                Text("暂无真实曲风数据（各平台歌曲接口未给曲风字段，不编）")
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.secondary)
                }
            }
            Section("本\(period.rawValue)听歌年代 TOP3") {
                if let items = officialReport?.ages, !items.isEmpty {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack {
                            Text(item.0)
                            Spacer()
                            Text("\(Int(item.1.rounded()))%").foregroundStyle(.secondary)
                        }
                    }
                    Text("网易官方报告").font(.custom("Kun2017-Regular", size: 11)).foregroundStyle(.tertiary)
                } else {
                Text("暂无真实年代数据（歌曲接口未给发行年代字段，不编）")
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.secondary)
                }
            }
            Section("本\(period.rawValue)听歌语言") {
                if let items = officialReport?.languages, !items.isEmpty {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        HStack {
                            Text(item.0)
                            Spacer()
                            Text("\(Int(item.1.rounded()))%").foregroundStyle(.secondary)
                        }
                    }
                    Text("网易官方报告").font(.custom("Kun2017-Regular", size: 11)).foregroundStyle(.tertiary)
                } else {
                Text("暂无真实语言数据（歌曲接口未给语言字段，不编）")
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.secondary)
                }
            }
            Section("本\(period.rawValue)单曲 TOP3") {
                if topSongs.isEmpty {
                    Text("本周期暂无 colder 播放记录（自 v1.0.75 起记录）")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(topSongs.enumerated()), id: \.offset) { i, song in
                      Button { playFromStats(song.track, queue: periodTracks) } label: {
                        HStack(spacing: 10) {
                            Text("\(i + 1)")
                                .foregroundStyle(.red)
                            coverThumb(song.cover)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).lineLimit(1)
                                Text(song.artist)
                                    .font(.custom("Kun2017-Regular", size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text("\(song.plays) 次")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                      }
                      .buttonStyle(.plain)
                    }
                }
            }
            Section("本\(period.rawValue)音乐人 TOP3") {
                if topArtists.isEmpty {
                    Text("本周期暂无 colder 播放记录（自 v1.0.75 起记录）")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(topArtists.enumerated()), id: \.offset) { i, artist in
                      Button { playArtist(artist.name) } label: {
                        HStack {
                            Text("\(i + 1)").foregroundStyle(.red)
                            Text(artist.name).lineLimit(1)
                            Spacer()
                            Text("\(artist.plays) 次 · \(ListeningSyncStore.formatDuration(artist.seconds))")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                      }
                      .buttonStyle(.plain)
                    }
                }
            }
            Section("本\(period.rawValue)唱片墙") {
                if albumTracks.isEmpty {
                    Text("本周期暂无唱片记录（自 v1.0.75 起记录）")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4),
                              spacing: 6) {
                        ForEach(albumTracks, id: \.id) { track in
                          Button { playFromStats(track, queue: albumTracks) } label: {
                            AsyncImage(url: track.coverURL) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFill()
                                default:
                                    Color.secondary.opacity(0.15)
                                }
                            }
                            .aspectRatio(1, contentMode: .fill)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                          }
                          .buttonStyle(.plain)
                        }
                    }
                }
                Button("生成海报 / 壁纸") { makePoster() }
            }
            } footer: {
                Text(platform == nil
                     ? "全部平台 colder 内真实播放整合；每日明细自 v1.0.75 起记录，之前的只有各平台总数。网易官方总时长含 colder 外播放，只对照不并入。"
                     : platform == .netease
                     ? "网易官方报告接口取数；每日柱子官方明细有则用官方，没有用 colder 每日记录（自 v1.0.75 起）。"
                     : "该平台没有官方听歌足迹接口，显示 colder 真实累计与每日记录（每日明细自 v1.0.75 起，之前的只有总数）。")
            }
        }
        .navigationTitle("听歌足迹")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadOfficial() }
        .sheet(isPresented: $showPoster) {
            if let posterImage {
                ShareSheet(items: [posterImage])
            }
        }
    }

    private var barChart: some View {
        let data = bars
        let maxSec = max(data.map(\.seconds).max() ?? 0, 1)
        return HStack(alignment: .bottom, spacing: period == .month ? 2 : 8) {
            ForEach(Array(data.enumerated()), id: \.offset) { _, bar in
                VStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(bar.seconds > 0 ? Color.red.opacity(0.75)
                                              : Color.secondary.opacity(0.15))
                        .frame(height: max(3, 110 * CGFloat(bar.seconds) / CGFloat(maxSec)))
                    if period != .month || Int(bar.label).map({ $0 % 5 == 1 || $0 == 30 }) == true {
                        Text(bar.label)
                            .font(.custom("Kun2017-Regular", size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    } else {
                        Text(" ")
                            .font(.custom("Kun2017-Regular", size: 10))
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }


    // MARK: 周期播放历史（colder 账本）

    private var periodRange: (from: String, to: String) {
        let cal = Calendar.current
        let now = Date()
        let to = ListeningSyncStore.dayString(now)
        switch period {
        case .week:
            let weekday = cal.component(.weekday, from: now)
            let monday = cal.date(byAdding: .day, value: -((weekday + 5) % 7),
                                  to: cal.startOfDay(for: now))!
            return (ListeningSyncStore.dayString(monday), to)
        case .month:
            let comps = cal.dateComponents([.year, .month], from: now)
            return (ListeningSyncStore.dayString(cal.date(from: comps)!), to)
        case .year:
            let year = cal.component(.year, from: now)
            return ("\(year)-01-01", to)
        }
    }

    private var periodEntries: [PlayHistoryStore.Entry] {
        let r = periodRange
        return PlayHistoryStore.entries(platform: platform, fromDay: r.from, toDay: r.to)
    }

    /// 周期内全部歌曲（去重，按次数/时长排序）：足迹点击播放时整列作队列。
    private var periodTracks: [Track] {
        var map: [String: (Track, Int, Int)] = [:]
        for e in periodEntries {
            guard let p = Platform(rawValue: e.platform) else { continue }
            let k = "\(e.platform):\(e.sid)"
            var cur = map[k] ?? (Track(sid: e.sid, platform: p, title: e.title,
                                       artist: e.artist, album: e.album,
                                       coverURL: e.cover.flatMap(URL.init(string:))), 0, 0)
            cur.1 += e.plays; cur.2 += e.seconds
            if cur.0.coverURL == nil { cur.0.coverURL = e.cover.flatMap(URL.init(string:)) }
            map[k] = cur
        }
        return map.values.sorted { ($0.1, $0.2) > ($1.1, $1.2) }.map(\.0)
    }

    private var topSongs: [(title: String, artist: String, cover: String?, plays: Int, track: Track)] {
        var plays: [String: Int] = [:]
        for e in periodEntries { plays["\(e.platform):\(e.sid)", default: 0] += e.plays }
        return periodTracks.prefix(3).map {
            (title: $0.title, artist: $0.artist, cover: $0.coverURL?.absoluteString,
             plays: plays[$0.id] ?? 0, track: $0)
        }
    }

    private func playFromStats(_ track: Track, queue: [Track]) {
        AppLog.info("听歌足迹", "点击播放 《\(track.title)》 平台=\(track.platform.displayName) 队列=\(queue.count)首")
        ColderState.shared.player.play(track, queue: queue.isEmpty ? [track] : queue)
    }

    /// 音乐人点击：播该音乐人本周期歌曲（整列作队列）。
    private func playArtist(_ name: String) {
        let queue = periodTracks.filter { $0.artist == name }
        guard let first = queue.first else { return }
        playFromStats(first, queue: queue)
    }

    private var topArtists: [(name: String, plays: Int, seconds: Int)] {
        var map: [String: (Int, Int)] = [:]
        for e in periodEntries where !e.artist.isEmpty {
            var cur = map[e.artist] ?? (0, 0)
            cur.0 += e.plays; cur.1 += e.seconds
            map[e.artist] = cur
        }
        return map.map { (name: $0.key, plays: $0.value.0, seconds: $0.value.1) }
            .sorted { ($0.plays, $0.seconds) > ($1.plays, $1.seconds) }
            .prefix(3)
            .map { $0 }
    }

    /// 唱片墙歌曲（封面去重）：点封面播该歌，整墙作队列。
    private var albumTracks: [Track] {
        var seen = Set<String>()
        var out: [Track] = []
        for track in periodTracks {
            guard let cover = track.coverURL?.absoluteString, !seen.contains(cover) else { continue }
            seen.insert(cover)
            out.append(track)
            if out.count >= 16 { break }
        }
        return out
    }

    @ViewBuilder
    private func coverThumb(_ cover: String?) -> some View {
        if let cover, let url = URL(string: cover) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image): image.resizable().scaledToFill()
                default: Color.secondary.opacity(0.15)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            Color.secondary.opacity(0.15)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    /// 海报/壁纸：足迹摘要图（总时长+周期+TOP 单曲/音乐人），
    /// 生成后系统分享（可存相册当壁纸）。
    @MainActor
    private func makePoster() {
        let poster = VStack(alignment: .leading, spacing: 14) {
            Text("听歌足迹")
                .font(.custom("Kun2017-Regular", size: 36))
            Text("\(platform?.displayName ?? "全部平台整合") · 总听歌时长")
                .foregroundStyle(.secondary)
            Text(ListeningSyncStore.formatDuration(totalSeconds))
                .font(.custom("Kun2017-Regular", size: 44))
            Text("本\(period.rawValue) \(ListeningSyncStore.formatDuration(periodSeconds)) · 已听 \(listenedDays)/\(periodDays) \(period == .year ? "月" : "天")")
            if let song = topSongs.first {
                Text("单曲 TOP1：\(song.title) — \(song.artist)（\(song.plays) 次）")
            }
            if let artist = topArtists.first {
                Text("音乐人 TOP1：\(artist.name)（\(artist.plays) 次）")
            }
            Spacer()
            Text("colder")
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(width: 390, height: 693, alignment: .topLeading)
        .background(Color(.systemBackground))
        let renderer = ImageRenderer(content: poster)
        renderer.scale = 3
        posterImage = renderer.uiImage
        showPoster = posterImage != nil
        AppLog.info("听歌足迹", "生成海报 平台=\(platform?.displayName ?? "全部整合") 成功=\(posterImage != nil)")
    }

    private func loadOfficial() async {
        // 单平台网易或整合视图都取网易官方（整合只作对照）。
        guard platform == nil || platform == .netease else { return }
        loading = true
        if officialTotal == nil {
            officialTotal = await NeteaseListen.fetchTotal()
        }
        officialReport = await NeteaseListen.fetchReport(type: period.apiType)
        loading = false
    }
}


/// 系统分享（海报存相册/发朋友）。
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
