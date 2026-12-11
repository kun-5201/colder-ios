import AVFoundation
import Foundation
import MediaPlayer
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

/// 播放引擎：AVPlayer 真实播放 + 队列 + 歌词 + 后台播放（锁屏/线控）。
///
/// 取链路（按源声明质量播）：
/// 1. 先调 `streamResolver`（总协调在 ColderState 里用 `bind(registry:)`
///    把 state.platforms 接进来；见 `bind` 的注释）。
/// 2. 本平台取不到（抛错）时走 LX 自定义源兜底 `lxStreamResolver`，
///    平台组在 `API/LXSource.swift` 落地 `LXSource.shared.streamURL(for:)`
///    后，总协调接线：`player.lxStreamResolver = { try await LXSource.shared.streamURL(for: $0) }`。
/// 3. 两路都取不到时停住并把原因写进 `errorMessage`（播放页红字显示，
///    点按可重试），不编假地址、不静默跳歌。
///
/// 切歌换壁纸：歌自然播完、或手动上一首/下一首切到另一首时，先调 `onTrackChanged`
/// （state 接上后换一张壁纸视频），再自动下一首 / 切到目标歌；
/// 到最后一首且循环关时停住，不循环、不崩。
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var currentTrack: Track?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var queue: [Track] = []
    @Published private(set) var queueIndex = 0
    @Published private(set) var lyrics: [LyricLine] = []
    @Published private(set) var currentLyricIndex: Int = -1
    @Published private(set) var errorMessage: String?
    @Published private(set) var streamQuality: String?
    @Published private(set) var isFromLX = false
    @Published var volume: Double = 1.0 {
        didSet { player?.volume = Float(max(0, min(1, volume))) }
    }
    @Published private(set) var repeatMode: RepeatMode = .off
    @Published private(set) var isShuffled = false

    /// 切歌的回调（state 接上后换壁纸视频）：歌自然播完、或手动上一首/下一首切到
    /// 另一首时各调一次；同一条换壁纸路径，不要另写一套。
    var onTrackChanged: (() -> Void)?

    /// 取链解析器：总协调接线。默认未接线时 play 会报“播放服务未接线”。
    var streamResolver: ((Track) async throws -> StreamInfo)?
    /// 歌词解析器：总协调接线（平台 lyrics 接口）。
    var lyricsResolver: ((Track) async throws -> [LyricLine])?
    /// LX 自定义源兜底：平台组落地 `LXSource.shared.streamURL(for:)` 后接线。
    var lxStreamResolver: ((Track) async throws -> StreamInfo)?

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
            return try await registry.service(for: track.platform).lyrics(for: track)
        }
    }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var loadTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var artworkData: Data?
    private var artworkImage: UIImage?
    private var artworkTrackId: String?
    private var itemStatusObserver: NSKeyValueObservation?
    private var itemFailObserver: NSObjectProtocol?
    private var itemStallObserver: NSObjectProtocol?

    init() {
        setupAudioSession()
        setupRemoteCommands()
    }

    deinit {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    // MARK: - 播放控制

    func play(_ track: Track, queue: [Track]) {
        AppLog.info("播放", "点歌 \(track.platform.displayName)《\(track.title)》- \(track.artist)，队列 \(queue.count) 首")
        let q = queue.isEmpty ? [track] : queue
        self.queue = q
        queueIndex = q.firstIndex(of: track) ?? 0
        loadCurrent()
    }

    func playAt(index: Int) {
        guard queue.indices.contains(index) else { return }
        queueIndex = index
        loadCurrent()
    }

    func toggle() {
        guard currentTrack != nil else { return }
        AppLog.info("播放", isPlaying ? "暂停" : "继续播放")
        if isPlaying {
            player?.pause()
            isPlaying = false
        } else {
            player?.play()
            isPlaying = true
        }
        updateNowPlayingInfo()
    }

    func next() {
        guard !queue.isEmpty else { return }
        var target: Int?
        if isShuffled, queue.count > 1 {
            var next = queueIndex
            while next == queueIndex { next = Int.random(in: 0..<queue.count) }
            target = next
        } else if queueIndex + 1 < queue.count {
            target = queueIndex + 1
        } else if repeatMode == .all, queue.count > 1 {
            target = 0
        }
        // 顺序到底停住：最后一首且循环关时不切歌，也不换壁纸。
        guard let target else { return }
        onTrackChanged?()
        playAt(index: target)
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            // 播了 3 秒以上按上一首是重播本首，不是切歌，不换壁纸。
            seek(to: 0)
            return
        }
        if queueIndex > 0 {
            onTrackChanged?()
            playAt(index: queueIndex - 1)
        } else {
            seek(to: 0)
        }
    }

    func seek(to time: TimeInterval) {
        guard let player, duration > 0 else { return }
        let t = max(0, min(duration, time))
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600))
        currentTime = t
        updateLyricIndex()
        updateNowPlayingInfo()
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode == .off ? .all : (repeatMode == .all ? .one : .off)
    }

    func toggleShuffle() {
        isShuffled.toggle()
    }

    func retry() {
        guard currentTrack != nil else { return }
        loadCurrent()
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
    }

    func clearQueue() {
        stop()
    }

    private func stop() {
        loadTask?.cancel()
        loadTask = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        currentTrack = nil
        queue = []
        queueIndex = 0
        lyrics = []
        currentLyricIndex = -1
        currentTime = 0
        duration = 0
        isPlaying = false
        errorMessage = nil
        updateNowPlayingInfo()
    }

    // MARK: - 取链 + 装载

    private func loadCurrent() {
        guard queue.indices.contains(queueIndex) else {
            AppLog.warn("播放", "loadCurrent 队列下标越界 index=\(queueIndex) count=\(queue.count)")
            return
        }
        let track = queue[queueIndex]
        AppLog.info("播放", "开始取链 \(track.platform.displayName)《\(track.title)》- \(track.artist) sid长度=\(track.sid.count) 音质=\(track.quality ?? "默认")")
        loadTask?.cancel()
        currentTrack = track
        currentTime = 0
        duration = (track.duration.isFinite && track.duration > 0) ? min(track.duration, 86400) : 0
        lyrics = []
        currentLyricIndex = -1
        errorMessage = nil
        streamQuality = nil
        isFromLX = false
        isPlaying = false
        artworkData = nil
        artworkImage = nil
        artworkTrackId = nil
        updateNowPlayingInfo()

        loadTask = Task { [weak self] in
            guard let self else { return }
            // 歌词与取链并行：歌词慢/挂不能挡播放（酷狗歌词两段请求
            // 最长 30 秒，串行等它等于点歌半分钟没声）。失败只留空。
            if let resolver = self.lyricsResolver {
                Task { [weak self] in
                    AppLog.debug("歌词", "开始取歌词 \(track.platform.displayName)《\(track.title)》")
                    let lines: [LyricLine]
                    do {
                        lines = try await resolver(track)
                        AppLog.debug("歌词", "歌词取到 \(lines.count) 行")
                    } catch {
                        AppLog.warn("歌词", "歌词取失败：\(error.localizedDescription)")
                        lines = []
                    }
                    await MainActor.run {
                        guard let self, self.currentTrack?.id == track.id else { return }
                        self.lyrics = lines
                        self.updateLyricIndex()
                    }
                }
            }

            // 取链：本平台 → LX 兜底。
            var info: StreamInfo?
            var lastError: Error?
            if let resolver = await self.streamResolver {
                do {
                    AppLog.info("取链", "调 \(track.platform.displayName) 官方取链")
                    info = try await resolver(track)
                    if let info {
                        AppLog.info("取链", "官方取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url)) 长度=\(info.url.absoluteString.count)")
                    }
                } catch {
                    AppLog.warn("取链", "官方取链失败：\(error.localizedDescription)，转 LX 兜底")
                    lastError = error
                }
            } else {
                lastError = NSError(domain: "colder", code: 404,
                                    userInfo: [NSLocalizedDescriptionKey: "播放服务未接线，总协调待接线"])
            }
            if info == nil, let lx = await self.lxStreamResolver {
                do {
                    AppLog.info("取链", "调 LX 自定义源兜底（平台=\(track.platform.displayName)）")
                    info = try await lx(track)
                    if let info {
                        AppLog.info("取链", "LX 取链成功 音质=\(info.quality) 地址=\(AppLog.safeURL(info.url)) 长度=\(info.url.absoluteString.count)")
                    }
                } catch {
                    AppLog.error("取链", "LX 兜底也失败：\(error.localizedDescription)")
                    lastError = error
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.currentTrack?.id == track.id else { return }
                guard let info else {
                    AppLog.error("播放", "取链全部失败，停住：\(lastError?.localizedDescription ?? "未知错误")")
                    self.errorMessage = "取不到播放地址：\(lastError?.localizedDescription ?? "未知错误")"
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                    return
                }
                self.streamQuality = info.quality
                self.isFromLX = info.fromLX
                self.startPlayback(url: info.url, track: track)
            }
        }
    }

    private func startPlayback(url: URL, track: Track) {
        AppLog.info("播放", "创建 AVPlayerItem 地址=\(AppLog.safeURL(url)) 长度=\(url.absoluteString.count)")
        if player == nil {
            player = AVPlayer()
            player?.volume = Float(volume)
            let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
            timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    self.currentTime = time.seconds
                    if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 {
                        self.duration = d
                    }
                    self.updateLyricIndex()
                    self.updateNowPlayingInfo()
                }
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let itemFailObserver { NotificationCenter.default.removeObserver(itemFailObserver) }
        if let itemStallObserver { NotificationCenter.default.removeObserver(itemStallObserver) }
        itemStatusObserver?.invalidate()
        let item = AVPlayerItem(url: url)
        itemStatusObserver = item.observe(\.status, options: [.new]) { item, _ in
            switch item.status {
            case .readyToPlay:
                AppLog.info("播放", "AVPlayerItem readyToPlay，时长=\(item.duration.seconds.isFinite ? String(format: "%.1f", item.duration.seconds) : "?")s")
            case .failed:
                AppLog.error("播放", "AVPlayerItem failed：\(item.error?.localizedDescription ?? "未知") code=\((item.error as NSError?)?.code ?? 0)")
            case .unknown:
                AppLog.debug("播放", "AVPlayerItem status unknown")
            @unknown default:
                break
            }
        }
        itemFailObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            AppLog.error("播放", "播放中途失败：\(err?.localizedDescription ?? "未知")")
        }
        itemStallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { _ in
            AppLog.warn("播放", "播放卡顿（stalled）")
        }
        player?.replaceCurrentItem(with: item)
        AppLog.info("播放", "已装载 item，调 play()")
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleTrackEnded() }
        }
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
        Task { await fetchArtwork(for: track) }
    }

    /// 自然播完：先通知 state 换壁纸，再按循环模式决定下一首。
    private func handleTrackEnded() {
        guard currentTrack != nil else { return }
        AppLog.info("播放", "一首播完《\(currentTrack?.title ?? "")》")
        onTrackChanged?()
        if repeatMode == .one {
            seek(to: 0)
            player?.play()
            isPlaying = true
            return
        }
        if queueIndex + 1 < queue.count {
            playAt(index: queueIndex + 1)
        } else if repeatMode == .all, queue.count > 1 {
            playAt(index: 0)
        } else {
            // 最后一首播完停住。
            isPlaying = false
            player?.pause()
            updateNowPlayingInfo()
        }
    }

    // MARK: - 歌词当前行

    private func updateLyricIndex() {
        guard !lyrics.isEmpty else {
            if currentLyricIndex != -1 { currentLyricIndex = -1 }
            return
        }
        let ms = currentTime
        var idx = -1
        for (i, line) in lyrics.enumerated() {
            if line.time <= ms { idx = i } else { break }
        }
        if idx != currentLyricIndex { currentLyricIndex = idx }
    }

    // MARK: - 后台播放

    private func setupAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            // 后台音频失败不挡前台播放；错误留在日志里。
            AppLog.error("播放", "音频会话设置失败：\(error.localizedDescription)")
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.currentTrack != nil, !self.isPlaying else { return }
                self.toggle()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                self.toggle()
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: event.positionTime) }
            return .success
        }
    }

    private func fetchArtwork(for track: Track) async {
        guard let url = track.coverURL, artworkTrackId != track.id else { return }
        artworkTrackId = track.id
        guard let data = try? await URLSession.shared.data(from: url).0,
              !data.isEmpty, let image = UIImage(data: data) else { return }
        await MainActor.run {
            guard self.currentTrack?.id == track.id else { return }
            self.artworkData = data
            self.artworkImage = image
            self.updateNowPlayingInfo()
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [:]
        if let track = currentTrack {
            info[MPMediaItemPropertyTitle] = track.title
            info[MPMediaItemPropertyArtist] = track.artist
            info[MPMediaItemPropertyAlbumTitle] = track.album
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
            // 用缓存好的 UIImage：每 0.25 秒 tick 重新解码整张封面
            // 是无谓的内存/CPU 压力（酷狗封面尤其大）。
            if let image = artworkImage {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info.isEmpty ? nil : info
    }
}

// MARK: - LRC 解析（平台组实现 lyrics(for:) 时可直接用）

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

    /// 当前行下标（还没开唱返回 -1）。
    static func currentLineIndex(lines: [LyricLine], at time: TimeInterval) -> Int {
        var idx = -1
        for (i, line) in lines.enumerated() {
            if line.time <= time { idx = i } else { break }
        }
        return idx
    }
}
