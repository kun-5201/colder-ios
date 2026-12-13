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
        /// 专辑封面地址（兜底）。
        var coverURL: String? = nil
        /// 主 App 下载压缩好的封面缩略图 base64（JPEG，<=约1.8KB）。
        /// 扩展在 Live Activity 里 .task 下载不可靠（真机右边只显音符），
        /// 重签包又没有 App Group，只能随状态带小图；总状态须 <4KB。
        var coverThumb: String? = nil
        /// 灵动岛紧凑态左边滚动窗口文字。主 App 每秒推一帧移一字——
        /// Live Activity 里 TimelineView 动画会被系统冻结（真机歌词截断不动），
        /// 只能靠状态推送滚动。展开/锁屏仍用 currentLine 整行。
        var pillLine: String? = nil
        /// 灵动岛歌词色（专辑封面主色提亮，酷狗式；无封面白色）。
        var lyricRGB: [Double]? = nil
    }

    /// 固定标识（attributes 起活动后不可变，只作占位）。
    var appName: String = "colder"
}
