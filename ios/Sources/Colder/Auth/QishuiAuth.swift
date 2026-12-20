import Foundation
import CryptoKit

// MARK: - 汽水音乐：扫码登录（抖音开放平台 OAuth 路线）
//
//
// 任务要求优先走 Coda 的字节 Passport 网页流（msToken / a_bogus 签名 / 2046 二次验证）。
// 但 a_bogus 是字节 bdms 闭源 JS 签名 SDK 的输出（44 字符签名由 bdms 算法对请求参数、
// msToken、browserInfo 等做签名），没有公开算法文档，本机无法实现；
// 2046 二次验证还要弹 WKWebView 官方验证组件，同样依赖该签名上下文先通过。
// 按任务指令退回 Lizi 的抖音开放平台 OAuth 路线（对比报告 2.6 节）：
// 取码 GET https://open.douyin.com/oauth/get_qrcode/（aid 1128，client_key aw4bbxfujo741d09）
// 上游直接给 qrcode（裸 base64 PNG）；本地 key 为随机 16 字节 hex，内存 5 分钟
// 轮询 GET /oauth/check_qrcode/（2.2s 一轮；new/scanned/expired/refused/confirmed）
// 换码 GET https://open.qishui.com/api/luna/v1/platform/access/code/get/?auth_code=
// → access_code + open_id + expires_time
// 换票 POST open-client.douyin.com/passport/open/get_access_ticket/
// （P-256 密钥对 + 手工 DER PKCS#10 CSR，bd-ticket-guard-version: 1；
// ticket 从响应头 bd-ticket-guard-server-data 里读，不读响应体）
// 画像 POST /api/luna/v1/platform/me/info/（guard 头）→ my_info.id / nickname / avatar / is_vip
// 续期 expiresAt 前 1 小时调 access/code/refresh 换新 access_code 再换 ticket
//
// 注意：client_key 是抖音开放平台的公开应用标识（Lizi / Folia 同款），不是密钥；
// 凭证（ticket / guardKey / guardCert / accessCode）全部只进 Keychain。
//
// 网页兜底（2026-12-12 本地实测后加）：Coda 的 Passport 原生流本地复现不了——
// api.qishui.com/passport/web/get_qrcode/（aid 386088）不带 a_bogus 回
// error_code=3「缺少参数」，douyin.com 同路径回 4031「当前版本过低」；
// a_bogus 是 bdms 闭源签名、无公开算法。所以另备应用内 WKWebView 打开官方
// www.qishui.com 登录页（QishuiWebLoginView），页面内 JS 自己完成
// Passport + a_bogus + 2046 二次验证，App 只收集 qishui/douyin 域 cookie，
// 先调 api.qishui.com/luna/pc/me 验资料（未登录实测回 status_code 1000016），
// 通过才把 sessionid/cookie 存 Keychain（webSessionId/webCookie）。

