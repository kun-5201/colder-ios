import ActivityKit
import Combine
import Foundation
import UIKit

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
        let l = Self.lines(lyrics: lyrics, index: index, fallbackTitle: track.title)
        let state = LockLyricsAttributes.ContentState(
            title: track.title, artist: track.artist,
            prevLine: l.prev, currentLine: l.current, nextLine: l.next,
            isPlaying: isPlaying,
            coverURL: track.coverURL?.absoluteString)
        let key = [state.title, state.artist, state.prevLine, state.currentLine,
                   state.nextLine, state.isPlaying ? "1" : "0",
                   state.coverURL ?? ""].joined(separator: "\n")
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
