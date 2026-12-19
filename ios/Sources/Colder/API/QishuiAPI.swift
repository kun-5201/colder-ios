import Foundation
import CryptoKit

// MARK: - 汽水音乐（LunaOpenSDK）
//
// 路由（Lizi Qishui.swift 校验过的通道，只学流程；这里按接口重写）：
// - 平台基址 https://open.douyin.com/api/luna/v1/platform；client_token 基址
//   https://open.qishui.com/api/luna/v1/platform；UA LunaOpenSDK/1.0.10。
// - 通用查询 qsCommon（aid 765213 / app_id 765213 / … / ac wifi）+ device_id /
//   did / iid / vehicle_id:qishui-<deviceId> / _timestamp（秒）/ _nonce（0~65535）。
// - 游客态：先 GET …/client/token/get/?<通用>&trigger_type=cold_start 取
//   client_token（顶层优先、data 兜底，单例缓存），之后平台 POST 带头
//   access-token: <client_token>；err_no 28001008 时清 token 重试一次
//   （仅 /search/、/playlist/detail/、/media/mget/、/media/mcheck/、
//   /artist/detail/、/artist/tracks/、/feed/mode/、/feed/song-tab/ 可重试）。
// - 登录态：头 access-token: ticket + bd-ticket-guard-version: 1 +
//   bd-ticket-guard-client-cert + bd-ticket-guard-client-data（base64 JSON
//   {ts_sign, req_content:"ticket,path,timestamp", req_sign, timestamp}；
//   req_sign 为 ECDSA P-256 + SHA-256（DER 编码 (r,s)，base64），签名内容
//   ticket=<ticket>&path=/api/luna/v1/platform<path>&timestamp=<秒>，
//   密钥为会话里的 guardKey PEM）。
// - 搜索：POST /search/，取 result_groups 里 id=="tracks" 组的
//   data[].entity.track；上游软失败（err_no==0 但缺 result_groups）时换新
//   _timestamp/_nonce 重试一次，仍缺则报搜索暂不可用。
// - 推荐：POST /feed/song-tab/（游客可用），body played_media/is_first_request/
//   with_client_cache/is_did_first_request/count/feed_preference → items。
// - 取链：recommend/search/playlistTracks 解析时把 track_entity 的
//   player_info 按 sid 缓存进实例（会话内，url_player_info 是签名 URL 有
//   时效）；streamURL 先查缓存走 resolveAudio，缓存失效/失败再回落
//   POST /media/mget/ 取 track_entity（游客态 mget 的 track_entity 没有
//   player_info，靠缓存才能播；登录态 mget 应有）。resolveAudio：
//   player_info.full 再 preview；video_model 的 video_list 逐项（跳过加密项、
//   空 main_url），档位映射 medium→standard、higher/highest→high、
//   lossless→lossless、hi_res→hires；无 video_model 时取 url_player_info 再拉
//   一次取 PlayInfoList；选档规则：取 rank ≤ 请求档的最高档，同档比 bitrate。
//   只出未加密资源，最高 high；仅 preview 可用时抛错（不把试听当正片交出去）。
// - 歌词：复用 /media/mget/ 取 display_info；lyric_info.lyric_entity.content
//   为歌词原文（KRC 形 [数字,数字] 开头时用 krcToLrc）。
// 凭证（ticket/guardKey/guardCert/guardTsSign/accessCode/deviceId/userId）
// 只从 ColderCredentials 读。
final class QishuiAPIService: PlatformService {
    var platform: Platform { .qishui }

    private static let qsUA = "LunaOpenSDK/1.0.10"
    private static let qsPrefix = "/api/luna/v1/platform"
    private static let qsPlatformBase = "https://open.douyin.com/api/luna/v1/platform"
    private static let qsPublicBase = "https://open.qishui.com/api/luna/v1/platform"
    private static let authCodes: Set<Int> = [28001003, 28001007, 28001008, 28003048, 10007]
    private static let retryableReads: Set<String> = ["/search/", "/playlist/detail/", "/media/mget/",
                                                       "/media/mcheck/", "/artist/detail/", "/artist/tracks/",
                                                       "/feed/mode/", "/feed/song-tab/"]
    private static let mediaHosts: Set<String> = ["365yg.com", "douyinvod.com", "douyinscdn.com", "bytefcdn.com",
                                                   "bytecdn.cn", "byteicdn.com", "ibytedtos.com", "pstatp.com",
                                                   "snssdk.com", "bytedance.com", "bytetos.com", "volcvideo.com",
                                                   "volccdn.com", "volces.com", "volcengineapi.com", "douyin.com",
                                                   "qishui.com", "zijieapi.com", "zjcdn.com"]

    private static let qsCommon: [(String, String)] = [
        ("aid", "765213"), ("app_id", "765213"), ("app_name", "byte_autoservice_lite"),
        ("version_code", "100010"), ("version_name", "1.0.10"), ("channel", "bydSong"),
        ("sdk_aid", "753999"), ("caller_name", "luna_open_sdk"), ("sdk_version_code", "100000100"),
        ("sdk_version_name", "0.0.1"), ("sdk_channel", "Test"), ("vehicle_type", "BYD"),
        ("device_brand", "BYD"), ("device_type", "BYD"), ("device_platform", "android"),
        ("resolution", "1920x1080"), ("os_version", "13"), ("ac", "wifi"),
    ]

    // MARK: 设备与会话

    private var clientTokenCache: String?

    /// player_info 会话内缓存（sid → player_info）：推荐/搜索/歌单的原始
    /// payload 里 track_entity 带 player_info，游客态重新拉 /media/mget/
    /// 却没有，游客取链只能靠这里。url_player_info 是签名 URL 有时效，
    /// 不落盘、不过期清理；失效时 streamURL 回落 mget，mget 拿到新的
    /// player_info 会覆盖这里。
    /// 必须 static 跨实例共享（2026-12-19 日志：漫游走 Charts 里临时
    /// new 的实例拉歌、缓存随实例丢弃，播放走注册表实例缓存恒空，
    /// mget 又不带 player_info，6 首连环「无 player_info」全靠 LX）。
    private static var playerInfoCache: [String: [String: Any]] = [:]
    private static let playerInfoLock = NSLock()
    private static func cachePlayerInfo(_ player: [String: Any], for id: String) {
        playerInfoLock.lock(); defer { playerInfoLock.unlock() }
        if playerInfoCache.count > 2000 { playerInfoCache.removeAll() }
        playerInfoCache[id] = player
    }
    private static func cachedPlayerInfo(for id: String) -> [String: Any]? {
        playerInfoLock.lock(); defer { playerInfoLock.unlock() }
        return playerInfoCache[id]
    }
    /// feed 请求计数：旧版每次都 is_first_request=true + count=1，
    /// 上游每次回同一首批；照 lizi feed 状态递增才往下翻新批。
    private var feedRequestCount = 0
    /// 无封面补图失败的歌单 sid（会话内负缓存）。
    private var coverFillFailed: Set<String> = []
    /// 登录失效只提示一次：同一会话内重复失败只记 debug，
    /// 任一 ticket 接口成功后重置（真失效修好后还能再提示）。
    private var authNoticeShown = false

    /// platform 回 HTML 登录页的专用错误码（与业务码区分，
    /// 调用方见此码立刻停组合重试，改提示网页登录）。
    static let webLoginRequiredCode = -28001

    private func noteAuthExpiredOnce(_ context: String) {
        if authNoticeShown {
            AppLog.debug("歌单", "汽水登录失效（已提示过，不重复报）\(context)")
            return
        }
        authNoticeShown = true
        AppLog.warn("歌单", "汽水登录已失效，请重新登录（\(context)；本会话只提示一次）")
        // 只有账号接口（/me/*）失效才记到「我的歌单」界面原因，
        // 公开读接口失效不污染歌单页。
        if context.contains("/me/") {
            ColderLoadErrors.record("汽水登录已失效，请去「我」页重新登录",
                                    platform: .qishui, kind: .myPlaylists)
        }
    }

    /// 界面层据此码弹「网页登录汽水」补全入口、登录后自动重试原操作，
    /// 不能只把错误文案显示出来让用户自己去「我」页找（已登录时
    /// 「我」页走账号信息页，旧版根本没有补网页登录的入口）。
    static func isWebLoginRequired(_ error: Error) -> Bool {
        (error as NSError).code == webLoginRequiredCode
    }

    /// 已存网页登录 cookie 是否存在（只判有无，不暴露值）：
    /// 账号信息页据此显示补全状态。
    static var hasStoredWebSession: Bool {
        !(ColderCredentials.fields(for: .qishui)["cookie"] ?? "").isEmpty
    }

    private static func isAuthExpired(_ error: Error) -> Bool {
        error.localizedDescription.contains("登录已失效")
    }