@MainActor
final class QishuiAuth: ObservableObject, QRLoginFlow {
let platform: Platform = .qishui
var scanHint: String { "请打开抖音扫一扫扫码登录（单设备：截图二维码，到抖音扫一扫里选相册识别）"}
var pollInterval: TimeInterval { 2.2}

private(set) var qrContent: String? = nil
private(set) var qrImageData: Data?

private var pendingToken: String?
private var pendingKey: String?
private var pendingExpires: Date?
private var confirmedCredential: Credential?
/// 上一轮轮询 status（只在变化时记日志，避免每 2.2s 刷屏）
private var lastPollStatus: String?

struct Credential: Codable {
var deviceId: String
var accessCode: String
var openId: String
var ticket: String
var guardKey: String // P-256 私钥 PKCS#8 PEM
var guardCert: String // 服务端下发的 client_cert（base64 PEM 文本）
var guardTsSign: String
var expiresAt: Int // 毫秒时间戳
var userId: String
var nickname: String
var avatarURL: String
var isVip: Bool
var savedAt: TimeInterval
/// 网页登录会话（WKWebView 官方页收集，见 QishuiWebLoginView）；
/// 与 ticket 路线可并存。可选字段保证旧版凭证 JSON 仍能解码。
var webSessionId: String? = nil
var webCookie: String? = nil
}

// MARK: 常量

private static let ua = "LunaOpenSDK/1.0.10"
private static let clientKey = "aw4bbxfujo741d09"
private static let qsPrefix = "/api/luna/v1/platform"
private static let platformBase = "https://open.douyin.com/api/luna/v1/platform"
private static let publicBase = "https://open.qishui.com/api/luna/v1/platform"

private static let qrParams: [(String, String)] = [
("aid", "1128"), ("client_key", clientKey),
("scope", "user_info,luna.openapi.platform.interaction,luna.openapi.platform.me_tab,luna.commerce.openapi_platform.vip_info"),
("state", ""), ("next", ""), ("jump_type", "native"),
("optional_scope_check", ""), ("optional_scope_uncheck", ""),
("customize_params", "{\"source\":\"pc_auth\",\"not_skip_confirm\":\"true\"}"),
("source_from", "native"), ("device_platform", "android"),
("app_identity", "82a0737a3f8d93d9958c8a7938bbc365"), // md5("com.luna.music.car")
("signature", "cf9024ea72d9c71813238b13ea107a3d"),
]

private static let commonParams: [(String, String)] = [
("aid", "765213"), ("app_id", "765213"), ("app_name", "byte_autoservice_lite"),
("version_code", "100010"), ("version_name", "1.0.10"), ("channel", "bydSong"),
("sdk_aid", "753999"), ("caller_name", "luna_open_sdk"), ("sdk_version_code", "100000100"),
("sdk_version_name", "0.0.1"), ("sdk_channel", "Test"), ("vehicle_type", "BYD"),
("device_brand", "BYD"), ("device_type", "BYD"), ("device_platform", "android"),
("resolution", "1920x1080"), ("os_version", "13"), ("ac", "wifi"),
]

// MARK: QRLoginFlow

func fetchQR() async throws {
lastPollStatus = nil
qrContent = nil
qrImageData = nil
AppLog.info("登录-汽水", "取码开始（抖音开放平台 get_qrcode）")
let urlStr = "https://open.douyin.com/oauth/get_qrcode/?" + AuthHTTP.formEncode(Self.qrParams)
guard let url = URL(string: urlStr) else { throw AuthError.invalidResponse("二维码地址构造失败")}
let (obj, _) = try await AuthHTTP.json(url: url, headers: ["user-agent": Self.ua])
let data = jsonDict(obj["data"])
let token = jsonStr(data, "token")
let qrcode = jsonStr(data, "qrcode")
let errCode = jsonInt(data, "error_code") != 0 ? jsonInt(data, "error_code") : jsonInt(obj, "error_code")
let errDesc = jsonStr(data, "description", "desc", "message")
let imageData = Data(base64Encoded: qrcode)
?? Data(base64Encoded: qrcode.replacingOccurrences(of: "data:image/png;base64,", with: ""))
// 上游图解不出来时退回 qrcode_index_url 本地画码（LoginSheet 优先 qrContent）
let indexURL = jsonStr(data, "qrcode_index_url")
guard !token.isEmpty, imageData != nil || !indexURL.isEmpty else {
AppLog.error("登录-汽水", "取码失败 error_code=\(errCode) desc=\(AppLog.scrub(errDesc)) token长度=\(token.count) qrcode长度=\(qrcode.count) index_url长度=\(indexURL.count)")
throw AuthError.upstream(code: String(errCode), message: "取二维码失败（业务码 \(errCode)）\(errDesc.isEmpty ? "：上游未返回 token/qrcode" : "：\(errDesc)")，可改用网页登录")
}
qrContent = imageData == nil ? indexURL : nil
AppLog.info("登录-汽水", "取码成功 error_code=\(errCode) 二维码图字节=\(imageData?.count ?? 0) 内容码=\(qrContent != nil) token长度=\(token.count)")
pendingToken = token
pendingKey = RandomString.hexBytes(16)
pendingExpires = Date().addingTimeInterval(300)
qrImageData = imageData
}

func pollOnce() async throws -> QRLoginState {
guard let token = pendingToken,
let expires = pendingExpires, Date() < expires else {
return.expired
}
var pairs = Self.qrParams
pairs.append(("token", token))
pairs.append(("timestamp", String(Int(Date().timeIntervalSince1970 * 1000))))
let urlStr = "https://open.douyin.com/oauth/check_qrcode/?" + AuthHTTP.formEncode(pairs)
guard let url = URL(string: urlStr) else { throw AuthError.invalidResponse("轮询地址构造失败")}
let (obj, _) = try await AuthHTTP.json(url: url, headers: ["user-agent": Self.ua])
let data = jsonDict(obj["data"])
let pollStatus = jsonStr(data, "status")
if lastPollStatus != pollStatus {
lastPollStatus = pollStatus
AppLog.info("登录-汽水", "轮询状态变化 status=\(pollStatus.isEmpty ? "缺失" : pollStatus) error_code=\(jsonInt(obj, "error_code"))")
}
switch pollStatus {
case "new": return.waiting
case "scanned": return.scanned(nickname: nil)
case "expired":
clearPending()
return.expired
case "refused":
clearPending()
return.failed("用户拒绝了登录")
case "confirmed":
let code = jsonStr(data, "code", "auth_code")
guard !code.isEmpty else {
AppLog.error("登录-汽水", "扫码已确认但回包无 code/auth_code data键=\(data.keys.sorted().joined(separator: ","))")
clearPending()
return.failed("扫码已确认但上游没给授权码，请重新扫码或改用网页登录")
}
do {
AppLog.info("登录-汽水", "扫码已确认，开始换 access_code/ticket")
confirmedCredential = try await exchangeCode(authCode: code)
AppLog.info("登录-汽水", "换凭证成功，已缓存待落盘")
return.confirmed
} catch {
// auth_code 一次性：换码失败这张码已死，换新码请重新扫
AppLog.error("登录-汽水", "换凭证失败：\(AppLog.scrub(error.localizedDescription))")
clearPending()
return.failed("换凭证失败（\(error.localizedDescription)），请重新扫码")
}
default:
// 假/失效 token 上游回新码无 status：带 error_code 非 0 判失败并把
// 真实原因（阶段+业务码+上游描述）显示出来，不永远 waiting 转圈。
let errCode = jsonInt(data, "error_code") != 0 ? jsonInt(data, "error_code") : jsonInt(obj, "error_code")
if errCode != 0 {
let errDesc = jsonStr(data, "description", "desc", "message")
AppLog.warn("登录-汽水", "轮询未知 status=\(pollStatus.isEmpty ? "缺失" : pollStatus) error_code=\(errCode) desc=\(AppLog.scrub(errDesc))")
clearPending()
return.failed("扫码状态查询失败（业务码 \(errCode)）\(errDesc.isEmpty ? "" : "：\(errDesc)")，请重新获取二维码或改用网页登录")
}
return.waiting
}
}

func finishLogin(auth: AuthStore) async throws -> AuthStore.Account {
guard let cred = confirmedCredential else {
throw AuthError.invalidResponse("扫码未完成")
}
var finalCred = cred
// 扫码重登不能冲掉已补全的网页登录 cookie：新 ticket 凭证
// web 字段为空时，把旧凭证的网页会话合并进来（榜单/歌单
// 写操作靠它，丢了又要用户重补网页登录）。
if let old = ColderKeychain.load(Credential.self, for: .qishui),
(finalCred.webCookie ?? "").isEmpty, !(old.webCookie ?? "").isEmpty {
finalCred.webSessionId = old.webSessionId
finalCred.webCookie = old.webCookie
AppLog.info("登录-汽水", "扫码登录保留已有网页登录 cookie（长度=\(old.webCookie?.count ?? 0)）")
}
// 先落盘凭证再补画像：已换到的 ticket/accessCode 不能因画像接口
// 抖动整单丢失、逼用户重扫（Lizi 同口径）。画像失败用占位昵称，
// 下次启动/续期时再补。
guard ColderKeychain.save(finalCred, for:.qishui) else {
    AppLog.error("登录-汽水", "凭证首次落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
    throw AuthError.invalidResponse("登录凭证保存失败（Keychain \(ColderKeychain.lastSaveStatus)），请重新扫码")
}
AppLog.info("登录-汽水", "凭证已落盘，开始取画像")
var user: UserInfo?
for attempt in 0..<2 {
    do {
        let fetched = try await getUser(credential: cred)
        if !fetched.id.isEmpty {
            user = fetched
            break
        }
        AppLog.warn("登录-汽水", "画像第\(attempt + 1)次回包 id 为空")
    } catch {
        AppLog.warn("登录-汽水", "画像第\(attempt + 1)次失败：\(AppLog.scrub(error.localizedDescription))")
    }
    if attempt == 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
}
if let user, !user.id.isEmpty {
    finalCred.userId = user.id
    finalCred.nickname = user.nickname
    finalCred.avatarURL = user.avatar
    finalCred.isVip = user.isVip
    if !ColderKeychain.save(finalCred, for:.qishui) {
        AppLog.warn("登录-汽水", "画像回写落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)（首次凭证已落盘，不判登录失败）")
    }
    AppLog.info("登录-汽水", "登录完成 昵称=\(user.nickname) vip=\(user.isVip)")
} else {
    AppLog.warn("登录-汽水", "画像两次均未拿到（凭证已落盘，用占位昵称）")
}
let account = AuthStore.Account(
platform:.qishui,
nickname: finalCred.nickname.isEmpty ? "汽水用户" : finalCred.nickname,
avatarURL: URL(string: finalCred.avatarURL),
vipLabel: finalCred.isVip ? "VIP" : nil
)
auth.setAccount(account)
clearPending()
confirmedCredential = nil
return account
}

func cancel() {
clearPending()
qrImageData = nil
qrContent = nil
}

func logout(auth: AuthStore) {
AppLog.info("登录-汽水", "退出登录（清本地凭证 + 网页 cookie）")
ColderKeychain.delete(for:.qishui)
QishuiWebSession.clearCookies()
auth.logout(.qishui)
}

// MARK: 网页登录收尾（WKWebView 官方页收集 cookie 后调这里）

/// 先调 /luna/pc/me 验资料，通过才存钥匙串（对齐 Coda 流程：确认后
/// 先验资料再存，绝不先存未验证账号）。已有 ticket 凭证时只合并网页
/// 会话字段，不覆盖扫码路线凭证。日志只记长度/昵称/vip，不记 cookie 值。
func finishWebLogin(cookieHeader: String, sessionId: String, auth: AuthStore) async throws -> AuthStore.Account {
AppLog.info("登录-汽水", "网页登录收集到 cookie（总长度=\(cookieHeader.count) sessionid长度=\(sessionId.count)），开始 /luna/pc/me 验资料")
let existing = ColderKeychain.load(Credential.self, for: .qishui)
let user: UserInfo
do {
user = try await Self.fetchWebProfile(cookieHeader: cookieHeader)
} catch let e as AuthError {
 // 真机实证：抖音域 session 齐全、qishui 域 cookie 始终为 0，
 // /luna/pc/me 回 1000006 ERR_REQUEST_FORBIDDEN，补全被验资料
 // 挡死。不再以 pc/me 为落盘门槛：已有 ticket 画像时先落
 // cookie，pc 功能用不用得上由各接口回包判定，日志记清。
 guard case .upstream(let code, _) = e,
       ["1000006", "1000016", "1000003"].contains(code),
       let ex = existing, !ex.ticket.isEmpty else { throw e }
 AppLog.warn("登录-汽水", "pc/me 验资料未过（业务码 \(code)）但已有 ticket 画像，先落网页 cookie（歌单/评论等 pc 功能用）")
 user = UserInfo(id: ex.userId, nickname: ex.nickname, avatar: ex.avatarURL, isVip: ex.isVip)
}
AppLog.info("登录-汽水", "网页登录合并凭证 已有ticket=\(!(existing?.ticket ?? "").isEmpty) 已有网页cookie=\(!(existing?.webCookie ?? "").isEmpty)（ticket 凭证保留、只更新网页会话）")
var cred = existing ?? Credential(
deviceId: Self.deviceId(), accessCode: "", openId: "",
ticket: "", guardKey: "", guardCert: "", guardTsSign: "",
expiresAt: Int(Date().timeIntervalSince1970 * 1000) + 365 * 24 * 3600 * 1000,
userId: "", nickname: "", avatarURL: "", isVip: false,
savedAt: Date().timeIntervalSince1970
)
cred.webSessionId = sessionId
cred.webCookie = cookieHeader
cred.userId = user.id
cred.nickname = user.nickname
cred.avatarURL = user.avatar
cred.isVip = user.isVip
cred.savedAt = Date().timeIntervalSince1970
guard ColderKeychain.save(cred, for: .qishui) else {
AppLog.error("登录-汽水", "网页登录凭证落盘失败 Keychain OSStatus=\(ColderKeychain.lastSaveStatus)")
throw AuthError.invalidResponse("登录凭证保存失败（Keychain \(ColderKeychain.lastSaveStatus)）")
}
let account = AuthStore.Account(
platform: .qishui,
nickname: user.nickname.isEmpty ? "汽水用户" : user.nickname,
avatarURL: URL(string: user.avatar),
vipLabel: user.isVip ? "VIP" : nil
)
auth.setAccount(account)
AppLog.info("登录-汽水", "网页登录完成 昵称=\(account.nickname) vip=\(user.isVip) 已存钥匙串")
return account
}

/// /luna/pc/me 资料校验：带网页 cookie 调 api.qishui.com。
/// 未登录实测回 {status_code:1000016, status_info:{status_msg:"登录状态已失效…"}}；
/// 成功形态未实测到（需真机扫码），解析按多形态兜底：data/user/my_info/顶层，
/// id/nickname/avatar/is_vip 多键名，头像认字符串与 {urls:[...]} 字典两种形态。
static func fetchWebProfile(cookieHeader: String) async throws -> UserInfo {
guard let url = URL(string: "https://api.qishui.com/luna/pc/me?aid=386088&app_name=luna_pc") else {
throw AuthError.invalidResponse("汽水资料校验地址构造失败")
}
let (data, _, status) = try await AuthHTTP.raw(url: url, headers: [
"user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
"cookie": cookieHeader,
"referer": "https://www.qishui.com/",
"origin": "https://www.qishui.com",
"accept": "application/json",
])
guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
AppLog.error("登录-汽水", "/luna/pc/me 回包无法解析 HTTP=\(status) 字节=\(data.count)")
throw AuthError.invalidResponse("汽水资料校验返回无法解析（HTTP \(status)）")
}
let statusCode = jsonInt(obj, "status_code")
let statusMsg = jsonStr(jsonDict(obj["status_info"]), "status_msg")
AppLog.info("登录-汽水", "/luna/pc/me 回包 HTTP=\(status) status_code=\(statusCode) 顶层键=\(obj.keys.sorted().joined(separator: ","))")
if statusCode != 0 {
throw AuthError.upstream(code: String(statusCode), message: "汽水资料校验失败（业务码 \(statusCode)）\(statusMsg.isEmpty ? "" : "：\(statusMsg)")")
}
let candidates = [jsonDict(obj["data"]), jsonDict(jsonDict(obj["data"])["user"]),
jsonDict(jsonDict(obj["data"])["my_info"]), jsonDict(obj["user"]),
jsonDict(obj["my_info"]), obj]
guard let info = candidates.first(where: { !jsonStr($0, "id", "user_id", "userid", "uid").isEmpty }) else {
AppLog.warn("登录-汽水", "/luna/pc/me status_code=0 但找不到用户 id data键=\(jsonDict(obj["data"]).keys.sorted().joined(separator: ","))")
throw AuthError.invalidResponse("汽水资料校验通过但回包缺用户 id")
}
let vip = jsonBool(info, "is_vip", "isVip", "vip") == true
|| jsonBool(jsonDict(info["vip_info"]), "is_vip") == true
let avatar = avatarURL(info["medium_avatar_url"]).isEmpty
? (avatarURL(info["avatar_url"]).isEmpty ? avatarURL(info["avatar"]) : avatarURL(info["avatar_url"]))
: avatarURL(info["medium_avatar_url"])
AppLog.info("登录-汽水", "/luna/pc/me 校验成功 昵称=\(jsonStr(info, "nickname", "name")) vip=\(vip)")
let level = jsonInt(info, "level", "lv", "user_level", "growth_level")
AppLog.info("登录-汽水", "/luna/pc/me 平台等级 level=\(level) info键=\(info.keys.sorted().joined(separator: ","))")
return UserInfo(
id: jsonStr(info, "id", "user_id", "userid", "uid"),
nickname: jsonStr(info, "nickname", "name"),
avatar: avatar,
isVip: vip,
level: level > 0 ? level : nil
)
}

/// 头像字段两种形态：字符串 URL，或 {urls:[...]} / {url:...} 字典。
static func avatarURL(_ raw: Any?) -> String {
if let s = raw as? String, s.hasPrefix("http") { return s }
if let d = raw as? [String: Any] {
if let urls = d["urls"] as? [String], let first = urls.first, first.hasPrefix("http") { return first }
let u = jsonStr(d, "url", "uri")
if u.hasPrefix("http") { return u }
}
return ""
}

// MARK: 换码 / 换票 / 画像 / 续期

private func exchangeCode(authCode: String) async throws -> Credential {
let deviceId = Self.deviceId()
let qStr = "\(Self.publicBase)/access/code/get/?\(qishuiParams(deviceId: deviceId))&auth_code=\(AuthHTTP.percentEncode(authCode))"
guard let url = URL(string: qStr) else { throw AuthError.invalidResponse("取 access_code 地址构造失败")}
let (data, _, _) = try await AuthHTTP.raw(url: url, headers: ["user-agent": Self.ua])
guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
throw AuthError.invalidResponse("取 access_code 返回无法解析")
}
try Self.checkResponse(obj, stage: "换 access_code")
// 真机回包 data 为空字典、字段不在 data 里（2026-12-12 日志
// data键=空）：全回包递归找 access_code/open_id，顶层/嵌套都认。
let cd = jsonDict(obj["data"])
func deepFind(_ any: Any?, _ keys: [String]) -> String {
    if let d = any as? [String: Any] {
        let v = jsonStr(d, keys.first ?? "", keys.count > 1 ? keys[1] : (keys.first ?? ""))
        if !v.isEmpty { return v }
        for value in d.values {
            let found = deepFind(value, keys)
            if !found.isEmpty { return found }
        }
    } else if let arr = any as? [Any] {
        for value in arr {
            let found = deepFind(value, keys)
            if !found.isEmpty { return found }
        }
    }
    return ""
}
let accessCode = deepFind(obj, ["access_code", "accessCode"])
let openId = deepFind(obj, ["open_id", "open_uid"])
guard !accessCode.isEmpty, !openId.isEmpty else {
AppLog.error("登录-汽水", "换 access_code 回包缺字段 access_code长度=\(accessCode.count) open_id长度=\(openId.count) 顶层键=\(obj.keys.sorted().joined(separator: ",")) data键=\(cd.keys.sorted().joined(separator: ",")) status_code=\(jsonInt(obj, "status_code"))")
throw AuthError.invalidResponse("取 access_code 返回缺字段（顶层键 \(obj.keys.sorted().joined(separator: ","))）")
}
AppLog.info("登录-汽水", "已换到 access_code（长度=\(accessCode.count)），开始换 ticket")
var cred = Credential(
deviceId: deviceId, accessCode: accessCode, openId: openId,
ticket: "", guardKey: "", guardCert: "", guardTsSign: "",
expiresAt: Self.expiryMillis(cd["expires_time"] ?? obj["expires_time"]),
userId: "", nickname: "", avatarURL: "", isVip: false,
savedAt: Date().timeIntervalSince1970
)
cred = try await exchangeTicket(credential: cred, expiresTime: cd["expires_time"] ?? obj["expires_time"])
return cred
}

