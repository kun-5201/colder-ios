import Foundation
import Combine
import UIKit

// MARK: - 波点/汽水自动领取会员（2026-12-19 用户定，含看广告）
//
// 核查结论（如实，不编造）：
// - 波点（QQ 音乐概念版）：官方每日登录领取 + 看 3 个短广告换
//   1 天会员，都在波点官方 App 内完成；colder 现有波点接口
//   （bd-api.kuwo.cn）无会员校验、无领取/广告任务接口。
// - 汽水：2026-12-19 反编译汽水音乐 22.1.0 安卓包找到官方
//   每日免费会员领取接口 POST /luna/commerce/v2/apply_free_vip
//   （RedeemApi.applyFreeVip 无参数，apply_status 0成功/3已领取），
//   colder 打开软件自动领取；看广告解锁（advert/incentive）
//   仍在官方 App 内真实观看，不伪造。
// 边界：广告只能打开官方 App 由用户真实观看后领取，绝不伪造
// 广告观看完成、不模拟回调刷奖励。colder 这边打开软件自动
// 检查并显示两平台状态（登录/会员），点按钮去官方 App 走
// 官方流程，回来进「我的」自动刷新状态。未登录跳过不打扰。

@MainActor
final class PlatformAutoClaimStore: ObservableObject {
    static let shared = PlatformAutoClaimStore()
    private init() {}

    @Published private(set) var bodianMessage = ""
    @Published private(set) var qishuiMessage = ""
    @Published private(set) var busy = false

    private func loggedIn(_ platform: Platform) -> Bool {
        switch platform {
        case .bodian:
            return !(ColderCredentials.fields(for: .bodian)["token"] ?? "").isEmpty
                || !(ColderCredentials.fields(for: .bodian)["uid"] ?? "").isEmpty
        case .qishui:
            return !(ColderCredentials.fields(for: .qishui)["ticket"] ?? "").isEmpty
                || !(ColderCredentials.fields(for: .qishui)["accessCode"] ?? "").isEmpty
        default:
            return false
        }
    }

    /// 打开软件自动检查：刷新汽水会员状态、波点如实标无接口。
    func runIfNeeded(reason: String) {
        guard AutoClaimStore.shared.enabled else {
            AppLog.info("自动领取", "波点/汽水检查跳过（\(reason)）：开关已关")
            return
        }
        refresh(reason: reason)
    }

    func refresh(reason: String) {
        // 波点：无会员校验/领取接口，状态只能如实说明。
        if loggedIn(.bodian) {
            bodianMessage = "已登录。每日登录领会员、看广告换 1 天会员在波点官方 App 内，colder 无可接官方接口；点下方去官方 App 真实观看领取"
            AppLog.info("自动领取", "波点检查（\(reason)）：已登录，官方领取/广告任务无可接接口，引导官方 App")
        } else {
            bodianMessage = "未登录，先点上方波点音乐登录；每日领会员/看广告在波点官方 App 内"
            AppLog.info("自动领取", "波点检查（\(reason)）：未登录跳过")
        }
        // 汽水：自动领取每日免费会员（apply_free_vip），
        // 当天领过不重复（按账号+日期记，换号不串账）；
        // 看广告解锁仍去官方 App 真实观看。
        if loggedIn(.qishui) {
            MembershipStore.shared.refresh(platform: .qishui, force: true)
            claimQishuiFreeVip(reason: reason)
        } else {
            qishuiMessage = "未登录，先点上方汽水音乐登录；登录后打开软件自动领取每日免费会员"
            AppLog.info("自动领取", "汽水检查（\(reason)）：未登录跳过")
        }
    }

    private var qishuiClaiming = false
    private var qishuiLastFailAt: Date?

    private func claimQishuiFreeVip(reason: String) {
        let uid = ColderCredentials.fields(for: .qishui)["userId"] ?? ""
        let day = Self.dayKey()
        let doneKey = "colder.qishuiFreeVip.done.\(uid).\(day)"
        if UserDefaults.standard.bool(forKey: doneKey) {
            qishuiMessage = "今日免费会员已领取。看广告解锁畅听仍可点下方去汽水官方 App 真实观看"
            AppLog.info("自动领取", "汽水检查（\(reason)）：今日已领取，不重复")
            return
        }
        if let t = qishuiLastFailAt, Date().timeIntervalSince(t) < 1800 {
            AppLog.info("自动领取", "汽水领取冷却中（\(reason)），跳过")
            return
        }
        guard !qishuiClaiming else { return }
        qishuiClaiming = true
        qishuiMessage = "正在自动领取汽水每日免费会员…"
        Task { @MainActor in
            defer { qishuiClaiming = false }
            do {
                let r = try await QishuiAPIService().applyFreeVip()
                switch r.status {
                case 0:
                    UserDefaults.standard.set(true, forKey: doneKey)
                    qishuiMessage = "汽水每日免费会员领取成功\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                    MembershipStore.shared.refresh(platform: .qishui, force: true)
                case 3:
                    UserDefaults.standard.set(true, forKey: doneKey)
                    qishuiMessage = "今日免费会员已领取\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                case 13:
                    qishuiMessage = "汽水免费会员不在活动期\(r.toast.isEmpty ? "" : "：\(r.toast)")；看广告解锁可去官方 App"
                    qishuiLastFailAt = Date()
                case 2:
                    qishuiMessage = "汽水免费会员设备领取达上限\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                    qishuiLastFailAt = Date()
                default:
                    qishuiMessage = "汽水免费会员领取未成功（状态\(r.status)\(r.toast.isEmpty ? "" : "：\(r.toast)")），稍后自动重试"
                    qishuiLastFailAt = Date()
                }
                AppLog.info("自动领取", "汽水 apply_free_vip 结果 status=\(r.status) toast=\(r.toast)")
            } catch {
                qishuiLastFailAt = Date()
                qishuiMessage = "汽水免费会员自动领取失败：\(error.localizedDescription)"
                AppLog.warn("自动领取", "汽水 apply_free_vip 失败：\(error.localizedDescription)")
            }
        }
    }

    private static func dayKey() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: Date())
    }

    /// 直达官方 App 看广告领会员（真实观看）；没装官方 App 时落 App Store。
    /// 深挖结论（2026-12-19）：波点每日领/看广告、汽水看广告解锁都在
    /// 官方 App 广告组件内（汽水 ExcitingVideoActivity），无网页活动页、
    /// 无官方任务/领取接口可接；bodian-music-api 全端点无会员/任务，
    /// qishui-api 全能力无福利/广告。只能直达官方 App。
    func openOfficialApp(_ platform: Platform) {
        let scheme = platform == .bodian ? "bodian://" : "qishui://"
        let store = platform == .bodian
            ? "itms-apps://apps.apple.com/cn/app/id1541981555"
            : "itms-apps://itunes.apple.com/search?term=%E6%B1%BD%E6%B0%B4%E9%9F%B3%E4%B9%90"
        if let url = URL(string: scheme), UIApplication.shared.canOpenURL(url) {
            AppLog.info("自动领取", "直达\(platform.displayName)官方 App（看广告真实观看领取）")
            UIApplication.shared.open(url)
        } else if let url = URL(string: store) {
            AppLog.info("自动领取", "\(platform.displayName)官方 App 未装，打开 App Store")
            UIApplication.shared.open(url)
        }
    }
}
