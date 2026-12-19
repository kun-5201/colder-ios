import Foundation
import Combine
import UIKit
import AVKit

// MARK: - 波点/汽水自动领取会员（2026-12-19 用户定：全部不跳转官方、点击就能领取、不能接的删除）
//
// - 波点：反编译6.0.8找到 advert/free/config 状态、
//   activity/v4/new_user/vip/receive/v2 新人每日领、
//   popup/login/welfare+activity/welfare/receive 登录福利，
//   colder内自动/点击领取。看广告换VIP须官方App内TME广告SDK
//   verifyContent，接不了已删除入口，不跳转。
// - 汽水：apply_free_vip每日免费会员自动/点击领取；看广告解锁
//   走Luna兜底广告colder内AVPlayer真实观看+官方done结算。
// 绝不伪造广告观看完成、不模拟回调。未登录跳过不打扰。

@MainActor
final class PlatformAutoClaimStore: ObservableObject {
    static let shared = PlatformAutoClaimStore()
    private init() {}

    @Published private(set) var bodianMessage = ""
    @Published private(set) var qishuiMessage = ""
    @Published private(set) var qishuiNeedsWebLogin = false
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
        if loggedIn(.bodian) {
            claimBodian(reason: reason)
        } else {
            bodianMessage = "未登录，先点上方波点音乐登录；登录后点下方领取福利会员"
            AppLog.info("自动领取", "波点检查（\(reason)）：未登录跳过")
        }
        // 汽水：自动领取每日免费会员（apply_free_vip），
        // 当天领过不重复（按账号+日期记，换号不串账）；
        // 看广告解锁点下方在 colder 内真实观看。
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
            qishuiMessage = "今日免费会员已领取。可点下方在 colder 内看广告解锁畅听"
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
                qishuiNeedsWebLogin = false
                switch r.status {
                case 0:
                    UserDefaults.standard.set(true, forKey: doneKey)
                    qishuiMessage = "汽水每日免费会员领取成功\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                    MembershipStore.shared.refresh(platform: .qishui, force: true)
                case 3:
                    UserDefaults.standard.set(true, forKey: doneKey)
                    qishuiMessage = "今日免费会员已领取\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                case 13:
                    qishuiMessage = "汽水免费会员不在活动期\(r.toast.isEmpty ? "" : "：\(r.toast)")；可点下方看广告解锁"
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
                if QishuiAPIService.isWebLoginRequired(error) { qishuiNeedsWebLogin = true }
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

    private var bodianClaiming = false
    private var bodianLastFailAt: Date?
    func claimBodian(reason: String) {
        guard loggedIn(.bodian), !bodianClaiming else { return }
        let uid = ColderCredentials.fields(for: .bodian)["uid"] ?? ""
        let doneKey = "colder.bodianWelfare.done.\(uid).\(Self.dayKey())"
        if reason != "点击领取", UserDefaults.standard.bool(forKey: doneKey) {
            bodianMessage = "今日波点福利会员已领取"
            return
        }
        if reason != "点击领取", let t = bodianLastFailAt, Date().timeIntervalSince(t) < 1800 { return }
        bodianClaiming = true; busy = true
        bodianMessage = "正在领取波点福利会员…"
        Task { @MainActor in
            defer { bodianClaiming = false; busy = false }
            do {
                let msg = try await BodianAPIService().claimBodianWelfare()
                bodianMessage = msg
                if msg.contains("已生效") { UserDefaults.standard.set(true, forKey: doneKey) }
                else { bodianLastFailAt = Date() }
                AppLog.info("自动领取", "波点领取（\(reason)）：\(msg)")
            } catch {
                bodianLastFailAt = Date()
                bodianMessage = "波点福利会员领取失败：\(error.localizedDescription)"
                AppLog.warn("自动领取", "波点领取失败：\(error.localizedDescription)")
            }
        }
    }

    /// 网页登录补全成功后自动重试领取（清冷却与需登录标记）。
    func qishuiWebLoginCompleted() {
        qishuiNeedsWebLogin = false
        AppLog.info("自动领取", "汽水网页登录补全成功，自动重试免费会员领取")
        claimQishuiTap()
    }

    func claimQishuiTap() {
        qishuiLastFailAt = nil
        let uid = ColderCredentials.fields(for: .qishui)["userId"] ?? ""
        UserDefaults.standard.removeObject(forKey: "colder.qishuiFreeVip.done.\(uid).\(Self.dayKey())")
        refresh(reason: "点击领取")
    }

    // 汽水广告：colder内真实观看
    @Published var adPlayer: AVPlayer?
    @Published var adSecondsLeft = 0
    private var adTask: Task<Void, Never>?
    func watchQishuiAd() {
        guard loggedIn(.qishui), adPlayer == nil else {
            if !loggedIn(.qishui) { qishuiMessage = "未登录，先点上方汽水音乐登录" }
            return
        }
        qishuiMessage = "正在加载汽水广告…"
        adTask = Task { @MainActor in
            do {
                let m = try await QishuiAPIService().qishuiAdMaterial()
                let player = AVPlayer(url: m.url)
                adPlayer = player; adSecondsLeft = m.seconds
                player.play()
                AppLog.info("自动领取", "汽水广告开始真实观看 seconds=\(m.seconds)")
                let start = Date()
                while Date().timeIntervalSince(start) < Double(m.seconds) {
                    if Task.isCancelled { player.pause(); adPlayer = nil; return }
                    adSecondsLeft = max(0, m.seconds - Int(Date().timeIntervalSince(start)))
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                player.pause(); adPlayer = nil; adSecondsLeft = 0
                let r = try await QishuiAPIService().qishuiAdDone(reqId: m.reqId, extra: m.extra, seconds: m.seconds)
                qishuiMessage = r.valid ? "看广告解锁成功\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                    : "广告已看完，官方结算未通过\(r.toast.isEmpty ? "" : "：\(r.toast)")"
                MembershipStore.shared.refresh(platform: .qishui, force: true)
            } catch {
                adPlayer = nil; adSecondsLeft = 0
                if QishuiAPIService.isWebLoginRequired(error) { qishuiNeedsWebLogin = true }
                qishuiMessage = "汽水广告失败：\(error.localizedDescription)"
                AppLog.warn("自动领取", "汽水广告失败：\(error.localizedDescription)")
            }
        }
    }
    func cancelQishuiAd() { adTask?.cancel(); adPlayer?.pause(); adPlayer = nil; adSecondsLeft = 0; qishuiMessage = "广告未看完，未领取" }
}
