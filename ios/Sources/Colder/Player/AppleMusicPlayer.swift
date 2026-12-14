import Foundation
import MediaPlayer

/// 系统播放引擎是否正在播 Apple Music 整首（听歌时长上报判定用：
/// 系统播放器播的整首由 Apple Music 自己计入，试听不计）。
enum AppleMusicPlaybackState {
    static var systemEngineActive = false
}

/// Apple Music 整首播放器（照以前 Lizi 的方式）：
/// MPMusicPlayerController.applicationMusicPlayer 按 store id 建队列，
/// 不需要 MusicKit entitlement；设备 Apple ID 有订阅时系统播整首，
/// 无订阅/地区曲库不符时系统可能只给试听或起播失败，由 PlaybackStore
/// 按系统报的时长判定并如实说明、回落 30 秒试听。
/// 队列由 PlaybackStore 拼（连续 Apple Music 段或单首），状态经三个
/// 回调同步回 PlaybackStore，与 AVPlayer 绝不同时出声。
@MainActor
final class AppleMusicPlayer {
    private let player = MPMusicPlayerController.applicationMusicPlayer

    var onProgress: ((TimeInterval, TimeInterval) -> Void)?
    var onNowPlayingItemChanged: ((String?) -> Void)?
    var onPlaybackEnded: (() -> Void)?

    private var progressTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var suppressEndedCallback = false
    /// 起播 token（双播修复）：每次 play/pause/stop/resume 都 +1。
    /// prepareToPlay 是异步的，旧 prepare 完成时 token 已变就
    /// 丢弃，绝不 player.play() 把已切走/已暂停的队列复活，
    /// 也不停新代际刚建的队列。
    private var startToken = 0

