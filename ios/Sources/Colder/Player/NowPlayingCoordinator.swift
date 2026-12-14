import Combine
import Foundation
import MediaPlayer
import UIKit

/// 锁屏 / 控制中心接线（照搬 lizikun `NowPlayingCoordinator` 核心，适配 colder）。
///
/// - Now Playing 写标题/歌手/专辑/时长/进度/速率/静态封面。colder 没有
///   lizikun 的动态封面（AnimatedArtworkManager / Apple 动态图）与喜欢
///   星标，那两部分不搬；无封面的歌不挂图（不挂默认白图，与旧 colder 一致）。
/// - 封面只在切歌时下载+解码一次（在飞去重 + 失败 10 秒重试一次、再失败
///   不重拉），解码好的 `MPMediaItemArtwork` 缓存复用；进度复写最多每
///   5 秒一次（throttle），绝不每 0.25 秒重解封面/重写 Now Playing。
/// - 远程命令：play / pause / next / previous / togglePlayPause /
///   changePlaybackPosition（拖动进度，旧 colder 有、lizikun 没有，保留）
///   显式打开；skipBackward / skipForward / like 强制关。每轮复核先
///   removeTarget 再 addTarget（重复 addTarget 会让一次按键触发多次），
///   状态变化 + 最多每 5 秒复核一次，切歌与回前台强制复核——防系统回落
///   到 ±10 秒。
/// - artwork 的 requestHandler 由系统在后台队列调用，闭包必须在
///   nonisolated 函数里创建并标 @Sendable（lizikun 闪退修复：@MainActor
///   隔离闭包被系统在后台线程调会 EXC_BREAKPOINT）。
@MainActor
final class NowPlayingCoordinator: ObservableObject {
    private weak var store: PlaybackStore?
    private var cancellables: Set<AnyCancellable> = []

    private var lastArtwork: MPMediaItemArtwork?
    /// lastArtwork 属于哪首歌：只挂归属本歌的那一张，新歌封面下载窗口里
    /// 绝不把上一首的静态图挂到新歌头上（lizikun r20 教训）。
    private var lastArtworkTrackId: String?
    private var lastCoverURL: String?
    private var lastTrackId: String?
    /// 合并式写 Now Playing 的门状态（见 writeNowPlaying 注释）。
    private var writeNowPlayingPending = false
    private var writeNowPlayingTask: Task<Void, Never>?
    private var lastReassertAt: Date = .distantPast
    /// 封面拉取已耗尽的曲目（下载失败 + 10 秒重试也失败）：不再为它重拉；
    /// 切走再切回（lastTrackId 变化）仍会重拉。
    private var coverFailedTrackId: String?
    /// 正在飞的封面拉取属于哪首歌（在飞去重：同首歌最多一个 fetch 在跑）。
    private var artworkFetchInFlightTrackId: String?
    private var lastLoggedPlaying: Bool?
    /// 定时关闭抑制：clearNowPlaying 后，在重新播放前所有
    /// 合并式 writeNowPlaying 都不许把信息写回来（岛清不掉
    /// 的根源：pause 触发的异步写在手动清除之后执行）。
    private var nowPlayingSuppressed = false
    /// 是否刚从后台回来（点岛启发式门：只在真进过后台且
    /// 正在播放时回前台才进播放器页，暂停浏览时锁屏解锁
    /// 不许把用户拽进播放器）。
    private var enteredBackground = false

