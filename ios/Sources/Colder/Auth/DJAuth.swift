import Foundation

// MARK: - DJ串烧集：手机号 + 短信验证码登录
//
// 流程（接口字段实测确认）：
//   发码 POST /api/SMS/Send body {"Phone"(Base64),"Type":10001,"deviceid","NetWork","Device"}
//   登录 POST /api/User/LoginBySms body {"Phone"(Base64),"Code"(Base64),"deviceid","NetWork","device"}
//   （2026-12-24 逆官方包调用点逐字段确认：两接口都是 5 字段字典，
//   只发 Phone/Type 服务端回「参数不正确」；字段大小写服务端不敏感，
//   缺 deviceid/NetWork/Device 才是真因）
//        → result.id / token（或 auth_token）/ nickname / avatar
// 签名与公共 query/头见 API/DJAPI.swift 的 DJClient；登录两接口
// 强制匿名（uid=0、token 空），不带旧凭证。凭证只进 Keychain
// （account=平台 rawValue "dj"），手机号/验证码不落盘、不进日志。
@MainActor
final class DJAuth {
    struct Credential: Codable {
        var uid: String
        var token: String
        var nickname: String
        var avatarURL: String
        var savedAt: TimeInterval
        var listenMinutes: Int? = nil
        var todayListenMinutes: Int? = nil
    }

    /// 发短信验证码。号码只做数字位校验，合法性以服务端回包为准。
    static func sendSMS(phone: String) async throws {
        let p = phone.filter { $0.isNumber }
        guard p.count == 11, p.hasPrefix("1") else { throw colderError("请输入11位手机号") }
        AppLog.info("登录-DJ串烧", "发送短信验证码 号码长度=\(p.count)")
        _ = try await DJClient.call(path: "/api/SMS/Send", method: "POST",
                                    bodyText: "{\"Phone\":\"\(Data(p.utf8).base64EncodedString())\",\"Type\":10001,\"deviceid\":\"\(DJClient.deviceId)\",\"NetWork\":1,\"Device\":3}",
                                    anonymous: true)
        AppLog.info("登录-DJ串烧", "短信验证码已发送")
    }

    /// 验证码登录：成功落 Keychain 并更新 AuthStore（「我的」显示）。
    static func loginBySMS(phone: String, code: String, auth: AuthStore) async throws -> AuthStore.Account {
        let p = phone.filter { $0.isNumber }
        let c = code.filter { $0.isNumber }
        guard p.count == 11, p.hasPrefix("1") else { throw colderError("请输入11位手机号") }
        guard !c.isEmpty else { throw colderError("请输入验证码") }
        AppLog.info("登录-DJ串烧", "验证码登录开始 号码长度=\(p.count) 验证码长度=\(c.count)")
        let obj = try await DJClient.call(
            path: "/api/User/LoginBySms", method: "POST",
            bodyText: "{\"Phone\":\"\(Data(p.utf8).base64EncodedString())\",\"Code\":\"\(Data(c.utf8).base64EncodedString())\",\"deviceid\":\"\(DJClient.deviceId)\",\"NetWork\":1,\"device\":3}",
            anonymous: true)
        let result = cdDict(obj, "result")
        let uid = cdStrOrNum(result, "id").isEmpty
            ? cdStrOrNum(result, "uid") : cdStrOrNum(result, "id")
        let token = cdStr(result, "token").isEmpty
            ? cdStr(result, "auth_token") : cdStr(result, "token")
        guard !uid.isEmpty, !token.isEmpty else {
            AppLog.error("登录-DJ串烧", "登录回包缺 id/token result键=\(result.keys.sorted().joined(separator: ","))")
            throw colderError("DJ串烧登录返回缺 id/token")
        }
        let nickname = cdStr(result, "nickname")
        let avatar = DJClient.imageURL(cdStr(result, "avatar"))?.absoluteString ?? ""
        let credential = Credential(
            uid: uid, token: token,
            nickname: nickname.isEmpty ? "DJ串烧用户 \(uid)" : nickname,
            avatarURL: avatar,
            savedAt: Date().timeIntervalSince1970)
        guard ColderKeychain.save(credential, for: .dj) else {
            AppLog.error("登录-DJ串烧", "凭证落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
            throw colderError("登录凭证保存失败，请重新登录")
        }
        AppLog.info("登录-DJ串烧", "登录完成 昵称=\(credential.nickname) 有头像=\(!avatar.isEmpty)")
        let account = AuthStore.Account(
            platform: .dj, nickname: credential.nickname,
            avatarURL: URL(string: avatar), vipLabel: nil)
        auth.setAccount(account)
        Task { @MainActor in await syncProfile(auth: auth) }
        return account
    }

    /// 画像同步（用户 2026-12-24 报头像昵称不同步）：登录后/启动恢复后
    /// 后台调 /api/User/Info?userId= 同步昵称头像；有值才覆盖，
    /// avatar 为 null 不清已有头像；失败只记日志不踢登录态。
    static func syncProfile(auth: AuthStore) async {
        guard let c: Credential = ColderKeychain.load(Credential.self, for: .dj),
              !c.token.isEmpty else { return }
        do {
            let obj = try await DJClient.call(
                path: "/api/User/Info", params: [("userId", c.uid)])
            let result = cdDict(obj, "result")
            let nickname = cdStr(result, "nickname")
            let avatar = DJClient.imageURL(cdStr(result, "avatar"))?.absoluteString ?? ""
            var updated = c
            if !nickname.isEmpty { updated.nickname = nickname }
            if !avatar.isEmpty { updated.avatarURL = avatar }
            // 听歌时长（User/Info duration/todayduration，单位分钟，
            // 抓包实证）：一并同步显示，账号行照其他平台总听歌样式。
            updated.listenMinutes = cdInt(result, "duration")
            updated.todayListenMinutes = cdInt(result, "todayduration")
            _ = ColderKeychain.save(updated, for: .dj)
            auth.setAccount(.init(platform: .dj, nickname: updated.nickname,
                                  avatarURL: URL(string: updated.avatarURL), vipLabel: nil,
                                  listenMinutes: updated.listenMinutes,
                                  todayListenMinutes: updated.todayListenMinutes))
            AppLog.info("登录-DJ串烧", "画像同步完成 有昵称=\(!nickname.isEmpty) 有头像=\(!avatar.isEmpty) 总听歌=\(updated.listenMinutes ?? 0)分钟 今日=\(updated.todayListenMinutes ?? 0)分钟")
        } catch {
            AppLog.warn("登录-DJ串烧", "画像同步失败（不踢登录态）：\(AppLog.scrub(error.localizedDescription))")
        }
    }

    func logout(auth: AuthStore) {
        AppLog.info("登录-DJ串烧", "退出登录（只清本地凭证）")
        ColderKeychain.delete(for: .dj)
        auth.logout(.dj)
    }
}
