import Foundation
import AVFoundation

/// 播放引擎：AVPlayer + 队列。播放完一首歌时通知 state 换壁纸。
/// 实现见 Player/PlayerEngine.swift；这里是骨架，编译基线用。
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var queue: [Track] = []
    @Published private(set) var queueIndex = 0

    /// 歌播完的回调（state 接上后换壁纸视频）
    var onTrackEnded: (() -> Void)?

    private var player: AVPlayer?
    private var timeObserver: Any?

    func play(_ track: Track, queue: [Track]) {
        self.queue = queue
        self.queueIndex = queue.firstIndex(of: track) ?? 0
        currentTrack = track
        // 真实取链在 Player/PlayerEngine.swift 里接平台服务；
        // 基线先只记状态，不发声。
        isPlaying = false
    }

    func toggle() {
        isPlaying.toggle()
        if isPlaying { player?.play() } else { player?.pause() }
    }

    func next() {
        guard !queue.isEmpty else { return }
        queueIndex = (queueIndex + 1) % queue.count
        play(queue[queueIndex], queue: queue)
    }

    func previous() {
        guard !queue.isEmpty else { return }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        play(queue[queueIndex], queue: queue)
    }

    func seek(to time: TimeInterval) {
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        currentTime = time
    }
}
