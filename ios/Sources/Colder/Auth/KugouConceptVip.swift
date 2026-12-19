import Foundation
import Combine

// MARK: - 酷狗概念版听歌领会员（2026-12-19 用户定）
//
// 概念版只保留「我的」登录 + 获取会员，不再是独立内容平台。
// 官方听歌领取路线（公开资料只学流程接口不抄代码）：
// - 每日听歌达标领取：POST 网关 /youth/v1/recharge/receive_vip_listen_song
//   参数全 query（source_id=90139、receive_day=当日，无 body），
//   err 131001=今日已领成功态。
// - 升级畅听：POST /youth/v1/listen_song/upgrade_vip_reward
//   query kugouid+ad_type=1 无 body，须先领取。
// - 听歌时长/等级：POST http://userinfo.user.kugou.com/v2/get_grade_info
//   （query 只有 dfid，body 带 p RSA 无填充加密；上报先查询取
//   d_sec 基线再带 diff_sec）。任何平台真实播放都算今日进度
//   （PlaybackStore.flushListening 无平台过滤），本地只上报真实
//   播放增量，不伪造超出实际播放的时长。
// - 到期：kugouvip /v1/get_union_vip（MembershipStore 同口径），
//   领取后概念版+酷狗双查到期看权益是否生效；
//   当月已领：GET /youth/v1/activity/get_month_vip_record 数本月日期。
// 历史公开规则为每日听歌 3 分钟领 1 天，现行门槛以官方回包为准，
// 界面以 180 秒为达标参考、领取结果如实显示官方 status/err/msg。
// 自动领取（2026-12-19 用户定）：开关默认开、可在会员区关；
// 启动/进会员区/播放达标时自动检查领取，当天已领不重复领，
// 自动领取失败 30 分钟冷却后下次触发再试，手动领取不受冷却限制。
// 换号隔离（2026-12-19 用户报换号不自动领取）：今日已领取标记、
// 自动领取冷却、已上报秒数、服务端 d_sec/等级/当月已领全部按概念版
// userid 分账；旧版全局 lastClaimDay 不分账号，A 号领过会误判 B 号
// 今日已领、自动/手动领取全被跳过。今日听歌秒数是本机真实播放
// （任何平台都算），各账号未上报=今日实际-该账号已上报，换号后
// 立即刷新该账号进度/当月记录，未领且达标自动领。旧全局账本不知
// 归属不迁移领取/冷却/已上报，服务端当月记录兜底判今日已领。
// 权益绑账号：概念版 token 与酷狗不通用；同账号时现有酷狗是否
// 受益以真机领取后酷狗会员查询/取链为准，不同账号不互通。
// 日志分类「概念版会员」：只记进度/达标/领取结果字段，不记凭证。

struct ConceptVipStepResult {
    var step: String
    var ok: Bool
    var http: Int
    var status: Int
    var err: Int
    var msg: String
    var keys: String
}

struct ConceptGradeInfo {
    var dSec: Int?
    var level: Int?
    var keys: String
}

@MainActor
final class KugouConceptVipStore: ObservableObject {
    static let shared = KugouConceptVipStore()
    private init() { loadLedger() }

    /// 达标参考秒数（历史公开规则 3 分钟；现行以官方回包为准）。
    static let targetSeconds = 180

    @Published private(set) var todaySeconds = 0
    @Published private(set) var unreportedSeconds = 0
    @Published private(set) var serverDSec: Int?
    @Published private(set) var gradeLevel: Int?
    @Published private(set) var monthClaimedDays: Int?
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published private(set) var lastClaimDay = ""
    /// 自动领取开关与网易签到共用一个（AutoClaimStore，默认开）。
    var autoClaimEnabled: Bool { AutoClaimStore.shared.enabled }

    private var ledgerDay = ""
    /// 当前账本所属概念版 userid（空=未登录）；换号时重载分账。
    private var ledgerAccountId = ""
    /// 该账号今日已上报秒数（分账）；未上报=今日实际-已上报。
    private var reportedTodaySeconds = 0
    /// 最近一首酷狗曲目的 mixsongid，领取前听歌打卡用（持久化）。
    private var lastKugouMixsongid = 0
    private var reporting = false
    /// 忙碌中换号：当前任务结束后补跑一次新账号检查，不丢触发。
    private var pendingAccountCheck = false
    private var lastReportAt: Date?
    /// 自动领取失败冷却（防每次触发刷接口）；手动领取不受限。
    private var lastAutoAttemptAt: Date?
    static let autoRetryCooldown: TimeInterval = 30 * 60

