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
            Task { @MainActor in self.onNowPlayingItemChanged?(self.nowPlayingStoreID) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange, object: player, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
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
    var playbackStateText: String { String(describing: player.playbackState.rawValue) }

    /// 按 store id 建队列起播。true 只代表 prepareToPlay 成功，
    /// 不代表系统放的是整首（时长判定在 PlaybackStore）。
    func play(storeIDs: [String]) async -> Bool {
        guard !storeIDs.isEmpty else { return false }
        startToken += 1
        let token = startToken
        suppressEndedCallback = false
        player.setQueue(with: storeIDs)
        let error: Error? = await withCheckedContinuation { cont in
            player.prepareToPlay { cont.resume(returning: $0) }
        }
        guard token == startToken else {
            AppLog.info("AppleMusic", "旧 prepare 完成已丢弃 token=\(token) 当前=\(startToken)，不起播")
            return false
        }
        if let error {
            AppLog.warn("AppleMusic", "applicationMusicPlayer prepareToPlay 失败：\(error.localizedDescription)")
            return false
        }
        player.play()
        startProgressTimer()
        return true
    }

    func resume() {
        startToken += 1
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
