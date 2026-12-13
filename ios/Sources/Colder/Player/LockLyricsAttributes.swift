import ActivityKit
import Foundation

/// 灵动岛/Live Activity 已删除（用户 2026-12-13 定「把灵动岛删了」）。
/// 独立锁屏歌词卡与灵动岛同属 Live Activity，一并删除；只保留
/// 系统 Now Playing 锁屏播放卡。本文件只留旧版活动类型定义，
/// 供启动时枚举并结束旧版残留活动，不再启动/更新任何活动，
/// 包内也不再带 Live Activity 扩展。
@available(iOS 16.2, *)
struct LockLyricsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var prevLine: String
        var currentLine: String
        var nextLine: String
        var isPlaying: Bool
        var coverURL: String? = nil
        var coverThumb: String? = nil
        var pillLine: String? = nil
        var lyricRGB: [Double]? = nil
    }
    var appName: String = "colder"
}

enum LegacyLiveActivityCleanup {
    /// 启动时清理旧版残留灵动岛/锁屏歌词卡活动。
    static func endAll() {
        guard #available(iOS 16.2, *) else { return }
        Task { @MainActor in
            let activities = Activity<LockLyricsAttributes>.activities
            if !activities.isEmpty {
                AppLog.info("灵动岛", "清理旧版残留 Live Activity \(activities.count) 个")
            }
            for a in activities {
                await a.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
