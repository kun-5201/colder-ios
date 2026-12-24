import AVFoundation
import MediaPlayer
import Combine
import Foundation
import UIKit

/// 循环模式：顺序到底停住 / 全部循环 / 单曲循环。
enum RepeatMode: String, CaseIterable {
    case off, all, one

    var iconName: String {
        switch self {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

/// 播放记忆开关（用户 2026-12-15 定：记住上次歌曲/队列/进度/
/// 平台/播放模式，重启恢复暂停待播；设置里可关，默认开）。
enum PlaybackMemorySettings {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "colder.playbackMemory.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.playbackMemory.enabled") }
    }
}

/// 听歌时长同步账本（2026-12-16 日志定位：网易累计 7.1 小时
/// 账号页只显示“已同步 83 秒”——旧 status 每批覆盖、只剩最后一
/// 批秒数；QQ 46 次 500003、酷狗熔断 27 次失败后秒数直接丢弃，
/// 无重试。现改为：每段实际收听先入持久待同步队列，平台确认
/// 成功才记入累计已同步并出队，失败保留待重试，账号页显示
/// 累计已同步 + 待同步真实秒数。只存曲目元数据，不存凭证。）
enum ListeningSyncStore {
    struct Entry: Codable {
        var track: Track
        var seconds: Int
        var firstAt: Double
    }
    private static let pendingKey = "colder.listening.pending.v1"
    static func totalKey(_ p: Platform) -> String { "colder.listening.total.\(p.rawValue)" }
    static func totalSeconds(_ p: Platform) -> Int {
        UserDefaults.standard.integer(forKey: totalKey(p))
    }
    // 每日听歌账本（听歌足迹周/月/年统计）：platform -> yyyy-MM-dd -> 秒。
    // 自 v1.0.75 起真实播放结算时记录；此前只有累计总数、无每日明细，
    // 统计页如实说明，不回填编造。
    private static let dailyKey = "colder.listening.daily.v1"
    static func recordDaily(_ p: Platform, seconds: Int) {
        guard seconds > 0 else { return }
        var all = dailyAll()
        let day = dayString(Date())
        var per = all[p.rawValue] ?? [:]
        per[day, default: 0] += seconds
        if per.count > 400 {
            for k in per.keys.sorted().prefix(per.count - 400) { per[k] = nil }
        }
        all[p.rawValue] = per
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: dailyKey)
        }
    }
    static func dailyAll() -> [String: [String: Int]] {
        guard let data = UserDefaults.standard.data(forKey: dailyKey),
              let v = try? JSONDecoder().decode([String: [String: Int]].self, from: data)
        else { return [:] }
        return v
    }
    static func daily(_ p: Platform) -> [String: Int] { dailyAll()[p.rawValue] ?? [:] }
    static func dayString(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
    /// 时长文案：X小时Y分 / Y分 / Z秒（足迹页与账号行共用）。
    static func formatDuration(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)小时\((seconds % 3600) / 60)分" }
        if seconds >= 60 { return "\(seconds / 60)分" }
        return "\(seconds)秒"
    }
    static func syncedKey(_ p: Platform) -> String { "colder.listening.synced.\(p.rawValue)" }
    static func statusKey(_ p: Platform) -> String { "colder.listening.status.\(p.rawValue)" }
    private static func retryKey(_ p: Platform) -> String { "colder.listening.nextRetry.\(p.rawValue)" }

    static func pending() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: pendingKey),
              let list = try? JSONDecoder().decode([Entry].self, from: data)
        else { return [] }
        return list
    }
    private static func save(_ list: [Entry]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: pendingKey)
        }
    }
    static func pendingSeconds(_ p: Platform) -> Int {
        pending().filter { $0.track.platform == p }.reduce(0) { $0 + $1.seconds }
    }
    static func syncedSeconds(_ p: Platform) -> Int {
        let v = UserDefaults.standard.integer(forKey: syncedKey(p))
        if v > 0 { return v }
        // 旧版 status 只存最后一批秒数（如“已同步 83 秒”），
        // 以它为累计下限种子，不虚报此前未知总量。
        if let s = UserDefaults.standard.string(forKey: statusKey(p)),
           s.hasPrefix("已同步"),
           let n = Int(s.filter(\.isNumber)), n > 0 {
            UserDefaults.standard.set(n, forKey: syncedKey(p))
            return n
        }
        return 0
    }
    /// 入队：同曲合并（小段攒满 10 秒才发，防误触刷时长，
    /// 暂停/切歌的零头不再丢）。
    static func enqueue(track: Track, seconds: Int) {
        guard seconds > 0 else { return }
        var list = pending()
        if let i = list.firstIndex(where: { $0.track.id == track.id }) {
            list[i].seconds += seconds
            list[i].track = track
        } else {
            list.append(Entry(track: track, seconds: seconds,
                              firstAt: Date().timeIntervalSince1970))
        }
        // 上限防无限膨胀：保留最近 500 首待同步。
        if list.count > 500 { list = Array(list.suffix(500)) }
        save(list)
        refreshStatus(track.platform)
    }
    static func refreshStatus(_ p: Platform) {
        let synced = syncedSeconds(p)
        let pending = pendingSeconds(p)
        let text = pending > 0
            ? "已同步累计 \(synced) 秒，待同步 \(pending) 秒"
            : "已同步累计 \(synced) 秒"
        UserDefaults.standard.set(text, forKey: statusKey(p))
    }
    private static var draining = false
    private static func failCountKey(_ p: Platform) -> String { "colder.listening.failCount.\(p.rawValue)" }
    /// 逐条上报待同步队列；成功记累计并出队，失败保留并对该
    /// 平台指数退避（10 分→30 分→2 小时→6 小时封顶，QQ
    /// 500003 通道被拒是确定性失败，2026-12-19 日志同一笔
    /// 723s 每 10 分钟刷一次共 11 次；退避拉长+日志只首次
    /// WARN、后续 DEBUG，秒数不丢、通道恢复后自动补报）。
    /// reporter 由 PlaybackStore.bind 接 registry。
    @MainActor
    static func drain(reporter: @escaping (Track, Int) async throws -> Void) {
        guard !draining else { return }
        draining = true
        Task { @MainActor in
            defer { draining = false }
            var list = pending()
            var i = 0
            while i < list.count {
                let entry = list[i]
                let p = entry.track.platform
                let nextRetry = UserDefaults.standard.double(forKey: retryKey(p))
                guard entry.seconds >= 10,
                      Date().timeIntervalSince1970 >= nextRetry else { i += 1; continue }
                do {
                    try await reporter(entry.track, entry.seconds)
                    let synced = syncedSeconds(p) + entry.seconds
                    UserDefaults.standard.set(synced, forKey: syncedKey(p))
                    UserDefaults.standard.removeObject(forKey: retryKey(p))
                    UserDefaults.standard.removeObject(forKey: failCountKey(p))
                    AppLog.info("听歌时长", "\(p.displayName)《\(entry.track.title)》上报成功 \(entry.seconds)s，累计已同步 \(synced)s")
                    list.remove(at: i)
                    save(list)
                    refreshStatus(p)
                } catch {
                    let fails = UserDefaults.standard.integer(forKey: failCountKey(p)) + 1
                    UserDefaults.standard.set(fails, forKey: failCountKey(p))
                    let backoff: TimeInterval = [600, 1800, 7200, 21600][min(fails - 1, 3)]
                    UserDefaults.standard.set(
                        Date().timeIntervalSince1970 + backoff, forKey: retryKey(p))
                    let msg = "\(p.displayName)《\(entry.track.title)》上报失败 \(entry.seconds)s 保留待重试（第\(fails)次失败，退避\(Int(backoff / 60))分钟）：\(error.localizedDescription)"
                    if fails == 1 { AppLog.warn("听歌时长", msg) } else { AppLog.debug("听歌时长", msg) }
                    refreshStatus(p)
                    i += 1
                }
            }
        }
    }
}

/// 播放历史账本（听歌足迹单曲/音乐人 TOP、唱片墙）：自 v1.0.75 起
/// 真实播放结算时记录，重启保留。曲风/年代/语言歌曲模型无此字段，
/// 足迹页如实标注暂无真实数据，不编。
enum PlayHistoryStore {
    struct Entry: Codable, Identifiable {
        var id: String { "\(platform):\(sid):\(day)" }
        var platform: String
        var sid: String
        var title: String
        var artist: String
        var album: String
        var cover: String?
        var day: String
        var seconds: Int
        var plays: Int
    }
    private static let key = "colder.playHistory.v1"
    static func all() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let v = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return v
    }
    static func record(track: Track, seconds: Int, countPlay: Bool) {
        guard seconds > 0 else { return }
        var list = all()
        let day = ListeningSyncStore.dayString(Date())
        if let i = list.firstIndex(where: {
            $0.platform == track.platform.rawValue && $0.sid == track.sid && $0.day == day
        }) {
            list[i].seconds += seconds
            if countPlay { list[i].plays += 1 }
            if list[i].cover == nil { list[i].cover = track.coverURL?.absoluteString }
        } else {
            list.append(Entry(platform: track.platform.rawValue, sid: track.sid,
                              title: track.title, artist: track.artist, album: track.album,
                              cover: track.coverURL?.absoluteString, day: day,
                              seconds: seconds, plays: countPlay ? 1 : 0))
        }
        if list.count > 3000 { list = Array(list.suffix(3000)) }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    /// 周期内条目（platform nil=全部整合）。
    static func entries(platform: Platform?, fromDay: String, toDay: String) -> [Entry] {
        all().filter {
            $0.day >= fromDay && $0.day <= toDay
                && (platform == nil || $0.platform == platform!.rawValue)
        }
    }
}

/// 播放记忆快照：只存曲目元数据（不存直链/凭证，续播时重新
/// 取链，过期直链不会被复活）。
struct PlaybackMemorySnapshot: Codable {
    var queue: [Track]
    var queueIndex: Int
    var position: TimeInterval
    var repeatMode: String
    var isShuffled: Bool
    var platform: String
    var savedAt: Date
}

/// 播放系统（用户 2026-12-12 定：播放系统就用 lizikun 的）。
///
/// 照搬 lizikun `PlaybackStore` 的核心架构与行为，适配 colder 接口；
/// lizikun 与 Lizi 模型深度耦合的部分不搬（云盘/
/// 质量阶梯/降档重试、喜欢、睡眠定时、待播下一首、启动恢复上次曲目）。
/// 锁屏/远程命令拆到 `NowPlayingCoordinator`，直链失败的代理重试拆到
/// `AudioProxyLoader`，与 lizikun 三文件分工一致。旧 `PlayerEngine` 已删，
/// 公开 API 与旧引擎保持兼容（视图层只改类型名），AppLog 埋点全保留。
///
/// 搬过来的 lizikun 行为：
/// - AVPlayer 常驻一只，0.25 秒 periodic observer 只装一次；
/// - 取链代际（generation）：新点播/停播时 +1 并取消在飞的取链/歌词任务，
///   旧任务回来对不上代际就退，绝不盖到新歌头上；
/// - 音频会话 `.playback` + `.mixWithOthers`，启动只设类别、第一次真正
///   播放才激活，激活不闩死（中断/后台丢会话后能重激活）；
/// - 中断 began 暂停并记 wasPlaying、ended 强制恢复（不等 shouldResume）；
///   输出路由旧设备拔掉（耳机/蓝牙）同步暂停态；回前台时 UI 认为在播就
///   补激活+续播，治「假在播没声」；
/// - 随机上一首也随机挑、全部循环时上一首/下一首绕回另一端；
///   随机/循环模式写盘，重启保留；
/// - seek 零容差；item 状态/结束/中途失败观察每次换 item 重建并带代际
///   守门，旧观察不串台；直链 item 失败自动走音频代理重试一次（每首
///   只一次），代理也失败才报错停住；
/// - resume 时没有 item / 已报错就重新取链起播，不假装在播。
///
/// 取链路：官方 `streamResolver`（`bind(registry:)` 接五平台 registry）
/// → 失败先试云盘匹配 `cloudStreamResolver`（用户 2026-12-12 网盘功能，
/// 实现另一路接线）→ 再走 LX 自定义源兜底 `lxStreamResolver` → 三路都
/// 取不到停住并把原因写进 `errorMessage`，不编假地址、不静默跳歌。
///
/// 切歌换壁纸：手动下一首、手动上一首、歌自然播完三条路都先调
/// `onTrackChanged`（state 接上后换静态图）再切歌；上一首点一次
/// 直接切上一首（不先重播本首），顺序到底停住不算切歌、不换壁纸。
@MainActor
final class PlaybackStore: ObservableObject {
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    /// 可拖动总时长：item 时长没回来时用曲目自带时长兜底，
    /// 否则进度条被 disabled、拖不动（DJ 等平台 item 时长晚到）。
    var effectiveDuration: TimeInterval {
        if duration > 0 { return duration }
        let d = currentTrack?.duration ?? 0
        return (d.isFinite && d > 0) ? min(d, 86400) : 0
    }
    /// seek 进行中守门：目标位置 + 截止时间。seek 未落地前
    /// periodic observer 报的旧位置不许把进度拉回去。
    private var seekTarget: TimeInterval?
    private var seekDeadline: Date?
    private var seekGeneration = 0
    /// 拖动进度条时的预览位置：只驱动界面（滑块/时间/歌词）
    /// 实时跟随手指，不动播放器；松手 seek 后清空。
    @Published var scrubPreviewTime: TimeInterval?
    var displayTime: TimeInterval { scrubPreviewTime ?? currentTime }
    var displayLyricIndex: Int {
        guard scrubPreviewTime != nil else { return currentLyricIndex }
        return ColderLyricsParser.currentLineIndex(lines: lyrics, at: displayTime)
    }
    @Published private(set) var queue: [Track] = []
    @Published private(set) var queueIndex = 0
    @Published private(set) var lyrics: [LyricLine] = []
    @Published private(set) var currentLyricIndex: Int = -1
    @Published private(set) var errorMessage: String?
    @Published private(set) var streamQuality: String?
    @Published private(set) var isFromLX = false
    @Published var volume: Double = 1.0 {
        didSet { player.volume = Float(max(0, min(1, volume))) }
    }
    @Published private(set) var repeatMode: RepeatMode = .off
    @Published private(set) var isShuffled = false

