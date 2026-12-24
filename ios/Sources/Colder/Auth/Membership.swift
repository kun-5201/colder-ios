import Foundation
import Combine

// MARK: - 会员识别（只识别显示，不卡取链音质）
//
// 口径（学 Coda 的流程/接口，不抄代码；见 coda-check/CODA_LOGIN_COMPARISON.md 会员部分）：
//   网易  weapi /music-vip-membership/client/vip/info：
//         redplus=SVIP、associator=VIP、musicPackage=音乐包，expireTime 在期才算；
//         不只信 profile.vipType（部分 SVIP 账号 vipType 回 0）。
//   QQ    musicu VipLogin.VipLoginInter.vip_login_base：identity 标志+到期日，
//         HugeVip=超级会员、LMFlag/svip=豪华绿钻、vip=绿钻；
//         有标志但全过期=非会员，标志字段全缺=未知。
//   酷狗  kugouvip.kugou.com/v1/get_union_vip（busi_type=concept、product_type=svip）：
//         vip_type/vip_name/expire_time，6=超级VIP、11=豪华VIP、其他>0=VIP，
//         vip_name 明确写等级时以名字为准；过期=非会员。
//   汽水  profile（/me/info/）的 is_vip：VIP / 非会员两档。
//   波点  无会员校验接口，恒未知，不编。
// 查询失败：保留上次结果并标“待更新”（没查到过就显示“待更新”），绝不踢登录态。
// 日志分类“会员”：只记平台、等级、到期日，不记任何凭证。

/// 一次会员查询的结果快照。
struct MembershipSnapshot {
    /// 显示文案：SVIP / VIP / 音乐包 / 超级会员 / 豪华绿钻 / 绿钻 /
    /// 超级VIP / 豪华VIP / 非会员 / 未知。
    var label: String
    /// true=会员，false=明确非会员，nil=未知（不当非会员）。
    var isMember: Bool?
    /// 到期日（接口给了才有；非会员时是最近一次过期日，仅供日志）。
    var expiry: Date?
    /// 平台账号等级（网易 Lv/QQ/酷狗 grade/汽水等官方接口真实值；
    /// 拿不到为 nil，界面不显示，绝不编。Apple/波点无等级恒 nil）。
    var level: Int?
    /// 官方今日听歌秒数（酷狗/概念版 get_grade_info d_sec；其他平台 nil）。
    var todaySeconds: Int?
    var checkedAt: Date

    static func unknown() -> MembershipSnapshot {
        MembershipSnapshot(label: "未知", isMember: nil, expiry: nil, level: nil, todaySeconds: nil, checkedAt: Date())
    }
    static func nonMember(expiry: Date? = nil) -> MembershipSnapshot {
        MembershipSnapshot(label: "非会员", isMember: false, expiry: expiry, level: nil, todaySeconds: nil, checkedAt: Date())
    }
    static func member(_ label: String, expiry: Date? = nil) -> MembershipSnapshot {
        MembershipSnapshot(label: label, isMember: true, expiry: expiry, level: nil, todaySeconds: nil, checkedAt: Date())
    }
}

/// 会员状态仓：“我的”页账号行标签的数据源。
/// 进“我的”页 refresh(auth:) 全查一遍；登录成功后 refresh(platform:force:) 查一次。
@MainActor
final class MembershipStore: ObservableObject {
    static let shared = MembershipStore()
    private init() {}

    @Published private(set) var snapshots: [Platform: MembershipSnapshot] = [:]
    @Published private(set) var checking: Set<Platform> = []
    /// 最近一次查询失败的平台（界面在标签后加“待更新”）。
    @Published private(set) var failed: Set<Platform> = []

    /// 代际号：登出/强制重查后，旧查询的迟到结果直接丢弃，不覆盖新结果。
    private var generations: [Platform: Int] = [:]
    private var checkingGeneration: [Platform: Int] = [:]