    func bind(store: PlaybackStore) {
        self.store = store
        cancellables.removeAll()
        // 切歌 / 播放切换 / 时长变化 → 重写 Now Playing + 复核命令。
        store.$currentTrack
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        store.$isPlaying
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        store.$duration
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        // 歌词行变 → 系统卡标题换当前行 + 下方三行卡同步（酷狗锁屏样式）。
        store.$currentLyricIndex
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        store.$lyrics
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        // 进度：Now Playing 的已播时间最多每 5 秒刷新一次（太密系统会节流；
        // 系统按 playbackRate 自己往前走，5 秒对一次表足够）。
        store.$currentTime
            .throttle(for: .seconds(5), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                Task { @MainActor in self?.writeNowPlaying() }
            }
            .store(in: &cancellables)
        // 回前台强制复核远程命令 + 重写一次（后台期间系统可能改过命令集）。
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.reassertRemoteCommands()
                    self.writeNowPlaying()
                    // 点系统灵动岛进 App：正在播放时直接进播放器页，
                    // 不停音乐（系统岛点按只前台 App，无 URL 回调，
                    // 与手动切回 App 无法区分）。旧代码只要有当前
                    // 歌曲回前台就进播放器：暂停后锁屏解锁、切去
                    // 回消息再回来都被拽走。收紧为真进过后台且
                    // 正在播放才进（岛只在播放时常驻）。
                    if self.enteredBackground, let store = self.store,
                       store.currentTrack != nil, store.isPlaying {
                        ColderState.shared.showPlayer = true
                        AppLog.info("锁屏", "回前台正在播放，进播放器页（点岛入口）")
                    }
                    self.enteredBackground = false
                }
            }
            .store(in: &cancellables)
        // 进后台再复写一次 Now Playing + 复核命令：系统灵动岛的
        // 归属在切后台时定格，信息/状态/命令集必须在这一刻齐全，
        // 点岛才激活 colder。
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.enteredBackground = true
                    self.reassertRemoteCommands()
                    self.writeNowPlaying()
                    AppLog.info("锁屏", "进后台复写 Now Playing playing=\(self.store?.isPlaying ?? false) 有歌=\(self.store?.currentTrack != nil)")
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)
            .sink { _ in
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                MPNowPlayingInfoCenter.default().playbackState = .stopped
            }
            .store(in: &cancellables)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        reassertRemoteCommands()
        writeNowPlaying()
    }

    // MARK: - Now Playing

    /// 按当前状态写一次 Now Playing（封面到货时也走这里补写）——合并式入口：
    /// 首个请求立即排一次执行；执行中/已排队时再来的请求只置 pending，
    /// 不再排队；执行完若 pending 置位，再跑一次（最后状态 wins：本体
    /// 每次都从当前状态重建 info，不读旧快照）。不设 timer、不等窗口。
    /// 定时关闭专用清除：置抑制位并清信息；之后合并式写
    /// 在重新播放（isPlaying=true）前一律保持清除态。
    func clearNowPlaying() {
        nowPlayingSuppressed = true
        writeNowPlayingPending = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        AppLog.info("锁屏", "Now Playing 已清除并抑制回写（定时关闭），系统岛消失")
    }

    func writeNowPlaying() {
        writeNowPlayingPending = true
        guard writeNowPlayingTask == nil else { return }
        writeNowPlayingTask = Task { @MainActor in
            defer { self.writeNowPlayingTask = nil }
            while self.writeNowPlayingPending {
                self.writeNowPlayingPending = false
                self.writeNowPlayingBody()
            }
        }
    }

    private func writeNowPlayingBody() {
        if nowPlayingSuppressed {
            if store?.isPlaying == true {
                nowPlayingSuppressed = false
                AppLog.info("锁屏", "重新播放，解除 Now Playing 抑制")
            } else {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                MPNowPlayingInfoCenter.default().playbackState = .stopped
                return
            }
        }
        guard let store, let track = store.currentTrack else {
            // 音乐停止/App 关闭：清 Now Playing，系统岛随之消失。
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            lastTrackId = nil
            AppLog.info("锁屏", "Now Playing 已清除（无当前歌曲），系统岛消失")
            return
        }
        reassertRemoteCommandsIfNeeded()
        let trackChanged = lastTrackId != track.id
        if trackChanged {
            // 换歌了：上一首的封面归属/失败标记清掉，绝不串到新歌。
            lastArtwork = nil
            lastArtworkTrackId = nil
            lastCoverURL = nil
            coverFailedTrackId = nil
        }
        // 系统播放岛/锁屏卡（用户 2026-12-13 补图定：删自定义
        // 歌词 Live Activity，只留 iOS 系统 Now Playing 卡）：
        // 标题=歌名、副标题=歌手，不再塞当前歌词行。卡的布局/
        // 波形/星/AirPlay 由 iOS 绘制，App 只供歌名/歌手/封面/
        // 进度/状态；系统岛播放时自动显示，App 不能单独关掉。
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            // 持久 ID 让系统把这首歌与 colder 的 Now Playing 绑定，
            // 点灵动岛/锁屏卡时激活本 App 而不是无归属展开。
            // 稳定哈希（String.hashValue 每启动随机，持久 ID
            // 名不副实）：FNV-1a 对 track.id 求值。
            MPMediaItemPropertyPersistentID: NSNumber(value: Self.stableID(track.id)),
            MPNowPlayingInfoPropertyPlaybackRate: store.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if !track.artist.isEmpty {
            info[MPMediaItemPropertyArtist] = track.artist
        }
        if !track.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = track.album }
        let duration = store.duration > 0 ? store.duration : track.duration
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = store.currentTime
        // 静态图只挂归属本歌的那一张（缓存好的 artwork，不重解码）。
        if let art = lastArtwork, lastArtworkTrackId == track.id {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = store.isPlaying ? .playing : .paused
        if lastLoggedPlaying != store.isPlaying {
            lastLoggedPlaying = store.isPlaying
            AppLog.info("锁屏", "Now Playing 状态=\(store.isPlaying ? "playing" : "paused") 《\(track.title)》")
        }
        if trackChanged {
            AppLog.info("锁屏", "Now Playing 更新《\(track.title)》-\(track.artist) 平台=\(track.platform.displayName) 播放=\(store.isPlaying) 时长=\(Int(duration)) 封面=\(info[MPMediaItemPropertyArtwork] != nil)")
        }
        lastTrackId = track.id
        // 封面还没到货（或换歌了）就去拉，到了补写一次；已拉取失败耗尽
        // 的歌不再重拉，在飞的同首歌不重复起取。
        if let url = track.coverURL, !url.absoluteString.isEmpty,
           lastArtworkTrackId != track.id,
           coverFailedTrackId != track.id,
           artworkFetchInFlightTrackId != track.id {
            lastCoverURL = url.absoluteString
            Task { await fetchArtwork(for: track, isRetry: false) }
        }
    }

    private static func stableID(_ string: String) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    // MARK: - 封面（切歌时解码一次）

    /// 锁屏封面：下载 + 解码离主线程（只挪取图本身，状态更新回主线程）；
    /// 到货后写静态 artwork 并补写 Now Playing。失败 10 秒后重试一次，
    /// 再失败立 coverFailedTrackId 不再重拉（切走再切回仍会重拉）。
    private func fetchArtwork(for track: Track, isRetry: Bool) async {
        guard artworkFetchInFlightTrackId != track.id else { return }
        guard let url = track.coverURL, !url.absoluteString.isEmpty else { return }
        artworkFetchInFlightTrackId = track.id
        defer { if artworkFetchInFlightTrackId == track.id { artworkFetchInFlightTrackId = nil } }
        let urlString = url.absoluteString
        AppLog.debug("播放", "锁屏封面开始拉取《\(track.title)》host=\(url.host ?? "")\(isRetry ? "（重试）" : "")")
        let image = await Task.detached { () -> UIImage? in
            guard let data = try? await URLSession.shared.data(from: url).0,
                  !data.isEmpty else { return nil }
            return UIImage(data: data)
        }.value
        // 歌已经切走了：旧下载丢弃，新歌那轮自己会拉。
        guard lastCoverURL == urlString, store?.currentTrack?.id == track.id else { return }
        guard let image, image.size.width > 0, image.size.height > 0 else {
            AppLog.warn("播放", "锁屏封面拉取失败《\(track.title)》host=\(url.host ?? "")\(isRetry ? "，重试也失败，不再重拉" : "，10 秒后重试一次")")
            if isRetry {
                coverFailedTrackId = track.id
            } else {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard self.lastCoverURL == urlString,
                          self.store?.currentTrack?.id == track.id,
                          self.lastArtworkTrackId != track.id else { return }
                    await self.fetchArtwork(for: track, isRetry: true)
                }
            }
            return
        }
        lastArtwork = Self.lockScreenArtwork(from: image)
        lastArtworkTrackId = track.id
        AppLog.debug("播放", "锁屏封面就绪《\(track.title)》host=\(url.host ?? "")")
        writeNowPlaying()
    }

    /// 锁屏静态图尺寸：最长边归一到 [1200, 1600]（小于 1200 放大到 1200，
    /// 大于 1600 压到 1600，中间原样）——图太小系统不展开全屏、太大吃内存。
    /// scale 固定 1.0，sized.size 的点数就是像素数。
    private static func lockScreenSized(_ image: UIImage) -> UIImage {
        let minEdge: CGFloat = 1200
        let maxEdge: CGFloat = 1600
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return image }
        guard longest < minEdge || longest > maxEdge else { return image }
        let targetEdge = min(max(longest, minEdge), maxEdge)
        let scale = targetEdge / longest
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// handler 按请求尺寸现裁：方形请求等比缩放、竖屏请求把方形封面
    /// center-crop（aspect-fill）裁成竖版填满请求矩形；裁切走原图，
    /// boundsSize 用归一后的方形，只作系统参考的最大方形尺寸。
    private static func lockScreenArtwork(from source: UIImage) -> MPMediaItemArtwork {
        let base = lockScreenSized(source)
        let scale = UIScreen.main.scale   // UIScreen.main 只能在主线程读，这里在 @MainActor 内取好再传
        return makeLockScreenArtwork(base: base, source: source, scale: scale)
    }

    /// 闪退修复：requestHandler 由系统在后台队列（MediaPlayer 内部队列）调用。
    /// 闭包必须在 nonisolated 函数里创建并标 @Sendable，里面只调
    /// nonisolated 的纯函数，不碰任何主线程状态；否则 @MainActor 隔离
    /// 闭包被系统在后台线程调会 EXC_BREAKPOINT（dispatch_assert_queue_fail）。
    private nonisolated static func makeLockScreenArtwork(base: UIImage, source: UIImage,
                                                          scale: CGFloat) -> MPMediaItemArtwork {
        // 每张 artwork 一份尺寸缓存（NSCache 线程安全；handler 可能在
        // 非主线程被系统调，普通字典会数据竞争）。缓存跟 artwork 对象同寿，
        // 切歌建新 artwork 时旧缓存一起丢，不会把上一首的图供到新歌。
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 8
        return MPMediaItemArtwork(boundsSize: base.size) { @Sendable requested in
            NowPlayingCoordinator.artworkImage(for: requested, from: source, fallback: base,
                                               scale: scale, cache: cache)
        }
    }

    /// 按请求尺寸供图：aspect-fill 裁成请求尺寸（点数；像素 = 点数 x 建
    /// artwork 时抓的屏幕 scale）。请求尺寸非法（<=0/NaN）回方形保底；
    /// 像素最长边封顶 3000。
    private nonisolated static func artworkImage(for requested: CGSize, from source: UIImage,
                                                 fallback: UIImage, scale: CGFloat,
                                                 cache: NSCache<NSString, UIImage>) -> UIImage {
        guard requested.width > 0, requested.height > 0,
              requested.width.isFinite, requested.height.isFinite,
              source.size.width > 0, source.size.height > 0 else { return fallback }
        let key = "\(Int(requested.width.rounded()))x\(Int(requested.height.rounded()))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        var target = requested
        let pixelLongest = max(target.width, target.height) * scale
        if pixelLongest > 3000 {
            let shrink = 3000 / pixelLongest
            target = CGSize(width: target.width * shrink, height: target.height * shrink)
        }
        let drawScale = max(target.width / source.size.width, target.height / source.size.height)
        let drawSize = CGSize(width: source.size.width * drawScale, height: source.size.height * drawScale)
        let drawOrigin = CGPoint(x: (target.width - drawSize.width) / 2, y: (target.height - drawSize.height) / 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let rendered = renderer.image { _ in
            source.draw(in: CGRect(origin: drawOrigin, size: drawSize))
        }
        cache.setObject(rendered, forKey: key)
        return rendered
    }

    // MARK: - 远程命令

    /// 复核一次（状态变化时调；距上次不足 5 秒且不是切歌时跳过，避免刷屏）。
    private func reassertRemoteCommandsIfNeeded() {
        let now = Date()
        let trackChanged = store?.currentTrack?.id != lastTrackId
        guard trackChanged || now.timeIntervalSince(lastReassertAt) >= 5 else { return }
        reassertRemoteCommands()
    }

    /// 强制复核（bind / 回前台 / 切歌时调）：先 removeTarget 再 addTarget，
    /// skipBackward/skipForward/like 显式关死，其余显式打开。
    func reassertRemoteCommands() {
        guard let store else { return }
        let center = MPRemoteCommandCenter.shared()
        center.skipBackwardCommand.removeTarget(nil)
        center.skipBackwardCommand.isEnabled = false
        center.skipForwardCommand.removeTarget(nil)
        center.skipForwardCommand.isEnabled = false
        // 收藏星：接现有喜欢同步（本地 likedIDs + 平台 setLiked，
        // 失败回滚），星的亮灭跟当前歌喜欢状态走。
        center.likeCommand.removeTarget(nil)
        center.likeCommand.isEnabled = true
        center.likeCommand.isActive = store.currentTrack.map {
            (UserDefaults.standard.string(forKey: "colder.player.liked") ?? "")
                .split(separator: ",").contains(Substring($0.id))
        } ?? false
        center.likeCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.toggleLikeFromRemote() }
            return .success
        }
        center.playCommand.removeTarget(nil)
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.resume() }
            return .success
        }
        center.pauseCommand.removeTarget(nil)
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.pause() }
            return .success
        }
        center.nextTrackCommand.removeTarget(nil)
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.next() }
            return .success
        }
        center.previousTrackCommand.removeTarget(nil)
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.previous() }
            return .success
        }
        center.togglePlayPauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak store] _ in
            Task { @MainActor in store?.toggle() }
            return .success
        }
        center.changePlaybackPositionCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak store] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in store?.seek(to: event.positionTime) }
            return .success
        }
        lastReassertAt = Date()
    }
}