    /// 私人漫游模式（2026-12-15 用户定：点击就播放、自动更新）：
    /// 漫游平台非空时队列快播完自动拉新一批续上，不断流不重复，
    /// 不显示歌曲清单。普通点歌/清空队列退出漫游。
    private(set) var roamPlatform: Platform?
    private var roamSeenIDs = Set<String>()
    private var roamRefilling = false
    private var roamSession = 0

    /// 切歌的回调（state 接上后换静态图）：手动下一首、手动上一首、
    /// 歌自然播完三条路各调一次；同一条换壁纸路径，不要另写一套。
    var onTrackChanged: (() -> Void)?

    /// 取链解析器：总协调接线。默认未接线时 play 会报“播放服务未接线”。
    var streamResolver: ((Track) async throws -> StreamInfo)?
    /// 歌词解析器：总协调接线（平台 lyrics 接口）。
    var lyricsResolver: ((Track) async throws -> [LyricLine])?
    /// 云盘匹配：官方取链失败后先试它（网盘实现另一路接线，未接线时
    /// 跳过直接走 LX）。命中回直链 + 音质说明，未命中抛错。
    var cloudStreamResolver: ((Track) async throws -> (url: URL, quality: String))?
    /// LX 自定义源兜底：总协调接线 `LXFallback.resolve(track:)`。
    var lxStreamResolver: ((Track) async throws -> StreamInfo)?
    /// 播放实测失败后换源重取：排除已失败的链，逐源往下试
    /// （总协调接线 `LXFallback.resolve(track:excludingURLs:)`）。
    /// 未接线时回落 lxStreamResolver 并靠同链守门防原地打转。
    var lxRetryResolver: ((Track, Set<String>) async throws -> StreamInfo)?
    /// 听歌时长同步：实际收听秒数上报平台账号（bind 时接 registry）。
    var listeningReporter: ((Track, Int) async throws -> Void)?
    /// 喜欢同步（锁屏/灵动岛收藏星用，bind 时接 registry）。
    var likeHandler: ((Track, Bool) async throws -> Void)?
    /// 定时关闭：截止时间 / 播完当前歌曲。剩余时间界面显示，
    /// 可取消；到时暂停并清锁屏控制器。
    @Published var sleepDeadline: Date?
    @Published var sleepAfterCurrent = false
    private var sleepTask: Task<Void, Never>?

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel(); sleepTask = nil
        sleepAfterCurrent = false
        guard let minutes, minutes > 0 else {
            sleepDeadline = nil
            AppLog.info("播放", "定时关闭已取消")
            return
        }
        let deadline = Date().addingTimeInterval(Double(minutes) * 60)
        sleepDeadline = deadline
        AppLog.info("播放", "定时关闭 \(minutes) 分钟后")
        sleepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60_000_000_000)
            guard let self, !Task.isCancelled, self.sleepDeadline == deadline else { return }
            self.fireSleepTimer()
        }
    }

    func setSleepAfterCurrent() {
        sleepTask?.cancel(); sleepTask = nil
        sleepDeadline = nil
        sleepAfterCurrent = true
        AppLog.info("播放", "定时关闭：播完当前歌曲")
    }

    func cancelSleepTimer() { setSleepTimer(minutes: nil) }

    private func fireSleepTimer() {
        sleepDeadline = nil
        sleepAfterCurrent = false
        AppLog.info("播放", "定时关闭到时，暂停并清锁屏控制器")
        pause()
        // 不能直接清 nowPlayingInfo：pause() 触发的合并式
        // writeNowPlaying 是异步 Task，稍后会把信息写回来，
        // 岛清不掉。走 coordinator 的抑制式清除。
        nowPlaying.clearNowPlaying()
    }

    private var listenedTrack: Track?
    private var listenedSeconds: Double = 0
    private var listenedTotalForTrack: Double = 0
    private var playCountedForTrack = false
    private var lastTickTime: Double?

    /// 把一个 PlatformRegistry 接进来（总协调在 ColderState.init 里调一次）：
    /// `player.bind(registry: platforms)`。
    func bind(registry: PlatformRegistry) {
        streamResolver = { [weak registry] track in
            guard let registry else {
                throw NSError(domain: "colder", code: 404,
                              userInfo: [NSLocalizedDescriptionKey: "播放服务未接线"])
            }
            return try await registry.streamURL(for: track)
        }
        lyricsResolver = { [weak registry] track in
            guard let registry else { return [] }
            return try await registry.lyrics(for: track)
        }
        listeningReporter = { [weak registry] track, seconds in
            guard let registry else { return }
            try await registry.reportListening(track: track, seconds: seconds)
        }
        // 启动即重试上次未同步成功的听歌时长（退避到期才发）。
        if let reporter = listeningReporter {
            ListeningSyncStore.drain(reporter: reporter)
        }
        likeHandler = { [weak registry] track, liked in
            guard let registry else { return }
            try await registry.setLiked(track: track, liked: liked)
        }
    }

    // MARK: - 内部

    private let player = AVPlayer()
    private let proxyLoader = AudioProxyLoader()
    private let nowPlaying = NowPlayingCoordinator()
    private var timeObserver: Any?
    private var itemStatusObserver: NSKeyValueObservation?
    private var itemObservers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []
    /// 取链代际：新点播/停播时 +1，在飞任务回来对不上就退。
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    /// 试听/直链失败兜底任务：必须可取消，切歌时与 loadTask
    /// 一起取消（旧写法裸 Task 不取消，旧歌兜底继续跑 LX
    /// 与当前歌抢 JS 队列，2026-12-19 日志旧代际丢弃）。
    private var fallbackTask: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    /// 当前这首歌的直链地址（代理重试用它重新拉流）。
    private var currentDirectURL: URL?
    /// 当前 item 若走代理，它的 colder-audio:// 地址（换 item 后释放映射）。
    private var currentProxyURL: URL?
    /// 这首歌是否已走过一次音频代理重试（每首只一次）。
    private var proxyTried = false
    /// 官方直链播放实测失败后转云盘/LX 只试一次，防循环。
    private var officialFailureFallbackTried = false
    /// LX/云盘链播放实测失败（Cannot Open 等）换源重取轮次，
    /// 每首最多 2 轮（2026-12-19 日志：LX 链探活 206 却播不
    /// 开、代理同链也失败后直接停住，共 6 次）。已失败链记
    /// 集合传给重取解析器排除，绝不无限重试同一条死链。
    private var streamRetryRound = 0
    private var failedStreamURLs: Set<String> = []
    /// 当前直链是否来自云盘匹配（云盘 CDN 域名任意，代理重试按 LX 同款
    /// 不限域名放行，不能按平台白名单拦）。
    private var isFromCloud = false
    /// 已处理过失败的 item（status failed 与 failedToEnd 可能双发，只处理一次）。
    private var lastFailedItemID: ObjectIdentifier?
    /// Apple Music 整首引擎（applicationMusicPlayer，懒创建：非 AM
    /// 点播全程不碰 MediaPlayer）。usingAppleMusicPlayer=true 时
    /// 播放/暂停/进度/seek 都走它，AVPlayer 停着，绝不同时出声。
    private var appleMusicPlayer: AppleMusicPlayer?
    private var usingAppleMusicPlayer = false
    /// 正在取链/prepare 的代际（双播修复）：非 nil 时 resume/toggle
    /// 不许把旧引擎拉起来，pause 则推进代际把在飞起播作废。
    private var pendingGeneration: Int?
    private var amPreviewChecked = false
    /// 卡顿恢复：当前 item 的 stall 次数与恢复任务（见
    /// handleStalled）。换 item/切歌清零。
    private var stallCount = 0
    private var stallRecoveryTask: Task<Void, Never>?
    /// 整首缓存下载任务：等缓冲充足再下，不与流播抢带宽。
    private var cacheDownloadTask: Task<Void, Never>?
    private var audioSessionActivated = false
    private var wasPlayingBeforeInterruption = false

    private static let repeatModeKey = "colder.player.repeatMode"
    private static let shuffleKey = "colder.player.isShuffled"
    private static let memoryKey = "colder.playbackMemory.snapshot.v1"
    /// 播放记忆节流：进度 tick 每 0.25 秒来，落盘最多 5 秒一次；
    /// 暂停/seek/切歌/退后台强制落盘，不丢最后位置。
    private var lastMemorySave = Date.distantPast
    /// 本次启动是否已恢复过记忆（只恢复一次，不盖用户新点播）。
    private var memoryRestored = false

    init() {
        // 随机与循环重启后保留（缺省：顺序、不随机；旧值非法时回落缺省）。
        if let raw = UserDefaults.standard.string(forKey: Self.repeatModeKey),
           let mode = RepeatMode(rawValue: raw) {
            repeatMode = mode
        }
        isShuffled = UserDefaults.standard.bool(forKey: Self.shuffleKey)
        configureAudioSession()
        player.volume = Float(volume)
        // 卡顿策略：等缓冲够再起播/续播（默认也是 true，写死
        // 防以后改动误关）；item 侧 preferredForwardBufferDuration
        // 与暂停预缓冲在 startPlayback 设置。
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.handleTimeUpdate(time) }
        }
        sessionObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        // 输出路由变化（耳机/蓝牙拔掉）：系统会自己把 AVPlayer 停掉，
        // 不监听的话 isPlaying 还挂着 true，UI 显示在播、实际没声。
        sessionObservers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleRouteChange(note) }
        })
        // 回前台补激活：后台丢会话后 .ended 可能漏掉；只在 UI 认为在播时
        // 补一道（会话重激活 + 续播），没在播时什么都不做，不抢别的 App。
        sessionObservers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidBecomeActive() }
        })
        // 退后台/被杀前强制落盘播放记忆：只靠 5 秒节流的话，
        // 划掉 App 时最后几秒进度会丢。
        for name in [UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification] {
            sessionObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.savePlaybackMemory(force: true) }
            })
        }
        nowPlaying.bind(store: self)
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        itemStatusObserver?.invalidate()
        for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: - 音频会话（lizikun：类别先设、播放才激活、激活不闩死）

    private func configureAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])  // 不混音：colder 是主播放 App，锁屏/系统岛控制器靠它成为 Now Playing
        } catch {
            // 后台音频失败不挡前台播放；错误留在日志里。
            AppLog.error("播放", "音频会话设置失败：\(error.localizedDescription)")
        }
    }

    /// setActive(true) 在已激活时是空操作，随时调都安全；第一次成功记一笔，
    /// 之后成功不记（每首起播都调，记了刷屏），失败永远记。
    private func ensureAudioSessionActive() {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if !audioSessionActivated {
                audioSessionActivated = true
                AppLog.debug("播放", "音频会话已激活（首次播放）")
            }
        } catch {
            AppLog.error("播放", "音频会话激活失败：\(error.localizedDescription)")
            // 激活失败也不拦着播；媒体播放时系统自己也会激活。
        }
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            // Apple Music 系统引擎自己处理中断；我们 pause() 会
            // 把刚起播的整首杀掉（2026-12-14 日志：整首已起播
            // 后 0.03s 音频中断开始→暂停，Music 无法播放）。
            // prepare/起播验证期间 using 标记已立（见
            // startAppleMusicTrack），pending 的 Apple 曲目同样
            // 不许 pause() 推进代际作废在飞起播。
            if usingAppleMusicPlayer
                || (pendingGeneration != nil && currentTrack?.platform == .apple) {
                AppLog.info("播放", "音频中断开始（Apple Music 系统引擎，不暂停）")
                wasPlayingBeforeInterruption = false
                return
            }
            wasPlayingBeforeInterruption = isPlaying || pendingGeneration != nil
            if isPlaying || pendingGeneration != nil {
                AppLog.info("播放", "音频中断开始，暂停（中断前在播/取链中）")
                pause()
            }
        case .ended:
            // 强制恢复——不等系统给 .shouldResume（系统常常不带，旧代码
            // 就此死停）。中断前在播、且当前曲目还在就重激活会话再续播。
            if wasPlayingBeforeInterruption, currentTrack != nil {
                wasPlayingBeforeInterruption = false
                AppLog.info("播放", "音频中断结束，强制续播")
                resume()
            } else {
                wasPlayingBeforeInterruption = false
            }
        @unknown default:
            break
        }
    }

    /// 只在旧设备拔掉时同步状态（不自动恢复：拔掉耳机后从扬声器突然
    /// 出声是错的，用户自己按播放再续）；新设备接上什么都不做。
    private func handleRouteChange(_ note: Notification) {
        guard let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
              reason == .oldDeviceUnavailable else { return }
        guard isPlaying else { return }
        if usingAppleMusicPlayer {
            // 系统引擎自己会停；只同步 UI 状态，不走 pause()
            // （pause 会推进代际/停双引擎，拔耳机后点播放还要能续）。
            AppLog.info("播放", "输出设备拔掉（Apple Music 系统引擎），同步暂停态")
            isPlaying = false
            nowPlaying.writeNowPlaying()
            return
        }
        AppLog.info("播放", "输出设备拔掉（耳机/蓝牙），暂停")
        pause()
    }

    private func handleDidBecomeActive() {
        guard isPlaying, pendingGeneration == nil else { return }
        ensureAudioSessionActive()
        if usingAppleMusicPlayer {
            silenceAVPlayer()
            // 系统引擎回前台：只同步进度，不重播；真被停了才原地续播。
            if let am = appleMusicPlayer {
                currentTime = am.currentPlaybackTime
                updateLyricIndex()
                if !am.isPlaying { am.resume() }
            }
            nowPlaying.writeNowPlaying()
            return
        }
        // 切后台再回来绝不重播：player 还在播就什么都不做，只同步进度；
        // 真被系统停了（rate=0）才原地续播，item 还在不重新取链。
        stopAppleMusicEngine()
        let t = player.currentTime().seconds
        if t.isFinite, t >= 0 { currentTime = t; updateLyricIndex() }
        if player.timeControlStatus == .playing || player.rate > 0 {
            AppLog.debug("播放", "回前台仍在播，进度=\(Int(currentTime))s，不重播")
            nowPlaying.writeNowPlaying()
            return
        }
        AppLog.debug("播放", "回前台补激活续播 进度=\(Int(currentTime))s")
        resume()
    }

    // MARK: - 播放记忆

    /// 落盘当前歌曲/队列/进度/平台/模式。开关关或无当前曲目不写；
    /// 队列上限 1000 首防 UserDefaults 膨胀。
    func savePlaybackMemory(force: Bool = false) {
        guard PlaybackMemorySettings.enabled, let track = currentTrack,
              !queue.isEmpty, queue.indices.contains(queueIndex) else { return }
        if force, !usingAppleMusicPlayer, player.currentItem != nil {
            let t = player.currentTime().seconds
            if t.isFinite, t >= 0 { currentTime = t }
        }
        let now = Date()
        if !force, now.timeIntervalSince(lastMemorySave) < 5 { return }
        lastMemorySave = now
        let capped = Array(queue.prefix(1000))
        let snapshot = PlaybackMemorySnapshot(
            queue: capped,
            queueIndex: min(queueIndex, capped.count - 1),
            position: max(0, currentTime),
            repeatMode: repeatMode.rawValue,
            isShuffled: isShuffled,
            platform: track.platform.rawValue,
            savedAt: now)
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: Self.memoryKey)
        }
    }

    func clearPlaybackMemory() {
        UserDefaults.standard.removeObject(forKey: Self.memoryKey)
    }

    /// 设置开关：关掉立即清记忆，不恢复；打开只影响之后保存/下次启动。
    func setPlaybackMemoryEnabled(_ on: Bool) {
        PlaybackMemorySettings.enabled = on
        if !on { clearPlaybackMemory() }
        AppLog.info("播放记忆", on ? "已开启" : "已关闭并清除记忆")
    }

    /// 启动恢复：只恢复界面状态（当前曲目/队列/进度/模式）暂停
    /// 待播，不取链不出声；点播放（首页壁纸卡片/迷你播放器/
    /// 播放器页）走 resume() 重新取链从记忆进度续播。
    /// 返回恢复到的平台（界面同步当前平台），无记忆回 nil。
    @discardableResult
    func restorePlaybackMemoryIfNeeded() -> Platform? {
        guard !memoryRestored else { return currentTrack?.platform }
        memoryRestored = true
        guard PlaybackMemorySettings.enabled, currentTrack == nil,
              let data = UserDefaults.standard.data(forKey: Self.memoryKey),
              let snapshot = try? JSONDecoder().decode(PlaybackMemorySnapshot.self, from: data),
              !snapshot.queue.isEmpty,
              snapshot.queue.indices.contains(snapshot.queueIndex) else {
            AppLog.info("播放记忆", "无可恢复记忆（开关=\(PlaybackMemorySettings.enabled)）")
            return nil
        }
        queue = snapshot.queue
        queueIndex = snapshot.queueIndex
        let track = queue[queueIndex]
        currentTrack = track
        duration = (track.duration.isFinite && track.duration > 0) ? min(track.duration, 86400) : 0
        // 进度贴到歌尾（上次已播完）就从头待播，不停在最后一秒。
        currentTime = (duration > 0 && snapshot.position >= duration - 2)
            ? 0 : max(0, snapshot.position)
        if let mode = RepeatMode(rawValue: snapshot.repeatMode) {
            repeatMode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: Self.repeatModeKey)
        }
        isShuffled = snapshot.isShuffled
        UserDefaults.standard.set(isShuffled, forKey: Self.shuffleKey)
        isPlaying = false
        AppLog.info("播放记忆", "已恢复 《\(track.title)》- \(track.artist) 平台=\(track.platform.displayName) 队列=\(queue.count)首 下标=\(queueIndex) 进度=\(Int(currentTime))s 循环=\(repeatMode.rawValue) 随机=\(isShuffled)，暂停待播")
        fetchLyrics(track: track, gen: generation)
        nowPlaying.writeNowPlaying()
        return track.platform
    }

    // MARK: - 播放控制

    func play(_ track: Track, queue: [Track], roam: Platform? = nil) {
        // 同一首正在取链时重复点播不重启：重启会 cancel 在飞任务，
        // 官方/云盘/LX 连环 CancellationError（2026-12-12 真机日志：
        // 连点同一首，LX 每次刚调脚本就被 cancelled）。
        if currentTrack?.id == track.id, pendingGeneration != nil, errorMessage == nil {
            AppLog.info("播放", "同一首正在取链，忽略重复点播 《\(track.title)》")
            return
        }
        AppLog.info("播放", "点歌 \(track.platform.displayName)《\(track.title)》- \(track.artist)，队列 \(queue.count) 首")
        let q = queue.isEmpty ? [track] : queue
        self.queue = q
        queueIndex = q.firstIndex(of: track) ?? 0
        roamSession += 1
        roamPlatform = roam
        roamSeenIDs = roam == nil ? [] : Set(q.map { Self.roamKey($0) })
        roamRefilling = false
        if let roam {
            AppLog.info("漫游", "\(roam.displayName) 私人漫游开始播放 \(q.count) 首，队列剩余≤3首自动拉新一批")
        }
        loadCurrent()
        savePlaybackMemory(force: true)
        maybeRefillRoam()
    }

    private static func roamKey(_ t: Track) -> String {
        let norm = { (x: String) in x.lowercased().filter { $0.isLetter || $0.isNumber } }
        return t.id + "|" + norm(t.title) + "|" + norm(t.artist)
    }

    /// 漫游自动更新：剩余 ≤3 首时后台拉新一批，去重后拼到队尾；
    /// 全重复最多连拉 3 批；失败记日志，下次切歌再试，不断流。
    func maybeRefillRoam() {
        guard let platform = roamPlatform, !roamRefilling else { return }
        let remaining = queue.count - 1 - queueIndex
        guard remaining <= 3 else { return }
        roamRefilling = true
        let session = roamSession
        AppLog.info("漫游", "\(platform.displayName) 队列剩余 \(remaining) 首，自动拉新一批")
        Task { @MainActor in
            defer { if session == roamSession { roamRefilling = false } }
            for attempt in 1...3 {
                guard session == roamSession, roamPlatform == platform else { return }
                do {
                    let batch = try await Charts.roamTracks(platform: platform)
                    guard session == roamSession, roamPlatform == platform else { return }
                    let fresh = batch.filter {
                        !$0.sid.isEmpty && !roamSeenIDs.contains(Self.roamKey($0))
                    }
                    if fresh.isEmpty {
                        AppLog.info("漫游", "\(platform.displayName) 第\(attempt)批 \(batch.count) 首全重复，再拉一批")
                        continue
                    }
                    fresh.forEach { roamSeenIDs.insert(Self.roamKey($0)) }
                    queue += fresh
                    AppLog.info("漫游", "\(platform.displayName) 自动续上 \(fresh.count) 首，队列共 \(queue.count) 首（已播去重池 \(roamSeenIDs.count)）")
                    savePlaybackMemory(force: true)
                    return
                } catch {
                    AppLog.warn("漫游", "\(platform.displayName) 自动拉新失败（第\(attempt)次）：\(error.localizedDescription)，下次切歌再试")
                    return
                }
            }
            AppLog.warn("漫游", "\(platform.displayName) 连拉3批全重复，暂不续，下次切歌再试")
        }
    }

    /// 长按卡片「下一首播放」：插入当前队列下一首（队列空则直接播）。
    func playNext(_ track: Track) {
        if queue.isEmpty || currentTrack == nil {
            play(track, queue: [track]); return
        }
        queue.removeAll { $0.id == track.id && queue.firstIndex(of: $0) != queueIndex }
        let at = min(queueIndex + 1, queue.count)
        queue.insert(track, at: at)
        savePlaybackMemory(force: true)
        AppLog.info("播放", "下一首播放已插入 《\(track.title)》 队列=\(queue.count)首 位置=\(at)")
    }

    func playAt(index: Int) {
        guard queue.indices.contains(index) else { return }
        queueIndex = index
        loadCurrent()
        savePlaybackMemory(force: true)
        maybeRefillRoam()
    }

    func toggle() {
        if currentTrack == nil {
            // 首页壁纸卡片播放按钮：启动没恢复到（开关后开/记忆
            // 后到）时先恢复记忆再续播，点一下就能继续上次。
            restorePlaybackMemoryIfNeeded()
        }
        guard currentTrack != nil else { return }
        AppLog.info("播放", isPlaying ? "暂停" : "继续播放")
        if isPlaying { pause() } else { resume() }
    }

    /// 继续播放：没有 item（还没取到链/已被停）或已报错时重新取链起播，
    /// 不拿 player.play() 空转假装在播；暂停后恢复（item 还在）直接播。
    func resume() {
        guard currentTrack != nil else { return }
        guard pendingGeneration == nil else {
            AppLog.info("播放", "取链/prepare 进行中，忽略 resume，防旧引擎复活双播")
            return
        }
        ensureAudioSessionActive()
        if usingAppleMusicPlayer {
            silenceAVPlayer()
            if appleMusicPlayer?.nowPlayingStoreID == nil {
                // 系统队列已播完：重新整首起播，不假装续播。
                loadCurrent()
            } else {
                appleMusicPlayer?.resume()
                isPlaying = true
                nowPlaying.writeNowPlaying()
            }
            return
        }
        // errorMessage 里有「官方失败已转自定义源」这类在播提示，不是
        // 致命错误——旧代码见 errorMessage 就 loadCurrent() 从头重播，
        // 切后台回前台必重播（2026-12-13 真机）。只有 item 没了/真
        // failed 才重新取链，且带上当前进度续播，不从 0 开始。
        stopAppleMusicEngine()
        if let item = player.currentItem, item.status != .failed {
            player.play()
            isPlaying = true
            nowPlaying.writeNowPlaying()
        } else {
            let t = player.currentTime().seconds
            let resumeAt = (t.isFinite && t > 1) ? t : currentTime
            AppLog.info("播放", "resume 无可用 item，重新取链续播 进度=\(Int(resumeAt))s")
            loadCurrent(resumeAt: resumeAt)
        }
    }

    func pause() {
        flushListening()
        // 双播修复：暂停必须同时停住两个引擎（回落试听/竞态时
        // usingAppleMusicPlayer 标记可能与实际发声引擎不一致，
        // 只停一个会剩一个继续响）。取链/prepare 进行中暂停则
        // 推进代际，在飞任务回来一律丢弃，不许暂停后自己起播。
        if pendingGeneration != nil {
            AppLog.info("播放", "取链/prepare 进行中暂停，作废在飞起播 gen=\(generation)")
            advanceGeneration()
        }
        player.pause()
        appleMusicPlayer?.pause()
        isPlaying = false
        savePlaybackMemory(force: true)
        nowPlaying.writeNowPlaying()
    }

    /// 静默 AVPlayer 并清 item（切到系统引擎/回前台同步时用）。
    private func silenceAVPlayer() {
        player.pause()
        if player.currentItem != nil {
            player.replaceCurrentItem(with: nil)
            clearItemObservers()
        }
    }

    func next() {
        guard !queue.isEmpty else { return }
        guard let target = advanceTarget() else {
            if roamPlatform != nil { maybeRefillRoam() }
            // 顺序到底停住：最后一首且循环关时不切歌，也不换壁纸。
            AppLog.debug("播放", "下一首已到队尾且循环关，停住不切")
            return
        }
        AppLog.info("播放", "切歌来源=下一首，换壁纸")
        onTrackChanged?()
        playAt(index: target)
    }

    func previous() {
        guard !queue.isEmpty else { return }
        // 用户 2026-12-13 定：点一次直接上一首，不再先重播本首要点第二次。
        var target: Int?
        if isShuffled, queue.count > 1 {
            var idx = queueIndex
            while idx == queueIndex { idx = Int.random(in: 0..<queue.count) }
            target = idx
        } else if queueIndex > 0 {
            target = queueIndex - 1
        } else if repeatMode == .all {
            target = queue.count - 1
        }
        guard let target else {
            seek(to: 0)
            return
        }
        AppLog.info("播放", "切歌来源=上一首，换壁纸")
        onTrackChanged?()
        playAt(index: target)
    }

    /// 下一首的目标下标（手动下一首与播完自动进共用）：随机挑一首不一样
    /// 的；顺序 +1；全部循环绕回队首；顺序到底返回 nil（停住）。
    private func advanceTarget() -> Int? {
        if roamPlatform != nil {
            // 漫游顺序播新歌，不随机回旧歌、不绕回队首重复。
            return queueIndex + 1 < queue.count ? queueIndex + 1 : nil
        }
        if isShuffled, queue.count > 1 {
            var idx = queueIndex
            while idx == queueIndex { idx = Int.random(in: 0..<queue.count) }
            return idx
        }
        if queueIndex + 1 < queue.count { return queueIndex + 1 }
        if repeatMode == .all, !queue.isEmpty { return 0 }
        return nil
    }

    func seek(to time: TimeInterval) {
        let total = effectiveDuration
        guard total > 0, time.isFinite else {
            AppLog.warn("播放", "seek 忽略：总时长=\(Int(total))s 目标=\(time)")
            return
        }
        let t = max(0, min(total, time))
        scrubPreviewTime = nil
        AppLog.info("播放", "seek 请求 \(Int(currentTime))s → \(Int(t))s / \(Int(total))s 平台=\(currentTrack?.platform.displayName ?? "-")")
        if usingAppleMusicPlayer {
            appleMusicPlayer?.seek(to: t)
            currentTime = t
            updateLyricIndex()
            savePlaybackMemory(force: true)
            nowPlaying.writeNowPlaying()
            return
        }
        if player.currentItem == nil {
            // 记忆恢复待播还没取链：拖进度只记位置，点播放从这里续。
            currentTime = t
            updateLyricIndex()
            savePlaybackMemory(force: true)
            nowPlaying.writeNowPlaying()
            return
        }
        seekGeneration += 1
        let gen = seekGeneration
        seekTarget = t
        seekDeadline = Date().addingTimeInterval(6)
        currentTime = t
        updateLyricIndex()
        savePlaybackMemory(force: true)
        nowPlaying.writeNowPlaying()
        // 流式音频零容差 seek 常被 AVPlayer 判失败（finished=false）
        // 或长时间不落地，进度随即被 observer 拉回原处，看起来
        // 就是「拖不动」。先给 1 秒容差，失败/落点偏差大再用
        // 无限容差重试一次。
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600)) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekGeneration == gen else { return }
                let actual = self.player.currentTime().seconds
                if finished, actual.isFinite, abs(actual - t) <= 3 {
                    self.seekTarget = nil; self.seekDeadline = nil
                    self.currentTime = actual
                    self.updateLyricIndex()
                    AppLog.info("播放", "seek 落地 \(Int(actual))s")
                    return
                }
                AppLog.warn("播放", "seek 未落地 finished=\(finished) 实际=\(actual.isFinite ? Int(actual) : -1)s 目标=\(Int(t))s，无限容差重试")
                self.seekDeadline = Date().addingTimeInterval(6)
                self.player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                                 toleranceBefore: .positiveInfinity,
                                 toleranceAfter: .positiveInfinity) { [weak self] finished2 in
                    Task { @MainActor in
                        guard let self, self.seekGeneration == gen else { return }
                        let actual2 = self.player.currentTime().seconds
                        self.seekTarget = nil; self.seekDeadline = nil
                        if actual2.isFinite, actual2 >= 0 {
                            self.currentTime = actual2
                            self.updateLyricIndex()
                        }
                        AppLog.info("播放", "seek 重试完成 finished=\(finished2) 实际=\(actual2.isFinite ? Int(actual2) : -1)s")
                    }
                }
            }
        }
    }

    /// 循环模式切换（顺序 → 全部循环 → 单曲循环；切完即写盘，重启保留）。
    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
        UserDefaults.standard.set(repeatMode.rawValue, forKey: Self.repeatModeKey)
        savePlaybackMemory(force: true)
        rebuildAppleMusicQueueIfNeeded()
    }

    func toggleShuffle() {
        setShuffled(!isShuffled)
    }

    /// 随机开关（切完即写盘，重启保留）。
    func setShuffled(_ on: Bool) {
        isShuffled = on
        UserDefaults.standard.set(on, forKey: Self.shuffleKey)
        savePlaybackMemory(force: true)
        rebuildAppleMusicQueueIfNeeded()
    }

    /// 随机/循环变了，系统引擎的队列段要按新规则重拼（保进度重起）。
    private func rebuildAppleMusicQueueIfNeeded() {
        guard usingAppleMusicPlayer, currentTrack?.platform == .apple else { return }
        loadCurrent(resumeAt: currentTime, autoplay: isPlaying)
    }

    func setVolume(_ value: Double) {
        volume = min(max(value, 0), 1)
    }

    /// 系统播放卡收藏星：本地 likedIDs 立即翻转 + 平台同步，
    /// 失败回滚（与播放页 toggleLike 同一口径）。
    func toggleLikeFromRemote() {
        guard let track = currentTrack else { return }
        let key = "colder.player.liked"
        var ids = (UserDefaults.standard.string(forKey: key) ?? "")
            .split(separator: ",").map(String.init)
        let nowLiked = !ids.contains(track.id)
        if nowLiked { ids.append(track.id) } else { ids.removeAll { $0 == track.id } }
        UserDefaults.standard.set(ids.joined(separator: ","), forKey: key)
        nowPlaying.writeNowPlaying()
        AppLog.info("喜欢", "系统卡收藏星 《\(track.title)》 -> \(nowLiked ? "喜欢" : "取消")")
        Task { @MainActor in
            do {
                try await likeHandler?(track, nowLiked)
            } catch {
                var cur = (UserDefaults.standard.string(forKey: key) ?? "")
                    .split(separator: ",").map(String.init)
                if nowLiked { cur.removeAll { $0 == track.id } } else { cur.append(track.id) }
                UserDefaults.standard.set(cur.joined(separator: ","), forKey: key)
                nowPlaying.writeNowPlaying()
                AppLog.warn("喜欢", "系统卡收藏同步失败已回滚：\(error.localizedDescription)")
            }
        }
    }

    func retry() {
        guard currentTrack != nil else { return }
        loadCurrent(resumeAt: currentTime)
    }

    /// 全音质下载（用户 2026-12-17 定解锁全音质下载）：
    /// 所选档（nil=最高可得，从全景声起）逐档往下试，
    /// 每档官方→云盘→落雪源（含内置 17 源+自加源，聆澜优先
    /// 由 LX 注册表顺序保证）；实际档达到所选档才立即下，
    /// 达不到先留作候选继续试其他来源/更低档，最后下能拿到
    /// 的最高实际档并如实显示，绝不低档冒充高档。
    /// 云盘/落雪内部本身逐档降（落雪脚本档位 ladder），只在
    /// 起始档试一次并记实际档，避免重复慢试。Apple DRM 拒绝。
    func downloadCurrent(quality: AudioQuality? = DownloadQualitySettings.selected,
                         completion: @escaping (Bool) -> Void) {
        guard let track = currentTrack else { completion(false); return }
        downloadTrack(track, quality: quality, completion: completion)
    }

    func downloadTrack(_ track: Track,
                       quality: AudioQuality? = DownloadQualitySettings.selected,
                       completion: @escaping (Bool) -> Void) {
        if track.platform == .apple {
            AppLog.warn("下载", "Apple Music 整首是 DRM，不能下载为文件 《\(track.title)》")
            errorMessage = "Apple Music 整首是 DRM，不能下载"
            completion(false); return
        }
        let startTier = quality ?? .atmos
        let existing = DownloadStore.shared.record(for: track)
        if let existing, quality == nil,
           AudioQuality.rank(ofLabel: existing.quality) >= AudioQuality.atmos.rank {
            AppLog.info("下载", "《\(track.title)》已下载最高档 \(existing.quality)，无需重下")
            completion(true); return
        }
        ColderDiskCache.setEnabled(true)
        AppLog.info("下载", "全音质下载开始 《\(track.title)》 平台=\(track.platform.displayName) 起始档=\(startTier.displayName)\(quality == nil ? "（最高可得）" : "") 已有=\(existing?.quality ?? "无")")
        Task { @MainActor in
            struct Candidate {
                var url: URL
                var label: String
                var rank: Int
                var fromLX: Bool
                var source: String
                var tier: AudioQuality
            }
            var best: Candidate?
            func consider(_ c: Candidate) {
                if best == nil || c.rank > best!.rank { best = c }
            }
            let tiers = AudioQuality.allCases
                .filter { $0.rank <= startTier.rank }
                .sorted { $0.rank > $1.rank }
            var triedCloud = false
            var triedLX = false
            for tier in tiers {
                let qt = self.qualityTrack(track, selected: tier)
                // 官方
                do {
                    if let info = try await self.streamResolver?(qt) {
                        let rank = AudioQuality.rank(ofLabel: info.quality)
                        AppLog.info("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=官方 结果=成功 实际档=\(info.quality.isEmpty ? "未知" : info.quality)")
                        let c = Candidate(url: info.url, label: info.quality, rank: rank,
                                          fromLX: info.fromLX, source: "官方", tier: tier)
                        if rank >= tier.rank {
                            completion(await self.finishDownload(track: track, candidateURL: c.url,
                                label: c.label, fromLX: c.fromLX, source: c.source,
                                requested: startTier, existing: existing))
                            return
                        }
                        consider(c)
                    } else {
                        AppLog.warn("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=官方 结果=无地址")
                    }
                } catch {
                    AppLog.warn("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=官方 结果=失败 \(error.localizedDescription)")
                }
                // 云盘（只试一次，文件质量固定）
                if !triedCloud {
                    triedCloud = true
                    if let cloud = self.cloudStreamResolver {
                        do {
                            let hit = try await cloud(qt)
                            let rank = AudioQuality.rank(ofLabel: hit.quality)
                            AppLog.info("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=云盘 结果=成功 实际档=\(hit.quality.isEmpty ? "未知" : hit.quality)")
                            let c = Candidate(url: hit.url, label: hit.quality, rank: rank,
                                              fromLX: false, source: "云盘", tier: tier)
                            if rank >= tier.rank {
                                completion(await self.finishDownload(track: track, candidateURL: c.url,
                                    label: c.label, fromLX: c.fromLX, source: c.source,
                                    requested: startTier, existing: existing))
                                return
                            }
                            consider(c)
                        } catch {
                            AppLog.warn("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=云盘 结果=失败 \(error.localizedDescription)")
                        }
                    }
                }
                // 落雪源（内部逐档降，只在起始档试一次）
                if !triedLX {
                    triedLX = true
                    if let lx = self.lxStreamResolver {
                        do {
                            let info = try await lx(qt)
                            let rank = AudioQuality.rank(ofLabel: info.quality)
                            AppLog.info("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=落雪 结果=成功 实际档=\(info.quality.isEmpty ? "未知" : info.quality)")
                            let c = Candidate(url: info.url, label: info.quality, rank: rank,
                                              fromLX: true, source: "落雪", tier: tier)
                            if rank >= tier.rank {
                                completion(await self.finishDownload(track: track, candidateURL: c.url,
                                    label: c.label, fromLX: c.fromLX, source: c.source,
                                    requested: startTier, existing: existing))
                                return
                            }
                            consider(c)
                        } catch {
                            AppLog.warn("下载", "尝试 平台=\(track.platform.displayName) 档位=\(tier.displayName) 来源=落雪 结果=失败 \(error.localizedDescription)")
                        }
                    }
                }
                // 已有候选达到下一档水平：不用再逐档空试，
                // 直接下候选并如实报实际档。
                if let best, best.rank >= tier.rank - 1, tier != tiers.last {
                    AppLog.info("下载", "已有候选实际档=\(best.label) 来源=\(best.source)，不再逐档空试")
                    break
                }
            }
            if let best {
                completion(await self.finishDownload(track: track, candidateURL: best.url,
                    label: best.label, fromLX: best.fromLX, source: best.source,
                    requested: startTier, existing: existing))
            } else {
                AppLog.error("下载", "《\(track.title)》全音质下载失败：\(startTier.displayName) 起逐档官方/云盘/落雪都没拿到")
                self.errorMessage = "下载失败：\(startTier.displayName) 及以下各档官方/云盘/落雪都没拿到，已记日志"
                completion(false)
            }
        }
    }

    /// 下载候选直链落盘并登记；实际档标签与文件格式对账：
    /// 格式是 FLAC 而标签更低时按无损标，标签未知不冒充。
    private func finishDownload(track: Track, candidateURL src: URL, label: String,
                                fromLX: Bool, source: String,
                                requested: AudioQuality,
                                existing: DownloadRecord?) async -> Bool {
        let rank = AudioQuality.rank(ofLabel: label)
        if let existing, AudioQuality.rank(ofLabel: existing.quality) > rank, rank > 0 {
            AppLog.info("下载", "已有下载实际档=\(existing.quality) 高于本次能拿到的 \(label)，不降级覆盖")
            errorMessage = "已下载 \(existing.quality)，本次最高只拿到 \(label)，未降级覆盖"
            return true
        }
        guard src.scheme == "http" || src.scheme == "https" else {
            AppLog.error("下载", "候选地址 scheme 不支持 来源=\(source)")
            errorMessage = "下载失败：地址不支持"
            return false
        }
        var req = URLRequest(url: src)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let referers: [Platform: String] = [
            .netease: "https://music.163.com/", .qq: "https://y.qq.com/",
            .kugou: "https://www.kugou.com/", .kugouLite: "https://www.kugou.com/", .qishui: "https://music.douyin.com/",
            .bodian: "https://www.kuwo.cn/", .apple: "https://music.apple.com/",
            .lx: "https://music.163.com/"]
        if let r = referers[track.platform] {
            req.setValue(r, forHTTPHeaderField: "Referer")
        }
        do {
            let (tmp, resp) = try await URLSession.shared.download(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let format = ColderDiskCache.audioExtension(ofFileAt: tmp) else {
                AppLog.error("下载", "《\(track.title)》下载文件失败 http=\(code) 来源=\(source)")
                errorMessage = "下载失败（http \(code)），已记日志"
                return false
            }
            var actualLabel = label
            if format == "flac", rank < AudioQuality.lossless.rank {
                actualLabel = "无损 FLAC"
            } else if actualLabel.isEmpty {
                actualLabel = "未知档（\(format.uppercased())）"
            }
            let key = ColderDiskCache.audioKey(platform: track.platform.rawValue,
                                               id: track.sid,
                                               quality: "dl-\(rank)")
            ColderDiskCache.storeFile(at: tmp, kind: .audio, key: key)
            guard let cached = ColderDiskCache.cachedAudioFile(key: key) else {
                AppLog.error("下载", "《\(track.title)》落盘后找不到文件")
                errorMessage = "下载失败：落盘失败，已记日志"
                return false
            }
            let ok = DownloadStore.shared.register(track: track, sourceFile: cached,
                                                   quality: actualLabel, fromLX: fromLX)
            if ok {
                if AudioQuality.rank(ofLabel: actualLabel) < requested.rank {
                    errorMessage = "\(requested.displayName) 没拿到，已下载实际档 \(actualLabel)（\(format.uppercased())）"
                    AppLog.warn("下载", "所选档 \(requested.displayName) 没拿到，实际下载 \(actualLabel) 格式=\(format) 来源=\(source)")
                } else {
                    errorMessage = nil
                    AppLog.info("下载", "下载完成 《\(track.title)》 实际档=\(actualLabel) 格式=\(format) 来源=\(source)")
                }
            }
            return ok
        } catch {
            AppLog.error("下载", "《\(track.title)》下载失败：\(error.localizedDescription)")
            errorMessage = "下载失败：\(error.localizedDescription)"
            return false
        }
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let removedCurrent = index == queueIndex
        queue.remove(at: index)
        if queue.isEmpty {
            stop()
            return
        }
        if removedCurrent {
            queueIndex = min(index, queue.count - 1)
            loadCurrent()
        } else if index < queueIndex {
            queueIndex -= 1
        }
        savePlaybackMemory(force: true)
        // 系统引擎队列段里可能还含刚删的歌，重拼保进度。
        if !removedCurrent { rebuildAppleMusicQueueIfNeeded() }
    }

    func clearQueue() {
        stop()
    }

    /// 停止并清空：先推进代际取消在飞取链（免得停播后取链回来又起播），
    /// 再停 player、释放代理映射、清状态、清锁屏信息。
    private func stop() {
        roamSession += 1
        roamPlatform = nil
        roamSeenIDs = []
        roamRefilling = false
        advanceGeneration()
        flushListening()
        stopAppleMusicEngine()
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearItemObservers()
        if let currentProxyURL { proxyLoader.release(url: currentProxyURL) }
        currentProxyURL = nil
        currentDirectURL = nil
        proxyTried = false
        officialFailureFallbackTried = false
        streamRetryRound = 0
        failedStreamURLs = []
        lastFailedItemID = nil
        currentTrack = nil
        queue = []
        queueIndex = 0
        lyrics = []
        currentLyricIndex = -1
        currentTime = 0
        duration = 0
        isPlaying = false
        errorMessage = nil
        streamQuality = nil
        isFromLX = false
        isFromCloud = false
        clearPlaybackMemory()
        nowPlaying.writeNowPlaying()
    }

    /// 代际 +1，并取消所有进行中的取链/歌词任务。唯一的代际入口：
    /// 新点播（loadCurrent）与停播（stop）都走这里，不各自加一。
    @discardableResult
    private func advanceGeneration() -> Int {
        generation += 1
        pendingGeneration = nil
        loadTask?.cancel()
        loadTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        stallCount = 0
        cacheDownloadTask?.cancel()
        cacheDownloadTask = nil
        return generation
    }

    // MARK: - 取链 + 装载

    /// 音质档映射（用户 2026-12-12 定，照 lizikun AudioQuality）：
    /// 标准/高品质/无损/高解析 → 各平台取链认的 quality 串，
    /// 平台没有的档由各 API ladder 自动降到最高可用，不编。
    /// 官方/云盘/落雪三腿都用映射后的 track（落雪 128k/320k/flac/flac24bit）。
    private func qualityTrack(_ track: Track, selected: AudioQuality = .current) -> Track {
        var t = track
        switch (track.platform, selected) {
        case (.netease, .standard): t.quality = "standard"
        case (.netease, .high): t.quality = "higher"
        case (.netease, .exhigh): t.quality = "exhigh"
        case (.netease, .lossless): t.quality = "lossless"
        case (.netease, .hires): t.quality = "hires"
        case (.netease, .master), (.netease, .atmos): t.quality = "jymaster"
        case (_, .standard): t.quality = "128k"
        case (_, .high): t.quality = "192k"
        case (_, .exhigh): t.quality = "320k"
        case (_, .lossless): t.quality = "flac"
        case (_, .hires): t.quality = track.platform == .lx ? "flac24bit" : "hires"
        case (_, .master): t.quality = "master"
        case (_, .atmos): t.quality = "atmos"
        }
        return t
    }

    /// 切档后当前歌按新档重新取链，保持进度（音质 UI 调）。
    func reloadCurrentForQualityChange() {
        guard currentTrack != nil else { return }
        if currentTrack?.platform == .apple {
            AppLog.info("音质", "Apple Music 音质由系统按订阅决定，不重取链")
            return
        }
        AppLog.info("音质", "切档重取链 档位=\(AudioQuality.current.displayName) 进度=\(Int(currentTime))s 播放中=\(isPlaying)")
        // 保进度也保暂停态：暂停时切档不许自己响起来。
        loadCurrent(resumeAt: currentTime, autoplay: isPlaying)
    }

    private func loadCurrent(resumeAt: Double = 0, autoplay: Bool = true) {
        guard queue.indices.contains(queueIndex) else {
            AppLog.warn("播放", "loadCurrent 队列下标越界 index=\(queueIndex) count=\(queue.count)")
            return
        }
        let track = qualityTrack(queue[queueIndex])
        AppLog.info("播放", "开始取链 \(track.platform.displayName)《\(track.title)》- \(track.artist) sid长度=\(track.sid.count) 选档=\(AudioQuality.current.displayName) 请求音质=\(track.quality ?? "默认")")
        if currentTrack?.id != track.id { flushListening() }
        // 双播修复：切歌立刻同时停两个引擎再取链。旧写法 AM→AM
        // 只暂停、AV 旧歌取链期间继续响、回落试听时系统引擎
        // 还留着队列，暂停/恢复/回前台都会把另一个引擎拉起来。
        silenceAVPlayer()
        stopAppleMusicEngine()
        let gen = advanceGeneration()
        pendingGeneration = gen
        AppLog.info("播放", "引擎仲裁 gen=\(gen) 双引擎已停，待起播 \(track.platform.displayName)《\(track.title)》")
        // 同一首重取链（切档/重试/回前台续播）：歌词保留不
        // 清空重拉，免得切档后歌词消失十几秒等跨平台搜索。
        let sameTrack = currentTrack?.id == track.id
        currentTrack = track
        currentTime = resumeAt
        duration = (track.duration.isFinite && track.duration > 0) ? min(track.duration, 86400) : 0
        if !sameTrack || lyrics.isEmpty {
            lyrics = []
            currentLyricIndex = -1
        }
        errorMessage = nil
        streamQuality = nil
        isFromLX = false
        isFromCloud = false
        isPlaying = false
        currentDirectURL = nil
        proxyTried = false
        officialFailureFallbackTried = false
        streamRetryRound = 0
        failedStreamURLs = []
        lastFailedItemID = nil
        nowPlaying.writeNowPlaying()

        if !sameTrack || lyrics.isEmpty {
            fetchLyrics(track: track, gen: gen)
        } else {
            AppLog.info("歌词", "同一首重取链，保留现有歌词 \(lyrics.count) 行不重拉")
            updateLyricIndex()
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            if track.platform == .apple {
                // Apple Music 先走系统整首引擎；失败/地区无曲才回落试听，
                // 原因写进界面，不假装整首。落雪不兜底 Apple Music。
                if let reason = await self.startAppleMusicTrack(
                    track: track, gen: gen, resumeAt: resumeAt, autoplay: autoplay) {
                    guard gen == self.generation, self.currentTrack?.id == track.id else { return }
                    AppLog.warn("AppleMusic", "整首起播未成：\(reason)，回落 30 秒试听")
                    await self.loadViaStream(track: track, gen: gen, resumeAt: 0, autoplay: autoplay)
                    if gen == self.generation, self.isPlaying {
                        self.errorMessage = "\(reason)，已回落 30 秒试听"
                    }
                }
                if gen == self.generation {
                    self.pendingGeneration = nil
                    self.loadTask = nil
                }
                return
            }
            await self.loadViaStream(track: track, gen: gen, resumeAt: resumeAt, autoplay: autoplay)
            if gen == self.generation {
                self.pendingGeneration = nil
                self.loadTask = nil
            }
        }
    }

    /// 歌词与播放并行拉（系统引擎自动切歌时也走这里）。
    private func fetchLyrics(track: Track, gen: Int) {
        guard let resolver = lyricsResolver else { return }
        lyricsTask?.cancel()
        lyricsTask = Task { [weak self] in
            AppLog.debug("歌词", "开始取歌词 \(track.platform.displayName)《\(track.title)》")
            let lines: [LyricLine]
            do {
                lines = try await resolver(track)
                AppLog.debug("歌词", "歌词取到 \(lines.count) 行")
            } catch {
                if isCancellationError(error) {
                    AppLog.debug("歌词", "歌词取已取消（切歌）")
                } else {
                    AppLog.warn("歌词", "歌词取失败：\(error.localizedDescription)")
                }
                lines = []
            }
            guard let self, gen == self.generation, self.currentTrack?.id == track.id else { return }
            self.lyrics = lines
            self.updateLyricIndex()
            self.nowPlaying.writeNowPlaying()
        }
    }

    /// 切歌词来源/开关后立即重拉当前歌歌词。
    func reloadLyrics() {
        guard let track = currentTrack else { return }
        fetchLyrics(track: track, gen: generation)
    }

    /// 取链编排：官方 → 云盘匹配 → 落雪兜底（Apple Music 只走官方试听）。
    private func loadViaStream(track: Track, gen: Int, resumeAt: Double, autoplay: Bool = true) async {
            // 取链编排：官方 → 云盘匹配 → 落雪兜底。
            var info: StreamInfo?
            var viaCloud = false
            var lastError: Error?
            var officialError: Error?
            // 显式下载优先：下载列表里的歌直接播本地文件，
            // 清理缓存/关缓存都不影响（下载在 Documents）。
            if track.platform != .apple,
               let record = DownloadStore.shared.record(for: track) {
                let file = DownloadStore.shared.fileURL(for: record)
                if FileManager.default.fileExists(atPath: file.path) {
                    AppLog.info("下载", "播本地下载文件 《\(track.title)》 格式=\(record.format)")
                    self.streamQuality = record.quality
                    self.isFromLX = record.fromLX
                    self.isFromCloud = false
                    self.startPlayback(url: file, track: track, gen: gen, resumeAt: resumeAt, autoplay: autoplay)
                    return
                }
            }
            // 歌曲音频缓存：播过的歌落盘，命中直接播本地文件不取链。
            let cacheKey = ColderDiskCache.audioKey(
                platform: track.platform.rawValue, id: track.sid,
                quality: AudioQuality.current.rawValue)
            if ColderDiskCache.isEnabled,
               let file = ColderDiskCache.cachedAudioFile(key: cacheKey) {
                AppLog.info("缓存", "歌曲音频缓存命中 《\(track.title)》 直接播本地")
                self.streamQuality = track.platform == .apple ? "试听30秒（缓存）" : "缓存"
                self.isFromLX = false
                self.isFromCloud = false
                self.startPlayback(url: file, track: track, gen: gen, resumeAt: resumeAt, autoplay: autoplay)
                return
            }
            if let resolver = self.streamResolver {
                do {
                    AppLog.info("取链", "调 \(track.platform.displayName) 官方取链")
                    info = try await resolver(track)
                    if let info {
                        AppLog.info("取链", "官方取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url)) 长度=\(info.url.absoluteString.count)")
                    }
                } catch {
                    if isCancellationError(error) || Task.isCancelled || gen != self.generation {
                        AppLog.debug("取链", "官方取链已取消（切歌），旧代际收尾")
                        return
                    }
                    AppLog.warn("取链", "官方取链失败：\(error.localizedDescription)，转云盘匹配")
                    lastError = error
                    officialError = error
                }
            } else {
                lastError = NSError(domain: "colder", code: 404,
                                    userInfo: [NSLocalizedDescriptionKey: "播放服务未接线，总协调待接线"])
            }
            if let got = info, got.isTrial {
                AppLog.warn("取链", "官方回的是试听链，不接受，转云盘/LX 兜底整首")
                officialError = colderError("官方仅提供试听（登录失效或需会员）")
                lastError = officialError
                info = nil
            }
            if Task.isCancelled || gen != self.generation { return }
            // QQ 云盘原文件（qqcloud:）无曲库链：不进云盘匹配/LX 循环，
            // 直接报官方那句写清的原因，不误报登录失败。
            let isQQCloudOriginal = track.sid.hasPrefix("qqcloud:") || track.platform == .apple
            if info == nil, !isQQCloudOriginal, let cloud = self.cloudStreamResolver {
                do {
                    AppLog.info("取链-云盘", "官方失败，试云盘匹配（平台=\(track.platform.displayName)《\(track.title)》）")
                    let hit = try await cloud(track)
                    info = StreamInfo(url: hit.url, quality: hit.quality, fromLX: false)
                    viaCloud = true
                    AppLog.info("取链-云盘", "命中 音质=\(hit.quality) 地址=\(AppLog.safeURL(hit.url)) 长度=\(hit.url.absoluteString.count)")
                } catch {
                    if isCancellationError(error) || Task.isCancelled || gen != self.generation {
                        AppLog.debug("取链-云盘", "云盘匹配已取消（切歌），旧代际收尾")
                        return
                    }
                    AppLog.warn("取链-云盘", "未命中：\(error.localizedDescription)，转 LX 兜底")
                    // 云盘未命中不覆盖 lastError：最终报错仍报官方/LX 的原因。
                }
            }
            if Task.isCancelled || gen != self.generation { return }
            if info == nil, !isQQCloudOriginal, let lx = self.lxStreamResolver {
                do {
                    AppLog.info("取链", "调 LX 自定义源兜底（平台=\(track.platform.displayName)）")
                    info = try await lx(track)
                    if let info {
                        AppLog.info("取链", "LX 取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url)) 长度=\(info.url.absoluteString.count)")
                    }
                } catch {
                    if isCancellationError(error) || Task.isCancelled || gen != self.generation {
                        AppLog.debug("取链", "LX 兜底已取消（切歌），旧代际收尾")
                        return
                    }
                    AppLog.error("取链", "LX 兜底也失败：\(error.localizedDescription)")
                    lastError = error
                }
            }
            guard !Task.isCancelled, gen == self.generation, self.currentTrack?.id == track.id else { return }
            guard let info else {
                AppLog.error("播放", "取链全部失败，停住：\(lastError?.localizedDescription ?? "未知错误")")
                self.errorMessage = "取不到播放地址：\(lastError?.localizedDescription ?? "未知错误")"
                self.isPlaying = false
                self.nowPlaying.writeNowPlaying()
                return
            }
            self.streamQuality = info.quality
            self.isFromLX = info.fromLX
            self.isFromCloud = viaCloud
            AppLog.info("音质", "实际档=\(info.quality.isEmpty ? "未知" : info.quality) 选档=\(AudioQuality.current.displayName) 来源=\(info.fromLX ? "落雪" : (viaCloud ? "云盘" : "官方"))")
            self.startPlayback(url: info.url, track: track, gen: gen, resumeAt: resumeAt, autoplay: autoplay)
            if info.fromLX, let officialError {
                // 有会员还走自定义源必须说明原因，不静默兜底
                self.errorMessage = "官方取链失败（\(officialError.localizedDescription)），已转自定义源"
            }
            // 播过的自动缓存：整首落盘（开关开才下），下次同歌
            // 同档直接命中。2026-12-14 日志：起播即整首下载与
            // 流播同链抢带宽，播放 stalled 3 次。改等缓冲领先
            // 进度 60 秒（或暂停/接近播完）再下，切歌取消。
            if track.platform != .apple, ColderDiskCache.isEnabled,
               info.url.scheme == "http" || info.url.scheme == "https" {
                scheduleCacheDownload(url: info.url, track: track,
                                      cacheKey: cacheKey, gen: gen)
            }
    }

    /// 当前 item 已缓冲到的最远时间（秒），无缓冲回 0。
    private func bufferedAheadSeconds() -> Double {
        guard let item = player.currentItem else { return 0 }
        var end = 0.0
        for range in item.loadedTimeRanges {
            let r = range.timeRangeValue
            end = max(end, r.start.seconds + r.duration.seconds)
        }
        return end.isFinite ? end : 0
    }

    /// 整首缓存下载延后：缓冲领先 60 秒/暂停/剩不到 30 秒
    /// 才开始，不与流播抢带宽（stall 主因之一）。最多等
    /// 3 分钟，仍不满足就放弃本轮（下次播再缓存）。
    private func scheduleCacheDownload(url: URL, track: Track, cacheKey: String, gen: Int) {
        cacheDownloadTask?.cancel()
        cacheDownloadTask = Task { @MainActor [weak self] in
            var ready = false
            for _ in 0..<36 {
                guard let self, gen == self.generation,
                      self.currentTrack?.id == track.id, !Task.isCancelled else { return }
                let ahead = self.bufferedAheadSeconds() - self.currentTime
                let remain = self.duration > 0 ? self.duration - self.currentTime : 999
                if ahead >= 60 || !self.isPlaying || remain <= 30 {
                    ready = true
                    AppLog.info("缓存", "开始整首缓存下载 《\(track.title)》 缓冲领先=\(Int(max(0, ahead)))s 播放中=\(self.isPlaying)")
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            guard ready, !Task.isCancelled else {
                AppLog.info("缓存", "缓冲一直不足，放弃本轮整首缓存 《\(track.title)》")
                return
            }
            do {
                let (tmp, resp) = try await URLSession.shared.download(from: url)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
                ColderDiskCache.storeFile(at: tmp, kind: .audio, key: cacheKey)
                AppLog.info("缓存", "歌曲音频已缓存 《\(track.title)》 现占用=\(ColderDiskCache.formatBytes(ColderDiskCache.totalBytes()))")
            } catch {
                if !Task.isCancelled {
                    AppLog.debug("缓存", "歌曲音频缓存下载失败 《\(track.title)》")
                }
            }
        }
    }

    /// 把地址交给 AVPlayer 并起播。非 http/https/代理 scheme 的地址直接
    /// 拒掉并报错（进 AVPlayer 也只会把失败推迟到 item failed）。
    private func startPlayback(url: URL, track: Track, gen: Int, resumeAt: Double = 0, autoplay: Bool = true) {
        guard gen == generation, currentTrack?.id == track.id else {
            AppLog.info("播放", "旧代际 AV 起播丢弃 gen=\(gen) 当前=\(generation)")
            return
        }
        // 双播修复：AV 起播前无条件停系统引擎（含 Apple Music
        // 回落 30 秒试听这条路，旧代码漏停，暂停只停系统引擎、
        // 恢复又把系统队列拉起来与试听同响）。
        stopAppleMusicEngine()
        pendingGeneration = nil
        AppLog.info("播放", "引擎仲裁 gen=\(gen) AVPlayer 起播，系统引擎已停")
        guard url.scheme == "http" || url.scheme == "https" || url.isFileURL
                || url.scheme == AudioProxyLoader.scheme else {
            AppLog.error("播放", "播放地址 scheme 不支持 scheme=\(url.scheme ?? "-")，停住")
            errorMessage = "播放地址无效（scheme=\(url.scheme ?? "-")），点按重试"
            isPlaying = false
            nowPlaying.writeNowPlaying()
            return
        }
        AppLog.info("播放", "创建 AVPlayerItem 地址=\(AppLog.safeURL(url)) 长度=\(url.absoluteString.count)")
        if url.scheme == "http" || url.scheme == "https" {
            currentDirectURL = url
        }
        let asset = AVURLAsset(url: url)
        if url.scheme == AudioProxyLoader.scheme {
            asset.resourceLoader.setDelegate(proxyLoader, queue: .main)
        }
        let item = AVPlayerItem(asset: asset)
        // 预缓冲：目标领先缓冲 20 秒，暂停时也允许用网络预拉
        // （切档保进度/暂停恢复时不从零缓冲）。本地文件无碍。
        item.preferredForwardBufferDuration = 20
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        stallCount = 0
        observe(item: item, gen: gen)
        let oldProxyURL = currentProxyURL
        player.replaceCurrentItem(with: item)
        // 旧 item 已被替换，它若走代理，映射现在才能释放（提前释放会让
        // 旧 item 后续的 Range 请求找不到 job）。
        if let oldProxyURL, oldProxyURL != url {
            proxyLoader.release(url: oldProxyURL)
        }
        currentProxyURL = url.scheme == AudioProxyLoader.scheme ? url : nil
        player.volume = Float(max(0, min(1, volume)))
        ensureAudioSessionActive()
        errorMessage = nil
        if resumeAt > 1 {
            // 先 seek 到位再 play：旧写法 seek 与 play 并发，
            // 切档/续播会先从 0 响一截再跳到进度处。seek 容差
            // 放宽到 0.5 秒（零容差在未缓冲段要等关键帧拉取，
            // 是切档后长时间无声的原因之一）。
            AppLog.info("播放", "已装载 item，seek 到 \(Int(resumeAt))s 后\(autoplay ? "起播" : "保持暂停")")
            isPlaying = autoplay
            player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                        toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
                Task { @MainActor in
                    guard let self, gen == self.generation,
                          self.player.currentItem === item else { return }
                    if autoplay, self.isPlaying {
                        self.player.play()
                        AppLog.info("播放", "seek 到位，调 play()")
                    }
                    self.nowPlaying.writeNowPlaying()
                }
            }
        } else if autoplay {
            AppLog.info("播放", "已装载 item，调 play()")
            player.play()
            isPlaying = true
        } else {
            AppLog.info("播放", "已装载 item，保持暂停（切档保暂停态）")
            isPlaying = false
        }
        nowPlaying.writeNowPlaying()
    }

    /// 监听当前 item 的状态与结束事件（每次换 item 都重建观察并带代际
    /// 守门，避免旧观察串台）。
    private func observe(item: AVPlayerItem, gen: Int) {
        clearItemObservers()
        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch item.status {
                case .readyToPlay:
                    AppLog.info("播放", "AVPlayerItem readyToPlay，时长=\(item.duration.seconds.isFinite ? String(format: "%.1f", item.duration.seconds) : "?")s")
                    let d = item.duration.seconds
                    // 试听兜底判定（六平台统一）：曲目本应 ≥120 秒，
                    // 实际链只有 ≤65 秒且不到一半，就是试听片段
                    // （网易/QQ 30 秒、酷狗 60 秒等），哪条路漏的
                    // 试听标记都在这里拦下，转云盘/LX 拿整首。
                    // 已是云盘/LX 链仍试听则如实标注不循环。
                    if let track = self.currentTrack, track.platform != .apple,
                       track.duration >= 120, d.isFinite, d > 0, d <= 65,
                       d < track.duration * 0.45 {
                        AppLog.warn("播放", "试听判定 \(track.platform.displayName)《\(track.title)》曲目时长=\(Int(track.duration))s 实际链时长=\(Int(d))s 来源=\(self.isFromLX ? "落雪" : (self.isFromCloud ? "云盘" : "官方/缓存"))")
                        if self.isFromLX || self.isFromCloud {
                            self.streamQuality = "试听\(Int(d))秒"
                            self.errorMessage = "这条链只有 \(Int(d)) 秒试听，整首取不到（确认登录/会员后重试）"
                            if d > 0 { self.duration = d }
                            self.nowPlaying.writeNowPlaying()
                            return
                        }
                        self.handleTrialStream(item: item, gen: gen, servedSeconds: d)
                        return
                    }
                    if d.isFinite, d > 0 { self.duration = d }
                    self.nowPlaying.writeNowPlaying()
                case .failed:
                    AppLog.error("播放", "AVPlayerItem failed：\(item.error?.localizedDescription ?? "未知") code=\((item.error as NSError?)?.code ?? 0)")
                    self.handlePlaybackFailure(item: item, gen: gen, error: item.error)
                case .unknown:
                    AppLog.debug("播放", "AVPlayerItem status unknown")
                @unknown default:
                    break
                }
            }
        }
        itemObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, gen == self.generation, !self.usingAppleMusicPlayer else { return }
                self.handleTrackEnded()
            }
        })
        itemObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            AppLog.error("播放", "播放中途失败：\(err?.localizedDescription ?? "未知")")
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handlePlaybackFailure(item: item, gen: gen, error: err)
            }
        })
        itemObservers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.handleStalled(item: item, gen: gen)
            }
        })
    }

    private func clearItemObservers() {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
        itemObservers = []
    }

    /// 卡顿恢复（2026-12-14 日志 stalled 3 次只记日志无人
    /// 处理）：先等 2.5 秒自愈（automaticallyWaits 缓冲够会
    /// 自己续）；仍 waiting 第 1 次补 play()，第 2 次原地
    /// seek 强制重拉 Range，第 3 次起直链转音频代理保进度
    /// 重拉（代理没试过才转）。用户已暂停/切歌不干预。
    private func handleStalled(item: AVPlayerItem, gen: Int) {
        stallCount += 1
        let count = stallCount
        let reason = player.reasonForWaitingToPlay?.rawValue ?? "-"
        AppLog.warn("播放", "播放卡顿（stalled）第\(count)次 进度=\(Int(currentTime))s 缓冲到=\(Int(bufferedAheadSeconds()))s 等待原因=\(reason)")
        stallRecoveryTask?.cancel()
        stallRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, gen == self.generation,
                  self.player.currentItem === item, self.isPlaying,
                  let track = self.currentTrack else { return }
            guard self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
                AppLog.info("播放", "卡顿已自愈 进度=\(Int(self.currentTime))s")
                return
            }
            if count >= 3, !self.proxyTried,
               let direct = self.currentDirectURL,
               direct.scheme == "http" || direct.scheme == "https" {
                self.proxyTried = true
                let source = (self.isFromLX || self.isFromCloud) ? "lx" : track.platform.rawValue
                AppLog.warn("播放", "卡顿 \(count) 次未愈，直链转音频代理保进度重拉 source=\(source) 进度=\(Int(self.currentTime))s")
                let proxyURL = self.proxyLoader.proxyURL(for: direct, source: source)
                self.startPlayback(url: proxyURL, track: track, gen: gen,
                                   resumeAt: self.currentTime)
                return
            }
            if count >= 2 {
                let t = self.currentTime
                AppLog.warn("播放", "卡顿未愈，原地 seek 重拉 进度=\(Int(t))s")
                self.player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                                 toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                                 toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, gen == self.generation, self.isPlaying else { return }
                        self.player.play()
                    }
                }
            } else {
                AppLog.info("播放", "卡顿未愈，补 play()")
                self.player.play()
            }
        }
    }

    /// 试听链处理：停当前试听、删可能缓存的试听文件，
    /// 转云盘/LX 拿整首；兜底失败如实报错并提示登录/会员。
    private func handleTrialStream(item: AVPlayerItem, gen: Int, servedSeconds: Double) {
        guard gen == generation, player.currentItem === item, let track = currentTrack else { return }
        guard !officialFailureFallbackTried else {
            streamQuality = "试听\(Int(servedSeconds))秒"
            errorMessage = "只有 \(Int(servedSeconds)) 秒试听，整首取不到（确认登录/会员后重试）"
            return
        }
        officialFailureFallbackTried = true
        // 缓存里若存的是试听文件，删掉免得下次又命中试听。
        let key = ColderDiskCache.audioKey(
            platform: track.platform.rawValue, id: track.sid,
            quality: AudioQuality.current.rawValue)
        ColderDiskCache.removeAudio(key: key)
        let reason = "官方只给 \(Int(servedSeconds)) 秒试听"
        AppLog.warn("播放", "\(reason)，转云盘/自定义源兜底整首 《\(track.title)》")
        errorMessage = "\(reason)，正在转自定义源找整首…"
        pendingGeneration = gen
        fallbackTask = Task { @MainActor in
            var fallback: StreamInfo?
            var viaCloud = false
            if let cloud = self.cloudStreamResolver,
               let hit = try? await cloud(track) {
                fallback = StreamInfo(url: hit.url, quality: hit.quality, fromLX: false)
                viaCloud = true
            } else if let lx = self.lxStreamResolver {
                fallback = try? await lx(track)
            }
            guard gen == self.generation, self.currentTrack?.id == track.id else {
                AppLog.info("播放", "旧代际试听兜底取链丢弃 gen=\(gen) 当前=\(self.generation)")
                return
            }
            guard let fallback, !fallback.isTrial else {
                self.pendingGeneration = nil
                self.isPlaying = false
                self.streamQuality = "试听\(Int(servedSeconds))秒"
                self.errorMessage = "\(reason)，自定义源也取不到整首（确认登录/会员后重试）"
                self.nowPlaying.writeNowPlaying()
                return
            }
            self.streamQuality = fallback.quality
            self.isFromLX = fallback.fromLX
            self.isFromCloud = viaCloud
            self.proxyTried = false
            self.startPlayback(url: fallback.url, track: track, gen: gen, resumeAt: 0)
            self.errorMessage = "\(reason)，已转\(fallback.fromLX ? "自定义源" : "云盘")整首"
        }
    }

    /// 地址进了播放器才发现是死的（防盗链 403 / CDN 抽风 / 解码失败）：
    /// 同一条直链走音频代理再试一次（每首只一次，带平台 Referer + Range
    /// 重新拉流）；代理也失败才报错停住，把原因写进 errorMessage。
    /// 播到一半失败走代理会从头播（lizikun 同款）。
    private func handlePlaybackFailure(item: AVPlayerItem, gen: Int, error: Error?) {
        guard gen == generation, player.currentItem === item, let track = currentTrack else { return }
        guard lastFailedItemID != ObjectIdentifier(item) else { return }
        lastFailedItemID = ObjectIdentifier(item)
        if player.currentItem?.asset is AVURLAsset,
           let assetURL = (player.currentItem?.asset as? AVURLAsset)?.url, assetURL.isFileURL {
            // 本地缓存文件播不开（损坏/格式不对）：删缓存重新取链一次，
            // 不再每次点都撞同一坏文件 Cannot Open。
            let key = ColderDiskCache.audioKey(
                platform: track.platform.rawValue, id: track.sid,
                quality: AudioQuality.current.rawValue)
            ColderDiskCache.removeAudio(key: key)
            AppLog.warn("播放", "本地缓存播放失败，已删缓存重新取链 《\(track.title)》")
            if let idx = queue.firstIndex(where: { $0.id == track.id }) {
                playAt(index: idx)
                return
            }
        }
        if !proxyTried, let direct = currentDirectURL,
           direct.scheme == "http" || direct.scheme == "https" {
            proxyTried = true
            let source = (isFromLX || isFromCloud) ? "lx" : track.platform.rawValue
            AppLog.warn("播放", "直链播放失败，自动走音频代理重试一次 source=\(source) 地址=\(AppLog.safeURL(direct))")
            let proxyURL = proxyLoader.proxyURL(for: direct, source: source)
            startPlayback(url: proxyURL, track: track, gen: gen, resumeAt: currentTime)
            return
        }
        if (isFromLX || isFromCloud), streamRetryRound < 2,
           lxRetryResolver != nil || lxStreamResolver != nil {
            // LX/云盘链实测播不开（Cannot Open -11828 等）且代理
            // 同链也失败：排除这条死链换源重取，最多 2 轮，不停住
            // 也不无限重试。缓存里若存了这条死链文件一并删掉。
            streamRetryRound += 1
            let round = streamRetryRound
            if let direct = currentDirectURL {
                failedStreamURLs.insert(direct.absoluteString)
            }
            let excluded = failedStreamURLs
            let reason = error?.localizedDescription ?? "未知错误"
            let resumeAt = currentTime
            let cacheKey = ColderDiskCache.audioKey(
                platform: track.platform.rawValue, id: track.sid,
                quality: AudioQuality.current.rawValue)
            ColderDiskCache.removeAudio(key: cacheKey)
            AppLog.warn("播放", "链播放失败（\(reason)）且代理已试，排除死链换源重取 第\(round)/2轮 已排除=\(excluded.count)条 《\(track.title)》")
            errorMessage = "播放失败（\(reason)），正在换源重试（第\(round)/2次）…"
            pendingGeneration = gen
            fallbackTask = Task { @MainActor in
                var fallback: StreamInfo?
                var resolveError: Error?
                do {
                    if let retry = self.lxRetryResolver {
                        fallback = try await retry(track, excluded)
                    } else if let lx = self.lxStreamResolver {
                        fallback = try await lx(track)
                    }
                } catch { resolveError = error }
                guard gen == self.generation, self.currentTrack?.id == track.id else {
                    AppLog.info("播放", "旧代际换源重取丢弃 gen=\(gen) 当前=\(self.generation)")
                    return
                }
                guard let fallback, !excluded.contains(fallback.url.absoluteString) else {
                    self.pendingGeneration = nil
                    self.isPlaying = false
                    let why = resolveError?.localizedDescription
                        ?? (fallback == nil ? "无可用地址" : "重取仍是同一条死链")
                    AppLog.error("播放", "换源重取第\(round)轮失败，停住：\(why)")
                    self.errorMessage = "播放失败：\(reason)，换源也取不到可播地址（\(why)），点按重试"
                    self.nowPlaying.writeNowPlaying()
                    return
                }
                self.streamQuality = fallback.quality
                self.isFromLX = fallback.fromLX
                self.isFromCloud = false
                self.proxyTried = false
                AppLog.info("播放", "换源重取第\(round)轮拿到新链 地址=\(AppLog.safeURL(fallback.url))，起播")
                self.startPlayback(url: fallback.url, track: track, gen: gen,
                                   resumeAt: resumeAt)
                self.errorMessage = "上一条链播放失败，已换源重试（第\(round)/2次）"
            }
            return
        }
        if !isFromLX, !isFromCloud, !officialFailureFallbackTried {
            // 官方直链+代理实测都失败才转云盘/LX，并把原因显示出来
            officialFailureFallbackTried = true
            let reason = error?.localizedDescription ?? "未知错误"
            AppLog.warn("播放", "官方直链播放失败（\(reason)），转云盘/自定义源兜底")
            errorMessage = "官方直链播放失败（\(reason)），正在转自定义源…"
            pendingGeneration = gen
            fallbackTask = Task { @MainActor in
                var fallback: StreamInfo?
                var viaCloud = false
                if let cloud = self.cloudStreamResolver,
                   let hit = try? await cloud(track) {
                    fallback = StreamInfo(url: hit.url, quality: hit.quality, fromLX: false)
                    viaCloud = true
                } else if let lx = self.lxStreamResolver {
                    fallback = try? await lx(track)
                }
                guard gen == self.generation, self.currentTrack?.id == track.id else {
                    AppLog.info("播放", "旧代际兜底取链丢弃 gen=\(gen) 当前=\(self.generation)")
                    return
                }
                guard let fallback else {
                    self.pendingGeneration = nil
                    self.isPlaying = false
                    self.errorMessage = "官方直链播放失败（\(reason)），自定义源也取不到地址"
                    self.nowPlaying.writeNowPlaying()
                    return
                }
                self.streamQuality = fallback.quality
                self.isFromLX = fallback.fromLX
                self.isFromCloud = viaCloud
                self.proxyTried = false
                self.startPlayback(url: fallback.url, track: track, gen: gen,
                                   resumeAt: self.currentTime)
                self.errorMessage = "官方直链播放失败（\(reason)），已转\(fallback.fromLX ? "自定义源" : "云盘")"
            }
            return
        }
        AppLog.error("播放", "播放失败且代理重试已用过/不可用，停住：\(error?.localizedDescription ?? "未知错误")")
        isPlaying = false
        errorMessage = "播放失败：\(error?.localizedDescription ?? "未知错误")，点按重试"
        nowPlaying.writeNowPlaying()
    }

    /// 自然播完：先通知 state 换壁纸，再按模式决定下一首（单曲循环重播
    /// 本首；随机挑一首；顺序下一首；全部循环绕回；到底停住）。
    private func handleTrackEnded() {
        guard currentTrack != nil else { return }
        if sleepAfterCurrent {
            flushListening()
            fireSleepTimer()
            return
        }
        AppLog.info("播放", "一首播完《\(currentTrack?.title ?? "")》，切歌来源=播完，换壁纸")
        onTrackChanged?()
        flushListening()
        if repeatMode == .one {
            seek(to: 0)
            ensureAudioSessionActive()
            if usingAppleMusicPlayer {
                silenceAVPlayer()
                appleMusicPlayer?.resume()
            } else {
                stopAppleMusicEngine()
                player.play()
            }
            isPlaying = true
            nowPlaying.writeNowPlaying()
            return
        }
        if let target = advanceTarget() {
            playAt(index: target)
        } else if roamPlatform != nil {
            // 漫游播到队尾新一批还没到：现拉一批续上，不断流。
            let endIndex = queueIndex
            let session = roamSession
            isPlaying = false
            AppLog.info("漫游", "播到队尾，现拉新一批续播")
            Task { @MainActor in
                self.maybeRefillRoam()
                for _ in 0..<40 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard session == self.roamSession, self.roamPlatform != nil else { return }
                    if self.queue.count > endIndex + 1 {
                        self.playAt(index: endIndex + 1)
                        return
                    }
                    if !self.roamRefilling { break }
                }
                if session == self.roamSession, self.queue.count <= endIndex + 1 {
                    AppLog.warn("漫游", "新一批没拉到，停在队尾")
                    self.currentTime = 0
                    self.savePlaybackMemory(force: true)
                    self.nowPlaying.writeNowPlaying()
                }
            }
        } else {
            // 最后一首播完停住（双引擎都停）；记忆进度归零，
            // 下次恢复从头待播不停在歌尾。
            currentTime = 0
            savePlaybackMemory(force: true)
            isPlaying = false
            stopAppleMusicEngine()
            player.pause()
            nowPlaying.writeNowPlaying()
        }
    }

    // MARK: - Apple Music 整首引擎

    private func stopAppleMusicEngine() {
        // 不看 using 标记：prepare 进行中/回落试听时标记可能为
        // false 但系统队列还在，必须真停并作废在飞 prepare。
        appleMusicPlayer?.stop()
        usingAppleMusicPlayer = false
        AppleMusicPlaybackState.systemEngineActive = false
    }

    /// 系统整首起播：成功回 nil，失败回原因（调用方回落试听并说明）。
    /// 不预查订阅、不要求登录：整首还是试听由系统按设备订阅决定。
    /// 不再起播前走 catalog availability 网络预检：它要现抠 token +
    /// 一次请求，慢、易被取消、404 还会误挡系统本可播的歌（日志
    /// catalog cancelled 多、整首从未真正起播）；直接 setQueue，
    /// 系统真进 playing 才算成，失败原因带状态码回落试听。
    private func startAppleMusicTrack(track: Track, gen: Int, resumeAt: Double, autoplay: Bool = true) async -> String? {
        let storeID = track.sid
        // store id 必须是纯数字 catalog id；album:/playlist:/lib:/
        // 资料库 i. 开头等 id 喂给 setQueue 只会静默失败。
        guard !storeID.isEmpty, storeID.allSatisfy({ $0.isNumber }) else {
            AppLog.warn("AppleMusic", "store id 不是纯数字 catalog id sid=\(storeID)，整首起播不了")
            return "这首歌没有可整首播放的 Apple Music store id"
        }
        guard await AppleMusicAuth.shared.ensurePlaybackAuthorization() else {
            guard gen == generation else { return "已切歌" }
            return "未授权访问 Apple Music（在系统设置里允许 colder 访问后重试）"
        }
        guard gen == generation, currentTrack?.id == track.id else {
            AppLog.info("AppleMusic", "旧代际整首起播丢弃 gen=\(gen) 当前=\(generation)")
            return "已切歌"
        }
        // 队列段：顺序播放时拼连续 Apple Music 段让系统自动进下一首；
        // 随机/单曲循环只给单首，切歌逻辑仍归 colder 队列管。
        // 段内出现非纯数字 sid 就断段，不把坏 id 喂给系统队列。
        var ids = [storeID]
        if !isShuffled, repeatMode != .one {
            ids = []
            for item in queue.dropFirst(queueIndex) {
                guard item.platform == .apple, !item.sid.isEmpty,
                      item.sid.allSatisfy({ $0.isNumber }) else { break }
                ids.append(item.sid)
            }
            if ids.isEmpty || ids[0] != storeID { ids = [storeID] }
        }
        // 切引擎先停 AVPlayer，绝不同时出声；音频会话在起播前
        // 激活（起播后再 setActive 会触发中断把刚起的整首打停）。
        silenceAVPlayer()
        ensureAudioSessionActive()
        if appleMusicPlayer == nil { appleMusicPlayer = AppleMusicPlayer() }
        guard let am = appleMusicPlayer else { return "系统播放器创建失败" }
        wireAppleMusicCallbacks(gen: gen)
        // using 标记起播前就立：prepare/验证期间音频中断 handler
        // 靠它识别系统引擎，不 pause() 把在飞起播作废。
        usingAppleMusicPlayer = true
        AppLog.info("AppleMusic", "applicationMusicPlayer 整首起播 storeID=\(storeID) 队列段=\(ids.count) 首 gen=\(gen)")
        let failure = await am.play(storeIDs: ids)
        guard gen == generation, currentTrack?.id == track.id else {
            // 不在这里 am.stop()：新代际可能已在同一系统播放器上
            // 建了新队列，旧任务停它会误杀新歌。旧 prepare 的
            // 复活由 AppleMusicPlayer 内部 token 守卫挡掉。
            AppLog.info("AppleMusic", "旧代际 prepare 回来丢弃 gen=\(gen) 当前=\(generation)")
            return "已切歌"
        }
        if let failure {
            usingAppleMusicPlayer = false
            AppleMusicPlaybackState.systemEngineActive = false
            AppLog.warn("AppleMusic", "整首起播失败 《\(track.title)》 原因=\(failure) 系统状态=\(am.playbackStateText)")
            return failure
        }
        silenceAVPlayer()
        pendingGeneration = nil
        AppLog.info("播放", "引擎仲裁 gen=\(gen) 系统引擎起播，AVPlayer 已停")
        AppleMusicPlaybackState.systemEngineActive = true
        amPreviewChecked = false
        streamQuality = "Apple Music 整首"
        isFromLX = false
        isFromCloud = false
        errorMessage = nil
        if resumeAt > 1 { am.seek(to: resumeAt) }
        if !autoplay {
            // 切档/重拼队列时原本暂停：系统引擎起播验证后立刻
            // 停在进度处，不许自己响（pause 不推进代际）。
            am.pause()
            AppLog.info("AppleMusic", "整首已装载保持暂停 进度=\(Int(resumeAt))s")
        }
        isPlaying = autoplay
        nowPlaying.writeNowPlaying()
        AppLog.info("AppleMusic", "整首已起播 《\(track.title)》 系统状态=\(am.playbackStateText) storeID=\(am.nowPlayingStoreID ?? "无")")
        return nil
    }

    private func wireAppleMusicCallbacks(gen: Int) {
        guard let am = appleMusicPlayer else { return }
        am.onProgress = { [weak self] time, dur in
            guard let self else { return }
            Task { @MainActor in
                guard self.usingAppleMusicPlayer, gen == self.generation else { return }
                guard time.isFinite else { return }
                self.currentTime = time
                // duration 只在真变时写：@Published 同值也发事件，
                // 每 0.5 秒写一次会让 NowPlayingCoordinator 每
                // 0.5 秒重写 Now Playing（卡顿点），throttle 失效。
                if dur.isFinite, dur > 0, abs(dur - self.duration) > 0.5 {
                    self.duration = dur
                }
                self.noteListeningTick(seconds: time)
                self.savePlaybackMemory()
                self.updateLyricIndex()
                // 试听判定：本应 60 秒以上的歌系统只报 ≤35 秒时长，
                // 说明系统只给了试听（无订阅/地区不符），如实标注。
                if !self.amPreviewChecked, dur.isFinite, dur > 0 {
                    self.amPreviewChecked = true
                    let expected = self.currentTrack?.duration ?? 0
                    AppLog.info("AppleMusic", "系统报时长=\(Int(dur))s 曲目时长=\(Int(expected))s storeID=\(self.currentTrack?.sid ?? "-")")
                    if expected > 60, dur <= 35 {
                        self.streamQuality = "试听30秒"
                        AppleMusicPlaybackState.systemEngineActive = false
                        self.errorMessage = "系统只给了 30 秒试听（无订阅或地区曲库不符）"
                        AppLog.warn("AppleMusic", "疑似只播试听 系统时长=\(Int(dur))s")
                    }
                }
            }
        }
        am.onNowPlayingItemChanged = { [weak self] storeID in
            guard let self else { return }
            Task { @MainActor in
                guard self.usingAppleMusicPlayer, gen == self.generation,
                      let storeID, !storeID.isEmpty,
                      let current = self.currentTrack, current.sid != storeID,
                      let idx = self.queue.indices.first(where: {
                          $0 > self.queueIndex && self.queue[$0].platform == .apple
                              && self.queue[$0].sid == storeID
                      }) else { return }
                // 定时「播完当前歌曲」：系统引擎自动进下一首
                // 绕过了 handleTrackEnded，这里补判，否则 Apple
                // Music 整首段永远不会到时停。
                if self.sleepAfterCurrent {
                    self.flushListening()
                    self.fireSleepTimer()
                    return
                }
                // 系统自动进下一首：同步 colder 队列/歌词/壁纸/时长结算。
                self.flushListening()
                self.onTrackChanged?()
                self.queueIndex = idx
                let track = self.qualityTrack(self.queue[idx])
                self.currentTrack = track
                self.currentTime = 0
                self.duration = track.duration > 0 ? track.duration : 0
                self.lyrics = []
                self.currentLyricIndex = -1
                self.errorMessage = nil
                self.streamQuality = "Apple Music 整首"
                self.amPreviewChecked = false
                AppleMusicPlaybackState.systemEngineActive = true
                self.isPlaying = true
                AppLog.info("AppleMusic", "系统自动切歌 《\(track.title)》 storeID=\(storeID)")
                self.savePlaybackMemory(force: true)
                self.fetchLyrics(track: track, gen: gen)
                self.nowPlaying.writeNowPlaying()
                self.maybeRefillRoam()
            }
        }
        am.onPlaybackEnded = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard self.usingAppleMusicPlayer, gen == self.generation else { return }
                AppLog.info("AppleMusic", "系统队列段播完，按 colder 队列继续")
                self.handleTrackEnded()
            }
        }
    }

    /// 实际收听秒数累计（AVPlayer 与系统引擎共用；拖进度不虚增）。
    private func noteListeningTick(seconds: Double) {
        if isPlaying, let track = currentTrack {
            if listenedTrack?.id != track.id {
                if listenedTrack != nil { flushListening() }
                listenedTrack = track; listenedSeconds = 0; lastTickTime = nil
                listenedTotalForTrack = 0; playCountedForTrack = false
            }
            if let last = lastTickTime {
                let delta = seconds - last
                if delta > 0, delta < 2 { listenedSeconds += delta }
            }
            lastTickTime = seconds
            if listenedSeconds >= 60 { flushListening(keepCurrent: true) }
        } else {
            lastTickTime = nil
        }
    }

    /// 听歌时长同步结算：实际收听秒数全量入持久待同步队列
    /// （零头同曲合并攒满 10 秒才发），本地累计与待同步分开记，
    /// 平台确认成功才记累计已同步；失败保留重试不丢秒数。
    /// keepCurrent=true 为播放中每 60 秒分段结算（长播/被杀不丢，
    /// 同步增量进行，不等切歌才一次报几百秒）。
    private func flushListening(keepCurrent: Bool = false) {
        guard let track = listenedTrack else { return }
        let seconds = Int(listenedSeconds)
        if keepCurrent {
            listenedSeconds -= Double(seconds)
        } else {
            listenedTrack = nil; listenedSeconds = 0; lastTickTime = nil
        }
        guard seconds > 0 else { return }
        listenedTotalForTrack += Double(seconds)
        // 听满 30 秒记一次播放（足迹单曲 TOP 次数口径）
        let countPlay = !playCountedForTrack && listenedTotalForTrack >= 30
        if countPlay { playCountedForTrack = true }
        PlayHistoryStore.record(track: track, seconds: seconds, countPlay: countPlay)
        let key = ListeningSyncStore.totalKey(track.platform)
        let total = UserDefaults.standard.integer(forKey: key) + seconds
        UserDefaults.standard.set(total, forKey: key)
        ListeningSyncStore.recordDaily(track.platform, seconds: seconds)
        ListeningSyncStore.enqueue(track: track, seconds: seconds)
        // 概念版听歌领会员：真实播放秒数同步累计今日进度并自动上报增量。
        KugouConceptVipStore.shared.noteActualListening(track: track, seconds: seconds)
        AppLog.info("听歌时长", "\(track.platform.displayName)《\(track.title)》实际收听 \(seconds)s 入待同步队列，本地累计 \(total)s，待同步 \(ListeningSyncStore.pendingSeconds(track.platform))s")
        if let reporter = listeningReporter {
            ListeningSyncStore.drain(reporter: reporter)
        }
    }

    // MARK: - 进度与歌词当前行

    private func handleTimeUpdate(_ time: CMTime) {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let seconds = time.seconds
        guard seconds.isFinite else { return }
        // seek 未落地时 observer 仍报旧位置：不许把刚拖到的
        // 进度拉回去（听歌计时也跳过，避免把跳跃算成收听）。
        if let target = seekTarget, let deadline = seekDeadline {
            if Date() < deadline, abs(seconds - target) > 3 {
                return
            }
            seekTarget = nil; seekDeadline = nil
        }
        noteListeningTick(seconds: seconds)
        // 同值/微变不写 @Published：0.25 秒 observer 在暂停边缘
        // 会重复报同一时间，每次写都触发整棵 SwiftUI 树重算。
        if abs(seconds - currentTime) >= 0.2 { currentTime = seconds }
        savePlaybackMemory()
        if duration <= 0 {
            let d = item.duration.seconds
            if d.isFinite, d > 0 { duration = d }
        }
        updateLyricIndex()
        // Now Playing 进度由 NowPlayingCoordinator 以 5 秒 throttle 复写，
        // 不在这里每 0.25 秒重写（更不重解封面）。
    }

    private func updateLyricIndex() {
        let idx = ColderLyricsParser.currentLineIndex(lines: lyrics, at: currentTime)
        if idx != currentLyricIndex { currentLyricIndex = idx }
    }
}