    // MARK: 触发

    /// 进“我的”页：已登录平台各查一次（查询中的不重复发），
    /// 未登录平台清掉旧快照。
    func refresh(auth: AuthStore) {
        for platform in Platform.allCases where platform != .lx {
            if auth.isLoggedIn(platform) {
                startCheck(platform, force: false)
            } else {
                clear(platform)
            }
        }
    }

    /// 登录成功后自动查一次（force：哪怕上一轮还在查也以这次为准）。
    func refresh(platform: Platform, force: Bool = false) {
        guard platform != .lx else { return }
        startCheck(platform, force: force)
    }

    /// 登出/未登录：清快照并作废在途查询。
    func clear(_ platform: Platform) {
        generations[platform, default: 0] += 1
        snapshots[platform] = nil
        failed.remove(platform)
        checking.remove(platform)
        checkingGeneration[platform] = nil
    }

    // MARK: 显示

    /// 账号行会员标签。fallback 是登录时粗判定存下的 vipLabel，
    /// 只在还没查到结果时垫底显示，查到后一律以查询结果为准。
    func badge(for platform: Platform, fallback: String?) -> (text: String, isMember: Bool) {
        if let snap = snapshots[platform] {
            // 用户 2026-12-20 定：VIP 徽章后面显示平台等级。
            var text = snap.label
            if let level = snap.level, level > 0 { text += " Lv.\(level)" }
            if failed.contains(platform) { text += "·待更新" }
            return (text, snap.isMember == true)
        }
        if checking.contains(platform) {
            return (fallback ?? "查询中", fallback != nil)
        }
        if failed.contains(platform) {
            return (fallback.map { "\($0)·待更新" } ?? "待更新", fallback != nil)
        }
        return (fallback ?? "未知", fallback != nil)
    }

    // MARK: 查询调度

    private func startCheck(_ platform: Platform, force: Bool) {
        if platform == .bodian {
            // 波点无会员校验接口，恒未知，不发请求、不编。
            snapshots[platform] = .unknown()
            failed.remove(platform)
            AppLog.info("会员", "\(platform.displayName) 无会员校验接口 等级=未知")
            return
        }
        if checking.contains(platform), !force { return }
        generations[platform, default: 0] += 1
        let generation = generations[platform, default: 0]
        checking.insert(platform)
        checkingGeneration[platform] = generation
        Task { await performCheck(platform, generation: generation) }
    }

    private func performCheck(_ platform: Platform, generation: Int) async {
        do {
            var snapshot: MembershipSnapshot
            if platform == .apple {
                let valid = await AppleMusicAuth.shared.verifySubscription(force: true)
                snapshot = valid ? .member("订阅有效")
                    : MembershipSnapshot(label: "订阅未确认", isMember: nil,
                                         expiry: nil, level: nil, todaySeconds: nil, checkedAt: Date())
            } else if platform == .qishui {
                // 汽水画像走现有 getUser（guard 头签名都在那边），只读 is_vip。
                let user = try await QishuiAuth().getUser()
                snapshot = user.isVip ? .member("VIP") : .nonMember()
                snapshot.level = user.level
            } else {
                snapshot = try await Self.fetch(platform)
            }
            finishCheck(platform, generation: generation)
            guard generations[platform, default: 0] == generation else { return }
            snapshots[platform] = snapshot
            failed.remove(platform)
            AppLog.info("会员", "\(platform.displayName) 会员=\(snapshot.label) 平台等级=\(snapshot.level.map(String.init) ?? "无") 到期=\(Self.expiryText(snapshot.expiry))")
        } catch {
            finishCheck(platform, generation: generation)
            guard generations[platform, default: 0] == generation else { return }
            // 失败保留旧快照、标待更新，不踢登录态。
            failed.insert(platform)
            AppLog.warn("会员", "\(platform.displayName) 查询失败（保留旧结果标待更新，不踢登录态）：\(AppLog.scrub(error.localizedDescription))")
        }
    }

