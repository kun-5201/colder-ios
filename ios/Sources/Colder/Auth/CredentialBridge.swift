import Foundation

/// 登录凭证 → 平台接口的桥（总协调接线文件）。
///
/// 实现 `ColderCredentialProvider`：各平台 API 只从这里读凭证字段，
/// 字段值由本文件从 Keychain 读出；未登录的平台返回 [:]，各服务自动走游客态。
/// 凭证只读，不写 Keychain、不记日志。
final class ColderCredentialBridge: ColderCredentialProvider {
    static let shared = ColderCredentialBridge()
    private init() {}

    func credentialFields(for platform: Platform) -> [String: String] {
        switch platform {
        case .netease:
            guard let c: NeteaseAuth.Credential = ColderKeychain.load(NeteaseAuth.Credential.self, for: .netease) else { return [:] }
            return [
                "MUSIC_U": c.cookies["MUSIC_U"] ?? "",
                "__csrf": c.cookies["__csrf"] ?? "",
                "cookie": AuthHTTP.cookieHeader(c.cookies),
            ]
        case .qq:
            guard let c: QQAuth.Credential = ColderKeychain.load(QQAuth.Credential.self, for: .qq) else { return [:] }
            // 存量凭证 loginType 误存 6（App 通道），网页扫码实为 2（微信 1）；
            // 桥上归一并把 tmeLoginType 写进 Cookie，云盘严格校验才认。
            let loginType = (c.loginType == 1 || c.loginType == 2) ? c.loginType
                : (c.musickey.hasPrefix("W_X_") ? 1 : 2)
            var jar = c.cookies
            jar["tmeLoginType"] = String(loginType)
            jar["uin"] = c.musicid
            jar["qm_keyst"] = c.musickey
            jar["qqmusic_key"] = c.musickey
            return [
                "musickey": c.musickey,
                "uin": c.musicid,
                "loginType": String(loginType),
                "encryptUin": !c.encryptUin.isEmpty ? c.encryptUin : (c.cookies["encryptUin"] ?? c.cookies["enc_host_uin"] ?? ""),
                "musicid": c.musicid,
                "cookie": AuthHTTP.cookieHeader(jar),
            ]
        case .kugou, .kugouLite:
            // 酷狗与酷狗概念版凭证分开存（Keychain account=平台
            // rawValue），token 不通用，绝不串路读。
            guard let c: KugouAuth.Credential = ColderKeychain.load(KugouAuth.Credential.self, for: platform) else { return [:] }
            return [
                "token": c.token,
                "userid": c.userid,
                "vip_type": String(c.vipType),
                "vip_token": c.vipToken,
                "cookie": KugouAuth.cookieHeader(platform: platform),
            ]
        case .qishui:
            guard let c: QishuiAuth.Credential = ColderKeychain.load(QishuiAuth.Credential.self, for: .qishui) else { return [:] }
            return [
                "ticket": c.ticket,
                "guardKey": c.guardKey,
                "guardCert": c.guardCert,
                "guardTsSign": c.guardTsSign,
                "accessCode": c.accessCode,
                "deviceId": c.deviceId,
                "userId": c.userId,
                // 网页登录会话：推荐/搜索/播放时 QishuiAPI 附带 Cookie 头
                "sessionid": c.webSessionId ?? "",
                "cookie": c.webCookie ?? "",
                "isVip": c.isVip ? "1" : "0",
            ]
        case .bodian:
            guard let c: BodianAuth.Credential = ColderKeychain.load(BodianAuth.Credential.self, for: .bodian) else { return [:] }
            return ["uid": c.uid, "token": c.token]
        case .dj:
            guard let c: DJAuth.Credential = ColderKeychain.load(DJAuth.Credential.self, for: .dj) else { return [:] }
            return ["uid": c.uid, "token": c.token]
        case .apple:
            // Apple Music token 只在 AppleMusicAuth 内部用，不经桥外发。
            return [:]
        case .lx:
            return [:]
        }
    }