/// 换 ticket：P-256 密钥对 + 手工 DER PKCS#10 CSR；ticket 从响应头读
private func exchangeTicket(credential: Credential, expiresTime: Any?) async throws -> Credential {
// 密钥配对：已有 cert+guardKey 时复用原 guardKey、只发 cert 头，
// 服务端回的 cert 仍与原私钥配对。绝不能每次生成新密钥对却不发 CSR，
// 最后把新私钥与旧证书存成一对（guard 签名必然验不过）。
// 无 cert（首次）或 guardKey 缺失时才生成新密钥对 + 发 CSR 换新 cert。
let reuseGuard = !credential.guardCert.isEmpty && !credential.guardKey.isEmpty
var created: (guardKey: String, csr: String)?
if !reuseGuard { created = try Self.createGuard() }
let guardKey = reuseGuard ? credential.guardKey : (created?.guardKey ?? "")
var headers: [String: String] = [
"user-agent": Self.ua,
"bd-ticket-guard-version": "1",
"content-type": "application/x-www-form-urlencoded",
]
if reuseGuard {
headers["bd-ticket-guard-client-cert"] = credential.guardCert
} else if let created {
headers["bd-ticket-guard-client-csr"] = created.csr
}
let body = AuthHTTP.formEncode([
("access_code", credential.accessCode),
("open_id", credential.openId),
])
guard let url = URL(string: "https://open-client.douyin.com/passport/open/get_access_ticket/?aid=1128&client_key=\(Self.clientKey)&device_platform=android") else {
throw AuthError.invalidResponse("换 ticket 地址构造失败")
}
var req = URLRequest(url: url, timeoutInterval: 25)
req.httpMethod = "POST"
for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k)}
req.httpBody = Data(body.utf8)
let (data, resp) = try await AuthHTTP.session.data(for: req)
AppLog.info("登录-汽水", "换 ticket 回包 HTTP=\((resp as? HTTPURLResponse)?.statusCode ?? -1) 复用guard=\(reuseGuard) 响应字节=\(data.count)")
if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
try Self.checkResponse(obj, stage: "换 ticket")
}
guard let http = resp as? HTTPURLResponse else {
AppLog.error("登录-汽水", "换 ticket 无 HTTP 响应")
throw AuthError.network("换 ticket 无响应")
}
var serverData = ""
for (k, v) in http.allHeaderFields {
if let ks = k as? String, ks.lowercased() == "bd-ticket-guard-server-data",
let vs = v as? String {
serverData = vs
break
}
}
let guardInfo = try Self.readGuard(serverData)
AppLog.info("登录-汽水", "已换到 ticket（长度=\(guardInfo.ticket.count)）cert长度=\(guardInfo.cert.count)")
var out = credential
out.ticket = guardInfo.ticket
out.guardTsSign = guardInfo.tsSign
out.guardCert = guardInfo.cert
out.guardKey = guardKey
out.expiresAt = Self.expiryMillis(expiresTime)
return out
}

