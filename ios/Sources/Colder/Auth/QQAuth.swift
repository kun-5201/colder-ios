import Foundation

// MARK: - QQ 音乐：ptlogin 扫码登录
//
// 流程（只学接口与流程，不抄任何第三方代码）：
//   xlogin 拿 pt_login_sig → ptqrshow 取图 + qrsig（appid 716027609，daid 383，pt_3rd_aid 100497308）
//   ptqrlogin 轮询（2.5s 一轮；ptqrtoken = hash33(qrsig)；o1vId 必带，否则 0 成功也拿不到 skey）
//         状态 0 成功 / 65·68 过期 / 67 已扫 / 66 等待
//   check_sig 跳转链手动跟最多 6 跳（禁自动重定向，逐跳收 Set-Cookie，区分 graph.qq.com 与 y.qq.com 的 p_skey）
//   graph.qq.com/oauth2.0/authorize POST 换 code（3 档 scope/openapi 依次试）
//   musicu.fcg QQConnectLogin.LoginServer.QQLogin 换 musickey
//   画像：fcg_get_profile_homepage → ptnick Cookie 解码 → q.qlogo.cn 头像兜底
//   会员：musicu VipLogin.VipLoginInter.vip_login_base（到期日参与判定）
//   续期：musickey 到期前 6 小时主动续（refresh_token / refresh_key），失败 5 分钟内不再试
//
// 保留字段（缺了 musickey 过期后会话就死）：openid / unionid / refresh_token /
// refresh_key / musickeyCreateTime / keyExpiresIn —— 全部进 Keychain。

@MainActor
final class QQAuth: ObservableObject, QRLoginFlow {
    let platform: Platform = .qq
    var scanHint: String { "请用手机 QQ 扫码登录" }
    var pollInterval: TimeInterval { 2.5 }

    private(set) var qrContent: String? = nil
    private(set) var qrImageData: Data?

    private var qrsig: String?
    private var ptLoginSig: String?
    private var jar: [String: String] = [:]          // ptlogin 票据罐
    private var pollErrors = 0
    private var pendingCheckURL: URL?
    private var scannedNickname: String?
    /// 上一轮轮询 code（只在变化时记日志，避免每 2.5s 刷屏）
    private var lastPollCode: String?

    private static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"

    struct Credential: Codable {
        var cookies: [String: String]   // 全部 ptlogin + musicu 票据（含 musickey / qm_keyst / p_skey / skey）
        var musicid: String
        var musickey: String
        var openid: String
        var unionid: String
        var refreshToken: String
        var refreshKey: String
        var encryptUin: String
        var loginType: Int
        var musickeyCreateTime: TimeInterval
        var keyExpiresIn: TimeInterval
        var renewalRetryAt: TimeInterval
        var nickname: String
        var avatarURL: String
        var vipLabel: String?
        var savedAt: TimeInterval

        var expiryDate: TimeInterval { musickeyCreateTime + keyExpiresIn }
        var canRenew: Bool { !refreshToken.isEmpty || !refreshKey.isEmpty }
    }

    // MARK: QRLoginFlow