    var reachedTarget: Bool { todaySeconds >= Self.targetSeconds }
    var claimedToday: Bool { lastClaimDay == Self.todayKey() }

    static func todayKey(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private var currentAccountId: String {
        ColderCredentials.fields(for: .kugouLite)["userid"] ?? ""
    }

    private func accountKey(_ name: String, accountId: String? = nil) -> String {
        let id = accountId ?? ledgerAccountId
        return "colder.conceptVip.acct.\(id.isEmpty ? "guest" : id).\(name)"
    }

    private static func maskedAccount(_ id: String) -> String {
        id.isEmpty ? "未登录" : "账号尾号\(String(id.suffix(4)))"
    }

    private func loadLedger() {
        let d = UserDefaults.standard
        ledgerDay = d.string(forKey: "colder.conceptVip.day") ?? Self.todayKey()
        if ledgerDay != Self.todayKey() {
            ledgerDay = Self.todayKey()
            todaySeconds = 0
        } else {
            todaySeconds = d.integer(forKey: "colder.conceptVip.todaySeconds")
        }
        lastKugouMixsongid = d.integer(forKey: "colder.conceptVip.lastMixsongid")
        ledgerAccountId = currentAccountId
        loadAccountLedger()
        saveLedger()
    }

    /// 载入当前账号分账：领取日/冷却/已上报；服务端数据清掉重查，
    /// 不把旧账号 d_sec/等级/当月已领显示到新账号上。
    private func loadAccountLedger() {
        let d = UserDefaults.standard
        lastClaimDay = d.string(forKey: accountKey("lastClaimDay")) ?? ""
        if d.string(forKey: accountKey("reportedDay")) == Self.todayKey() {
            reportedTodaySeconds = d.integer(forKey: accountKey("reportedSeconds"))
        } else {
            reportedTodaySeconds = 0
        }
        if let t = d.object(forKey: accountKey("lastAutoAttemptAt")) as? Double, t > 0 {
            lastAutoAttemptAt = Date(timeIntervalSince1970: t)
        } else {
            lastAutoAttemptAt = nil
        }
        serverDSec = nil
        gradeLevel = nil
        monthClaimedDays = nil
        updateUnreported()
    }

    private func updateUnreported() {
        unreportedSeconds = max(0, todaySeconds - reportedTodaySeconds)
    }

    /// 换号/登录/登出后立即切账并重新检查：该账号未领且达标自动领。
    /// 登录完成处显式调；各入口 syncAccountIfNeeded 兜底（凭证被
    /// 其他路径换掉时也能发现）。
    func accountDidChange(reason: String) {
        let now = currentAccountId
        if now != ledgerAccountId {
            AppLog.info("概念版会员", "账号切换（\(reason)）\(Self.maskedAccount(ledgerAccountId))->\(Self.maskedAccount(now))，切分账重新检查领取状态 今日实际=\(todaySeconds)s")
            ledgerAccountId = now
            loadAccountLedger()
            message = ""
            saveLedger()
        }
        if isLoggedIn {
            if busy { pendingAccountCheck = true }
            refresh(reason: reason)
        }
    }

    private func finishBusy() {
        busy = false
        if pendingAccountCheck {
            pendingAccountCheck = false
            AppLog.info("概念版会员", "忙碌结束补跑账号检查（换号触发）")
            refresh()
        }
    }

    private func syncAccountIfNeeded() {
        let now = currentAccountId
        guard now != ledgerAccountId else { return }
        AppLog.info("概念版会员", "检测到账号变化 \(Self.maskedAccount(ledgerAccountId))->\(Self.maskedAccount(now))，切分账 今日实际=\(todaySeconds)s")
        ledgerAccountId = now
        loadAccountLedger()
        message = ""
        saveLedger()
    }

    private func saveLedger() {
        let d = UserDefaults.standard
        d.set(ledgerDay, forKey: "colder.conceptVip.day")
        d.set(todaySeconds, forKey: "colder.conceptVip.todaySeconds")
        d.set(lastKugouMixsongid, forKey: "colder.conceptVip.lastMixsongid")
        d.set(lastClaimDay, forKey: accountKey("lastClaimDay"))
        d.set(Self.todayKey(), forKey: accountKey("reportedDay"))
        d.set(reportedTodaySeconds, forKey: accountKey("reportedSeconds"))
        d.set(lastAutoAttemptAt?.timeIntervalSince1970 ?? 0,
              forKey: accountKey("lastAutoAttemptAt"))
    }


    private func rollDayIfNeeded() {
        let today = Self.todayKey()
        guard ledgerDay != today else { return }
        AppLog.info("概念版会员", "跨天重置今日听歌进度 \(ledgerDay)->\(today) 昨日实际=\(todaySeconds)s 未上报=\(unreportedSeconds)s（不跨天补报）")
        ledgerDay = today
        todaySeconds = 0
        reportedTodaySeconds = 0
        updateUnreported()
        saveLedger()
    }

    private var isLoggedIn: Bool {
        !(ColderCredentials.fields(for: .kugouLite)["token"] ?? "").isEmpty
    }

    /// 真实播放累计：PlaybackStore 每段实际收听结算时调。
    /// 只累计实际秒数；概念版未登录也记本地进度，登录后上报增量。
    func noteActualListening(track: Track, seconds: Int) {
        guard seconds > 0 else { return }
        syncAccountIfNeeded()
        rollDayIfNeeded()
        if track.platform == .kugou, let mix = Int(track.extraId ?? ""), mix > 0 {
            lastKugouMixsongid = mix
        }
        let before = todaySeconds
        todaySeconds += seconds
        updateUnreported()
        saveLedger()
        AppLog.info("概念版会员", "今日听歌进度 \(before)s->\(todaySeconds)s 目标参考=\(Self.targetSeconds)s 达标=\(reachedTarget) 未上报=\(unreportedSeconds)s 来源平台=\(track.platform.displayName)《\(track.title)》")
        if before < Self.targetSeconds, reachedTarget {
            AppLog.info("概念版会员", "今日听歌已达标参考 \(todaySeconds)s，\(autoClaimEnabled ? "自动领取" : "可手动领取")")
            if !claimedToday {
                message = autoClaimEnabled
                    ? "今日听歌已达 \(todaySeconds / 60) 分钟，正在自动领取会员…"
                    : "今日听歌已达 \(todaySeconds / 60) 分钟，可领取会员"
            }
        }
        if reachedTarget, autoClaimEnabled, !claimedToday {
            // 播放达标自动领取（领取流程内先强制上报真实增量）。
            maybeAutoClaim(reason: "播放达标")
        } else {
            reportIfNeeded(track: track)
        }
    }

    /// 自动上报真实增量（节流 60 秒/攒满 60 秒；领取前强制上报）。
    func reportIfNeeded(track: Track? = nil, force: Bool = false) {
        syncAccountIfNeeded()
        guard isLoggedIn, unreportedSeconds > 0, !reporting else { return }
        if !force {
            guard unreportedSeconds >= 60 else { return }
            if let last = lastReportAt, Date().timeIntervalSince(last) < 60 { return }
        }
        reporting = true
        let diff = unreportedSeconds
        Task { @MainActor in
            defer { reporting = false }
            await report(diff: diff, track: track)
        }
    }

    /// 分片上报：单次 diff 过大（旧版积压 4928s 一次上报）可能被
    /// 服务端拒，按 ≤1800s 分片逐片上报，成功一片扣一片，
    /// 中途失败保留剩余，不整包回滚。
    private func report(diff: Int, track: Track?) async {
        let accountAtStart = ledgerAccountId
        let service = KugouAPIService(platform: .kugouLite)
        var remaining = diff
        while remaining > 0 {
            let chunk = min(remaining, 1800)
            do {
                let info = try await service.conceptGradeReport(diffSec: chunk, track: track)
                if ledgerAccountId == accountAtStart {
                    reportedTodaySeconds += chunk
                    updateUnreported()
                } else {
                    // 上报途中换号：已上报记回原账号分账，不串到新账号。
                    let d = UserDefaults.standard
                    let key = accountKey("reportedSeconds", accountId: accountAtStart)
                    let dayKey = accountKey("reportedDay", accountId: accountAtStart)
                    let base = d.string(forKey: dayKey) == Self.todayKey() ? d.integer(forKey: key) : 0
                    d.set(Self.todayKey(), forKey: dayKey)
                    d.set(base + chunk, forKey: key)
                    AppLog.info("概念版会员", "上报途中换号，diff_sec=\(chunk) 记回原账号\(Self.maskedAccount(accountAtStart))分账")
                    return
                }
                remaining -= chunk
                lastReportAt = Date()
                if let d = info.dSec { serverDSec = d }
                if let l = info.level { gradeLevel = l }
                saveLedger()
                AppLog.info("概念版会员", "听歌时长上报成功 diff_sec=\(chunk) 服务端d_sec=\(info.dSec.map(String.init) ?? "无") 等级=\(info.level.map(String.init) ?? "无") 今日实际=\(todaySeconds)s 未上报=\(unreportedSeconds)s 回包键=\(info.keys)")
            } catch {
                lastReportAt = Date()
                AppLog.warn("概念版会员", "听歌时长上报失败 diff_sec=\(chunk) 保留未上报=\(unreportedSeconds)s：\(AppLog.scrub(error.localizedDescription))")
                return
            }
        }
    }

    /// 刷新：服务端 d_sec/等级 + 当月已领天数 + 会员到期（MembershipStore）。
    func refresh(reason: String = "进会员区") {
        syncAccountIfNeeded()
        rollDayIfNeeded()
        guard isLoggedIn else {
            message = "先扫码登录酷狗概念版，再听歌领取会员"
            AppLog.info("概念版会员", "刷新跳过：概念版未登录 今日实际=\(todaySeconds)s")
            return
        }
        guard !busy else { pendingAccountCheck = true; return }
        busy = true
        let accountAtStart = ledgerAccountId
        Task { @MainActor in
            defer { finishBusy() }
            let service = KugouAPIService(platform: .kugouLite)
            do {
                let info = try await service.conceptGradeQuery()
                guard ledgerAccountId == accountAtStart else {
                    AppLog.info("概念版会员", "刷新途中换号，旧账号结果丢弃，结束后补跑新账号检查")
                    pendingAccountCheck = true
                    return
                }
                if let d = info.dSec { serverDSec = d }
                if let l = info.level { gradeLevel = l }
                AppLog.info("概念版会员", "进度刷新 服务端d_sec=\(info.dSec.map(String.init) ?? "无") 等级=\(info.level.map(String.init) ?? "无") 今日实际=\(todaySeconds)s 达标=\(reachedTarget) 回包键=\(info.keys)")
            } catch {
                AppLog.warn("概念版会员", "进度刷新失败 今日实际=\(todaySeconds)s：\(AppLog.scrub(error.localizedDescription))")
            }
            if let record = await service.conceptMonthClaimRecord() {
                guard ledgerAccountId == accountAtStart else {
                    pendingAccountCheck = true
                    return
                }
                monthClaimedDays = record.days
                if record.claimedToday, !claimedToday {
                    // 服务端当月记录含今日：该账号今日已领（换号后
                    // 本地分账无标记时以服务端为准，不重复领）。
                    lastClaimDay = Self.todayKey()
                    saveLedger()
                    AppLog.info("概念版会员", "服务端当月记录含今日，该账号今日已领取，标记分账")
                }
            }
            MembershipStore.shared.refresh(platform: .kugouLite, force: true)
            MembershipStore.shared.refresh(platform: .kugou, force: true)
            if autoClaimEnabled, reachedTarget, !claimedToday {
                if autoCooldownRemaining() > 0 {
                    AppLog.info("概念版会员", "进会员区自动领取冷却中 剩余=\(Int(autoCooldownRemaining()))s 今日实际=\(todaySeconds)s")
                    reportIfNeeded(force: true)
                } else {
                    await performClaim(auto: true, reason: reason)
                }
            } else {
                if claimedToday {
                    AppLog.info("概念版会员", "领取检查（\(reason)）：该账号今日已领取，不重复领取")
                }
                reportIfNeeded(force: true)
            }
        }
    }

    private func autoCooldownRemaining() -> TimeInterval {
        guard let last = lastAutoAttemptAt else { return 0 }
        return max(0, Self.autoRetryCooldown - Date().timeIntervalSince(last))
    }

    /// 自动领取检查：启动/播放达标/打开开关时调。
    /// 未登录、未达标、今日已领、开关关、忙碌、冷却中都跳过并记日志。
    func maybeAutoClaim(reason: String) {
        syncAccountIfNeeded()
        rollDayIfNeeded()
        guard autoClaimEnabled else {
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：开关已关")
            return
        }
        guard isLoggedIn else {
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：概念版未登录 今日实际=\(todaySeconds)s 达标=\(reachedTarget)")
            return
        }
        guard reachedTarget else {
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：未达标 今日实际=\(todaySeconds)s 目标参考=\(Self.targetSeconds)s")
            return
        }
        guard !claimedToday else {
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：今日已领取，不重复领取")
            return
        }
        guard !busy else {
            pendingAccountCheck = true
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：领取/刷新进行中，结束后补跑检查")
            return
        }
        let remain = autoCooldownRemaining()
        guard remain <= 0 else {
            AppLog.info("概念版会员", "自动领取跳过（\(reason)）：失败冷却中 剩余=\(Int(remain))s，可手动领取")
            return
        }
        busy = true
        message = "已达标，正在自动领取会员…"
        AppLog.info("概念版会员", "自动领取触发（\(reason)）今日实际=\(todaySeconds)s")
        Task { @MainActor in
            defer { finishBusy() }
            await performClaim(auto: true, reason: reason)
        }
    }

    /// 手动达标领取（会员区按钮；不受自动冷却限制）。
    func claim() {
        syncAccountIfNeeded()
        rollDayIfNeeded()
        guard isLoggedIn else {
            message = "概念版未登录或已过期，点上方酷狗概念版重新扫码"
            AppLog.warn("概念版会员", "领取跳过：概念版未登录")
            return
        }
        guard !claimedToday else {
            message = "今日已领取，不重复领取"
            AppLog.info("概念版会员", "手动领取跳过：今日已领取")
            return
        }
        guard reachedTarget else {
            message = "今日已听 \(todaySeconds / 60) 分 \(todaySeconds % 60) 秒，听满 \(Self.targetSeconds / 60) 分钟后领取"
            AppLog.info("概念版会员", "领取未达标 今日实际=\(todaySeconds)s 目标参考=\(Self.targetSeconds)s")
            return
        }
        guard !busy else { return }
        busy = true
        message = "正在上报听歌时长并领取…"
        Task { @MainActor in
            defer { finishBusy() }
            await performClaim(auto: false, reason: "手动领取")
        }
    }

    /// 领取本体：先强制上报真实增量（分片），再听歌打卡，
    /// 再走官方听歌领取+升级，最后刷新概念版与现有酷狗会员。
    /// grade 上报失败不挡打卡/领取（2026-12-19 用户报领取失败：
    /// 旧版打卡被 grade 502 连带挡住、source_id 还误写 90137）。
    /// 成功判定只看领取步；失败文案显示官方 err/msg 真实原因。
    /// 调用方负责 busy 置位/复位。自动领取失败记冷却时间。
    private func performClaim(auto: Bool, reason: String) async {
        let accountAtStart = ledgerAccountId
        if unreportedSeconds > 0 {
            await report(diff: unreportedSeconds, track: nil)
        }
        let service = KugouAPIService(platform: .kugouLite)
        if lastKugouMixsongid > 0 {
            let chk = await service.conceptListenCheckin(mixsongid: lastKugouMixsongid)
            AppLog.info("概念版会员", "领取前打卡 成功=\(chk.ok) http=\(chk.http) status=\(chk.status) err=\(chk.err) msg=\(chk.msg)")
        } else {
            AppLog.info("概念版会员", "领取前打卡跳过：暂无酷狗曲目 mixsongid，直接领取")
        }
        let steps = await service.conceptClaimListenVip(receiveDay: Self.todayKey())
        for s in steps {
            AppLog.info("概念版会员", "领取步骤=\(s.step) 成功=\(s.ok) http=\(s.http) status=\(s.status) err=\(s.err) msg=\(s.msg) 回包键=\(s.keys)")
        }
        let receive = steps.first
        let anyOK = receive?.ok == true
        if ledgerAccountId != accountAtStart {
            AppLog.info("概念版会员", "领取途中换号，结果不记到新账号分账 成功=\(anyOK)")
            return
        }
        if anyOK {
            lastClaimDay = Self.todayKey()
            lastAutoAttemptAt = nil
            saveLedger()
            message = auto ? "已自动领取今日会员，正在刷新到期时间"
                           : "领取请求已成功，正在刷新会员到期时间"
        } else {
            if auto {
                lastAutoAttemptAt = Date()
                saveLedger()
            }
            let detail = receive.map { "http=\($0.http) err=\($0.err)\($0.msg.isEmpty ? "" : "：\($0.msg)")" } ?? "无回包"
            message = "\(auto ? "自动领取" : "领取")失败（\(detail)）\(auto ? "，30 分钟后自动重试，也可手动领取" : "")，看日志「概念版会员」"
        }
        if let record = await service.conceptMonthClaimRecord() {
            monthClaimedDays = record.days
        }
        // 同账号权益验证：概念版与现有酷狗各查一次到期，
        // 不编造互通结论，界面/日志以两次查询结果为准。
        MembershipStore.shared.refresh(platform: .kugouLite, force: true)
        MembershipStore.shared.refresh(platform: .kugou, force: true)
        AppLog.info("概念版会员", "领取流程结束 方式=\(auto ? "自动" : "手动") 触发=\(reason) 成功=\(anyOK) 今日实际=\(todaySeconds)s 当月已领=\(monthClaimedDays.map(String.init) ?? "未知") 已触发概念版+酷狗会员刷新")
    }
}