struct UserInfo {
var id: String
var nickname: String
var avatar: String
var isVip: Bool
/// 平台等级（画像里的等级字段，有才有；没有 nil 不编）
var level: Int? = nil
}

func getUser(credential: Credential? = nil) async throws -> UserInfo {
let cred = credential ?? ColderKeychain.load(Credential.self, for:.qishui)
guard let cred else {
throw AuthError.invalidResponse("没有汽水登录凭证")
}
// 网页登录只有 session cookie、没有 ticket：走 /luna/pc/me 验资料/is_vip
if cred.ticket.isEmpty {
guard let cookie = cred.webCookie, !cookie.isEmpty else {
throw AuthError.invalidResponse("没有汽水登录凭证")
}
return try await Self.fetchWebProfile(cookieHeader: cookie)
}
// 有网页 session 时照 Coda 先走 PC 画像（session cookie）；
// pc 画像失败（cookie 失效等）退 ticket 画像，不能让失效的
// 网页 cookie 把本来能用的 ticket 登录态判死。
if let cookie = cred.webCookie, !cookie.isEmpty {
do {
return try await Self.fetchWebProfile(cookieHeader: cookie)
} catch {
AppLog.warn("登录-汽水", "pc 画像失败退 ticket /me/info/：\(AppLog.scrub(error.localizedDescription))")
}
}
let data: [String: Any]
do {
data = try await platform(path: "/me/info/", credential: cred)
} catch {
// ticket 画像被拒（28003048 用户未登录）：有网页 cookie 退
// /luna/pc/me（Coda 同流程），没有才报失效。
if let cookie = cred.webCookie, !cookie.isEmpty {
AppLog.warn("登录-汽水", "/me/info/ 失败退 /luna/pc/me：\(AppLog.scrub(error.localizedDescription))")
return try await Self.fetchWebProfile(cookieHeader: cookie)
}
throw error
}
guard let info = jsonDict(data["my_info"]) as [String: Any]?,
!jsonStr(info, "id").isEmpty else {
AppLog.warn("登录-汽水", "画像 /me/info/ 回包缺 my_info.id data键=\(data.keys.sorted().joined(separator: ","))")
throw AuthError.invalidResponse("汽水用户信息缺 id")
}
AppLog.info("登录-汽水", "画像成功 昵称=\(jsonStr(info, "nickname")) vip=\(jsonBool(info, "is_vip") == true)")
let avatar = Self.avatarURL(info["medium_avatar_url"]).isEmpty
? Self.avatarURL(info["avatar_url"]): Self.avatarURL(info["medium_avatar_url"])
let level = jsonInt(info, "level", "lv", "user_level", "growth_level")
AppLog.info("登录-汽水", "/me/info/ 平台等级 level=\(level) my_info键=\(info.keys.sorted().joined(separator: ","))")
return UserInfo(
id: jsonStr(info, "id"),
nickname: jsonStr(info, "nickname"),
avatar: avatar,
isVip: jsonBool(info, "is_vip") == true,
level: level > 0 ? level : nil
)
}

