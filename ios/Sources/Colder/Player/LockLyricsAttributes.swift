import ActivityKit
import Foundation

/// 锁屏歌词卡（Live Activity，照用户 2026-12-13 酷狗锁屏截图）：
/// 系统播放卡下面一张三行歌词卡——上一行 / 当前行（加粗）/ 下一行。
/// 本文件同时编进 App 与 ColderLiveActivity 扩展两个 target，
/// 只依赖 ActivityKit/Foundation，别往里加 App 内部类型。
/// 歌名/歌手也放 ContentState（不放 attributes），切歌只 update
/// 不重起活动——后台切歌重起会被系统拦（not foreground）。
@available(iOS 16.2, *)
struct LockLyricsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var prevLine: String
        var currentLine: String
        var nextLine: String
        var isPlaying: Bool
        /// 专辑封面地址（灵动岛紧凑态右边圆形封面、展开左上封面）。
        /// 扩展自己下载缓存——重签包没有 App Group 容器可用。
        var coverURL: String? = nil
    }

    /// 固定标识（attributes 起活动后不可变，只作占位）。
    var appName: String = "colder"
}