    func fetchQR() async throws {
        jar = [:]
        qrsig = nil
        ptLoginSig = nil
        pollErrors = 0
        lastPollCode = nil
        AppLog.info("登录-QQ", "取码开始（xlogin → ptqrshow）")
        // 1. xlogin 拿 pt_login_sig（拿不到也不致命）
        if let xlogin = URL(string: "https://xui.ptlogin2.qq.com/cgi-bin/xlogin?appid=716027609&daid=383&style=33&login_text=%E7%99%BB%E5%BD%95&hide_title_bar=1&hide_border=1&target=self&s_url=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump&pt_3rd_aid=100497308&theme=2&verify_theme=") {
            var req = URLRequest(url: xlogin, timeoutInterval: 5)
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            if let (_, resp) = try? await Self.noRedirectSession().data(for: req) {
                collectCookies(from: resp)
                ptLoginSig = jar["pt_login_sig"]
                AppLog.debug("登录-QQ", "xlogin 完成 HTTP=\((resp as? HTTPURLResponse)?.statusCode ?? -1) pt_login_sig=\(ptLoginSig == nil ? "未拿到(不致命)" : "已拿到")")
            } else {
                AppLog.warn("登录-QQ", "xlogin 请求失败（不致命，继续 ptqrshow）")
            }
        }
        // 2. ptqrshow 取图 + qrsig
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrshow")!
        comps.queryItems = [
            URLQueryItem(name: "appid", value: "716027609"),
            URLQueryItem(name: "e", value: "2"),
            URLQueryItem(name: "l", value: "M"),
            URLQueryItem(name: "s", value: "3"),
            URLQueryItem(name: "d", value: "72"),
            URLQueryItem(name: "v", value: "4"),
            URLQueryItem(name: "t", value: String(format: "%.6f", Double.random(in: 0...1))),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
        ]
        guard let showURL = comps.url else { throw AuthError.invalidResponse("二维码地址构造失败") }
        var req = URLRequest(url: showURL, timeoutInterval: 8)
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, resp) = try await Self.noRedirectSession().data(for: req)
        collectCookies(from: resp)
        let showStatus = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard showStatus == 200,
              let sig = jar["qrsig"], !sig.isEmpty else {
            AppLog.error("登录-QQ", "ptqrshow 取码失败 HTTP=\(showStatus) qrsig=\((jar["qrsig"] ?? "").isEmpty ? "缺失" : "有") 响应字节=\(data.count)")
            throw AuthError.invalidResponse("QQ 当前拒绝了二维码请求，请稍后重试")
        }
        guard looksLikeImage(data) else {
            AppLog.error("登录-QQ", "ptqrshow 回包不是图片 HTTP=\(showStatus) 响应字节=\(data.count)")
            throw AuthError.invalidResponse("QQ 当前拒绝了二维码请求，请稍后重试")
        }
        AppLog.info("登录-QQ", "取码成功 HTTP=\(showStatus) 二维码图字节=\(data.count) qrsig长度=\(sig.count)")
        qrsig = sig
        qrImageData = data
    }

    func pollOnce() async throws -> QRLoginState {
        guard let sig = qrsig else { throw AuthError.invalidResponse("二维码未生成") }
        jar["qrsig"] = sig
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        comps.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: String(Self.hash33(sig))),
            URLQueryItem(name: "ptredirect", value: "0"),
            URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(Int(Date().timeIntervalSince1970 * 1000))"),
            URLQueryItem(name: "js_ver", value: "22080914"),
            URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "login_sig", value: ptLoginSig ?? ""),
            URLQueryItem(name: "pt_uistyle", value: "40"),
            URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "o1vId", value: "49283d5cbb01a744d46314da4608d929"),
        ]
        guard let url = comps.url else { throw AuthError.invalidResponse("轮询地址构造失败") }
        var req = URLRequest(url: url, timeoutInterval: 10)
        var pollCookie = "qrsig=\(sig)"
        if let s = ptLoginSig, !s.isEmpty { pollCookie += "; pt_login_sig=\(s)" }
        req.setValue(pollCookie, forHTTPHeaderField: "Cookie")
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await Self.noRedirectSession().data(for: req)
        } catch {
            pollErrors += 1
            AppLog.warn("登录-QQ", "轮询请求失败 连续=\(pollErrors)/8：\(AppLog.scrub(error.localizedDescription))")
            if pollErrors >= 8 { throw AuthError.network("QQ 轮询多次失败") }
            return .waiting
        }
        collectCookies(from: resp)
        guard let body = String(data: data, encoding: .utf8),
              let parsed = Self.parseCallback(body) else {
            pollErrors += 1
            AppLog.warn("登录-QQ", "轮询回包无法解析 ptuiCB HTTP=\((resp as? HTTPURLResponse)?.statusCode ?? -1) 字节=\(data.count) 连续=\(pollErrors)/8")
            if pollErrors >= 8 { throw AuthError.invalidResponse("QQ 轮询返回无法识别") }
            return .waiting
        }
        pollErrors = 0
        if lastPollCode != parsed.code {
            lastPollCode = parsed.code
            AppLog.info("登录-QQ", "轮询状态码变化 code=\(parsed.code)（0成功/65·68过期/67已扫/66等待）带昵称=\(!(parsed.nickname ?? "").isEmpty) 带check地址=\(parsed.url != nil)")
        }
        switch parsed.code {
        case "0":
            pendingCheckURL = parsed.url
            scannedNickname = parsed.nickname
            return .confirmed
        case "65", "68":
            return .expired
        case "67":
            return .scanned(nickname: parsed.nickname)
        case "66":
            return .waiting
        default:
            return .failed("QQ 扫码失败（\(parsed.code)）")
        }
    }

    func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
        guard let checkURL = pendingCheckURL else {
            throw AuthError.invalidResponse("扫码未完成")
        }
        AppLog.info("登录-QQ", "扫码确认，开始 OAuth 换 musickey check地址=\(AppLog.safeURL(checkURL))")
        let credential = try await completeOAuth(checkURL: checkURL)
        guard ColderKeychain.save(credential, for: .qq) else {
            AppLog.error("登录-QQ", "凭证落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
            throw AuthError.invalidResponse("登录凭证保存失败，请重新扫码")
        }
        AppLog.info("登录-QQ", "登录完成 昵称=\(credential.nickname) vip=\(credential.vipLabel ?? "无/未知") 可续期=\(credential.canRenew)")
        let account = AuthStore.Account(
            platform: .qq,
            nickname: credential.nickname,
            avatarURL: URL(string: credential.avatarURL),
            vipLabel: credential.vipLabel
        )
        auth.setAccount(account)
        return account
    }

    func cancel() {
        qrsig = nil
        qrImageData = nil
        pendingCheckURL = nil
    }

    func logout(auth: AuthStore) {
        jar = [:]
        AppLog.info("登录-QQ", "退出登录（只清本地凭证）")
        ColderKeychain.delete(for: .qq)
        auth.logout(.qq)
    }

    // MARK: OAuth 交换（check_sig → authorize → musicu QQLogin）

    private func completeOAuth(checkURL: URL) async throws -> Credential {
        // 1. check_sig 跳转链手动跟最多 6 跳
        let session = Self.noRedirectSession()
        var currentURL = checkURL
        var graphPSKey: String?
        var yqqPSKey: String?
        for hop in 0..<6 {
            AppLog.debug("登录-QQ", "check_sig 第\(hop + 1)跳 地址=\(AppLog.safeURL(currentURL))")
            var req = URLRequest(url: currentURL, timeoutInterval: 10)
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            req.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            req.setValue(AuthHTTP.cookieHeader(jar), forHTTPHeaderField: "Cookie")
            let (_, resp) = try await session.data(for: req)
            AppLog.debug("登录-QQ", "check_sig 第\(hop + 1)跳 HTTP=\((resp as? HTTPURLResponse)?.statusCode ?? -1) cookie键数=\(jar.count)")
            collectCookies(from: resp)
            if let host = currentURL.host, host.contains("graph.qq.com") {
                graphPSKey = jar["p_skey"]
            }
            if let host = currentURL.host, host.contains("y.qq.com") {
                yqqPSKey = jar["p_skey"]
            }
            guard let http = resp as? HTTPURLResponse,
                  (300...399).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
                break
            }
            currentURL = next
        }
        // g_tk 必须用 p_skey 算（graph 的优先；有的 check_sig 变体回 qqmusic_key，用它算会错）
        let gtkSource = graphPSKey ?? yqqPSKey ?? jar["p_skey"] ?? jar["skey"] ?? ""
        AppLog.info("登录-QQ", "check_sig 跳转链结束 graph_p_skey=\(graphPSKey == nil ? "无" : "有") yqq_p_skey=\(yqqPSKey == nil ? "无" : "有") cookie键=\(jar.keys.sorted().joined(separator: ","))")
        guard !gtkSource.isEmpty else {
            AppLog.error("登录-QQ", "check_sig 后无 p_skey/skey，算不了 g_tk")
            throw AuthError.invalidResponse("QQ 扫码成功，但未拿到登录票据，请重新扫码")
        }
        let gtk = Self.hash5381(gtkSource)

        // 2. graph authorize：3 档依次试，取第一个吐 code 的
        let variants: [(scope: String, openapi: String)] = [
            ("get_user_info,get_app_friends", "1010_1030"),
            ("get_user_info,get_app_friends", "80901010_1030"),
            ("all", "80901010_1030"),
        ]
        var foundCode: String?
        for (variantIndex, variant) in variants.enumerated() {
            AppLog.debug("登录-QQ", "graph authorize 尝试第\(variantIndex + 1)/\(variants.count)档 scope=\(variant.scope) openapi=\(variant.openapi)")
            let fields: [String: String] = [
                "response_type": "code",
                "client_id": "100497308",
                "redirect_uri": "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/",
                "scope": variant.scope,
                "state": "state",
                "switch": "",
                "from_ptlogin": "1",
                "src": "1",
                "update_auth": "1",
                "openapi": variant.openapi,
                "g_tk": String(gtk),
                "auth_time": String(Int(Date().timeIntervalSince1970 * 1000)),
                "ui": "DFEC5395-9E69-4D3E-96A6-300BB770874D",
            ]
            guard let authURL = URL(string: "https://graph.qq.com/oauth2.0/authorize") else { continue }
            var authReq = URLRequest(url: authURL, timeoutInterval: 10)
            authReq.httpMethod = "POST"
            authReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            authReq.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            authReq.setValue("https://graph.qq.com/oauth2.0/show?which=Login&display=pc&client_id=100497308", forHTTPHeaderField: "Referer")
            authReq.setValue("https://graph.qq.com", forHTTPHeaderField: "Origin")
            authReq.setValue(AuthHTTP.cookieHeader(jar), forHTTPHeaderField: "Cookie")
            authReq.httpBody = AuthHTTP.formBody(fields.map { ($0.key, $0.value) })
            let (authData, authResp) = try await Self.noRedirectSession().data(for: authReq)
            collectCookies(from: authResp)
            if let code = Self.extractCode(from: authData, response: authResp), !code.isEmpty {
                AppLog.info("登录-QQ", "graph authorize 第\(variantIndex + 1)档拿到 code（长度=\(code.count)）HTTP=\((authResp as? HTTPURLResponse)?.statusCode ?? -1)")
                foundCode = code
                break
            }
            AppLog.warn("登录-QQ", "graph authorize 第\(variantIndex + 1)档未拿到 code HTTP=\((authResp as? HTTPURLResponse)?.statusCode ?? -1) 响应字节=\(authData.count)")
        }
        guard let code = foundCode else {
            AppLog.error("登录-QQ", "graph authorize 三档均未拿到 code")
            throw AuthError.invalidResponse("QQ 扫码成功，但音乐登录凭证获取失败，请重新扫码")
        }

        // 3. musicu QQLogin 换 musickey（注意是 "req" 不是 "req_0"）
        let loginPayload: [String: Any] = [
            "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0, "tmeLoginType": 2],
            "req": ["module": "QQConnectLogin.LoginServer", "method": "QQLogin", "param": ["code": code]],
        ]
        guard let loginBody = try? JSONSerialization.data(withJSONObject: loginPayload),
              let loginURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw AuthError.invalidResponse("QQ 凭证请求构造失败")
        }
        var loginReq = URLRequest(url: loginURL, timeoutInterval: 10)
        loginReq.httpMethod = "POST"
        loginReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        loginReq.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        loginReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        loginReq.setValue(AuthHTTP.cookieHeader(jar), forHTTPHeaderField: "Cookie")
        loginReq.httpBody = loginBody
        let (loginData, _) = try await Self.noRedirectSession().data(for: loginReq)
        guard let root = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any] else {
            throw AuthError.invalidResponse("QQ 凭证返回无法解析")
        }
        let retCode = firstInt(in: root, containers: ["req", "req_0"], keys: ["code", "ret"])
        AppLog.info("登录-QQ", "musicu QQLogin 回包 retCode=\(retCode.map(String.init) ?? "缺失")")
        if let retCode, retCode != 0 {
            AppLog.error("登录-QQ", "musicu QQLogin 换凭证失败 retCode=\(retCode)")
            throw AuthError.invalidResponse("QQ 凭证换取失败（\(retCode)）")
        }
        var dataDict: [String: Any] = [:]
        for container in ["req", "req_0"] {
            if let d = jsonDict(jsonDict(root[container])["data"]) as [String: Any]?, !d.isEmpty {
                dataDict = d
                break
            }
        }
        if dataDict.isEmpty { dataDict = jsonDict(root["data"]) }
        let musickey = jsonStr(dataDict, "musickey")
        let musicid = jsonStr(dataDict, "musicid", "str_musicid")
        guard !musickey.isEmpty, !musicid.isEmpty, musicid != "0" else {
            AppLog.error("登录-QQ", "musicu 回包缺 musickey/musicid musickey长度=\(musickey.count) musicid长度=\(musicid.count) data键=\(dataDict.keys.sorted().joined(separator: ","))")
            throw AuthError.invalidResponse("QQ 扫码成功，但未换到 musickey，请重新扫码")
        }
        AppLog.info("登录-QQ", "已换到 musickey（长度=\(musickey.count)）refresh_token=\(jsonStr(dataDict, "refresh_token").isEmpty ? "无" : "有") refresh_key=\(jsonStr(dataDict, "refresh_key").isEmpty ? "无" : "有")")
        jar["musickey"] = musickey
        jar["qm_keyst"] = musickey
        jar["qqmusic_key"] = musickey
        jar["uin"] = musicid

        var credential = Credential(
            cookies: jar,
            musicid: musicid,
            musickey: musickey,
            openid: jsonStr(dataDict, "openid"),
            unionid: jsonStr(dataDict, "unionid"),
            refreshToken: jsonStr(dataDict, "refresh_token"),
            refreshKey: jsonStr(dataDict, "refresh_key"),
            encryptUin: jsonStr(dataDict, "encryptUin"),
            loginType: musickey.hasPrefix("W_X_") ? 1 : 2,
            musickeyCreateTime: Date().timeIntervalSince1970,
            keyExpiresIn: jsonDouble(dataDict, "keyExpiresIn") > 0 ? jsonDouble(dataDict, "keyExpiresIn") : 259200,
            renewalRetryAt: 0,
            nickname: scannedNickname ?? jsonStr(dataDict, "nick", "nickname"),
            avatarURL: jsonStr(dataDict, "logo", "avatarUrl"),
            vipLabel: nil,
            savedAt: Date().timeIntervalSince1970
        )

        // 4. 画像（四级兜底：个人主页 → ptnick 解码 → q.qlogo.cn 头像）
        let fetchedProfile: Profile?
        do {
            fetchedProfile = try await fetchProfile(credential: credential)
        } catch {
            AppLog.warn("登录-QQ", "画像获取失败（不阻塞登录）：\(AppLog.scrub(error.localizedDescription))")
            fetchedProfile = nil
        }
        if let profile = fetchedProfile {
            if !profile.nickname.isEmpty { credential.nickname = profile.nickname }
            if let avatar = profile.avatarURL, !avatar.absoluteString.isEmpty {
                credential.avatarURL = avatar.absoluteString
            }
            credential.vipLabel = profile.vipLabel
        }
        if credential.nickname.isEmpty { credential.nickname = "QQ用户 \(musicid)" }
        if credential.avatarURL.isEmpty {
            credential.avatarURL = "https://q.qlogo.cn/headimg_dl?dst_uin=\(musicid)&spec=640"
        }
        return credential
    }

    // MARK: 画像 / 会员

    struct Profile {
        var nickname: String
        var avatarURL: URL?
        var vipLabel: String?
    }

    func fetchProfile(credential: Credential? = nil) async throws -> Profile {
        let cred = credential ?? ColderKeychain.load(Credential.self, for: .qq)
        guard let cred, !cred.musicid.isEmpty else {
            throw AuthError.invalidResponse("没有 QQ 登录凭证")
        }
        var nickname = ""
        var avatarURL: URL?
        // 个人主页接口
        let gtk = Self.hash5381(cred.cookies["p_skey"] ?? cred.cookies["skey"] ?? "")
        var comps = URLComponents(string: "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg")!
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
        if let url = comps.url {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
            req.setValue(AuthHTTP.cookieHeader(cred.cookies), forHTTPHeaderField: "Cookie")
            if let (data, _) = try? await AuthHTTP.session.data(for: req),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let creator = jsonDict(jsonDict(obj["data"])["creator"])
                nickname = jsonStr(creator, "nick")
                let pic = jsonStr(creator, "headpic", "avatar")
                if !pic.isEmpty { avatarURL = URL(string: pic) }
            }
        }
        // ptnick Cookie 十六进制解码兜底
        if nickname.isEmpty {
            for (k, v) in cred.cookies where k.hasPrefix("ptnick_") {
                if let decoded = Self.decodePtnick(v), !decoded.isEmpty {
                    nickname = decoded
                    break
                }
            }
        }
        if nickname.isEmpty { nickname = scannedNickname ?? "" }
        if avatarURL == nil {
            avatarURL = URL(string: "https://q.qlogo.cn/headimg_dl?dst_uin=\(cred.musicid)&spec=640")
        }
        // 会员：vip_login_base，到期日参与判定；查不到记未知（nil），不当非会员
        let vipLabel = await fetchVipLabel(credential: cred)
        AppLog.info("登录-QQ", "画像完成 昵称=\(nickname.isEmpty ? "未拿到" : nickname) 有头像=\(avatarURL != nil) vip=\(vipLabel ?? "无/未知")")
        return Profile(nickname: nickname, avatarURL: avatarURL, vipLabel: vipLabel)
    }

    private func fetchVipLabel(credential: Credential) async -> String? {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": credential.musicid],
            "req_0": ["module": "VipLogin.VipLoginInter", "method": "vip_login_base",
                      "param": ["uin": credential.musicid]],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(AuthHTTP.cookieHeader(credential.cookies), forHTTPHeaderField: "Cookie")
        req.httpBody = body
        guard let (data, _) = try? await AuthHTTP.session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataDict = jsonDict(jsonDict(obj["req_0"])["data"]) as [String: Any]? else { return nil }
        let now = Date().timeIntervalSince1970
        func notExpired(_ key: String) -> Bool {
            let ts = jsonDouble(dataDict, key)
            return ts <= 0 || ts > now
        }
        // HugeVip → 超级会员；LMFlag/svip → 豪华绿钻；vip → 绿钻；过期不算
        if jsonInt(dataDict, "HugeVip") > 0 && notExpired("HugeVipOverdate") { return "超级会员" }
        if (jsonInt(dataDict, "LMFlag") > 0 || jsonInt(dataDict, "svip") > 0) && notExpired("LMOverdate") { return "豪华绿钻" }
        if jsonInt(dataDict, "vip") > 0 && notExpired("vipOverdate") { return "绿钻" }
        if jsonInt(dataDict, "iSuperVip") > 0 { return "SVIP" }
        return nil
    }

    // MARK: musickey 主动续期（到期前 6 小时续，失败 5 分钟内不再试）

    /// 供总协调在启动 / 前台恢复时调用；返回 true 表示续期成功并已写回 Keychain。
    @discardableResult
    static func refreshCredentialIfNeeded(auth: AuthStore) async -> Bool {
        guard var cred: Credential = ColderKeychain.load(Credential.self, for: .qq),
              cred.canRenew else { return false }
        let now = Date().timeIntervalSince1970
        guard now > cred.expiryDate - 6 * 3600, now >= cred.renewalRetryAt else { return false }
        AppLog.info("登录-QQ", "musickey 到期前续期开始")
        do {
            let refreshed = try await renew(credential: cred)
            cred.cookies.merge(refreshed.cookies) { _, new in new }
            cred.musickey = refreshed.musickey
            cred.musicid = refreshed.musicid.isEmpty ? cred.musicid : refreshed.musicid
            cred.openid = refreshed.openid.isEmpty ? cred.openid : refreshed.openid
            cred.unionid = refreshed.unionid.isEmpty ? cred.unionid : refreshed.unionid
            cred.refreshToken = refreshed.refreshToken.isEmpty ? cred.refreshToken : refreshed.refreshToken
            cred.refreshKey = refreshed.refreshKey.isEmpty ? cred.refreshKey : refreshed.refreshKey
            cred.musickeyCreateTime = refreshed.musickeyCreateTime
            cred.keyExpiresIn = refreshed.keyExpiresIn > 0 ? refreshed.keyExpiresIn : cred.keyExpiresIn
            cred.renewalRetryAt = 0
            let savedOK = ColderKeychain.save(cred, for: .qq)
            AppLog.info("登录-QQ", "musickey 续期成功 落盘=\(savedOK)")
            return savedOK
        } catch {
            // 失败 5 分钟内不再试（不删凭证、不踢登录态）
            AppLog.warn("登录-QQ", "musickey 续期失败（5 分钟内不再试）：\(AppLog.scrub(error.localizedDescription))")
            cred.renewalRetryAt = now + 300
            ColderKeychain.save(cred, for: .qq)
            return false
        }
    }

    /// 后台续期循环：每 30 分钟检查一次；系统睡眠/挂起后恢复即补查。
    /// 总协调在 App 启动时调一次即可：`Task { await QQAuth.startRenewalLoop(auth: state.auth) }`
    static func startRenewalLoop(auth: AuthStore) async {
        while !Task.isCancelled {
            _ = await refreshCredentialIfNeeded(auth: auth)
            try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
        }
    }

    private static func renew(credential: Credential) async throws -> Credential {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "uin": credential.musicid,
                     "tmeLoginType": credential.musickey.hasPrefix("W_X_") ? 1 : 2],
            "req_0": ["module": "music.login.LoginServer", "method": "Login",
                      "param": [
                        "openid": credential.openid,
                        "refresh_token": credential.refreshToken,
                        "str_musicid": credential.musicid,
                        "musickey": credential.musickey,
                        "unionid": credential.unionid,
                        "refresh_key": credential.refreshKey,
                        "loginMode": 2,
                      ]],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else {
            throw AuthError.invalidResponse("续期请求构造失败")
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue(AuthHTTP.cookieHeader(credential.cookies), forHTTPHeaderField: "Cookie")
        req.httpBody = body
        let (data, _) = try await AuthHTTP.session.data(for: req)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataDict = jsonDict(jsonDict(obj["req_0"])["data"]) as [String: Any]? else {
            throw AuthError.invalidResponse("续期返回无法解析")
        }
        let musickey = jsonStr(dataDict, "musickey")
        guard !musickey.isEmpty else {
            throw AuthError.invalidResponse("续期未换到新 musickey")
        }
        var out = credential
        out.cookies["musickey"] = musickey
        out.cookies["qm_keyst"] = musickey
        out.cookies["qqmusic_key"] = musickey
        out.musickey = musickey
        out.musicid = jsonStr(dataDict, "musicid", "str_musicid").isEmpty ? credential.musicid : jsonStr(dataDict, "musicid", "str_musicid")
        out.openid = jsonStr(dataDict, "openid").isEmpty ? credential.openid : jsonStr(dataDict, "openid")
        out.unionid = jsonStr(dataDict, "unionid").isEmpty ? credential.unionid : jsonStr(dataDict, "unionid")
        out.refreshToken = jsonStr(dataDict, "refresh_token").isEmpty ? credential.refreshToken : jsonStr(dataDict, "refresh_token")
        out.refreshKey = jsonStr(dataDict, "refresh_key").isEmpty ? credential.refreshKey : jsonStr(dataDict, "refresh_key")
        out.musickeyCreateTime = Date().timeIntervalSince1970
        out.keyExpiresIn = jsonDouble(dataDict, "keyExpiresIn") > 0 ? jsonDouble(dataDict, "keyExpiresIn") : credential.keyExpiresIn
        return out
    }

    // MARK: 内部工具

    private func collectCookies(from response: URLResponse) {
        guard let http = response as? HTTPURLResponse else { return }
        AuthHTTP.mergeSetCookies(AuthHTTP.setCookieValues(from: http), into: &jar)
    }

    private func looksLikeImage(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        // PNG / JPEG / GIF 魔数
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF]
        let gif: [UInt8] = [0x47, 0x49, 0x46]
        let head = [UInt8](data.prefix(4))
        return head.starts(with: png) || head.starts(with: jpeg) || head.starts(with: gif)
    }

    private func firstInt(in root: [String: Any], containers: [String], keys: [String]) -> Int? {
        for container in containers {
            let dict = jsonDict(jsonDict(root[container])["data"])
            for key in keys {
                if let n = dict[key] as? NSNumber { return n.intValue }
            }
            let c = jsonDict(root[container])
            for key in keys {
                if let n = c[key] as? NSNumber { return n.intValue }
            }
        }
        return nil
    }

    /// ptuiCB('0','0','https://...check_sig...','0','登录成功','昵称') 解析
    private static func parseCallback(_ body: String) -> (code: String, url: URL?, nickname: String?)? {
        guard body.contains("ptuiCB") else { return nil }
        var parts: [String] = []
        var current = ""
        var inQuote = false
        var escaped = false
        for ch in body {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "'" { inQuote.toggle(); continue }
            if ch == "," && !inQuote { parts.append(current); current = ""; continue }
            if inQuote { current.append(ch) }
        }
        parts.append(current)
        guard parts.count >= 1 else { return nil }
        let code = parts[0]
        let url = parts.count > 2 ? URL(string: parts[2]) : nil
        let nickname = parts.count > 5 && !parts[5].isEmpty ? parts[5] : nil
        return (code, url, nickname)
    }

    /// authorize 响应里取 code（Location 跳转或页面里的 code= 参数）
    private static func extractCode(from data: Data, response: URLResponse) -> String? {
        if let http = response as? HTTPURLResponse,
           let location = http.value(forHTTPHeaderField: "Location"),
           let comps = URLComponents(string: location),
           let code = comps.queryItems?.first(where: { $0.name == "code" })?.value {
            return code
        }
        if let url = response.url,
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let code = comps.queryItems?.first(where: { $0.name == "code" })?.value {
            return code
        }
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        // 页面内 "code=XXXX" 或 code":"XXXX"
        let patterns = ["code=", "code\":\"", "code\": \""]
        for pattern in patterns {
            if let range = body.range(of: pattern) {
                let rest = body[range.upperBound...]
                let end = rest.firstIndex(where: { $0 == "&" || $0 == "\"" || $0 == "'" || $0 == "<" }) ?? rest.endIndex
                let code = String(rest[..<end])
                if !code.isEmpty { return code }
            }
        }
        return nil
    }

    /// ptnick_* Cookie：十六进制编码的 UTF-8 昵称
    private static func decodePtnick(_ value: String) -> String? {
        let cleaned = value.replacingOccurrences(of: "%", with: "")
        guard cleaned.count % 2 == 0, !cleaned.isEmpty,
              cleaned.allSatisfy({ $0.isHexDigit }) else { return nil }
        var bytes: [UInt8] = []
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let b = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// 禁自动重定向的会话（check_sig 跳转链必须逐跳暴露响应）
    private static func noRedirectSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirectDelegate()
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: JS 语义的 hash（Double 累加 + 32 位截断，模拟 JS 数字溢出）

    static func hash33(_ value: String) -> Int {
        var result: Double = 0
        for unit in value.utf16 {
            result += Double(toInt32Shift(result)) + Double(unit)
        }
        return Int(toInt32(result) & 0x7FFF_FFFF)
    }

    nonisolated static func hash5381(_ value: String) -> Int {
        var result: Double = 5381
        for unit in value.utf16 {
            result += Double(toInt32Shift(result)) + Double(unit)
        }
        return Int(toInt32(result) & 0x7FFF_FFFF)
    }

    nonisolated private static func toInt32Shift(_ value: Double) -> Int32 {
        Int32(bitPattern: toUInt32(value) &* 32)
    }

    nonisolated private static func toInt32(_ value: Double) -> Int32 {
        Int32(bitPattern: toUInt32(value))
    }

    /// JS ToUint32：对 NaN/无穷取 0，其余取模 2^32
    nonisolated private static func toUInt32(_ value: Double) -> UInt32 {
        guard value.isFinite else { return 0 }
        let mod = value.truncatingRemainder(dividingBy: 4294967296)
        let positive = mod < 0 ? mod + 4294967296 : mod
        return UInt32(positive)
    }
}