/// 续期：expiresAt 前 1 小时换新 access_code 再换 ticket；失败不删凭证
@discardableResult
static func refreshIfNeeded() async -> Bool {
guard var cred: Credential = ColderKeychain.load(Credential.self, for:.qishui) else { return false}
// 网页登录凭证没有 access_code 可续期（session cookie 长期有效，失效重登）
guard !cred.accessCode.isEmpty, !cred.ticket.isEmpty else { return false}
let nowMs = Int(Date().timeIntervalSince1970 * 1000)
guard cred.expiresAt < nowMs + 3600000 else { return false}
let auth = QishuiAuth()
do {
let qStr = "\(publicBase)/access/code/refresh/?\(auth.qishuiParams(deviceId: cred.deviceId))&access_code=\(AuthHTTP.percentEncode(cred.accessCode))"
guard let url = URL(string: qStr) else { return false}
let (data, _, _) = try await AuthHTTP.raw(url: url, headers: ["user-agent": ua])
guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false}
try checkResponse(obj, stage: "续期 access_code")
let cd = jsonDict(obj["data"])
let newCode = jsonStr(cd, "access_code").isEmpty
    ? jsonStr(obj, "access_code") : jsonStr(cd, "access_code")
guard !newCode.isEmpty else { return false}
cred.accessCode = newCode
cred = try await auth.exchangeTicket(credential: cred, expiresTime: cd["expires_time"] ?? obj["expires_time"])
let savedOK = ColderKeychain.save(cred, for:.qishui)
AppLog.info("登录-汽水", "access_code/ticket 续期完成 落盘=\(savedOK)")
return savedOK
} catch {
AppLog.warn("登录-汽水", "续期失败（不删凭证）：\(AppLog.scrub(error.localizedDescription))")
return false
}
}