// MARK: - LRC 解析（原 PlayerEngine.swift 尾部，平台组实现 lyrics(for:) 时可直接用）

/// 最小 LRC 解析：`[mm:ss.xx]歌词` 行；一行多个时间戳会拆成多行；
/// 无时间戳 / 空行跳过；不编假词，解析不到返回空数组。
enum ColderLyricsParser {
    static func parseLRC(_ lrc: String) -> [LyricLine] {
        var out: [LyricLine] = []
        let pattern = #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for raw in lrc.components(separatedBy: "\n") {
            let ns = raw as NSString
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            var text = regex.stringByReplacingMatches(
                in: raw, range: NSRange(location: 0, length: ns.length), withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            text = text.replacingOccurrences(of: #"<\d+:\d+(?:\.\d+)?>"#, with: "",
                                             options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            for m in matches {
                guard m.numberOfRanges == 3 else { continue }
                let mm = Double(Int(ns.substring(with: m.range(at: 1))) ?? 0)
                let ss = Double(ns.substring(with: m.range(at: 2))
                    .replacingOccurrences(of: ":", with: ".")) ?? 0
                out.append(LyricLine(time: mm * 60 + ss, text: text))
            }
        }
        out.sort { $0.time < $1.time }
        return out
    }

    /// 当前行下标（还没开唱返回 -1）。lines 已按 time 升序，
    /// 二分查找：进度 tick 每 0.25 秒调一次，长歌词线性扫是
    /// 主线程无谓开销。
    static func currentLineIndex(lines: [LyricLine], at time: TimeInterval) -> Int {
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }
}