    init() {
        player.beginGeneratingPlaybackNotifications()
        observers.append(NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange, object: player, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                AppLog.info("AppleMusic", "系统 nowPlayingItem 变化 storeID=\(self.nowPlayingStoreID ?? "无") 状态=\(self.playbackStateText) 系统时长=\(Int(self.player.nowPlayingItem?.playbackDuration ?? 0))s")
                self.onNowPlayingItemChanged?(self.nowPlayingStoreID)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange, object: player, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                AppLog.info("AppleMusic", "系统播放状态变化 状态=\(self.playbackStateText) storeID=\(self.nowPlayingStoreID ?? "无") 进度=\(Int(self.player.currentPlaybackTime))s")
                if self.player.playbackState == .stopped, !self.suppressEndedCallback {
                    self.onPlaybackEnded?()
                }
            }
        })
    }

    var nowPlayingStoreID: String? {
        player.nowPlayingItem?.value(forProperty: MPMediaItemPropertyPlaybackStoreID) as? String
    }

    var isPlaying: Bool { player.playbackState == .playing }
    var currentPlaybackTime: TimeInterval { player.currentPlaybackTime }
    var playbackStateText: String {
        let name: String
        switch player.playbackState {
        case .stopped: name = "stopped"
        case .playing: name = "playing"
        case .paused: name = "paused"
        case .interrupted: name = "interrupted"
        case .seekingForward: name = "seekingForward"
        case .seekingBackward: name = "seekingBackward"
        @unknown default: name = "unknown"
        }
        return "\(name)(\(player.playbackState.rawValue))"
    }

    /// 按 store id 建队列起播。回 nil 才代表系统真的进入 playing；
    /// prepareToPlay 成功但 play() 后状态停在 stopped/paused/
    /// interrupted（无订阅、地区无曲、未授权时系统常这样静默失败）
    /// 一律回带状态码的原因，调用方回落试听，不假装整首在播。
    /// 是否整首仍由 PlaybackStore 按系统报时长判定。
    func play(storeIDs: [String]) async -> String? {
        guard !storeIDs.isEmpty else { return "系统播放器队列为空" }
        startToken += 1
        let token = startToken
        // 起播验证完成前压住 ended 回调：起播失败时系统报 stopped，
        // 不能冒充「队列播完」让 PlaybackStore 自动切下一首；
        // 真进 playing 后才放行（见下方成功分支）。
        suppressEndedCallback = true
        // 系统队列不许自己随机/循环：顺序与切歌归 colder 队列管，
        // 否则系统内部顺序与 colder queueIndex 对不上、自动切歌串台。
        player.shuffleMode = .off
        player.repeatMode = .none
        AppLog.info("AppleMusic", "setQueue storeIDs=\(storeIDs.count) 首 首个=\(storeIDs[0]) 起播前状态=\(playbackStateText)")
        player.setQueue(with: storeIDs)
        // prepareToPlay 完成回调系统偶发不回（队列被 stop/
        // 地区无曲时见过）：无超时会让 loadTask 永久挂起、
        // pendingGeneration 不清，之后 resume 全被忽略。
        // 10 秒封顶，超时按起播失败回落试听；迟到的回调
        // 只恢复那个已放弃的 continuation，不再 play()。
        // 不能用 TaskGroup 竞速：group 会等所有子任务结束，
        // prepare 回调永不回时超时子任务赢了也出不了 group。
        // 用 resume-once 竞速，迟到回调直接丢弃。
        let prepareResult: String? = await withCheckedContinuation { cont in
            let race = PrepareRace(cont)
            player.prepareToPlay { error in
                if let error {
                    let ns = error as NSError
                    race.finish("系统播放器准备失败（\(ns.domain) \(ns.code)）")
                } else {
                    race.finish(nil)
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                race.finish("系统播放器准备超时（10 秒无回调）")
            }
        }
        let error: Error? = prepareResult.map {
            NSError(domain: "colder.applemusic", code: -1,
                    userInfo: [NSLocalizedDescriptionKey: $0])
        }
        guard token == startToken else {
            AppLog.info("AppleMusic", "旧 prepare 完成已丢弃 token=\(token) 当前=\(startToken)，不起播")
            return "已切歌"
        }
        if let error {
            let ns = error as NSError
            AppLog.warn("AppleMusic", "applicationMusicPlayer prepareToPlay 失败 域=\(ns.domain) 码=\(ns.code)：\(error.localizedDescription) 状态=\(playbackStateText)")
            return error.localizedDescription
        }
        AppLog.info("AppleMusic", "prepareToPlay 成功 状态=\(playbackStateText) storeID=\(nowPlayingStoreID ?? "无")，调 play()")
        player.play()
        // 验真在播：最多等 5 秒，playing 立刻成功；中途停在
        // paused/interrupted 补一次 play()（系统加载完偶尔不自动
        // 进 playing）；stopped 且无 item 持续 1 秒判失败。
        var stoppedTicks = 0
        var retriedPlay = false
        for tick in 0..<25 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard token == startToken else {
                AppLog.info("AppleMusic", "起播验证中被切走/暂停 token=\(token) 当前=\(startToken)")
                return "已切歌"
            }
            if player.playbackState == .playing {
                AppLog.info("AppleMusic", "系统真在播 状态=\(playbackStateText) storeID=\(nowPlayingStoreID ?? "无") 系统时长=\(Int(player.nowPlayingItem?.playbackDuration ?? 0))s 等待=\(tick + 1) 步")
                suppressEndedCallback = false
                startProgressTimer()
                return nil
            }
            if player.playbackState == .stopped, player.nowPlayingItem == nil {
                stoppedTicks += 1
                if stoppedTicks >= 5 {
                    AppLog.warn("AppleMusic", "play() 后系统停住 状态=\(playbackStateText) 无 nowPlayingItem，判起播失败")
                    return "系统播放器起播后停住（状态 \(playbackStateText)，无订阅或地区曲库不符）"
                }
            } else {
                stoppedTicks = 0
            }
            if tick == 9, !retriedPlay {
                retriedPlay = true
                AppLog.info("AppleMusic", "play() 后 2 秒未进 playing 状态=\(playbackStateText) storeID=\(nowPlayingStoreID ?? "无")，补一次 play()")
                player.play()
            }
        }
        AppLog.warn("AppleMusic", "play() 后 5 秒未进 playing 状态=\(playbackStateText) storeID=\(nowPlayingStoreID ?? "无") 进度=\(Int(player.currentPlaybackTime))s，判起播失败")
        player.pause()
        return "系统播放器未进入播放（状态 \(playbackStateText)，无订阅或地区曲库不符）"
    }

    func resume() {
        startToken += 1
        suppressEndedCallback = false
        AppLog.info("AppleMusic", "系统引擎 resume 状态=\(playbackStateText) storeID=\(nowPlayingStoreID ?? "无")")
        player.play()
        startProgressTimer()
    }

    func pause() {
        startToken += 1
        player.pause()
        stopProgressTimer()
    }

    func stop() {
        startToken += 1
        suppressEndedCallback = true
        player.stop()
        stopProgressTimer()
        // suppress 不立刻清：stop 的 .stopped 通知是异步发的，
        // 立刻清会让它冒充「队列播完」触发切歌。下一次 play
        // 时才清（play 里 suppressEndedCallback=false）。
    }

    func seek(to time: TimeInterval) {
        player.currentPlaybackTime = max(0, time)
    }

    private func startProgressTimer() {
        stopProgressTimer()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                let duration = self.player.nowPlayingItem?.playbackDuration ?? 0
                self.onProgress?(self.player.currentPlaybackTime, duration)
            }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }
}

/// prepareToPlay 与超时竞速的 resume-once 盒（回调队列不定，
/// 用锁保证 continuation 只恢复一次）。
private final class PrepareRace {
    private let lock = NSLock()
    private var cont: CheckedContinuation<String?, Never>?
    init(_ cont: CheckedContinuation<String?, Never>) { self.cont = cont }
    func finish(_ value: String?) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