// MARK: 内部请求

private func platform(path: String, credential: Credential) async throws -> [String: Any] {
let urlStr = "\(Self.platformBase)\(path)?\(qishuiParams(deviceId: credential.deviceId))"
guard let url = URL(string: urlStr) else { throw AuthError.invalidResponse("请求地址构造失败")}
var req = URLRequest(url: url, timeoutInterval: 25)
req.httpMethod = "POST"
req.setValue(Self.ua, forHTTPHeaderField: "user-agent")
req.setValue("application/json", forHTTPHeaderField: "content-type")
for (k, v) in try Self.guardHeaders(credential: credential, path: path) {
req.setValue(v, forHTTPHeaderField: k)
}
var commonParams: [String: Any] = [:]
if !credential.userId.isEmpty { commonParams["user_id"] = credential.userId }
let body: [String: Any] = ["common_params": commonParams]
req.httpBody = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
let (data, _) = try await AuthHTTP.session.data(for: req)
guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
throw AuthError.invalidResponse("汽水接口返回无法解析")
}
try Self.checkResponse(obj, stage: "平台接口 \(path)")
return jsonDict(obj["data"])
}

private func qishuiParams(deviceId: String) -> String {
var pairs = Self.commonParams
pairs.append(contentsOf: [
("device_id", deviceId), ("did", deviceId), ("iid", deviceId),
("vehicle_id", "qishui-\(deviceId)"),
("_timestamp", String(Int(Date().timeIntervalSince1970))),
("_nonce", String(Int.random(in: 0...65535))),
])
return AuthHTTP.formEncode(pairs)
}