    private static func isCancelled(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func deviceId() -> String {
        ColderDevice.persistedID(key: "colder.qishui.deviceId") {
            var bytes = [UInt8](repeating: 0, count: 8)
            for i in 0..<8 { bytes[i] = UInt8.random(in: 0...255) }
            var value: UInt64 = 0
            for b in bytes { value = (value << 8) | UInt64(b) }
            return String(value % 9_000_000_000_000_000_000 + 1_000_000_000_000_000_000)
        }
    }

    private var session: [String: String]? {
        let f = ColderCredentials.fields(for: .qishui)
        guard !(f["ticket"] ?? "").isEmpty, !(f["guardKey"] ?? "").isEmpty,
              !(f["guardCert"] ?? "").isEmpty, !(f["guardTsSign"] ?? "").isEmpty,
              !(f["accessCode"] ?? "").isEmpty else { return nil }
        return f
    }

    private var isLoggedIn: Bool { session != nil }

    /// 网页登录会话 cookie（WKWebView 官方页收集、finishWebLogin
    /// 验过 /luna/pc/me 才落 Keychain，经 CredentialBridge 以
    /// "cookie" 字段读出）。platform 与 pc 两路都附带：ticket 路
    /// 旧版不叠加 cookie，真机 /me/playlist/create/、delete/
    /// ticket 态恒回 HTML 登录页——补完网页登录后必须把 cookie
    /// 一起带上才有机会认。只记长度，绝不记值。
    private var webCookie: String {
        ColderCredentials.fields(for: .qishui)["cookie"] ?? ""
    }

    private var hasWebSession: Bool { !webCookie.isEmpty }

    /// 上次见到的网页 cookie 哈希：补完/更换网页登录后清掉
    /// 歌单封面负缓存，让登录后自动重试真的重打详情，
    /// 不被补登录前的失败结论挡住（服务是注册表单例、常驻）。
    private var lastSeenWebCookieHash: Int?

    private func noteWebSessionChange() {
        let h = webCookie.hashValue
        guard h != lastSeenWebCookieHash else { return }
        let first = lastSeenWebCookieHash == nil
        lastSeenWebCookieHash = h
        if !first {
            coverFillFailed.removeAll()
            AppLog.info("汽水", "网页登录 cookie 已变化（长度=\(webCookie.count)），清歌单封面负缓存，登录后重试重打详情")
        }
    }

    // MARK: 通用查询与请求

    private func qishuiParams(deviceId: String) -> String {
        var pairs = Self.qsCommon
        pairs.append(contentsOf: [
            ("device_id", deviceId), ("did", deviceId), ("iid", deviceId),
            ("vehicle_id", "qishui-\(deviceId)"),
            ("_timestamp", String(Int(Date().timeIntervalSince1970))),
            ("_nonce", String(Int.random(in: 0...65535))),
        ])
        return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
    }

    private func checkResponse(_ obj: [String: Any]) throws -> [String: Any] {
        var code = 0
        if let n = obj["err_no"] as? NSNumber { code = n.intValue }
        else if let d = obj["data"] as? [String: Any], let n = d["error_code"] as? NSNumber { code = n.intValue }
        guard code == 0 else {
            let msg = cdStr(obj, "err_msg").isEmpty
                ? cdStr(cdDict(obj, "data"), "err_msg") : cdStr(obj, "err_msg")
            // 28001008 是 token 失效：platform() 里清 token 重试一次，
            // 所以这里必须把码留在文案里，不能直接判成登录失效。
            if code == 28001008 { throw colderError(msg.isEmpty ? "汽水会话过期（28001008）" : "\(msg)（28001008）") }
            if Self.authCodes.contains(code) { throw colderError("汽水登录已失效（业务码 \(code)），请重新登录") }
            throw colderError(msg.isEmpty ? "汽水接口失败（业务码 \(code)）" : "\(msg)（业务码 \(code)）")
        }
        return obj
    }

    private func qsFetch(url: URL, headers: [String: String], method: String = "GET", body: Data? = nil) async throws -> Data {
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, method: method, body: body, timeout: 25)
        if resp.statusCode == 429 { throw colderError("汽水接口限流（429）") }
        if resp.statusCode == 401 || resp.statusCode == 403 { throw colderError("汽水登录已失效，请重新登录") }
        guard (200...299).contains(resp.statusCode) else { throw colderError("汽水 HTTP \(resp.statusCode)") }
        return data
    }

    private func clientToken() async throws -> String {
        if let t = clientTokenCache, !t.isEmpty { return t }
        let urlStr = "\(Self.qsPublicBase)/client/token/get/?\(qishuiParams(deviceId: deviceId()))&trigger_type=cold_start"
        guard let url = URL(string: urlStr) else { throw colderError("汽水 client_token 请求构造失败") }
        let data = try await qsFetch(url: url, headers: ["user-agent": Self.qsUA])
        guard let obj = ColderHTTP.jsonObject(data) else { throw colderError("汽水 client_token 返回无法解析") }
        let checked = try checkResponse(obj)
        let token = cdStr(checked, "client_token").isEmpty
            ? cdStr(cdDict(checked, "data"), "client_token") : cdStr(checked, "client_token")
        guard !token.isEmpty else { throw colderError("汽水 client_token 缺失") }
        clientTokenCache = token
        return token
    }

    /// ticket-guard 请求头：content = ticket=&path=/api/luna/v1/platform{path}&timestamp=（秒）；
    /// req_sign 为 ECDSA P-256 + SHA-256（DER 编码 (r,s)，base64）；
    /// body JSON {ts_sign, req_content:"ticket,path,timestamp", req_sign, timestamp} 整体 base64。
    private func guardHeaders(credential: [String: String], path: String, signPath: String? = nil) throws -> [String: String] {
        guard let ticket = credential["ticket"], !ticket.isEmpty, ticket.count <= 16384,
              let guardKey = credential["guardKey"], !guardKey.isEmpty, guardKey.count <= 16384,
              let guardCert = credential["guardCert"], !guardCert.isEmpty, guardCert.count <= 16384,
              let guardTsSign = credential["guardTsSign"], !guardTsSign.isEmpty, guardTsSign.count <= 16384 else {
            throw colderError("汽水 guard 凭证不完整")
        }
        let key: P256.Signing.PrivateKey
        do {
            key = try P256.Signing.PrivateKey(pemRepresentation: guardKey)
        } catch {
            throw colderError("汽水 guard 密钥无效")
        }
        let timestamp = Int(Date().timeIntervalSince1970)
        let content = "ticket=\(ticket)&path=\(signPath ?? (Self.qsPrefix + path))&timestamp=\(timestamp)"
        let sig = try key.signature(for: Data(content.utf8))
        let body: [String: Any] = ["ts_sign": guardTsSign, "req_content": "ticket,path,timestamp",
                                   "req_sign": sig.derRepresentation.base64EncodedString(), "timestamp": timestamp]
        guard let bodyData = ColderHTTP.jsonData(body) else { throw colderError("汽水 guard 请求构造失败") }
        return ["access-token": ticket, "bd-ticket-guard-version": "1",
                "bd-ticket-guard-client-cert": guardCert,
                "bd-ticket-guard-client-data": bodyData.base64EncodedString()]
    }