    private func finishCheck(_ platform: Platform, generation: Int) {
        if checkingGeneration[platform] == generation {
            checking.remove(platform)
            checkingGeneration[platform] = nil
        }
    }

    private static func expiryText(_ date: Date?) -> String {
        guard let date else { return "无/未知" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    // MARK: 各平台查询（读 Keychain 已存凭证，只读不写）

    private nonisolated static func fetch(_ platform: Platform) async throws -> MembershipSnapshot {
        switch platform {
        case .netease: return try await fetchNetease()
        case .qq: return try await fetchQQ()
        case .kugou, .kugouLite: return try await fetchKugou(platform: platform)
        case .qishui, .bodian, .apple, .lx, .dj: return .unknown()
        }
    }

    /// 网易：weapi /music-vip-membership/client/vip/info，
    /// data.{redplus,associator,musicPackage}.expireTime 在期才算。
    private nonisolated static func fetchNetease() async throws -> MembershipSnapshot {
        guard let cred: NeteaseAuth.Credential =
                ColderKeychain.load(NeteaseAuth.Credential.self, for: .netease),
              !(cred.cookies["MUSIC_U"] ?? "").isEmpty else {
            throw AuthError.invalidResponse("没有网易登录凭证")
        }
        let csrf = cred.cookies["__csrf"] ?? ""
        let level = await Self.fetchNeteaseLevel(cookies: cred.cookies, csrf: csrf)
        guard let enc = NetEaseCrypto.weapi(["csrf_token": csrf]),
              let url = URL(string: "https://music.163.com/weapi/music-vip-membership/client/vip/info") else {
            throw AuthError.invalidResponse("网易会员请求构造失败")
        }
        let headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "Origin": "https://music.163.com",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
            "Cookie": AuthHTTP.cookieHeader(cred.cookies),
        ]
        let body = AuthHTTP.formBody([("params", enc.params),
                                      ("encSecKey", enc.encSecKey),
                                      ("csrf_token", csrf)])
        let (obj, _) = try await AuthHTTP.json(url: url, method: "POST", headers: headers, body: body)
        let code = jsonInt(obj, "code")
        if code != 0, code != 200 {
            throw AuthError.upstream(code: String(code), message: "网易会员接口失败（code \(code)）")
        }
        let data = jsonDict(obj["data"])
        guard !data.isEmpty else {
            throw AuthError.invalidResponse("网易会员回包缺 data")
        }
        // 三档按高到低：redplus=SVIP、associator=VIP、musicPackage=音乐包。
        let tiers: [(key: String, label: String)] = [
            ("redplus", "SVIP"), ("associator", "VIP"), ("musicPackage", "音乐包"),
        ]
        var sawTierField = false
        var latestPastExpiry: Date?
        for tier in tiers {
            guard let sub = data[tier.key] as? [String: Any] else { continue }
            sawTierField = true
            if let expiry = parseExpiry(sub["expireTime"]) {
                if expiry > Date() {
                    var snap = MembershipSnapshot.member(tier.label, expiry: expiry)
                    snap.level = level
                    return snap
                }
                if latestPastExpiry == nil || expiry > latestPastExpiry! {
                    latestPastExpiry = expiry
                }
            }
        }
        // 三档字段全缺 = 回包形状不对，记未知不当非会员；
        // 字段在但都不在期 = 明确非会员（过期同理）。
        guard sawTierField else {
            var snap = MembershipSnapshot.unknown(); snap.level = level; return snap
        }
        var snap = MembershipSnapshot.nonMember(expiry: latestPastExpiry)
        snap.level = level
        return snap
    }

    /// 网易账号等级：account/get 取 uid → weapi /v1/user/detail/{uid}
    /// 顶层 level（官方用户详情字段）。失败回 nil 不挡会员判定。
    private nonisolated static func fetchNeteaseLevel(cookies: [String: String], csrf: String) async -> Int? {
        func weapi(_ path: String, _ payload: [String: Any]) async -> [String: Any]? {
            var p = payload; p["csrf_token"] = csrf
            guard let enc = NetEaseCrypto.weapi(p),
                  let url = URL(string: "https://music.163.com/weapi" + path) else { return nil }
            let headers = ["Content-Type": "application/x-www-form-urlencoded",
                           "Referer": "https://music.163.com", "Origin": "https://music.163.com",
                           "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
                           "Cookie": AuthHTTP.cookieHeader(cookies)]
            let body = AuthHTTP.formBody([("params", enc.params), ("encSecKey", enc.encSecKey), ("csrf_token", csrf)])
            return try? await AuthHTTP.json(url: url, method: "POST", headers: headers, body: body).0
        }
        guard let acct = await weapi("/w/nuser/account/get", [:]) else { return nil }
        var profile = jsonDict(acct["profile"])
        if profile.isEmpty { profile = jsonDict(jsonDict(acct["data"])["profile"]) }
        let uid = jsonStr(profile, "userId")
        guard !uid.isEmpty, let detail = await weapi("/v1/user/detail/\(uid)", [:]) else {
            AppLog.info("会员", "网易平台等级未拿到 uid=\(uid.isEmpty ? "无" : "有")")
            return nil
        }
        let level = jsonInt(detail, "level")
        AppLog.info("会员", "网易平台等级 level=\(level) detail键=\(detail.keys.sorted().joined(separator: ","))")
        return level > 0 ? level : nil
    }

    /// QQ：musicu VipLogin.VipLoginInter.vip_login_base，
    /// identity 标志+到期日参与判定。
    private nonisolated static func fetchQQ() async throws -> MembershipSnapshot {
        guard let cred: QQAuth.Credential =
                ColderKeychain.load(QQAuth.Credential.self, for: .qq),
              !cred.musicid.isEmpty, !cred.musickey.isEmpty else {
            throw AuthError.invalidResponse("没有 QQ 登录凭证")
        }
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": cred.musicid],
            "req_0": ["module": "VipLogin.VipLoginInter", "method": "vip_login_base",
                      "param": ["uin": cred.musicid]],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw AuthError.invalidResponse("QQ 会员请求构造失败")
        }
        let headers: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
            "Referer": "https://y.qq.com/",
            "Cookie": AuthHTTP.cookieHeader(cred.cookies),
        ]
        let (obj, _) = try await AuthHTTP.json(url: url, method: "POST", headers: headers, body: body)
        let req = jsonDict(obj["req_0"])
        if let code = req["code"] as? NSNumber, code.intValue != 0 {
            throw AuthError.upstream(code: String(code.intValue),
                                     message: "QQ 会员接口失败（code \(code.intValue)）")
        }
        let data = jsonDict(req["data"])
        guard !data.isEmpty else {
            throw AuthError.invalidResponse("QQ 会员回包缺 data")
        }
        let level = await Self.fetchQQLevel(cred: cred)
        // 标志在 data.identity 里（个别回包平铺在 data），两处合并、identity 优先。
        var merged = data
        for (k, v) in jsonDict(data["identity"]) { merged[k] = v }