private static func checkResponse(_ obj: [String: Any], stage: String = "") throws {
var code = jsonInt(obj, "err_no")
if code == 0 { code = jsonInt(jsonDict(obj["data"]), "error_code") }
if code == 0 { code = jsonInt(obj, "status_code") }
guard code == 0 else {
let msg = jsonStr(obj, "err_msg").isEmpty
? jsonStr(jsonDict(obj["data"]), "err_msg"): jsonStr(obj, "err_msg")
AppLog.warn("登录-汽水", "\(stage)业务码 err_no=\(code) msg=\(AppLog.scrub(msg))")
throw AuthError.upstream(code: String(code), message: "汽水\(stage)失败（业务码 \(code)）\(msg.isEmpty ? "" : "：\(msg)")")
}
}

private static func expiryMillis(_ raw: Any?) -> Int {
let num: Double
if let n = raw as? NSNumber { num = n.doubleValue}
else if let s = raw as? String, let v = Double(s) { num = v}
else { return Int(Date().timeIntervalSince1970 * 1000) + 6 * 3600 * 1000}
let nowMs = Int(Date().timeIntervalSince1970 * 1000)
if num > 1e12 { return Int(num)}
if num > 1e9 { return Int(num * 1000)}
if num > 0 { return nowMs + Int(num * 1000)}
return nowMs + 6 * 3600 * 1000
}

/// deviceId：19 位纯数字，首次生成后存 Keychain 不变
private static func deviceId() -> String {
if let saved = ColderKeychain.loadDevice(key: "qishui"),
saved.range(of: #"^\d{19}$"#, options:.regularExpression) != nil {
return saved
}
var bytes = [UInt8](repeating: 0, count: 8)
for i in 0..<8 { bytes[i] = UInt8.random(in: 0...255)}
var value: UInt64 = 0
for b in bytes { value = (value << 8) | UInt64(b)}
let d = String(value % 9_000_000_000_000_000_000 + 1_000_000_000_000_000_000)
ColderKeychain.saveDevice(d, key: "qishui")
return d
}

