import ActivityKit
import Combine
import Foundation
import UIKit
import CoreImage
import ImageIO

/// 锁屏三行歌词卡的驱动（Live Activity）。
///
/// iOS 能做到的程度（如实）：锁屏下面那张卡只能走 Live Activity——
/// 系统决定它出现的位置/圆角/底色材质，App 只供三行文字；
/// 它同时会出现在灵动岛（紧凑/展开），关不掉单独一边。
/// 起活动必须 App 在前台（后台 request 必抛 not foreground），
/// 所以播放开始时在前台起好，锁屏后只 update 歌词行；
/// 后台才开始播（锁屏切歌起新活动）会暂存、回前台再起。
/// 更新频率受系统节流（NSSupportsLiveActivitiesFrequentUpdates
/// 已声明，用户在设置里关掉「更频繁更新」时歌词行可能滞后）。
@MainActor
final class LockLyricsActivityManager {
    private var activity: Any?
    private var lastPushedKey: String?
    private var pendingState: Any?
    private var startGeneration = 0
    // 灵动岛滚动帧 + 封面缩略图状态
    private var lastTrack: Track?
    private var lastLyrics: [LyricLine] = []
    private var lastIndex = -1
    private var lastPlaying = false
    private var marqueeOffset = 0
    private var marqueeLine = ""
    private var marqueeTimer: Timer?
    private var coverThumb: String?
    private var coverThumbKey: String?
    private var coverFetchKey: String?
    private var lyricRGB: [Double]?
    private var coverFailCount: [String: Int] = [:]

    init() {
        // 清上次残留活动（App 被杀后卡可能还挂在锁屏）。
        if #available(iOS 16.2, *) {
            Task { @MainActor in
                for a in Activity<LockLyricsAttributes>.activities {
                    await a.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.retryPending() }
            }
            .store(in: &cancellables)
    }

    private var cancellables: Set<AnyCancellable> = []

    /// 当前三行歌词（无歌词时 current 回落歌名，上下行空）。
    static func lines(lyrics: [LyricLine], index: Int, fallbackTitle: String)
        -> (prev: String, current: String, next: String) {
        guard index >= 0, index < lyrics.count else {
            // 还没开唱：当前行显示第一行歌词（没有歌词就歌名），
            // 下一行显示第二行——锁屏卡不空着。
            if let first = lyrics.first {
                return ("", first.text, lyrics.count > 1 ? lyrics[1].text : "")
            }
            return ("", fallbackTitle, "")
        }
        let prev = index > 0 ? lyrics[index - 1].text : ""
        let next = index + 1 < lyrics.count ? lyrics[index + 1].text : ""
        return (prev, lyrics[index].text, next)
    }

    func push(track: Track?, lyrics: [LyricLine], index: Int, isPlaying: Bool) {
        guard #available(iOS 16.2, *) else { return }
        guard let track else { end(); return }
        lastTrack = track; lastLyrics = lyrics; lastIndex = index; lastPlaying = isPlaying
        let l = Self.lines(lyrics: lyrics, index: index, fallbackTitle: track.title)
        let pillSource = l.current.isEmpty ? track.title : l.current
        if pillSource != marqueeLine { marqueeLine = pillSource; marqueeOffset = 0 }
        ensureCoverThumb(track: track)
        let state = LockLyricsAttributes.ContentState(
            title: track.title, artist: track.artist,
            prevLine: l.prev, currentLine: l.current, nextLine: l.next,
            isPlaying: isPlaying,
            coverURL: track.coverURL?.absoluteString,
            coverThumb: coverThumbKey == track.coverURL?.absoluteString ? coverThumb : nil,
            pillLine: Self.pillWindow(pillSource, offset: marqueeOffset),
            lyricRGB: coverThumbKey == track.coverURL?.absoluteString ? lyricRGB : nil)
        let key = [state.title, state.artist, state.prevLine, state.currentLine,
                   state.nextLine, state.isPlaying ? "1" : "0",
                   state.coverURL ?? "", state.coverThumb ?? "",
                   state.pillLine ?? "",
                   (state.lyricRGB ?? []).map { String($0) }.joined(separator: ",")].joined(separator: "\n")
        updateMarqueeTimer(needsScroll: pillSource.count > Self.pillWindowChars && isPlaying)
        if let activity = activity as? Activity<LockLyricsAttributes>,
           activity.activityState != .active {
            // 系统把活动结束了（超时/划掉/预算）：旧引用更新是空转，
            // 灵动岛就死了。清掉重起（酷狗保活同理靠状态监听重建）。
            AppLog.warn("锁屏", "歌词卡已被系统结束 state=\(activity.activityState)，重起")
            self.activity = nil
            lastPushedKey = nil
        }
        guard key != lastPushedKey else { return }
        lastPushedKey = key
        if let activity = activity as? Activity<LockLyricsAttributes> {
            Task { @MainActor in
                await activity.update(ActivityContent(state: state, staleDate: nil))
            }
            return
        }
        start(state: state)
    }