        // 高到低：HugeVip=超级会员、LMFlag/svip=豪华绿钻、vip=绿钻。
        let tiers: [(label: String, flags: [String], expiries: [String])] = [
            ("超级会员", ["HugeVip", "hugeVip", "iSuperVip"],
             ["HugeVipOverdate", "hugeVipOverdate", "HugeVipExpireTime"]),
            ("豪华绿钻", ["LMFlag", "svip", "sVip", "luxuryVip"],
             ["LMOverdate", "svipOverdate", "sVipOverdate", "LMExpireTime"]),
            ("绿钻", ["vip", "greenVip"],
             ["vipOverdate", "VipOverdate", "vipExpireTime"]),
        ]
        var sawFlagField = false
        var latestPastExpiry: Date?
        for tier in tiers {
            let presentFlags = tier.flags.filter { merged[$0] != nil }
            if !presentFlags.isEmpty { sawFlagField = true }
            guard presentFlags.contains(where: { jsonInt(merged, $0) > 0 }) else { continue }
            let expiry = tier.expiries.compactMap { parseExpiry(merged[$0]) }.first
            if let expiry, expiry <= Date() {
                // 有标志但已过期：记下过期日，继续看低档是否还在期。
                if latestPastExpiry == nil || expiry > latestPastExpiry! {
                    latestPastExpiry = expiry
                }
                continue
            }
            var snap = MembershipSnapshot.member(tier.label, expiry: expiry)
            snap.level = level
            return snap
        }
        // 标志字段全缺 = 未知；字段在但全 0 / 全过期 = 非会员。
        guard sawFlagField else {
            var snap = MembershipSnapshot.unknown(); snap.level = level; return snap
        }
        var snap = MembershipSnapshot.nonMember(expiry: latestPastExpiry)
        snap.level = level
        return snap
    }

    /// QQ 音乐等级：音响力等级接口（music.soundPower.SoundPowerSvr
    /// QueryLevelDetailPage，data.powerInfo.level）；旧主页接口
    /// creator 真机回空（2026-12-20 日志 level=0 creator键=空），
    /// 只作兜底。拿不到回 nil 不编，回包键记日志。
    private nonisolated static func fetchQQLevel(cred: QQAuth.Credential) async -> Int? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": cred.musicid],
            "req_0": ["module": "music.soundPower.SoundPowerSvr",
                      "method": "QueryLevelDetailPage", "param": [String: Any]()],
        ]
        if let body = try? JSONSerialization.data(withJSONObject: payload),
           let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") {
            let headers: [String: String] = [
                "Content-Type": "application/json; charset=utf-8",
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                "Referer": "https://y.qq.com/",
                "Cookie": AuthHTTP.cookieHeader(cred.cookies),
            ]
            if let (obj, _) = try? await AuthHTTP.json(url: url, method: "POST", headers: headers, body: body) {
                let req = jsonDict(obj["req_0"])
                let data = jsonDict(req["data"])
                let power = jsonDict(data["powerInfo"])
                let level = jsonInt(power, "level")
                AppLog.info("会员", "QQ音响力等级 code=\((req["code"] as? NSNumber)?.intValue ?? -1) level=\(level) powerInfo键=\(power.keys.sorted().joined(separator: ",")) data键=\(data.keys.sorted().joined(separator: ","))")
                if level > 0 { return level }
            } else {
                AppLog.info("会员", "QQ音响力等级接口请求失败，试主页兜底")
            }
        }
        let gtk = QQAuth.hash5381(cred.cookies["p_skey"] ?? cred.cookies["skey"] ?? "")
        var comps = URLComponents(string: "https://c6.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")!
        comps.queryItems = [
            URLQueryItem(name: "g_tk", value: String(gtk)),
            URLQueryItem(name: "cid", value: "205360838"),
            URLQueryItem(name: "userid", value: cred.musicid),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf-8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                     forHTTPHeaderField: "User-Agent")
        req.setValue(AuthHTTP.cookieHeader(cred.cookies), forHTTPHeaderField: "Cookie")
        guard let (data, _) = try? await AuthHTTP.session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppLog.info("会员", "QQ平台等级未拿到（主页接口失败）")
            return nil
        }
        let creator = jsonDict(jsonDict(obj["data"])["creator"])
        let level = jsonInt(creator, "level", "lv", "userLevel", "musicLevel", "growthLevel")
        AppLog.info("会员", "QQ平台等级 level=\(level) creator键=\(creator.keys.sorted().joined(separator: ","))")
        return level > 0 ? level : nil
    }

    /// 酷狗：kugouvip.kugou.com/v1/get_union_vip
    /// （busi_type=concept、product_type=svip），android 网关签名同 API 侧口径。
    private nonisolated static func fetchKugou(platform: Platform) async throws -> MembershipSnapshot {
        guard let cred: KugouAuth.Credential =
                ColderKeychain.load(KugouAuth.Credential.self, for: platform),
              !cred.token.isEmpty, !cred.userid.isEmpty else {
            throw AuthError.invalidResponse("没有\(platform.displayName)登录凭证")
        }
        // dfid 未注册时会员接口必拒 20017：先注册设备再查（注册走
        // detached 不被页面取消连带，见 KugouAPI.registerDevice）。
        if KugouDevice.current(platform: platform).dfid == "-" {
            AppLog.info("会员", "\(platform.displayName) dfid 未注册，先注册设备再查会员")
            _ = await KugouAPIService(platform: platform).registerDeviceAfterLogin()
        }
        let device = KugouDevice.current(platform: platform)
        let clienttime = String(Int(Date().timeIntervalSince1970))
        var params: [String: String] = [
            "dfid": device.dfid,
            "mid": device.mid,
            "uuid": "-",
            "appid": "3116",
            "clientver": "11440",
            "clienttime": clienttime,
            "token": cred.token,
            "userid": cred.userid,
            "busi_type": "concept",
            "product_type": "svip",
            "opt_product_types": "dvip,qvip",
        ]
        // android 签名：salt + 按 key 排序的 k=v 串 + salt，MD5。
        let salt = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
        let sorted = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        params["signature"] = MD5.hex(salt + sorted + salt)
        var comps = URLComponents(string: "https://kugouvip.kugou.com/v1/get_union_vip")!
        comps.queryItems = params.keys.sorted().map { URLQueryItem(name: $0, value: params[$0]) }
        guard let url = comps.url else {
            throw AuthError.invalidResponse("\(platform.displayName)会员请求构造失败")
        }
        var headers: [String: String] = [
            "dfid": device.dfid,
            "clienttime": clienttime,
            "mid": device.mid,
            "kg-rc": "1",
            "kg-thash": "5d816a0",
            "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "User-Agent": "Android15-1070-11083-46-0-DiscoveryDRADprotocol-wifi",
        ]
        // Coda get_union_vip 不发 Cookie，只带 UA/mid/dfid；整罐 web
        // cookie（含浏览器 kg_dfid）会让上游拒认凭证。
        // 注意：URL query 里带 token，绝不把 URL 记进日志。
        let (obj, _) = try await AuthHTTP.json(url: url, headers: headers)
        let errorCode = jsonInt(obj, "error_code", "errcode")
        if errorCode != 0 {
            throw AuthError.upstream(code: String(errorCode),
                                     message: "\(platform.displayName)会员接口失败（error_code \(errorCode)）")
        }
        if let status = obj["status"] as? NSNumber, status.intValue == 0 {
            throw AuthError.upstream(code: "0", message: "\(platform.displayName)会员接口失败（status 0）")
        }
        let data = jsonDict(obj["data"])
        guard !data.isEmpty else {
            throw AuthError.invalidResponse("\(platform.displayName)会员回包缺 data")
        }
        // 候选：data 本身 + busi_vip 数组逐项（等级字段可能在任一处）。
        var candidates: [[String: Any]] = [data]
        if let busi = data["busi_vip"] as? [[String: Any]] {
            candidates.append(contentsOf: busi)
        }
        var sawField = false
        var best: (rank: Int, label: String, expiry: Date?)?
        var latestPastExpiry: Date?
        for candidate in candidates {
            let type = jsonInt(candidate, "vip_type", "vipType")
            let isVip = jsonInt(candidate, "is_vip", "isVip")
            let name = jsonStr(candidate, "vip_name", "vipName")
            let expiry = parseExpiry(candidate["expire_time"] ?? candidate["expireTime"]
                                     ?? candidate["end_time"] ?? candidate["endTime"])
            if candidate["vip_type"] != nil || candidate["vipType"] != nil
                || candidate["is_vip"] != nil || !name.isEmpty || expiry != nil {
                sawField = true
            }
            // vip_name 明确写等级时以名字为准，否则按 vip_type 分档。
            let ranked: (rank: Int, label: String)?
            if name.contains("超级") {
                ranked = (3, "超级VIP")
            } else if name.contains("豪华") {
                ranked = (2, "豪华VIP")
            } else if name.uppercased().contains("VIP") {
                ranked = (1, "VIP")
            } else if type == 6 {
                ranked = (3, "超级VIP")
            } else if type == 11 {
                ranked = (2, "豪华VIP")
            } else if type > 0 || isVip > 0 {
                ranked = (1, "VIP")
            } else {
                ranked = nil
            }
            guard let ranked else { continue }
            if let expiry, expiry <= Date() {
                if latestPastExpiry == nil || expiry > latestPastExpiry! {
                    latestPastExpiry = expiry
                }
                continue
            }
            if best == nil || ranked.rank > best!.rank
                || (ranked.rank == best!.rank
                    && (expiry ?? .distantPast) > (best!.expiry ?? .distantPast)) {
                best = (ranked.rank, ranked.label, expiry)
            }
        }
        // 平台等级走 get_grade_info 的 p_grade（概念版同接口；
        // 酷狗主号同账号 grade，失败回 nil 不挡会员判定）。
        let grade = try? await KugouAPIService(platform: platform).conceptGradeQuery()
        let level = grade?.level
        let today = grade?.dSec
        if let best {
            var snap = MembershipSnapshot.member(best.label, expiry: best.expiry)
            snap.level = level ?? nil
            snap.todaySeconds = today ?? nil
            return snap
        }
        // 等级字段全缺 = 未知；字段在但无在期等级（0 / 全过期）= 非会员。
        guard sawField else {
            var snap = MembershipSnapshot.unknown(); snap.level = level ?? nil; snap.todaySeconds = today ?? nil; return snap
        }
        var snap = MembershipSnapshot.nonMember(expiry: latestPastExpiry)
        snap.level = level ?? nil
        snap.todaySeconds = today ?? nil
        return snap
    }

    // MARK: 到期日解析

    /// 到期值归一：秒/毫秒 epoch（数字或数字串）、yyyy-MM-dd[ HH:mm:ss] 日期串都认；
    /// 缺失/非法/0 回 nil（调用方按“无到期信息”处理，不凭空判过期）。
    /// 日期串按东八区解；只有日期时算到当天结束。
    nonisolated static func parseExpiry(_ value: Any?) -> Date? {
        if let n = value as? NSNumber {
            return epochDate(n.doubleValue)
        }
        guard let s = value as? String else { return nil }
        let text = s.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        if let v = Double(text) { return epochDate(v) }
        let formats: [(String, Bool)] = [
            ("yyyy-MM-dd HH:mm:ss", false),
            ("yyyy/MM/dd HH:mm:ss", false),
            ("yyyy-MM-dd'T'HH:mm:ss", false),
            ("yyyy-MM-dd", true),
            ("yyyy/MM/dd", true),
        ]
        for (format, dateOnly) in formats {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
            f.dateFormat = format
            if let date = f.date(from: text) {
                return dateOnly ? date.addingTimeInterval(86_399) : date
            }
        }
        return nil
    }

    private nonisolated static func epochDate(_ v: Double) -> Date? {
        guard v > 0 else { return nil }
        if v > 1_000_000_000_000 { return Date(timeIntervalSince1970: v / 1000) }
        if v > 1_000_000_000 { return Date(timeIntervalSince1970: v) }
        return nil
    }
}