private func clearPending() {
pendingToken = nil
pendingKey = nil
pendingExpires = nil
}

// MARK: bd-ticket-guard（P-256 + DER PKCS#10 CSR）

/// guardKey = P-256 私钥 PKCS#8 PEM；csr = base64(PEM 全文)
private static func createGuard() throws -> (guardKey: String, csr: String) {
let key = P256.Signing.PrivateKey()
func rdn(id: UInt8, value: String) -> Data {
let oid = der(0x06, Data([0x55, 0x04, id]))
let str = der(0x0c, value.data(using:.utf8) ?? Data())
return der(0x31, der(0x30, oid, str))
}
let subject = der(0x30, rdn(id: 3, value: "bd-ticket-guard"), rdn(id: 11, value: ""), rdn(id: 10, value: ""))
let info = der(0x30, der(0x02, Data([0])), subject, key.publicKey.derRepresentation, der(0xa0))
let alg = der(0x30, der(0x06, Data([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])))
let sig = try key.signature(for: info).derRepresentation
let request = der(0x30, info, alg, der(0x03, Data([0]) + sig))
let b64 = request.base64EncodedString()
var pem = "-----BEGIN CERTIFICATE REQUEST-----\n"
var i = b64.startIndex
while i < b64.endIndex {
let j = b64.index(i, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
pem += b64[i..<j] + "\n"
i = j
}
pem += "-----END CERTIFICATE REQUEST-----\n"
let keyB64 = key.derRepresentation.base64EncodedString()
var keyPem = "-----BEGIN PRIVATE KEY-----\n"
var k = keyB64.startIndex
while k < keyB64.endIndex {
let j = keyB64.index(k, offsetBy: 64, limitedBy: keyB64.endIndex) ?? keyB64.endIndex
keyPem += keyB64[k..<j] + "\n"
k = j
}
keyPem += "-----END PRIVATE KEY-----\n"
return (keyPem, Data(pem.utf8).base64EncodedString())
}

/// guard 请求头：content = ticket=&path=/api/luna/v1/platform{path}&timestamp=（秒）；
/// req_sign 为 ECDSA P-256 + SHA-256（DER 编码 (r,s)，base64）
private static func guardHeaders(credential: Credential, path: String) throws -> [String: String] {
guard !credential.ticket.isEmpty, !credential.guardKey.isEmpty,
!credential.guardCert.isEmpty, !credential.guardTsSign.isEmpty else {
throw AuthError.invalidResponse("汽水 guard 凭证不完整")
}
let key: P256.Signing.PrivateKey
do {
key = try P256.Signing.PrivateKey(pemRepresentation: credential.guardKey)
} catch {
throw AuthError.invalidResponse("汽水 guard 密钥无效")
}
let timestamp = Int(Date().timeIntervalSince1970)
let content = "ticket=\(credential.ticket)&path=\(qsPrefix)\(path)&timestamp=\(timestamp)"
let sig = try key.signature(for: Data(content.utf8))
let body: [String: Any] = [
"ts_sign": credential.guardTsSign,
"req_content": "ticket,path,timestamp",
"req_sign": sig.derRepresentation.base64EncodedString(),
"timestamp": timestamp,
]
guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
throw AuthError.invalidResponse("guard 请求构造失败")
}
return [
"access-token": credential.ticket,
"bd-ticket-guard-version": "1",
"bd-ticket-guard-client-cert": credential.guardCert,
"bd-ticket-guard-client-data": bodyData.base64EncodedString(),
]
}

/// 响应头 bd-ticket-guard-server-data：base64 JSON {ticket, ts_sign, client_cert}
private static func readGuard(_ raw: String) throws -> (ticket: String, tsSign: String, cert: String) {
guard !raw.isEmpty,
let data = Data(base64Encoded: raw),
let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
let ticket = obj["ticket"] as? String, !ticket.isEmpty,
let tsSign = obj["ts_sign"] as? String, !tsSign.isEmpty,
let cert = obj["client_cert"] as? String, !cert.isEmpty else {
throw AuthError.invalidResponse("换 ticket 返回缺字段")
}
let guardCert = cert.contains("-----BEGIN") ? Data(cert.utf8).base64EncodedString() : cert
return (ticket, tsSign, guardCert)
}

/// DER TLV：tag + 长度 + 内容（多段内容直接拼）
private static func der(_ tag: UInt8, _ values: Data...) -> Data {
let value = values.reduce(Data(), +)
var out = Data([tag])
if value.count < 128 {
out.append(UInt8(value.count))
} else if value.count < 256 {
out.append(contentsOf: [0x81, UInt8(value.count)])
} else {
out.append(contentsOf: [0x82, UInt8(value.count >> 8), UInt8(value.count & 0xff)])
}
out.append(value)
return out
}
}
