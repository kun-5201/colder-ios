import Foundation
import Combine

// MARK: - 自动领取（后台自动，无入口）
// 酷狗概念版听歌领会员 + 网易云签到：打开软件自动执行，
// 播放达标也触发（KugouConceptVipStore）。「我的」页入口
// 已按用户 2026-12-20 定删除，只留我的下载/日志/关于；
// 领取逻辑保留后台自动，无开关、无手动入口，恒开。
// 未登录/未达标/今日已领/已签都静默跳过，只记日志。

@MainActor
final class AutoClaimStore: ObservableObject {
    static let shared = AutoClaimStore()
    private init() {}

    /// 恒开：入口已删，不再有开关可关。
    var enabled: Bool { true }

    /// 打开软件时两项一起自动执行。
    func runAll(reason: String) {
        AppLog.info("自动领取", "后台自动执行（\(reason)）：概念版领会员 + 网易签到（无入口）")
        KugouConceptVipStore.shared.maybeAutoClaim(reason: reason)
        NeteaseAutoSignStore.shared.runIfNeeded(reason: reason)
    }
}