    /// 启动时把 Keychain 里已存账号恢复进 AuthStore（只恢复显示态，不判有效性；
    /// 有效性由各平台画像/续期流程在使用时校验）。
    @MainActor
    static func restoreAccounts(into auth: AuthStore) {
        var restored: [String] = []
        if let c: NeteaseAuth.Credential = ColderKeychain.load(NeteaseAuth.Credential.self, for: .netease), !c.cookies.isEmpty {
            auth.setAccount(.init(platform: .netease, nickname: c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: c.vipLabel))
            restored.append(Platform.netease.displayName)
        }
        if let c: QQAuth.Credential = ColderKeychain.load(QQAuth.Credential.self, for: .qq), !c.musickey.isEmpty {
            auth.setAccount(.init(platform: .qq, nickname: c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: c.vipLabel))
            restored.append(Platform.qq.displayName)
        }
        for platform in [Platform.kugou, .kugouLite] {
            if let c: KugouAuth.Credential = ColderKeychain.load(KugouAuth.Credential.self, for: platform), !c.token.isEmpty {
                auth.setAccount(.init(platform: platform, nickname: c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: c.vipType > 0 ? "VIP" : nil))
                restored.append(platform.displayName)
                // 启动恢复后后台校验登录态（user_verify）：明确失效
                // 标过期提示重扫码；未知（网络等）不踢登录态。校验
                // 期间用户已重登换了 token 时不误标（比对 token）。
                let tokenAtRestore = c.token
                Task { @MainActor in
                    let valid = await KugouAPIService(platform: platform).verifyLoginValid()
                    AppLog.info("登录", "\(platform.displayName) 启动恢复校验 user_verify=\(valid.map { $0 ? "有效" : "失效" } ?? "未知（不踢登录态）")")
                    guard valid == false,
                          let now: KugouAuth.Credential = ColderKeychain.load(KugouAuth.Credential.self, for: platform),
                          now.token == tokenAtRestore else { return }
                    auth.markStale(platform)
                    AppLog.warn("登录", "\(platform.displayName) 登录已过期，已标过期，请到「我的」点该行重新扫码登录")
                }
            }
        }
        if let c: QishuiAuth.Credential = ColderKeychain.load(QishuiAuth.Credential.self, for: .qishui),
           !c.ticket.isEmpty || !(c.webSessionId ?? "").isEmpty {
            auth.setAccount(.init(platform: .qishui, nickname: c.nickname.isEmpty ? "汽水用户" : c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: c.isVip ? "VIP" : nil))
            restored.append(Platform.qishui.displayName)
        }
        if let c: BodianAuth.Credential = ColderKeychain.load(BodianAuth.Credential.self, for: .bodian), !c.token.isEmpty {
            auth.setAccount(.init(platform: .bodian, nickname: c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: nil))
            restored.append(Platform.bodian.displayName)
        }
        if let c: DJAuth.Credential = ColderKeychain.load(DJAuth.Credential.self, for: .dj), !c.token.isEmpty {
            auth.setAccount(.init(platform: .dj, nickname: c.nickname, avatarURL: URL(string: c.avatarURL), vipLabel: nil, listenMinutes: c.listenMinutes, todayListenMinutes: c.todayListenMinutes))
            restored.append(Platform.dj.displayName)
            Task { @MainActor in await DJAuth.syncProfile(auth: auth) }
        }
        if AppleMusicAuth.shared.isLoggedIn {
            auth.setAccount(.init(platform: .apple, nickname: "Apple Music",
                                  avatarURL: nil, vipLabel: "订阅未确认"))
            restored.append(Platform.apple.displayName)
            Task { await AppleMusicAuth.shared.verifySubscription() }
        }
        if restored.isEmpty {
            AppLog.info("登录", "启动恢复：Keychain 无已存账号（五平台均未登录或凭证为空）")
        } else {
            AppLog.info("登录", "启动恢复已存账号：\(restored.joined(separator: "、"))")
        }
    }

    /// 登出：清 Keychain 里本平台凭证 + AuthStore（只清本地，服务端撤销由各平台 logout 自己尽力做）。
    @MainActor
    static func logout(_ platform: Platform, auth: AuthStore) {
        AppLog.info("登录", "退出登录 平台=\(platform.displayName)")
        switch platform {
        case .netease: NeteaseAuth().logout(auth: auth)
        case .qq: QQAuth().logout(auth: auth)
        case .kugou, .kugouLite: KugouAuth(platform: platform).logout(auth: auth)
        case .qishui: QishuiAuth().logout(auth: auth)
        case .bodian: BodianAuth().logout(auth: auth)
        case .dj: DJAuth().logout(auth: auth)
        case .apple:
            AppleMusicAuth.shared.signOut()
            auth.logout(.apple)
        case .lx: break
        }
    }
}