    /// platform(path)：POST open.douyin.com/api/luna/v1/platform{path}?{公共查询}。
    /// body 平铺业务参数 + common_params（登录时含 user_id）；28001008 仅可重试路径重试一次。
    private func platform(path: String, body: [String: Any] = [:], attempt: Int = 0,
                          forceLogin: Bool = false) async throws -> [String: Any] {
        // ticket 只用于账号接口（/me/*）；公开读接口（搜索/推荐/歌单详情/
        // mget 等）照 Lizi 用 client_token——登录后误用 ticket 调
        // /playlist/detail/ 真机被拒 28001003，/me/playlist/ 却正常。
        // 评论发表/时长上报是账号写接口，同样走 ticket guard 登录态。
        let needsLogin = forceLogin || path.hasPrefix("/me/") || path.contains("comments/create")
            || path.contains("/action")
        let cred = needsLogin ? session : nil
        let devId = cred?["deviceId"]?.isEmpty == false ? cred!["deviceId"]! : deviceId()
        var fullBody = body
        if let uid = cred?["userId"], !uid.isEmpty {
            fullBody["common_params"] = ["user_id": uid]
        } else {
            fullBody["common_params"] = [:] as [String: Any]
        }
        guard let url = URL(string: "\(Self.qsPlatformBase)\(path)?\(qishuiParams(deviceId: devId))"),
              let bodyData = ColderHTTP.jsonData(fullBody) else {
            throw colderError("汽水请求构造失败")
        }
        var headers: [String: String] = ["user-agent": Self.qsUA, "content-type": "application/json"]
        if let c = cred {
            for (k, v) in try guardHeaders(credential: c, path: path) { headers[k] = v }
        } else {
            headers["access-token"] = try await clientToken()
        }
        // 网页 cookie 两路都带（ticket 路也不例外，见 webCookie 注释）；
        // 登录态文案把 cookie 有无写清，下次日志一眼能分清
        // 「没补网页登录」还是「补了仍被拒」。
        let loginState = (cred != nil ? "ticket" : "client_token")
            + (hasWebSession ? "+网页cookie" : "无网页cookie")
        if hasWebSession {
            headers["cookie"] = webCookie
            AppLog.debug("汽水", "platform \(path) 附带网页登录 cookie（长度=\(webCookie.count) 登录态=\(loginState)）")
        }
        do {
            let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers,
                                                          method: "POST", body: bodyData, timeout: 25)
            if resp.statusCode == 429 { throw colderError("汽水接口限流（429）\(path)") }
            if resp.statusCode == 401 || resp.statusCode == 403 {
                noteAuthExpiredOnce("HTTP \(resp.statusCode) \(path)")
                throw colderError("汽水登录已失效（HTTP \(resp.statusCode) \(path)），请重新登录")
            }
            guard (200...299).contains(resp.statusCode) else {
                AppLog.warn("汽水", "platform \(path) http=\(resp.statusCode) 字节=\(data.count) 登录态=\(loginState)")
                throw colderError("汽水 HTTP \(resp.statusCode)（\(path)）")
            }
            guard let obj = ColderHTTP.jsonObject(data) else {
                let ctype = resp.value(forHTTPHeaderField: "Content-Type") ?? "无"
                // 回 HTML = 被打回网页登录页（真机新建/删除歌单
                // ticket 态恒回 3635 字节 text/html）：不是解析
                // 故障，是此接口不认 ticket、需网页登录。识别后
                // 抛专用码，调用方立刻停，不再换斜杠/换路重试。
                let head = String(data: data.prefix(256), encoding: .utf8) ?? ""
                let isHTML = ctype.lowercased().contains("text/html")
                    || head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
                if isHTML {
                    AppLog.warn("汽水", "platform \(path) 回 HTML 登录页（需网页登录）http=\(resp.statusCode) 字节=\(data.count) 类型=\(ctype) 登录态=\(loginState)")
                    throw colderError("汽水需网页登录（\(path) 回 HTML 登录页，ticket 登录态不认此接口），请点「网页登录汽水」补全登录，登录后会自动重试",
                                      code: Self.webLoginRequiredCode)
                }
                AppLog.warn("汽水", "platform \(path) 回包无法解析 http=\(resp.statusCode) 字节=\(data.count) 类型=\(ctype) 登录态=\(loginState)")
                throw colderError("汽水返回无法解析（\(path) http=\(resp.statusCode) 字节=\(data.count)）")
            }
            let checked: [String: Any]
            do {
                checked = try checkResponse(obj)
            } catch {
                if Self.isAuthExpired(error) { noteAuthExpiredOnce(path) }
                throw error
            }
            guard let d = checked["data"] as? [String: Any] else { throw colderError("汽水返回缺 data") }
            if cred != nil { authNoticeShown = false }
            return d
        } catch let e as NSError where e.domain == "colder" {
            // err_no 28001008：清 token 重试一次（仅可重试路径）。
            if e.localizedDescription.contains("28001008"), attempt == 0, Self.retryableReads.contains(path) {
                clientTokenCache = nil
                return try await platform(path: path, body: body, attempt: 1, forceLogin: forceLogin)
            }
            throw e
        }
    }

    // MARK: 归一化

    private static func qsMediaURL(_ raw: String) -> String? {
        guard let url = URL(string: raw), url.scheme == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        for allowed in mediaHosts {
            if host == allowed || host.hasSuffix("." + allowed) { return raw }
        }
        return nil
    }

    private static func qsPickCover(_ raw: [String: Any]) -> String {
        // 新形态 cover_url：{uri, urls[], template_prefix, template} →
        // urls[0] + uri + "~" + prefix + "-" + (template 或 resize:480:480.image)。
        // 实测：该拼法回 200 image/jpeg；裸拼 urls[0]+uri 回 400。
        if let uri = raw["uri"] as? String, !uri.isEmpty,
           let urls = raw["urls"] as? [String], let host = urls.first, !host.isEmpty {
            let prefix = cdStr(raw, "template_prefix")
            let template = cdStr(raw, "template")
            let suffix = template.isEmpty ? "resize:480:480.image" : template
            if !prefix.isEmpty {
                return "\(host)\(uri)~\(prefix)-\(suffix)"
            }
            return "\(host)\(uri)"
        }
        // 旧形态 cover：template_prefix 存在时加 `~<prefix>-<template>` 后缀；
        // template 为空时用 `~<prefix>-resize:480:480.image`。
        guard let prefix = raw["template_prefix"] as? String, !prefix.isEmpty else { return "" }
        let template = cdStr(raw, "template")
        if template.isEmpty { return "\(prefix)~\(prefix)-resize:480:480.image" }
        return "\(prefix)~\(prefix)-\(template)"
    }

    private func qishuiTrack(_ raw: [String: Any], requireCover: Bool = true) -> Track? {
        let track = ((raw["entity"] as? [String: Any])?["track_wrapper"] as? [String: Any])?["track"] as? [String: Any]
            ?? (raw["track_entity"] as? [String: Any])
            ?? ((raw["entity"] as? [String: Any])?["media"] as? [String: Any])?["track_entity"] as? [String: Any]
            ?? ((raw["entity"] as? [String: Any])?["track"] as? [String: Any])
            ?? (raw["track"] as? [String: Any]) ?? raw
        let base = cdDict(track, "base_info")
        let rel = cdDict(track, "related_info")
        let display = cdDict(track, "display_info")
        let artists = cdArr(rel, "artist_links").compactMap { cdStr($0, "name") }
        let album = cdDict(rel, "album_link")
        // 封面：先读 display_info.cover_url（新形态，uri+urls+模板后缀拼图，
        // 实测 200 image/jpeg），再读旧形态 display_info.cover。
        let coverRaw = (display["cover_url"] as? [String: Any])
            ?? (display["cover"] as? [String: Any]) ?? [:]
        let cover = Self.qsPickCover(coverRaw)
        // 封面规则（SPEC.md）：无真实封面的歌不进 recommend/search 列表；
        // 旧形态拼出的相对串（无 https 头）不算真实封面地址，同样丢弃。
        if requireCover, !base.isEmpty {
            guard cover.hasPrefix("https://"), URL(string: cover) != nil else { return nil }
        }
        let id = cdStr(base, "id").isEmpty ? cdStr(track, "id") : cdStr(base, "id")
        guard !id.isEmpty else { return nil }
        // 缓存 player_info 供 streamURL 取链（游客态 mget 没有 player_info）。
        // 只在带 player_info 时覆盖；不带时保留旧缓存，不清掉还能播的。
        if let player = (track["player_info"] as? [String: Any])
            ?? (raw["player_info"] as? [String: Any]), !player.isEmpty {
            Self.cachePlayerInfo(player, for: id)
        }
        // PC 接口扁平 track 形态（Coda song()）：id/name/artists[]/album/
        // duration/url_cover，没有 base_info。
        if base.isEmpty, !cdStr(track, "name").isEmpty {
            let flatArtists = cdArr(track, "artists").compactMap { cdStr($0, "name") }
            let flatAlbum = cdDict(track, "album")
            var flatCover = cdStr(track, "url_cover")
            if flatCover.isEmpty { flatCover = Self.qsPickCover(cdDict(track, "cover_url")) }
            if flatCover.isEmpty { flatCover = Self.qsPickCover(cdDict(flatAlbum, "url_cover")) }
            if flatCover.isEmpty { flatCover = Self.qsPickCover(cdDict(album, "url_cover")) }
            if flatCover.isEmpty { flatCover = Self.qsPickCover(cdDict(flatAlbum, "cover_url")) }
            if flatCover.isEmpty { flatCover = cdStr(flatAlbum, "url_cover") }
            if requireCover {
                guard flatCover.hasPrefix("https://") else { return nil }
            }
            let durMs = cdInt(track, "duration_ms") != 0 ? cdInt(track, "duration_ms") : cdInt(track, "duration")
            return Track(sid: id, platform: .qishui, title: cdStr(track, "name"),
                         artist: flatArtists.isEmpty ? "未知歌手" : flatArtists.joined(separator: " / "),
                         album: cdStr(flatAlbum, "name"),
                         coverURL: flatCover.hasPrefix("https://") ? URL(string: flatCover) : nil,
                         duration: TimeInterval(durMs) / 1000)
        }
        return Track(
            sid: id, platform: .qishui,
            title: cdStr(base, "name"),
            artist: artists.isEmpty ? "未知歌手" : artists.joined(separator: " / "),
            album: cdStr(album, "name"),
            coverURL: cover.hasPrefix("https://") ? URL(string: cover) : nil,
            duration: TimeInterval(cdInt(base, "duration_ms")) / 1000
        )
    }

    // MARK: PlatformService

    func recommend() async throws -> [Track] {
        feedRequestCount += 1
        let n = feedRequestCount
        let data = try await platform(path: "/feed/song-tab/", body: [
            "played_media": [], "is_first_request": n == 1,
            "with_client_cache": n != 1, "is_did_first_request": false, "count": 50,
            "feed_preference": ["scene_mode_id": NSNull(), "scene_mode_select_time": NSNull(),
                                "preference_mode": NSNull(), "total_request_count": n,
                                "preference_mode_request_count": n, "current_mode_request_count": n],
        ])
        guard let items = data["items"] as? [[String: Any]] else { return [] }
        let tracks = items.filter { cdStr($0, "type").isEmpty || cdStr($0, "type") == "track" }
            .compactMap { qishuiTrack($0) }
        if !tracks.isEmpty { return Array(tracks.prefix(100)) }
        // 退回方案：搜索热门词顶上。
        return try await search("周杰伦")
    }

    /// luna/pc 网页接口（api.qishui.com，Coda 同路径）：榜单/评论/
    /// 新建/删除歌单都走这里、都要网页 cookie。根因（2026-12-19
    /// 真机日志）：旧写法把 /luna/pc/charts/、/pc/comments/ 拼到
    /// platform 基址（open.douyin.com/api/luna/v1/platform）后走
    /// client_token，恒回 3635 字节 HTML 登录页——不是 ticket
    /// 失效，是 pc 路径拼错了基址；无网页 cookie 时 pc 路回
    /// status_code=1000016，如实报需网页登录。
    private func qishuiPC(path: String, body: [String: Any]) async throws -> [String: Any] {
        try await qishuiPCRequest(path: path, method: "POST", query: [], body: body)
    }

    /// pc 读接口（榜单/评论）：GET + query，返回 data 字典
    /// （无 data 时回顶层），调用方按已知键名解析、日志记键名。
    private func qishuiPCGet(path: String, query: [(String, String)] = []) async throws -> [String: Any] {
        let obj = try await qishuiPCRequest(path: path, method: "GET", query: query, body: nil)
        let d = cdDict(obj, "data")
        return d.isEmpty ? obj : d
    }

    private func qishuiPCRequest(path: String, method: String,
                                 query: [(String, String)],
                                 body: [String: Any]?) async throws -> [String: Any] {
        noteWebSessionChange()
        var comps = URLComponents(string: "https://api.qishui.com" + path)
        let deviceMs = Int(Date().timeIntervalSince1970 * 1000)
        comps?.queryItems = [
            URLQueryItem(name: "aid", value: "386088"),
            URLQueryItem(name: "app_name", value: "luna_pc"),
            URLQueryItem(name: "region", value: "cn"),
            URLQueryItem(name: "geo_region", value: "cn"),
            URLQueryItem(name: "os_region", value: "cn"),
            URLQueryItem(name: "device_id", value: String(deviceMs)),
            URLQueryItem(name: "iid", value: String(deviceMs + 1)),
            URLQueryItem(name: "version_name", value: "3.3.0"),
            URLQueryItem(name: "version_code", value: "30030000"),
            URLQueryItem(name: "channel", value: "official"),
            URLQueryItem(name: "device_platform", value: "windows"),
        ] + query.map { URLQueryItem(name: $0.0, value: $0.1) }
        let bodyData = body.flatMap { ColderHTTP.jsonData($0) }
        guard let url = comps?.url, body == nil || bodyData != nil else {
            throw colderError("汽水 pc 请求构造失败（\(path)）")
        }
        var headers: [String: String] = [
            "user-agent": "LunaPC/3.3.0(359450208)",
            "referer": "https://www.qishui.com/",
            "origin": "https://www.qishui.com",
            "accept": "application/json",
            "x-luna-background-type": "foreground",
            "x-luna-platform": "windows",
            "x-luna-app-name": "luna_pc",
        ]
        if body != nil { headers["content-type"] = "application/json" }
        if hasWebSession { headers["cookie"] = webCookie }
        // ticket guard 一并带上：apply_free_vip/广告是安卓 App 接口，
        // 官方 App 靠 passport 会话，colder 的 OAuth ticket 可能被认；
        // 网页 cookie 缺失时不再本地拦截，先打了再按回包判定。
        if let cred = session {
            if let guardH = try? guardHeaders(credential: cred, path: path) {
                for (k, v) in guardH { headers[k] = v }
            }
        }
        AppLog.debug("汽水", "pc \(method) \(path) 网页cookie=\(hasWebSession ? "有(长度\(webCookie.count))" : "无")")
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers,
                                                      method: method, body: bodyData, timeout: 25)
        guard let obj = ColderHTTP.jsonObject(data) else {
            let ctype = resp.value(forHTTPHeaderField: "Content-Type") ?? "无"
            let head = String(data: data.prefix(256), encoding: .utf8) ?? ""
            let isHTML = ctype.lowercased().contains("text/html")
                || head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
            AppLog.warn("汽水", "pc \(path) 回包无法解析 http=\(resp.statusCode) 字节=\(data.count) 类型=\(ctype) 网页cookie=\(hasWebSession ? "有" : "无") HTML=\(isHTML)")
            if isHTML {
                throw colderError("汽水需网页登录（pc \(path) 回 HTML 登录页，网页 cookie 缺失或已失效），请点「网页登录汽水」补全登录，登录后会自动重试",
                                  code: Self.webLoginRequiredCode)
            }
            throw colderError("汽水 pc 返回无法解析（\(path) http=\(resp.statusCode)）")
        }
        let code = cdInt(obj, "status_code")
        AppLog.info("汽水", "pc \(method) \(path) http=\(resp.statusCode) status_code=\(code) 键=\(obj.keys.sorted().joined(separator: ",")) data键=\(cdDict(obj, "data").keys.sorted().joined(separator: ",")) 网页cookie=\(hasWebSession ? "有" : "无")")
        guard resp.statusCode == 200, code == 0 else {
            // 1000016 = pc 路无/失效网页 cookie（真机无 cookie
            // 新建/删除恒回此码）：如实报需网页登录，不当普通失败。
            if code == 1000016 || code == 1000003 {
                throw colderError("汽水需网页登录（pc \(path) status_code=1000016，网页 cookie 缺失或已失效），请点「网页登录汽水」补全登录，登录后会自动重试",
                                  code: Self.webLoginRequiredCode)
            }
            throw colderError("汽水 pc 失败（\(path) http=\(resp.statusCode) status_code=\(code)）")
        }
        return obj
    }

    /// 安卓 App 接口（commerce/advert）：实测带 pc 参数
    /// （aid=386088&app_name=luna_pc&device_platform=windows）回
    /// http=403 空包，裸请求回正常 JSON（未登录 status_code=1000003）。
    /// 先 cookie-only，官方回未登录且有 ticket 时再带按真实路径
    /// 签名的 ticket-guard 重试一次；日志记每路 http/status_code。
    private func qishuiApp(path: String, method: String = "POST",
                           query: [(String, String)] = [],
                           body: [String: Any]? = [:]) async throws -> [String: Any] {
        noteWebSessionChange()
        var comps = URLComponents(string: "https://api.qishui.com" + path)
        if !query.isEmpty { comps?.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = comps?.url else { throw colderError("汽水 app 请求构造失败（\(path)）") }
        let bodyData = body.flatMap { ColderHTTP.jsonData($0) }
        for attempt in 0...1 {
            var headers: [String: String] = ["accept": "application/json",
                                             "user-agent": "com.luna.music/22.1.0"]
            if body != nil { headers["content-type"] = "application/json" }
            if hasWebSession { headers["cookie"] = webCookie }
            if attempt == 1, let cred = session,
               let guardH = try? guardHeaders(credential: cred, path: path, signPath: path) {
                for (k, v) in guardH { headers[k] = v }
            }
            let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers,
                                                          method: method, body: bodyData, timeout: 25)
            guard let obj = ColderHTTP.jsonObject(data) else {
                AppLog.warn("汽水", "app \(method) \(path) 第\(attempt + 1)路回包无法解析 http=\(resp.statusCode) 字节=\(data.count)")
                throw colderError("汽水 app 返回无法解析（\(path) http=\(resp.statusCode)）")
            }
            let code = cdInt(obj, "status_code")
            let msg = cdStr(cdDict(obj, "status_info"), "status_msg")
            AppLog.info("汽水", "app \(method) \(path) 第\(attempt + 1)路 http=\(resp.statusCode) status_code=\(code) msg=\(msg) 键=\(obj.keys.sorted().joined(separator: ","))")
            if code == 0 { return obj }
            if (code == 1000003 || code == 1000016 || code == 1000006) && attempt == 0 && session != nil {
                continue
            }
            if code == 1000003 || code == 1000016 || code == 1000006 {
                throw colderError("汽水需网页登录（app \(path) status_code=\(code) \(msg)），请点「网页登录汽水」补全登录，登录后会自动重试",
                                  code: Self.webLoginRequiredCode)
            }
            throw colderError("汽水 app 失败（\(path) http=\(resp.statusCode) status_code=\(code) \(msg)）")
        }
        throw colderError("汽水 app 失败（\(path)）")
    }

    /// 歌单写操作（新建/删除/加歌）统一走法，真机日志定版：
    /// - 有网页 cookie：pc 路是已知通路，先走 pc，只打一次；
    ///   pc 报需网页登录（1000016）即停，不再打 platform。
    /// - 无网页 cookie：platform 只试一次（带斜杠正路），回 HTML
    ///   即识别为需网页登录立刻停；不再试无斜杠变体、不再打
    ///   无 cookie 恒回 1000016 的 pc 路（旧版三路全打、错报
    ///   「无法解析」刷屏）。platform 若哪天认 ticket，一次就通。
    private func playlistWrite(action: String, platformPath: String,
                               platformBody: [String: Any],
                               pcPath: String, pcBody: [String: Any]) async throws {
        if hasWebSession {
            do {
                _ = try await qishuiPC(path: pcPath, body: pcBody)
                AppLog.info("歌单", "汽水\(action) pc 路成功")
                return
            } catch {
                if Self.isCancelled(error) { throw error }
                AppLog.warn("歌单", "汽水\(action) pc 路失败：\(error.localizedDescription)")
                if Self.isWebLoginRequired(error) || Self.isAuthExpired(error) {
                    throw error
                }
                // pc 非登录类失败：落到 platform 一次兜底。
            }
        }
        do {
            let data = try await platform(path: platformPath, body: platformBody)
            AppLog.info("歌单", "汽水\(action) \(platformPath) 成功 键=\(data.keys.sorted().joined(separator: ","))")
        } catch {
            if Self.isCancelled(error) { throw error }
            AppLog.warn("歌单", "汽水\(action) \(platformPath) 失败：\(error.localizedDescription)")
            if Self.isWebLoginRequired(error) {
                throw colderError("汽水\(action)失败：需网页登录（\(hasWebSession ? "网页 cookie 已失效或 pc 路未认" : "当前只有 ticket 登录态、pc 路无网页 cookie")，platform 回 HTML 登录页），请点「网页登录汽水」补全登录，登录后会自动重试",
                                  code: Self.webLoginRequiredCode)
            }
            throw colderError("汽水\(action)失败：\(error.localizedDescription)")
        }
    }

    func createPlaylist(name: String) async throws {
        try await playlistWrite(
            action: "新建歌单《\(name)》",
            platformPath: "/me/playlist/create/",
            platformBody: ["name": name, "is_private": false],
            pcPath: "/luna/pc/me/playlist",
            pcBody: ["name": name, "is_private": false])
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        try await playlistWrite(
            action: "删除歌单《\(playlist.name)》",
            platformPath: "/me/playlist/delete/",
            platformBody: ["playlist_ids": [playlist.sid]],
            pcPath: "/luna/pc/me/playlist/delete",
            pcBody: ["playlist_ids": [playlist.sid]])
    }

    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        try await playlistWrite(
            action: "加入歌单《\(playlist.name)》",
            platformPath: "/me/playlist/add_media/",
            platformBody: ["playlist_id": playlist.sid, "media_ids": [track.sid], "media_type": 1],
            pcPath: "/luna/pc/me/playlist/add_media",
            pcBody: ["playlist_id": playlist.sid, "media_ids": [track.sid]])
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let searchId = UUID().uuidString
        let body: [String: Any] = [
            "q": q, "cursor": String(page * 20), "search_id": searchId, "from_search_id": searchId,
            "search_method": "input", "search_type": "track", "search_scene": "normal",
            "scene_name": "search", "ab_param": "", "last_viewed_media": [:] as [String: Any],
        ]
        // 上游软失败（err_no==0 但缺 result_groups）时换新 _timestamp/_nonce 重试一次。
        for attempt in 1...2 {
            let data = try await platform(path: "/search/", body: body)
            if let groups = data["result_groups"] as? [[String: Any]] {
                let group = groups.first { cdStr($0, "id") == "tracks" } ?? groups.first ?? [:]
                let rows = (group["data"] as? [[String: Any]]) ?? []
                let tracks = rows.compactMap { ($0["entity"] as? [String: Any])?["track"] as? [String: Any] }
                    .compactMap { qishuiTrack($0) }
                AppLog.info("搜索", "汽水《\(q)》第\(page + 1)页 \(tracks.count) 首 cursor=\(page * 20) 组键=\(group.keys.sorted().joined(separator: ","))")
                return tracks
            }
            if attempt == 1 { try? await Task.sleep(nanoseconds: 500_000_000) }
        }
        throw colderError("汽水搜索暂不可用")
    }

    // MARK: 取链

    private func songDetail(id: String) async throws -> [String: Any] {
        let data = try await platform(path: "/media/mget/", body: [
            "media_list": [["id": id, "type": "track"]], "card_context": [:] as [String: Any],
        ])
        guard let list = data["media_list"] as? [[String: Any]] else {
            AppLog.warn("取链-汽水", "mget 回包缺 media_list")
            throw colderError("汽水歌曲详情缺 media_list")
        }
        for item in list {
            let mid = String(cdInt(item, "media_id"))
            let tid = cdStr(cdDict(cdDict(item, "track_entity"), "base_info"), "id")
            guard mid == id || tid == id else { continue }
            guard let track = item["track_entity"] as? [String: Any] else {
                throw colderError("汽水歌曲不可播")
            }
            // mget 拿到 player_info 时刷新缓存（登录态回落取链后，
            // 下次先走新缓存；游客态 mget 没有，不动旧缓存）。
            let hasPlayer = (track["player_info"] as? [String: Any])?.isEmpty == false
            AppLog.debug("取链-汽水", "mget 命中歌曲 media_list条数=\(list.count) 带player_info=\(hasPlayer) 已登录=\(isLoggedIn)")
            if let player = track["player_info"] as? [String: Any], !player.isEmpty {
                Self.cachePlayerInfo(player, for: id)
            }
            return track
        }
        AppLog.warn("取链-汽水", "mget media_list 无匹配歌曲 条数=\(list.count)")
        throw colderError("汽水未找到该歌曲")
    }

    private func resolveAudio(track: [String: Any], requested req: String) async throws -> StreamInfo {
        guard let player = track["player_info"] as? [String: Any] else {
            AppLog.warn("取链-汽水", "resolveAudio 无 player_info track键=\(track.keys.sorted().joined(separator: ",")) 已登录=\(isLoggedIn)")
            throw colderError("汽水无播放信息")
        }
        AppLog.debug("取链-汽水", "resolveAudio 请求档位=\(req) player_info键=\(player.keys.sorted().joined(separator: ","))")
        let levels: [String: String] = ["medium": "standard", "higher": "high", "highest": "high",
                                         "lossless": "lossless", "hi_res": "hires"]
        func rank(_ q: String) -> Int { ["standard", "high", "lossless", "hires"].firstIndex(of: q) ?? -1 }
        func encrypted(_ item: [String: Any]) -> Bool {
            let ei = cdDict(item, "encrypt_info")
            return (ei["encrypt"] as? NSNumber)?.boolValue == true
                || (ei["spade_a"] as? NSNumber)?.boolValue == true
                || item["PlayAuth"] != nil || cdInt(item, "Encrypt") != 0
        }
        for variant in ["full", "preview"] {
            guard let info = (player[variant] as? [String: Any])?["video_model_info"] as? [String: Any] else { continue }
            var candidates: [(url: String, quality: String, bitrate: Int)] = []
            var skipped = false
            func add(_ raw: String?, quality: String, bitrate: Int) {
                guard let raw = raw, let url = Self.qsMediaURL(raw) else { skipped = true; return }
                candidates.append((url, levels[quality] ?? "standard", bitrate))
            }
            if let modelRaw = info["video_model"] {
                let model: [String: Any]?
                if let s = modelRaw as? String { model = ColderHTTP.jsonObject(Data(s.utf8)) }
                else { model = modelRaw as? [String: Any] }
                guard let m = model else { throw colderError("汽水播放模型无效") }
                for item in (m["video_list"] as? [[String: Any]]) ?? [] {
                    if encrypted(item) || cdStr(item, "main_url").isEmpty { continue }
                    let meta = cdDict(item, "video_meta")
                    add(cdStr(item, "main_url"), quality: cdStr(meta, "quality"), bitrate: cdInt(meta, "bitrate"))
                }
            }
            if candidates.isEmpty, let playInfo = info["url_player_info"] as? String, let url = Self.qsMediaURL(playInfo) {
                let data = try await qsFetch(url: URL(string: url)!, headers: ["user-agent": Self.qsUA])
                guard let obj = ColderHTTP.jsonObject(data) else { throw colderError("汽水 PlayInfoList 缺失") }
                let list = (((obj["Result"] as? [String: Any])?["Data"] as? [String: Any])?["PlayInfoList"] as? [[String: Any]])
                    ?? ((obj["data"] as? [String: Any])?["PlayInfoList"] as? [[String: Any]])
                    ?? (obj["PlayInfoList"] as? [[String: Any]])
                guard let list = list else { throw colderError("汽水 PlayInfoList 缺失") }
                for item in list {
                    if encrypted(item) || cdStr(item, "MainPlayUrl").isEmpty { continue }
                    add(cdStr(item, "MainPlayUrl"), quality: cdStr(item, "Quality"), bitrate: cdInt(item, "Bitrate"))
                }
            } else if candidates.isEmpty, info["url_player_info"] != nil { skipped = true }
            AppLog.debug("取链-汽水", "variant=\(variant) 候选数=\(candidates.count) 有地址被白名单/校验跳过=\(skipped)")
            if candidates.isEmpty {
                if skipped {
                    AppLog.warn("取链-汽水", "variant=\(variant) 候选全被跳过（地址不在白名单内）")
                    throw colderError("汽水媒体地址不在白名单内")
                }
                continue
            }
            let allowed = candidates.filter { rank($0.quality) <= rank(req) }
            let chosen = (allowed.isEmpty ? candidates : allowed).sorted {
                rank($0.quality) != rank($1.quality) ? rank($0.quality) > rank($1.quality) : $0.bitrate > $1.bitrate
            }[0]
            if variant == "preview" {
                // 仅试听可用时抛错，不把试听当正片交出去。
                AppLog.warn("取链-汽水", "仅 preview 试听可用（候选数=\(candidates.count)），抛错不交试听")
                throw colderError("汽水仅提供试听（登录失效或需会员，请确认登录）")
            }
            AppLog.info("取链-汽水", "取链成功 variant=\(variant) 档位=\(chosen.quality) bitrate=\(chosen.bitrate) 地址=\(AppLog.safeURLString(chosen.url)) 长度=\(chosen.url.count)")
            return StreamInfo(url: URL(string: chosen.url)!, quality: chosen.quality, fromLX: false)
        }
        AppLog.warn("取链-汽水", "full/preview 均无可用未加密候选")
        throw colderError("汽水只返回了加密音频，无法播放")
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        AppLog.info("取链-汽水", "开始取链 《\(track.title)》-\(track.artist) sid长度=\(track.sid.count) 请求档位=\(track.quality ?? "未指定") 已登录=\(isLoggedIn) player_info缓存命中=\(Self.cachedPlayerInfo(for: track.sid) != nil)")
        let req: String
        switch track.quality?.lowercased() {
        case "flac", "lossless", "hires": req = "lossless"
        case "320k", "high": req = "high"
        default: req = "lossless" // 请求 lossless 即取最佳可用档（rank ≤ 请求档的最高档）
        }
        // 先查 player_info 缓存（游客态只有这条路）；缓存里的签名 URL
        // 失效或仅试听/全加密时回落 mget（登录态 mget 应有 player_info，
        // 拿到新的会刷新缓存）。不删旧缓存：游客态 mget 给不出新的，
        // 删了重试就再没机会；登录态回落成功时 songDetail 已覆盖。
        if let cached = Self.cachedPlayerInfo(for: track.sid) {
            do {
                let info = try await resolveAudio(track: ["player_info": cached], requested: req)
                AppLog.info("取链-汽水", "缓存 player_info 取链成功 档位=\(info.quality)")
                return info
            } catch let cacheError {
                AppLog.warn("取链-汽水", "缓存 player_info 取链失败：\(AppLog.scrub(cacheError.localizedDescription))，回落 mget")
                do {
                    let detail = try await songDetail(id: track.sid)
                    let info = try await resolveAudio(track: detail, requested: req)
                    AppLog.info("取链-汽水", "mget 回落取链成功 档位=\(info.quality)")
                    return info
                } catch {
                    AppLog.error("取链-汽水", "缓存与 mget 两路均失败 缓存错=\(AppLog.scrub(cacheError.localizedDescription)) mget错=\(AppLog.scrub(error.localizedDescription))")
                    // 两路都失败：缓存是确定性结论（仅试听/全加密/地址
                    // 不在白名单）时报缓存的错，保住「仅试听」语义；
                    // 其余（签名 URL 失效等）报 mget 的错。
                    let msg = cacheError.localizedDescription
                    if msg.contains("仅提供试听") || msg.contains("只返回了加密")
                        || msg.contains("不在白名单") {
                        throw cacheError
                    }
                    throw error
                }
            }
        }
        AppLog.debug("取链-汽水", "无 player_info 缓存，直接 mget 取链")
        do {
            let detail = try await songDetail(id: track.sid)
            let info = try await resolveAudio(track: detail, requested: req)
            AppLog.info("取链-汽水", "mget 取链成功 档位=\(info.quality)")
            return info
        } catch {
            AppLog.error("取链-汽水", "mget 取链失败 《\(track.title)》-\(track.artist)：\(AppLog.scrub(error.localizedDescription))")
            throw error
        }
    }

    // MARK: 歌词

    func lyrics(for track: Track) async throws -> [LyricLine] {
        do {
            let detail = try await songDetail(id: track.sid)
            let display = cdDict(detail, "display_info")
            let lyricInfo = cdDict(display, "lyric_info")
            let entity = cdDict(lyricInfo, "lyric_entity")
            let content = cdStr(entity, "content")
            guard !content.isEmpty else { return [] }
            // KRC 形 [数字,数字] 开头时转行级 LRC，否则当 LRC 直读。
            if content.hasPrefix("[") {
                let head = content.prefix(32)
                if head.range(of: #"^\[\d+,\d+\]"#, options: .regularExpression) != nil {
                    let lines = parseKRC(content)
                    AppLog.info("歌词", "汽水官方逐字 \(lines.count) 行")
                    return lines.isEmpty ? parseLRC(krcToLrc(content)) : lines
                }
            }
            return parseLRC(content)
        } catch {
            return []
        }
    }

    // MARK: 歌单（端点见 Lizi Qishui.swift userPlaylists/playlistPage，
    // 只学流程）

    /// 推荐歌单：Lizi 汽水只有按关键词搜歌单（/search/ search_type
    /// playlist），没有推荐歌单端点；不拿热门词搜索冒充推荐，直接回空。
    func recommendedPlaylists() async throws -> [Playlist] {
        []
    }

    /// 汽水歌单行归一化：base_info 的 id/name/track_count/creator_name，
    /// display_info 的 cover_url/cover 走 qsPickCover 拼图；
    /// ownerId 读 base_info 的 owner/creator 字段（详情要 owner_id，
    /// 读不到留空，详情接口对自建/喜欢歌单可空）。
    private func qishuiPlaylist(_ raw: [String: Any]) -> Playlist? {
        // 真机全是「未命名歌单」无封面：行结构与假设不一致。
        // 递归找带 id 的 base_info（行可能多包一层 playlist/item/entity），
        // 歌单名/封面多字段兜底，键名记日志定位真实结构。
        guard let (playlist, base) = Self.findPlaylistBase(raw) else { return nil }
        let id = cdStrOrNum(base, "id")
        guard !id.isEmpty else { return nil }
        let display = cdDict(playlist, "display_info")
        var cover = ""
        // 真机 display_info 键：url_cover 才是封面对象（2026-12-13 日志
        // display键含 url_cover，旧代码没读它，4 个歌单全无封面）。
        for dict in [cdDict(display, "url_cover"), cdDict(display, "cover"),
                     cdDict(display, "cover_url"),
                     cdDict(playlist, "url_cover"), cdDict(playlist, "cover"),
                     cdDict(playlist, "cover_url"),
                     cdDict(base, "url_cover"), cdDict(base, "cover"),
                     cdDict(base, "cover_url")] where !dict.isEmpty {
            cover = Self.qsPickCover(dict)
            if !cover.isEmpty { break }
        }
        if cover.isEmpty {
            cover = cdFirstStr(display, "url_cover", "cover_url_str", "pic_url", "image_url")
            if cover.isEmpty { cover = cdFirstStr(playlist, "url_cover", "cover_url_str", "pic_url", "image_url") }
        }
        var name = cdFirstStr(base, "name", "title", "playlist_name")
        if name.isEmpty { name = cdFirstStr(playlist, "name", "title", "playlist_name") }
        if name.isEmpty { name = cdFirstStr(display, "name", "title") }
        return Playlist(
            sid: id, platform: .qishui,
            name: name.isEmpty ? "未命名歌单" : name,
            coverURL: cover.hasPrefix("https://") ? URL(string: cover) : nil,
            trackCount: [cdInt(base, "track_count"), cdInt(base, "song_count"),
                         cdInt(cdDict(playlist, "resource_cnt"), "track_count"),
                         cdInt(cdDict(playlist, "stats"), "track_count")].first { $0 != 0 } ?? 0,
            creator: cdFirstStr(base, "creator_name", "owner_name", "nickname"),
            ownerId: cdFirstStr(base, "owner_id", "creator_id", "user_id"),
            qishuiType: cdInt(base, "type")
        )
    }

    /// 递归找歌单对象：含 base_info.id 的字典即歌单本体。
    private static func findPlaylistBase(_ raw: [String: Any], depth: Int = 0) -> ([String: Any], [String: Any])? {
        let base = cdDict(raw, "base_info")
        if !cdStrOrNum(base, "id").isEmpty { return (raw, base) }
        guard depth < 4 else { return nil }
        for key in ["playlist", "item", "entity", "collection", "data", "info"] {
            let child = cdDict(raw, key)
            if !child.isEmpty, let found = findPlaylistBase(child, depth: depth + 1) {
                return found
            }
        }
        for value in raw.values {
            if let child = value as? [String: Any],
               let found = findPlaylistBase(child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    /// 从回包里找歌单行：常见键 + 递归找含 base_info.id 的对象
    /// （收藏回包层级各异，抖音收藏行可能多包一层）。
    private static func playlistRows(_ data: [String: Any]) -> [[String: Any]] {
        for key in ["playlists", "playlist_list", "mixed_collections",
                    "collections", "items", "entities", "list"] {
            let rows = cdArr(data, key)
            if !rows.isEmpty { return rows }
        }
        var out: [[String: Any]] = []
        func walk(_ v: Any, _ depth: Int) {
            guard depth < 5 else { return }
            if let d = v as? [String: Any] {
                if findPlaylistBase(d) != nil { out.append(d); return }
                for child in d.values { walk(child, depth + 1) }
            } else if let a = v as? [Any] {
                for child in a { walk(child, depth + 1) }
            }
        }
        walk(data, 0)
        return out
    }

    /// 我的歌单：platform /me/playlist/（自建）+ /me/collection/mixed/
    /// （收藏，item_types ["playlist"]），count 100 + cursor 翻页
    /// （has_more/next_cursor），两路各自兜底、按 id 去重。
    /// 未登录回空。
    func myPlaylists() async throws -> [Playlist] {
        noteWebSessionChange()
        guard isLoggedIn || hasWebSession else { return [] }
        var playlists: [Playlist] = []
        var seen = Set<String>()
        // 自建 + 收藏（含抖音收藏歌单）：mixed 收藏多路试，item_types
        // 只给 playlist 拿不到时再试不带类型/全类型，行结构递归找。
        // 只走实测通的两路（自建 /me/playlist/ + 收藏 mixed）；
        // 猜测的 /me/collection/playlist/、/me/favorite/playlist/
        // 真机恒回无法解析（v1.0.37 日志），删掉不再打死路。
        for path in ["/me/playlist/", "/me/collection/mixed/"] {
            var cursor = ""
            for _ in 0..<20 {
                do {
                    var data = try await platform(path: path, body: [
                        "count": 100, "cursor": cursor, "item_types": ["playlist"],
                    ])
                    var rows = Self.playlistRows(data)
                    if rows.isEmpty && path != "/me/playlist/" && cursor.isEmpty {
                        // 抖音收藏可能不在 playlist 类型下：不带类型再试。
                        if let d2 = try? await platform(path: path, body: [
                            "count": 100, "cursor": cursor]) {
                            let r2 = Self.playlistRows(d2)
                            AppLog.info("歌单", "汽水收藏 \(path) 不带类型行数=\(r2.count) 数据键=\(d2.keys.sorted().joined(separator: ","))")
                            if !r2.isEmpty { data = d2; rows = r2 }
                        }
                    }
                    AppLog.info("歌单", "汽水我的歌单 \(path) 数据键=\(data.keys.sorted().joined(separator: ",")) 行数=\(rows.count)")
                    if let first = rows.first {
                        let found = Self.findPlaylistBase(first)
                        AppLog.info("歌单", "汽水我的歌单 \(path) 行数=\(rows.count) 行键=\(first.keys.sorted().joined(separator: ",")) 歌单键=\(found?.0.keys.sorted().joined(separator: ",") ?? "无") base键=\(found?.1.keys.sorted().joined(separator: ",") ?? "无") display键=\(found.map { cdDict($0.0, "display_info").keys.sorted().joined(separator: ",") } ?? "无")")
                    }
                    for row in rows {
                        if let p = qishuiPlaylist(row), !seen.contains(p.sid) {
                            seen.insert(p.sid)
                            playlists.append(p)
                        }
                    }
                    let hasMore = (data["has_more"] as? NSNumber)?.boolValue == true
                    let next = cdStr(data, "next_cursor")
                    guard hasMore, !next.isEmpty, next != cursor, !rows.isEmpty else { break }
                    cursor = next
                } catch {
                    if Self.isCancelled(error) {
                        AppLog.debug("歌单", "汽水我的歌单 \(path) 已取消，不报失败")
                        return playlists
                    }
                    AppLog.warn("歌单", "汽水我的歌单 \(path) 失败：\(error.localizedDescription) 登录态=ticket\(isLoggedIn ? "有" : "无")/网页cookie\(hasWebSession ? "有" : "无")")
                    break
                }
            }
        }
        // 无封面歌单拿第一首封面补头像，不留占位；详情拉不到的
        // 会话内记负缓存，不每次刷新都四组合重打（v1.0.37 日志
        // 同一张单每次刷新都报四遍记录不存在）。
        for i in playlists.indices where playlists[i].coverURL == nil {
            if Task.isCancelled { break }
            if coverFillFailed.contains(playlists[i].sid) { continue }
            let tracks = (try? await playlistTracks(playlists[i])) ?? []
            if tracks.isEmpty { coverFillFailed.insert(playlists[i].sid) }
            if let cover = tracks.first?.coverURL {
                playlists[i].coverURL = cover
                AppLog.info("歌单", "汽水歌单《\(playlists[i].name)》无封面，已用首曲封面补")
            }
        }
        AppLog.info("歌单", "汽水我的歌单解析 \(playlists.count) 个，未命名 \(playlists.filter { $0.name == "未命名歌单" }.count) 个，无封面 \(playlists.filter { $0.coverURL == nil }.count) 个")
        return playlists
    }

    /// 歌单歌曲：规范组合只打一次——「我喜欢」type=1+空 owner，
    /// 其余 type=null+owner_id（Lizi playlistPage/likedSongs 同款）。
    /// 旧版四组合 client_token + 两组合 ticket + pc 共七打，真机
    /// 全回记录不存在 28001035 / 登录失效 28001003（ticket 详情
    /// 不认、自建私有歌单 client_token 看不见），纯刷屏。现：
    /// 规范组合失败/回空且有网页 cookie 时 pc 详情试一次；无网页
    /// cookie 直接如实报错（自建/私有需网页登录），只报一次。
    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        noteWebSessionChange()
        guard !playlist.sid.isEmpty else { return [] }
        ColderLoadErrors.clear(platform: .qishui, kind: .playlistTracks)
        let (type, owner): (Int?, String) = playlist.qishuiType == 1
            ? (1, "") : (nil, playlist.ownerId)
        let result = await qishuiPlaylistTracks(playlist, type: type, ownerId: owner)
        if !result.tracks.isEmpty { return result.tracks }
        if let error = result.error {
            if Self.isCancelled(error) { throw error }
            // 登录失效/需网页登录：停，不换组合、不打 pc 假重试
            // （pc 无 cookie 恒 1000005/1000016）。
            if Self.isAuthExpired(error) || Self.isWebLoginRequired(error) {
                throw error
            }
            let notExist = error.localizedDescription.contains("28001035")
            if hasWebSession {
                let pc = await qishuiPlaylistTracksPC(playlist)
                if !pc.tracks.isEmpty { return pc.tracks }
                if pc.needsWebLogin {
                    let text = "汽水歌单详情需网页登录（pc 详情 status_code=1000016，网页 cookie 已失效），请点「网页登录汽水」补全登录，登录后会自动重试"
                    AppLog.warn("歌单", "\(text) sid长度=\(playlist.sid.count) type=\(playlist.qishuiType)")
                    ColderLoadErrors.record(text, platform: .qishui, kind: .playlistTracks)
                    throw colderError(text, code: Self.webLoginRequiredCode)
                }
                let text = notExist
                    ? "汽水歌单详情记录不存在（业务码 28001035），网页登录态也拉不到，歌单可能已删除或不公开"
                    : "汽水歌单详情失败：\(error.localizedDescription)"
                AppLog.warn("歌单", "\(text) sid长度=\(playlist.sid.count) type=\(playlist.qishuiType)")
                ColderLoadErrors.record(text, platform: .qishui, kind: .playlistTracks)
                throw colderError(text)
            }
            let text = notExist
                ? "汽水歌单详情记录不存在（业务码 28001035）：自建/私有歌单需网页登录，请点「网页登录汽水」补全登录，登录后会自动重试；公开歌单则可能已删除"
                : "汽水歌单详情失败：\(error.localizedDescription)"
            AppLog.warn("歌单", "\(text) sid长度=\(playlist.sid.count) type=\(playlist.qishuiType) owner长度=\(playlist.ownerId.count)")
            ColderLoadErrors.record(text, platform: .qishui, kind: .playlistTracks)
            // 带专用码，界面据此弹补登录入口并在登录后自动重试，
            // 不再只显示一句让用户去「我」页找入口的文案。
            throw colderError(text, code: notExist ? Self.webLoginRequiredCode : 2)
        }
        // 接口成功但回空：标称有歌且有网页 cookie 时 pc 试一次，
        // 否则就是空歌单，如实回空不报错。
        if playlist.trackCount > 0, hasWebSession {
            let pc = await qishuiPlaylistTracksPC(playlist)
            if !pc.tracks.isEmpty { return pc.tracks }
            if pc.needsWebLogin {
                let text = "汽水歌单详情需网页登录（pc 详情 status_code=1000016，网页 cookie 已失效），请点「网页登录汽水」补全登录，登录后会自动重试"
                ColderLoadErrors.record(text, platform: .qishui, kind: .playlistTracks)
                throw colderError(text, code: Self.webLoginRequiredCode)
            }
        }
        return []
    }

    private func qishuiPlaylistTracks(_ playlist: Playlist, type: Int?, ownerId: String)
        async -> (tracks: [Track], error: Error?) {
        var tracks: [Track] = []
        var seen = Set<String>()
        var cursor = "0"
        for page in 0..<20 {
            do {
                let data = try await platform(path: "/playlist/detail/", body: [
                    "playlist_id": playlist.sid, "owner_id": ownerId,
                    "count": 100, "cursor": cursor,
                    "type": type.map { $0 as Any } ?? NSNull(),
                ])
                var rows = cdArr(data, "media_entities")
                if rows.isEmpty { rows = cdArr(data, "media_list") }
                if rows.isEmpty { rows = cdArr(data, "tracks") }
                var parsed = 0
                for row in rows {
                    // 歌单曲目不强制封面：media_entities 可能不带 cover，
                    // 旧 qishuiTrack 封面校验会把整单歌全丢（真机没歌曲）。
                    if let track = qishuiTrack(row, requireCover: false), !seen.contains(track.id) {
                        seen.insert(track.id)
                        tracks.append(track); parsed += 1
                    }
                }
                AppLog.info("歌单", "汽水歌单详情 type=\(type.map(String.init) ?? "null") owner长度=\(ownerId.count) 页=\(page) 数据键=\(data.keys.sorted().joined(separator: ",")) 行数=\(rows.count) 解析=\(parsed) 累计=\(tracks.count) has_more=\((data["has_more"] as? NSNumber)?.boolValue == true)")
                let hasMore = (data["has_more"] as? NSNumber)?.boolValue == true
                let next = cdStr(data, "next_cursor")
                guard hasMore, !next.isEmpty, next != cursor, !rows.isEmpty else { break }
                cursor = next
            } catch {
                if Self.isCancelled(error) {
                    AppLog.debug("歌单", "汽水歌单详情已取消，不报失败")
                } else if tracks.isEmpty {
                    AppLog.warn("歌单", "汽水歌单详情失败 type=\(type.map(String.init) ?? "null") owner长度=\(ownerId.count) 页=\(page) 错误=\(error.localizedDescription)")
                } else {
                    AppLog.warn("歌单", "汽水歌单详情第\(page + 1)页失败，保留已取 \(tracks.count) 首：\(error.localizedDescription)")
                }
                return (tracks, tracks.isEmpty ? error : nil)
            }
        }
        return (tracks, nil)
    }

    /// pc 歌单详情：走 qishuiPCGet（api.qishui.com + 网页 cookie）。
    /// needsWebLogin 单独回给调用方：cookie 失效（1000016/HTML）
    /// 不能被吞成「空歌单」，界面要据此弹补登录并自动重试。
    private func qishuiPlaylistTracksPC(_ playlist: Playlist)
        async -> (tracks: [Track], needsWebLogin: Bool) {
        // 无网页 cookie pc 详情恒回 status_code=1000005 空包，
        // 不打死路（调用方已按需网页登录如实报错）。
        guard hasWebSession else { return ([], true) }
        var tracks: [Track] = []
        var seen = Set<String>()
        var cursor = ""
        for page in 0..<20 {
            do {
                let d = try await qishuiPCGet(path: "/luna/pc/playlist/detail", query: [
                    ("playlist_id", playlist.sid), ("count", "50"), ("cursor", cursor),
                ])
                var rows = cdArr(d, "media_resources")
                if rows.isEmpty { rows = cdArr(d, "media_entities") }
                if rows.isEmpty { rows = cdArr(d, "media_list") }
                if rows.isEmpty { rows = cdArr(d, "tracks") }
                if rows.isEmpty { rows = cdArr(cdDict(d, "playlist"), "media_entities") }
                if rows.isEmpty { rows = cdArr(cdDict(d, "playlist"), "media_resources") }
                var parsed = 0
                for row in rows {
                    if let t = qishuiTrack(row, requireCover: false), !seen.contains(t.id) {
                        seen.insert(t.id); tracks.append(t); parsed += 1
                    }
                }
                AppLog.info("歌单", "汽水 pc 详情 页=\(page) data键=\(d.keys.sorted().joined(separator: ",")) 行数=\(rows.count) 解析=\(parsed) 累计=\(tracks.count)")
                let hasMore = (d["has_more"] as? NSNumber)?.boolValue == true
                let next = cdStr(d, "next_cursor")
                guard hasMore, !next.isEmpty, next != cursor, !rows.isEmpty else { break }
                cursor = next
            } catch {
                if Self.isCancelled(error) {
                    AppLog.debug("歌单", "汽水 pc 详情已取消，不报失败")
                } else {
                    AppLog.warn("歌单", "汽水 pc 详情失败 页=\(page)：\(error.localizedDescription)")
                }
                return (tracks, Self.isWebLoginRequired(error))
            }
        }
        return (tracks, false)
    }
}

// MARK: - 排行榜（/luna/pc/charts 是详情前缀、须带榜单 ID，
// 没有目录接口；旧版拿它当目录恒失败。目录改内置 4 榜不发请求，
// cover 留 nil 靠第一名专辑图补；详情解析 chart.track_ranks。
// 榜单不弹网页登录：目录不发请求，详情失败如实报错。）
extension QishuiAPIService {
    func chartBoards() async throws -> [ChartBoard] {
        let boards = [
            ChartBoard(sid: "7036274230471712007", platform: .qishui, name: "热歌榜", coverURL: nil),
            ChartBoard(sid: "7060812597884869927", platform: .qishui, name: "新歌榜", coverURL: nil),
            ChartBoard(sid: "7061475546400005410", platform: .qishui, name: "欧美榜", coverURL: nil),
            ChartBoard(sid: "7415959718721494311", platform: .qishui, name: "音乐人歌曲榜", coverURL: nil),
        ]
        AppLog.info("排行榜", "汽水榜单目录 内置\(boards.count)榜（无目录接口，不发请求）")
        return boards
    }

    func chartTracks(id: String) async throws -> [Track] {
        let d = try await qishuiPCGet(path: "/luna/pc/charts/\(id)")
        AppLog.info("排行榜", "汽水 chart \(id) 键=\(d.keys.sorted().joined(separator: ",")) chart键=\(cdDict(d, "chart").keys.sorted().joined(separator: ",")) 网页cookie=\(hasWebSession ? "有" : "无")")
        var rows = cdArr(cdDict(d, "chart"), "track_ranks")
        if rows.isEmpty { rows = cdArr(d, "track_ranks") }
        if rows.isEmpty {
            for key in ["tracks", "track_list", "media_resources", "media_entities",
                        "media_list", "list", "items", "songs"] {
                rows = cdArr(d, key)
                if !rows.isEmpty { break }
            }
        }
        // track_ranks 每行 qishuiTrack（行内 track/track_entity
        // 由它解包）；榜内不强制封面，文字先上屏。
        let tracks = rows.compactMap { qishuiTrack($0, requireCover: false) }
        AppLog.info("排行榜", "汽水榜单 \(id) 歌曲 \(tracks.count) 首 行数=\(rows.count) 带封面=\(tracks.filter { $0.coverURL != nil }.count)\(rows.first.map { " 行键=" + $0.keys.sorted().joined(separator: ",") } ?? "")")
        if tracks.isEmpty { throw colderError("汽水榜单歌曲拉取失败（pc 接口未返回可解析歌曲，键名已记日志）") }
        return tracks
    }
}

// MARK: - 评论（汽水 luna 接口里没找到评论端点，如实说明不编）
extension QishuiAPIService {
    private static var commentCursors: [String: String] = [:]
    private var commentCursor: [String: String] {
        get { Self.commentCursors }
        set { Self.commentCursors = newValue }
    }

    func comments(for track: Track) async throws -> [SongComment] {
        try await comments(for: track, page: 0)
    }

    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        // 官方评论：GET api.qishui.com/luna/pc/comments
        // group_id=track_id group_type=0 cursor 分页 count=50。
        // 旧版拼 platform 基址三变体恒回 HTML（2026-12-19 日志），
        // 现只打 pc 正路一次、带网页 cookie；无 cookie 回
        // 1000016 → 专用码，不再三路连打刷屏。
        if page == 0 { commentCursor[track.sid] = "" }
        let cursor = commentCursor[track.sid] ?? ""
        let d = try await qishuiPCGet(path: "/luna/pc/comments", query: [
            ("group_id", track.sid), ("group_type", "0"),
            ("cursor", cursor), ("count", "50"), ("image_strategy", "2"),
        ])
        let out = Self.extractComments(d)
        if let next = d["cursor"] as? String, !next.isEmpty {
            commentCursor[track.sid] = next
        } else if let n = d["cursor"] as? NSNumber {
            commentCursor[track.sid] = n.stringValue
        }
        AppLog.info("汽水", "评论取到 \(out.count) 条 page=\(page) total=\(cdInt(d, "count")) has_more=\(cdInt(d, "has_more")) 键=\(d.keys.sorted().joined(separator: ","))")
        if out.isEmpty && page == 0 {
            throw colderError("汽水评论接口没回数据（pc 回包键名已记日志）")
        }
        return out
    }

    func postComment(for track: Track, content: String) async throws {
        guard isLoggedIn || hasWebSession else {
            throw colderError("汽水未登录，登录后才能发评论")
        }
        // 官方发表：POST api.qishui.com/luna/pc/comments/create
        // group_id/group_type=0/text（旧版拼 platform 基址恒 HTML）。
        let d = try await qishuiPC(path: "/luna/pc/comments/create", body: [
            "group_id": track.sid, "group_type": 0, "comment_type": 0,
            "text": content, "hashtags": [String](), "reply_id": "",
            "reply_to_reply_id": "", "reply_to_user_id": "",
            "text_extra": [String]()])
        AppLog.info("汽水", "发评论回包键=\(d.keys.sorted().joined(separator: ","))")
    }

    /// 汽水免费会员领取（2026-12-19 反编译汽水音乐 22.1.0 安卓包
    /// com.luna.music 找到）：RedeemApi.applyFreeVip() 无参数，
    /// POST api.qishui.com/luna/commerce/v2/apply_free_vip。
    /// 无凭证实测回 status_code=1000003「未登录」；回包
    /// apply_status：0 成功 / 1 风控 / 2 设备达上限 / 3 今日已领取 /
    /// 13 不在活动期（ApplyFreeVipStatus 枚举实证），另有 toast。
    /// 走网页 cookie 同 pc 路；这是官方每日免费会员领取，
    /// 不是广告解锁（advert/incentive 仍须官方 App 真实观看）。
    func applyFreeVip() async throws -> (status: Int, toast: String) {
        AppLog.info("自动领取", "汽水 apply_free_vip 开始 网页cookie=\(hasWebSession ? "有(长度\(webCookie.count))" : "无") ticket=\(session != nil)")
        let obj = try await qishuiApp(path: "/luna/commerce/v2/apply_free_vip", body: [:])
        let data = cdDict(obj, "data")
        let status = cdInt(obj, "apply_status") != 0 || obj["apply_status"] != nil
            ? cdInt(obj, "apply_status") : cdInt(data, "apply_status")
        let toast = cdStr(obj, "toast").isEmpty ? cdStr(data, "toast") : cdStr(obj, "toast")
        AppLog.info("自动领取", "汽水 apply_free_vip apply_status=\(status) toast=\(toast) 键=\(obj.keys.sorted().joined(separator: ",")) data键=\(data.keys.sorted().joined(separator: ","))")
        return (status, toast)
    }

    // MARK: 汽水广告解锁（Luna兜底广告真实观看，2026-12-19反编译）
    // retrieve取素材→fallback/done/info领post_done_extra→colder内
    // AVPlayer真播满launch_duration→done结算，服务端is_valid为准。
    // 穿山甲主路奖励归汽水appId，第三方接不了；不伪造观看。
    func qishuiAdMaterial() async throws -> (url: URL, seconds: Int, reqId: String, extra: String) {
        AppLog.info("自动领取", "汽水广告素材开始 网页cookie=\(hasWebSession ? "有(长度\(webCookie.count))" : "无") ticket=\(session != nil)")
        let obj = try await qishuiApp(path: "/luna/advert/incentive/retrieve", method: "GET", body: nil)
        var videoURL = ""; var seconds = 30
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                if videoURL.isEmpty, let u = d["url"] as? String, u.hasSuffix(".mp4") { videoURL = u }
                let ld = cdInt(d, "launch_duration"); if ld > 0 { seconds = ld }
                for c in d.values { walk(c) }
            } else if let a = v as? [Any] { for c in a { walk(c) } }
        }
        walk(obj)
        guard let url = URL(string: videoURL) else { throw colderError("汽水广告素材为空，稍后再试") }
        let reqId = UUID().uuidString
        let info = try await qishuiApp(path: "/luna/advert/fallback/done/info", method: "GET", query: [("req_id", reqId)], body: nil)
        let extra = cdStr(info, "post_done_extra").isEmpty ? cdStr(cdDict(info, "data"), "post_done_extra") : cdStr(info, "post_done_extra")
        AppLog.info("自动领取", "汽水广告素材 seconds=\(seconds) extra有=\(!extra.isEmpty)")
        return (url, seconds, reqId, extra)
    }

    func qishuiAdDone(reqId: String, extra: String, seconds: Int) async throws -> (valid: Bool, toast: String) {
        let obj = try await qishuiApp(path: "/luna/advert/incentive/done", body: [
            "transaction_id": reqId, "task_from": 0, "compensate": false,
            "launch_duration": seconds, "play_type": 0,
            "post_done_extra": extra, "quests_type": 0, "tasks": [Any]()])
        let data = cdDict(obj, "data")
        let valid = (obj["is_valid"] as? Bool) ?? (data["is_valid"] as? Bool) ?? false
        let toast = cdStr(obj, "toast").isEmpty ? cdStr(data, "toast") : cdStr(obj, "toast")
        AppLog.info("自动领取", "汽水广告done is_valid=\(valid) toast=\(toast) 键=\(obj.keys.sorted().joined(separator: ",")) data键=\(data.keys.sorted().joined(separator: ","))")
        return (valid, toast)
    }

    func reportListening(track: Track, seconds: Int) async throws {
        guard isLoggedIn || hasWebSession else {
            throw colderError("汽水未登录，听歌时长不上报")
        }
        // 行为上报 POST api.qishui.com/luna/pc/action 带实际收听
        // 秒数（旧版拼 platform 基址）；回包记日志核对。
        let d = try await qishuiPC(path: "/luna/pc/action", body: [
            "action": "play", "track_id": track.sid,
            "play_duration": seconds, "duration": Int(track.duration)])
        AppLog.info("汽水", "听歌时长上报 \(seconds)s 回包键=\(d.keys.sorted().joined(separator: ","))")
    }

    private static func extractComments(_ obj: Any) -> [SongComment] {
        var out: [SongComment] = []; var seen = Set<String>()
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                let content = cdFirstStr(d, "content", "text", "comment_content")
                let user = cdDict(d, "user")
                let nick = cdFirstStr(d, "nickname", "user_name", "nick").isEmpty
                    ? cdFirstStr(user, "nickname", "name") : cdFirstStr(d, "nickname", "user_name", "nick")
                if !content.isEmpty && !nick.isEmpty && seen.insert(nick + content).inserted {
                    out.append(SongComment(
                        id: cdFirstStr(d, "id", "comment_id", "cid").isEmpty
                            ? nick + content : cdFirstStr(d, "id", "comment_id", "cid"),
                        nickname: nick,
                        avatarURL: URL(string: cdFirstStr(user, "avatar_url", "avatar", "pic")),
                        content: content,
                        likedCount: cdFirstInt(d, "like_count", "digg_count", "praise_count"),
                        time: TimeInterval(cdFirstInt(d, "create_time", "time")),
                        hot: false))
                }
                for child in d.values { walk(child) }
            } else if let a = v as? [Any] {
                for child in a { walk(child) }
            }
        }
        walk(obj)
        return out
    }

    func setLiked(track: Track, liked: Bool) async throws {
        guard isLoggedIn || hasWebSession else {
            throw colderError("汽水未登录，喜欢同步不了，先登录")
        }
        // 多路径依次试、逐路记错（旧版只抛最后一路「无法解析」，
        // 看不出哪条路回了什么，2026-12-13 日志）。
        // Coda 目录真实接口：luna/pc/me/collection/media[/delete]
        // （旧五路猜测路径真机全「无法解析」，2026-12-13 日志）。
        var lastError: Error?
        // pc 正路（api.qishui.com + 网页 cookie）；旧版把
        // /pc/me/... 拼 platform 基址恒回 HTML。platform
        // /me/collection/media/ ticket 路留作最后一路兜底。
        let mediaPath = liked ? "/luna/pc/me/collection/media" : "/luna/pc/me/collection/media/delete"
        let attempts: [(String, [String: Any], Bool)] = [
            (mediaPath, ["media_id": track.sid, "media_type": 1], true),
            (mediaPath, ["track_id": track.sid, "type": 1], true),
            (mediaPath, ["id": track.sid, "media_type": "track"], true),
            ("/me/collection/media/", ["media_id": track.sid, "media_type": 1], false),
        ]
        for (path, body, isPC) in attempts {
            do {
                let d = isPC
                    ? try await qishuiPC(path: path, body: body)
                    : try await platform(path: path, body: body)
                AppLog.info("汽水", "喜欢同步 liked=\(liked) 路径=\(path) 回包键=\(d.keys.sorted().joined(separator: ","))")
                return
            } catch {
                lastError = error
                AppLog.warn("汽水", "喜欢同步 \(path) 失败：\(error.localizedDescription)")
                // 回 HTML/登录失效是登录态问题，换参数组合也不会
                // 好，立刻停，不四组合连打刷屏。
                if Self.isWebLoginRequired(error) || Self.isAuthExpired(error)
                    || Self.isCancelled(error) { break }
            }
        }
        throw lastError ?? colderError("汽水喜欢同步失败")
    }
}