    static let pillWindowChars = 7
    /// 滚动窗口：整行 + 一字空白循环，offset 每帧移一字。
    static func pillWindow(_ line: String, offset: Int) -> String {
        let chars = Array(line.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count > pillWindowChars else { return String(chars) }
        let ring = chars + ["\u{3000}"]
        let start = ((offset % ring.count) + ring.count) % ring.count
        return String((0..<pillWindowChars).map { ring[(start + $0) % ring.count] })
    }

    private func updateMarqueeTimer(needsScroll: Bool) {
        if needsScroll {
            guard marqueeTimer == nil else { return }
            marqueeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.lastPlaying, let track = self.lastTrack else { return }
                    self.marqueeOffset += 1
                    self.push(track: track, lyrics: self.lastLyrics,
                              index: self.lastIndex, isPlaying: self.lastPlaying)
                }
            }
        } else {
            marqueeTimer?.invalidate(); marqueeTimer = nil
        }
    }

    /// 主 App 下封面压成小 JPEG 随状态带给扩展（扩展自己下不可靠）。
    private func ensureCoverThumb(track: Track) {
        guard let url = track.coverURL, !url.absoluteString.isEmpty else {
            coverThumb = nil; coverThumbKey = nil; lyricRGB = nil; return
        }
        let key = url.absoluteString
        // 失败别每秒重试刷日志（真机日志 64 次）：同一封面最多试 3 次。
        guard coverThumbKey != key, coverFetchKey != key,
              (coverFailCount[key] ?? 0) < 3 else { return }
        coverFetchKey = key
        Task { @MainActor in
            defer { if self.coverFetchKey == key { self.coverFetchKey = nil } }
            // 先用封面磁盘缓存（播放器已下过的图），没有再下并存缓存。
            var data = ColderDiskCache.data(kind: .cover, key: ColderDiskCache.coverKey(for: url))
            var http = 0
            // 缓存里躺着非图片数据时旧逻辑拿它重试 3 次全失败、封面
            // 永远不出（2026-12-13 日志字节=368648 三连失败）：解不开
            // 就删缓存重下。
            if let cached = data, UIImage(data: cached) == nil {
                AppLog.warn("锁屏", "封面缓存非图片 字节=\(cached.count)，删缓存重下")
                ColderDiskCache.remove(kind: .cover, key: ColderDiskCache.coverKey(for: url))
                data = nil
            }
            if data == nil {
                if let (d, resp) = try? await URLSession.shared.data(from: url) {
                    data = d; http = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if http == 200 { ColderDiskCache.store(d, kind: .cover, key: ColderDiskCache.coverKey(for: url)) }
                }
            }
            guard let data, let image = UIImage(data: data),
                  let thumb = Self.makeThumb(image) else {
                self.coverFailCount[key, default: 0] += 1
                AppLog.warn("锁屏", "灵动岛封面缩略图生成失败 http=\(http) 字节=\(data?.count ?? 0) 第\(self.coverFailCount[key] ?? 0)次")
                return
            }
            self.coverFailCount[key] = nil
            self.coverThumb = thumb
            self.coverThumbKey = key
            self.lyricRGB = Self.albumLyricRGB(image)
            AppLog.info("锁屏", "灵动岛封面缩略图就绪 \(thumb.count) 字符")
            if let t = self.lastTrack, t.coverURL?.absoluteString == key {
                self.push(track: t, lyrics: self.lastLyrics,
                          index: self.lastIndex, isPlaying: self.lastPlaying)
            }
        }
    }

    /// 封面平均色提亮作灵动岛歌词色（酷狗式按专辑色）。
    static func albumLyricRGB(_ image: UIImage) -> [Double]? {
        guard let ci = CIImage(image: image),
              let filter = CIFilter(name: "CIAreaAverage",
                  parameters: [kCIInputImageKey: ci,
                               kCIInputExtentKey: CIVector(cgRect: ci.extent)]),
              let out = filter.outputImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(out, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: nil)
        var rgb = pixel.prefix(3).map { Double($0) / 255 }
        let peak = rgb.max() ?? 0
        if peak > 0.01 && peak < 0.75 {
            let k = 0.85 / peak
            rgb = rgb.map { min(1, $0 * k) }
        }
        return peak <= 0.01 ? nil : rgb
    }

    /// 72px 起步压 JPEG，超 1200 字节逐级降尺寸/质量（状态总限 4KB）。
    static func makeThumb(_ image: UIImage) -> String? {
        for side in [72.0, 60.0, 48.0, 40.0, 32.0, 24.0, 20.0, 16.0] {
            // 必须 scale=1：默认按屏幕 3x 渲染，72pt 实际 216px，
            // JPEG 怎么压都超 1200 字节上限，缩略图永远生成失败
            // （真机日志 2026-12-13 http=0 字节有值仍失败）。
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: side, height: side), format: format)
            let scaled = renderer.image { _ in
                image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
            }
            for quality in [0.55, 0.4, 0.3, 0.2, 0.12, 0.08] {
                if let data = scaled.jpegData(compressionQuality: quality), data.count <= 1200 {
                    return data.base64EncodedString()
                }
            }
        }
        return nil
    }

    @available(iOS 16.2, *)
    private func start(state: LockLyricsAttributes.ContentState) {
        let info = ActivityAuthorizationInfo()
        guard info.areActivitiesEnabled else {
            AppLog.warn("锁屏", "Live Activity 未允许（系统设置里关了），歌词卡不起")
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            pendingState = state
            return
        }
        startGeneration += 1
        let gen = startGeneration
        Task { @MainActor in
            for a in Activity<LockLyricsAttributes>.activities {
                await a.end(nil, dismissalPolicy: .immediate)
            }
            guard gen == self.startGeneration else { return }
            do {
                let a = try Activity.request(
                    attributes: LockLyricsAttributes(),
                    content: ActivityContent(state: state, staleDate: nil),
                    pushType: nil)
                self.activity = a
                AppLog.info("锁屏", "歌词卡已起《\(state.title)》")
                Task { @MainActor in
                    for await st in a.activityStateUpdates {
                        if st != .active {
                            AppLog.warn("锁屏", "歌词卡状态变 \(st)，下次推送重起")
                            if (self.activity as? Activity<LockLyricsAttributes>)?.id == a.id {
                                self.activity = nil
                                self.lastPushedKey = nil
                            }
                            break
                        }
                    }
                }
            } catch {
                AppLog.warn("锁屏", "歌词卡启动失败：\(error.localizedDescription)")
                if error.localizedDescription.localizedCaseInsensitiveContains("not foreground") {
                    self.pendingState = state
                }
            }
        }
    }

    private func retryPending() {
        guard #available(iOS 16.2, *) else { return }
        guard let state = pendingState as? LockLyricsAttributes.ContentState else { return }
        pendingState = nil
        if activity == nil { start(state: state) }
    }

    func end() {
        marqueeTimer?.invalidate(); marqueeTimer = nil
        lastTrack = nil; lastPlaying = false
        lastPushedKey = nil
        pendingState = nil
        startGeneration += 1
        guard #available(iOS 16.2, *),
              let activity = activity as? Activity<LockLyricsAttributes> else {
            activity = nil
            return
        }
        self.activity = nil
        Task { @MainActor in
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
