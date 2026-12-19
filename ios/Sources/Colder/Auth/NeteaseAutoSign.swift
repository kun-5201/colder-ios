import Foundation
import Combine

// MARK: - 网易云打开软件自动签到（2026-12-19 用户定）
//
// 打开 colder 自动签到，与概念版领会员共用「自动领取」一个开关（默认开）：
// - 每日签到：weapi /point/dailyTask，type=0 安卓端（3 经验）、
//   type=1 网页端（2 经验），两端同日可各签一次（公开接口口径）。
// - 云贝签到：weapi /usertool/point/sign；失败再试 /point/yunbei/sign，
//   每步 code/msg/回包键记日志「网易签到」，以官方回包为准不编造。
// 当天已签不重复（本地记日 + 官方「已签到/重复」回包都算已签）；
// 未登录静默跳过不打扰；失败 30 分钟冷却，下次打开再试，
// 也可在「我的」点「立即签到」手动重试（不受冷却限制）。
// 结果在「我的」网易云签到区如实显示。不记凭证。

@MainActor
final class NeteaseAutoSignStore: ObservableObject {
    static let shared = NeteaseAutoSignStore()
    private init() { load() }

    /// 自动签到开关与概念版领会员共用一个（AutoClaimStore，默认开）。
    var enabled: Bool { AutoClaimStore.shared.enabled }
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published private(set) var lastSignDay = ""

    private var lastAttemptAt: Date?
    static let retryCooldown: TimeInterval = 30 * 60

    var signedToday: Bool { lastSignDay == KugouConceptVipStore.todayKey() }
    private var isLoggedIn: Bool {
        !(ColderCredentials.fields(for: .netease)["MUSIC_U"] ?? "").isEmpty
    }

    private func load() {
        let d = UserDefaults.standard
        lastSignDay = d.string(forKey: "colder.neteaseAutoSign.lastSignDay") ?? ""
        message = d.string(forKey: "colder.neteaseAutoSign.message") ?? ""
        if let t = d.object(forKey: "colder.neteaseAutoSign.lastAttemptAt") as? Double, t > 0 {
            lastAttemptAt = Date(timeIntervalSince1970: t)
        }
        if signedToday, message.isEmpty { message = "今日已签到" }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(lastSignDay, forKey: "colder.neteaseAutoSign.lastSignDay")
        d.set(message, forKey: "colder.neteaseAutoSign.message")
        d.set(lastAttemptAt?.timeIntervalSince1970 ?? 0,
              forKey: "colder.neteaseAutoSign.lastAttemptAt")
    }


    /// 打开软件/进「我的」时调：开关关、未登录、今日已签、冷却中都跳过。
    func runIfNeeded(reason: String) {
        guard enabled else {
            AppLog.info("网易签到", "自动签到跳过（\(reason)）：开关已关")
            return
        }
        guard isLoggedIn else {
            AppLog.info("网易签到", "自动签到跳过（\(reason)）：网易未登录")
            return
        }
        guard !signedToday else {
            AppLog.info("网易签到", "自动签到跳过（\(reason)）：今日已签到，不重复")
            if message.isEmpty { message = "今日已签到"; save() }
            return
        }
        guard !busy else { return }
        if let last = lastAttemptAt {
            let remain = Self.retryCooldown - Date().timeIntervalSince(last)
            if remain > 0 {
                AppLog.info("网易签到", "自动签到跳过（\(reason)）：失败冷却中 剩余=\(Int(remain))s，可手动签到")
                return
            }
        }
        AppLog.info("网易签到", "自动签到触发（\(reason)）")
        sign(auto: true)
    }

    /// 手动立即签到（不受开关/冷却限制，今日已签仍不重复）。
    func signNow() {
        guard isLoggedIn else {
            message = "网易未登录，先点上方网易云音乐登录"
            AppLog.info("网易签到", "手动签到跳过：网易未登录")
            return
        }
        guard !signedToday else {
            message = "今日已签到，不重复签到"
            AppLog.info("网易签到", "手动签到跳过：今日已签到")
            return
        }
        guard !busy else { return }
        sign(auto: false)
    }

    private struct Step {
        var name: String
        var ok: Bool
        var already: Bool
        var detail: String
    }

    private func sign(auto: Bool) {
        busy = true
        message = auto ? "正在自动签到…" : "正在签到…"
        Task { @MainActor in
            defer { busy = false }
            let service = NeteaseAPIService()
            var steps: [Step] = []
            steps.append(await step(service, name: "每日签到安卓端",
                                    path: "/point/dailyTask", payload: ["type": 0]))
            steps.append(await step(service, name: "每日签到网页端",
                                    path: "/point/dailyTask", payload: ["type": 1]))
            var yunbei = await step(service, name: "云贝签到",
                                    path: "/usertool/point/sign", payload: [:])
            if !yunbei.ok, !yunbei.already {
                let alt = await step(service, name: "云贝签到备用路",
                                     path: "/point/yunbei/sign", payload: [:])
                if alt.ok || alt.already { yunbei = alt }
            }
            steps.append(yunbei)

            let done = steps.contains { $0.ok || $0.already }
            let summary = steps.map { "\($0.name)：\($0.detail)" }.joined(separator: "；")
            if done {
                lastSignDay = KugouConceptVipStore.todayKey()
                lastAttemptAt = nil
                message = "今日已签到（\(summary)）"
            } else {
                if auto { lastAttemptAt = Date() }
                message = "签到未成功（\(summary)），看日志「网易签到」"
            }
            save()
            AppLog.info("网易签到", "签到流程结束 方式=\(auto ? "自动" : "手动") 今日已签=\(signedToday) \(summary)")
        }
    }

    private func step(_ service: NeteaseAPIService, name: String,
                      path: String, payload: [String: Any]) async -> Step {
        do {
            let res = try await service.weapiRequest(path, payload)
            let code = (res["code"] as? NSNumber)?.intValue ?? 0
            let msg = (res["msg"] as? String) ?? (res["message"] as? String) ?? ""
            let point = (res["point"] as? NSNumber)?.intValue
            let keys = res.keys.sorted().joined(separator: ",")
            let already = msg.contains("已签") || msg.contains("重复") || code == -2
            let ok = code == 200
            AppLog.info("网易签到", "接口=\(name) path=\(path) code=\(code) msg=\(msg) point=\(point.map(String.init) ?? "无") 回包键=\(keys)")
            let detail: String
            if ok {
                detail = point.map { "成功 +\($0)" } ?? "成功"
            } else if already {
                detail = "今日已签"
            } else {
                detail = "失败 code=\(code)\(msg.isEmpty ? "" : " \(msg)")"
            }
            return Step(name: name, ok: ok, already: already, detail: detail)
        } catch {
            AppLog.warn("网易签到", "接口=\(name) path=\(path) 请求失败：\(AppLog.scrub(error.localizedDescription))")
            return Step(name: name, ok: false, already: false, detail: "请求失败")
        }
    }
}
