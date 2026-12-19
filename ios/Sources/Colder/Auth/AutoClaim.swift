import Foundation
import Combine

// MARK: - 自动领取（2026-12-19 用户定：合并成一个功能）
//
// 酷狗概念版听歌领会员 + 网易云签到 + 波点/汽水会员检查合并为一个「自动领取」：
// 一个开关（默认开，「我的」自动领取区可关）、打开软件自动执行两项，
// 状态集中在「我的」自动领取区一处显示，不再两个分散开关。
// 未登录/未达标/今日已领/已签都静默跳过，只记日志不打扰。

@MainActor
final class AutoClaimStore: ObservableObject {
    static let shared = AutoClaimStore()
    private init() {
        // 未设置过=默认开；用户关过则保留关。
        enabled = UserDefaults.standard.object(forKey: "colder.autoClaim.enabled") as? Bool ?? true
    }

    @Published private(set) var enabled: Bool

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: "colder.autoClaim.enabled")
        AppLog.info("自动领取", "开关=\(on ? "开" : "关")（概念版领会员+网易签到共用）")
        if on { runAll(reason: "打开自动领取开关") }
    }

    /// 打开软件/打开开关时两项一起自动执行。
    func runAll(reason: String) {
        guard enabled else {
            AppLog.info("自动领取", "跳过（\(reason)）：开关已关")
            return
        }
        AppLog.info("自动领取", "自动执行（\(reason)）：概念版领会员 + 网易签到 + 波点/汽水检查")
        KugouConceptVipStore.shared.maybeAutoClaim(reason: reason)
        NeteaseAutoSignStore.shared.runIfNeeded(reason: reason)
        PlatformAutoClaimStore.shared.runIfNeeded(reason: reason)
    }
}
