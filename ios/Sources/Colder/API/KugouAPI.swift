import Foundation
import CommonCrypto
import Security

// MARK: - 酷狗音乐（概念版只保留登录+听歌领会员，共用本实现）
//
// 2026-12-19 用户定：酷狗概念版撤独立平台，只保留「我的」登录
// 入口 + 官方听歌领取会员（见 Auth/KugouConceptVip.swift）。
// 查公开资料（MakcRe/KuGouMusicApi，只学流程接口不抄代码）
// 确认：概念版=lite 口径 appid 3116 / clientver 11440、
// Android-lite 签名盐与 signKey 盐；与标准版 token 不通用。
// 本服务按 platform 参数化：内容功能只注册酷狗一份，概念版
// 实例只供登录后设备注册/会员/听歌领取；凭证（Keychain
// account=平台 rawValue）、设备身份全部按平台隔离。
//
// 路由（Lizi FoliaKugou.swift 校验过的通道，只学流程；这里按接口重写）：
// - 网关 https://gateway.kugou.com，概念版（lite）appid 3116 / clientver
//   11440；签名 Android-lite：MD5(盐 + 按 key 排好序的 key=value 串 + body
//   + 盐)，盐 LnT6xpN3khm36zse0QzvmgTZ3waWdRSA。
// - 搜索：登录态走网关 /v3/search/song；匿名走
//   https://complexsearch.kugou.com/v2/search/song（mid=MD5(当前毫秒)）。
//   登录态第 1 页回空时退回匿名。
// - 推荐：POST /youth/v1/song/single_card_recommend；备选每日推荐
//   /everyday_song_recommend、新歌速递 /musicadservice/container/v1/newsong_publish。
// - 取链：GET 网关 /v5/url（key=signKey，MD5(hash + 盐
//   185672dd44712f60bb1736df5a377e82 + appid + mid + userid)）；档位
//   ladder 128→[128]、320→[320,128]、flac→[flac,320,128]、
//   high/hires→[high,flac,320,128]；401/403/errcode 152 立刻认需登录；
//   20018 只是「该档位不给地址」，只降档不映射成 VIP；失败兜底 legacy
//   playInfo → 网页 getdata。
// - 歌词：不走网关，走 lyrics.kugou.com：/v1/search 取 id/accesskey →
//   /download（fmt krc），KRC 解码（base64 → 跳 krc1 头 → XOR 16 字节密钥
//   → zlib 解压）→ krcToLrc。
// 游客态可用；登录后 token/userid 进网关参数、整罐 Cookie 进请求头。
// 凭证（token/userid/vip_type/vip_token/整罐 Cookie）只从 ColderCredentials 读。
// Track 带 albumId + extraId（=album_audio_id），/v5/url 每档先带
// album 参数、再 hash-only（0,0）两变体（2026-12-19 补齐，旧版
// 两个参数都没发）；status=2 是逐曲权益拒绝（priv_status=0），
// 不是登录失效，降档走完转 legacy/网页/LX。
final class KugouAPIService: PlatformService {
    let platform: Platform

    /// platform 只取 .kugou / .kugouLite；其余值按酷狗处理不崩。
    init(platform: Platform = .kugou) {
        self.platform = platform == .kugouLite ? .kugouLite : .kugou
    }

    /// 日志/报错里的平台名（酷狗音乐 / 酷狗概念版），两路可区分。
    private var platformName: String { platform.displayName }

    private static let gatewayBase = "https://gateway.kugou.com"
    private static let liteAppid = "3116"
    private static let liteClientver = "11440"
    private static let gatewayUA = "Android15-1070-11083-46-0-DiscoveryDRADprotocol-wifi"
    private static let anonSearchUA = "Android14-1070-11070-201-0-SearchSong-wifi"
    private static let lyricUA = "Android14-1070-11070-201-0-Lyric-wifi"
    private static let androidLiteSalt = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
    private static let signKeyLiteSalt = "185672dd44712f60bb1736df5a377e82"
    private static let krcKey: [UInt8] = [64, 71, 97, 119, 94, 50, 116, 71, 81, 54, 49, 45, 206, 210, 110, 105]
    private static let liteRSAPublicKeyB64 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDECi0Np2UR87scwrvTr72L6oO01rBbbBPriSDFPxr3Z5syug0O24QyQO8bg27+0+4kBzTBTBOZ/WWU0WryL1JSXRTXLgFVxtzIY41Pe7lPOgsfTCn5kZcvKhYKJesKnnJDNr5/abvTGf+rHG3YRwsCHcQ08/q6ifSioBszvb3QiwIDAQAB"

    // MARK: 设备与登录态

    private var device: (guid: String, mid: String, dfid: String) {
        // 与登录共用同一设备身份（唯一落点见 Auth/KugouAuth.swift 的 KugouDevice）
        let d = KugouDevice.current(platform: platform)
        return (d.guid, d.mid, d.dfid)
    }

    private func saveDfid(_ dfid: String) {
        // register_dev 的 dfid 回写统一设备身份，登录侧读到的也是它
        KugouDevice.saveDfid(dfid, platform: platform)
    }

    private var login: (token: String, userid: String, vipType: String, vipToken: String) {
        let f = ColderCredentials.fields(for: platform)
        return (f["token"] ?? "", f["userid"] ?? "", f["vip_type"] ?? "", f["vip_token"] ?? "")
    }

    private var isLoggedIn: Bool { !login.token.isEmpty }

    private var webCookieHeader: String? {
        guard let cookie = ColderCredentials.cookieHeader(for: platform), !cookie.isEmpty else { return nil }
        var jar: [String: String] = [:]
        var order: [String] = []
        for seg in cookie.split(separator: ";") {
            let kv = seg.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = kv[0].trimmingCharacters(in: .whitespaces)
            let v = kv[1].trimmingCharacters(in: .whitespaces)
            guard !k.isEmpty, !v.isEmpty else { continue }
            if jar[k] == nil { order.append(k) }
            jar[k] = v
        }
        let dev = device
        if dev.dfid != "-" { jar["dfid"] = dev.dfid; if !order.contains("dfid") { order.append("dfid") } }
        if !login.token.isEmpty { jar["token"] = login.token; if !order.contains("token") { order.append("token") } }
        if !login.userid.isEmpty { jar["userid"] = login.userid; if !order.contains("userid") { order.append("userid") } }
        guard !order.isEmpty else { return nil }
        return order.map { "\($0)=\(jar[$0]!)" }.joined(separator: "; ")
    }

    // MARK: - 有序 JSON（签名要与 body 字节一致；JSONSerialization 会按键排序，签不过）

    private indirect enum JVal {
        case s(String)
        case i(Int)
        case b(Bool)
        case n
        case a([JVal])
        case o([(String, JVal)])
    }

    private static func jsonString(_ v: JVal) -> String {
        switch v {
        case .s(let s):
            var out = "\""
            for ch in s {
                switch ch {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default: out.append(ch)
                }
            }
            return out + "\""
        case .i(let n): return String(n)
        case .b(let b): return b ? "true" : "false"
        case .n: return "null"
        case .a(let arr): return "[" + arr.map { jsonString($0) }.joined(separator: ",") + "]"
        case .o(let pairs): return "{" + pairs.map { jsonString(.s($0.0)) + ":" + jsonString($0.1) }.joined(separator: ",") + "}"
        }
    }

    // MARK: - 签名与加密

    private static func sortedParamString(_ params: [String: String]) -> String {
        params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
    }

    private static func androidSignature(_ params: [String: String], body: Data?,
                                         salt: String = androidLiteSalt) -> String {
        var all = Data(salt.utf8)
        all.append(Data(sortedParamString(params).utf8))
        all.append(body ?? Data())
        all.append(Data(salt.utf8))
        return ColderCrypto.md5Hex(all)
    }

    private static func signKey(hash: String, mid: String, userid: String, appid: String) -> String {
        ColderCrypto.md5Hex(hash + signKeyLiteSalt + appid + mid + (userid.isEmpty ? "0" : userid))
    }


    private static func litePublicKey() -> SecKey? {
        guard let der = Data(base64Encoded: liteRSAPublicKeyB64) else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
    }

    private func rsaPKCS1EncryptHex(_ json: String) -> String? {
        guard let key = Self.litePublicKey(),
              let plain = json.data(using: .utf8),
              let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, plain as CFData, nil) as Data? else { return nil }
        return cipher.map { String(format: "%02x", $0) }.joined()
    }

    /// grade 接口 p：RSA 无填充、明文右补零到 128 字节（1024 位），
    /// .rsaEncryptionRaw 加密后大写 hex（与 PKCS1 版 register_dev 不同）。
    private func rsaRawRightPaddedHex(_ json: String) -> String? {
        guard let key = Self.litePublicKey(),
              var plain = json.data(using: .utf8), plain.count <= 128 else { return nil }
        plain.append(Data(count: 128 - plain.count))
        guard let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, plain as CFData, nil) as Data? else { return nil }
        return cipher.map { String(format: "%02X", $0) }.joined()
    }

    private static func aesEncryptJSON(_ json: String) -> (key: String, base64: String)? {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var key = ""
        for _ in 0..<6 { key.append(alphabet[Int.random(in: 0..<alphabet.count)]) }
        let md5 = ColderCrypto.md5Hex(key)
        guard let keyData = String(md5.prefix(16)).data(using: .utf8),
              let ivData = String(md5.dropFirst(16).prefix(16)).data(using: .utf8),
              let plain = json.data(using: .utf8) else { return nil }
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCapacity = out.count
        let status = keyData.withUnsafeBytes { kPtr in
            ivData.withUnsafeBytes { ivPtr in
                plain.withUnsafeBytes { pPtr in
                    out.withUnsafeMutableBytes { oPtr in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                kPtr.baseAddress, keyData.count, ivPtr.baseAddress,
                                pPtr.baseAddress, plain.count, oPtr.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return (key, out.base64EncodedString())
    }

    private static func aesDecryptJSON(_ base64: String, key: String) -> [String: Any]? {
        let md5 = ColderCrypto.md5Hex(key)
        guard let keyData = String(md5.prefix(16)).data(using: .utf8),
              let ivData = String(md5.dropFirst(16).prefix(16)).data(using: .utf8),
              let cipher = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCapacity = out.count
        let status = keyData.withUnsafeBytes { kPtr in
            ivData.withUnsafeBytes { ivPtr in
                cipher.withUnsafeBytes { cPtr in
                    out.withUnsafeMutableBytes { oPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                kPtr.baseAddress, keyData.count, ivPtr.baseAddress,
                                cPtr.baseAddress, cipher.count, oPtr.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return ColderHTTP.jsonObject(out)
    }

    // MARK: - 网关

    private struct KGResponse {
        var httpStatus: Int
        var json: [String: Any]?
        var raw: Data
    }

    private func gateway(path: String, baseURL: String = gatewayBase, method: String = "GET",
                         params: [String: String] = [:], body: JVal? = nil, bodyRaw: Data? = nil,
                         xRouter: String? = nil, encryptKey: Bool = false,
                         clearDefault: Bool = false, skipSignature: Bool = false,
                         signatureSalt: String? = nil,
                         extraHeaders: [String: String] = [:]) async throws -> KGResponse {
        let dev = device
        let clienttime = String(Int(Date().timeIntervalSince1970))
        var allParams: [String: String] = [:]
        if !clearDefault {
            allParams["dfid"] = dev.dfid
            allParams["mid"] = dev.mid
            allParams["uuid"] = "-"
            allParams["appid"] = Self.liteAppid
            allParams["clientver"] = Self.liteClientver
            allParams["clienttime"] = clienttime
            if !login.token.isEmpty { allParams["token"] = login.token }
            if !login.userid.isEmpty { allParams["userid"] = login.userid }
        }
        for (k, v) in params { allParams[k] = v }
        if encryptKey {
            allParams["key"] = Self.signKey(hash: (allParams["hash"] ?? "").lowercased(),
                                            mid: dev.mid, userid: login.userid,
                                            appid: allParams["appid"] ?? Self.liteAppid)
        }
        let bodyData: Data? = bodyRaw ?? (body.map { Data(Self.jsonString($0).utf8) })
        if !skipSignature {
            // 签名盐必须与 query 的 appid 族别一致：appid=1005（标准族）
            // 却用 lite 盐签，上游回 20006 err signature（2026-12-19
            // 删歌单真机日志；Folia 同款混族构造）。默认 lite 族不变。
            allParams["signature"] = Self.androidSignature(
                allParams, body: bodyData, salt: signatureSalt ?? Self.androidLiteSalt)
        }
        var comps = URLComponents(string: baseURL + path)
        comps?.queryItems = allParams.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps?.url else { throw colderError("\(platformName)网关请求构造失败") }
        var headers: [String: String] = [
            "dfid": dev.dfid, "clienttime": clienttime, "mid": dev.mid,
            "kg-rc": "1", "kg-thash": "5d816a0", "kg-rec": "1",
            "kg-rf": "B9EDA08A64250DEFFBCADDEE00F8F25F",
            "User-Agent": Self.gatewayUA,
        ]
        if let xRouter { headers["x-router"] = xRouter }
        if let cookie = webCookieHeader, !cookie.isEmpty { headers["Cookie"] = cookie }
        if method.uppercased() != "GET", body != nil, headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json"
        }
        // extraHeaders 覆盖默认头（大小写不敏感先删旧键，避免同名双头）。
        for (k, v) in extraHeaders {
            for old in headers.keys where old.lowercased() == k.lowercased() {
                headers.removeValue(forKey: old)
            }
            headers[k] = v
        }
        AppLog.debug("酷狗", "\(platformName) 网关请求 \(method) \(path) 登录态=\(login.token.isEmpty ? "未登录" : "已登录") 参数名=\(allParams.keys.sorted().joined(separator: ","))")
        AppLog.debug("酷狗", "网关 fetch 开始 \(path)")
        do {
            let (data, http) = try await ColderHTTP.fetch(url: url, headers: headers, method: method, body: bodyData, timeout: 20)
            let json = ColderHTTP.jsonObject(data)
            AppLog.debug("酷狗", "网关响应 \(path) http=\(http.statusCode) status=\(Self.upstreamStatus(json)) error_code=\(Self.upstreamErrorCode(json)) 字节=\(data.count)")
            return KGResponse(httpStatus: http.statusCode, json: json, raw: data)
        } catch {
            if (error as? URLError)?.code == .cancelled || error is CancellationError {
                AppLog.debug("酷狗", "网关请求已取消 \(path)，不报失败")
            } else {
                AppLog.warn("酷狗", "网关请求失败 \(path)：\(error.localizedDescription)")
            }
            throw error
        }
    }

    private static func upstreamStatus(_ json: [String: Any]?) -> Int {
        guard let json else { return 0 }
        if let s = json["status"] as? Int { return s }
        if let s = json["status"] as? NSNumber { return s.intValue }
        if let e = json["error_code"] as? Int { return e == 0 ? 1 : 0 }
        if let e = json["error_code"] as? NSNumber { return e.intValue == 0 ? 1 : 0 }
        if let e = json["errcode"] as? Int { return e == 0 ? 1 : 0 }
        if let e = json["errcode"] as? NSNumber { return e.intValue == 0 ? 1 : 0 }
        if let e = json["errcode"] as? String { return (Int(e) ?? 0) == 0 ? 1 : 0 }
        return 1
    }

    private static func upstreamErrorCode(_ json: [String: Any]?) -> Int {
        guard let json else { return 0 }
        for key in ["error_code", "errcode"] {
            if let e = json[key] as? Int { return e }
            if let e = json[key] as? NSNumber { return e.intValue }
            if let e = json[key] as? String, let n = Int(e) { return n }
        }
        return 0
    }

    private static func needsVerify(_ json: [String: Any]?) -> Bool {
        guard let json else { return false }
        guard upstreamStatus(json) == 0 else { return false }
        if upstreamErrorCode(json) == 20028 { return true }
        let msg = cdFirstStr(json, "error", "error_msg", "msg")
        return msg.contains("本次请求需要验证")
    }

    private func withRegisterRetry(_ work: () async throws -> KGResponse) async throws -> KGResponse {
        let first = try await work()
        guard Self.needsVerify(first.json) else { return first }
        AppLog.warn("酷狗", "风控需验证（20028），注册设备后重试一次")
        let ok = await registerDevice()
        AppLog.info("酷狗", "设备注册结果：\(ok ? "成功" : "失败")")
        return try await work()
    }

    /// 设备注册：POST userservice.kugou.com/risk/v2/r_register_dev；
    /// body 是 AES 加密的设备信息 JSON（base64），`p` 是 RSA PKCS1 加密的
    /// {aes key, uid, token}（小写 hex）；回包同样 AES 解密，data.dfid 存下。
    /// register_dev 失败时间缓存：风控不给 dfid 时别每首歌都重跑
    /// RSA+AES+一次网络（10 分钟内只试一次）。
    private static var lastRegisterFailureAt: [Platform: Date] = [:]

    /// 登录成功后立即注册设备拿 dfid（lizikun 登录→register→画像/VIP；
    /// 不注册 dfid="-" 时歌单/会员/云盘全被拒 20017/20010）。
    @discardableResult
    func registerDeviceAfterLogin() async -> Bool {
        for attempt in 0..<3 {
            if await registerDevice() { return true }
            AppLog.warn("酷狗", "登录后注册设备第\(attempt + 1)次失败")
            try? await Task.sleep(nanoseconds: 800_000_000)
        }
        return false
    }

    private func registerDevice() async -> Bool {
        // 注册不能被调用方任务取消连带杀掉：歌单页 .task 随页面/平台
        // 切换取消时，注册请求被 cancelled 且被记成失败、10 分钟内不再
        // 重试，dfid 一直 "-"，会员/歌单全 20017（2026-12-12 真机日志）。
        // 放 detached 任务跑完，取消只影响等待方。
        return await Task.detached { [self] in
            await registerDeviceUncancellable()
        }.value
    }

    private func registerDeviceUncancellable() async -> Bool {
        if let last = Self.lastRegisterFailureAt[platform],
           Date().timeIntervalSince(last) < 600 {
            AppLog.debug("酷狗", "注册设备在失败冷却期内，跳过")
            return false
        }
        let dev = device
        let info: JVal = .o([
            ("availableRamSize", .i(4983533568)), ("availableRomSize", .i(48114719)),
            ("availableSDSize", .i(48114717)), ("basebandVer", .s("")),
            ("batteryLevel", .i(100)), ("batteryStatus", .i(3)),
            ("brand", .s("Redmi")), ("buildSerial", .s("unknown")),
            ("device", .s("marble")), ("imei", .s(dev.guid)), ("imsi", .s("")),
            ("manufacturer", .s("Xiaomi")), ("uuid", .s(dev.guid)),
            ("accelerometer", .b(false)), ("accelerometerValue", .s("")),
            ("gravity", .b(false)), ("gravityValue", .s("")),
            ("gyroscope", .b(false)), ("gyroscopeValue", .s("")),
            ("light", .b(false)), ("lightValue", .s("")),
            ("magnetic", .b(false)), ("magneticValue", .s("")),
            ("orientation", .b(false)), ("orientationValue", .s("")),
            ("pressure", .b(false)), ("pressureValue", .s("")),
            ("step_counter", .b(false)), ("step_counterValue", .s("")),
            ("temperature", .b(false)), ("temperatureValue", .s("")),
        ])
        guard let aes = Self.aesEncryptJSON(Self.jsonString(info)) else { return false }
        let pJSON = Self.jsonString(.o([
            ("aes", .s(aes.key)),
            ("uid", .i(Int(login.userid) ?? 0)),
            ("token", .s(login.token)),
        ]))
        guard let p = rsaPKCS1EncryptHex(pJSON) else { return false }
        do {
            let res = try await gateway(path: "/risk/v2/r_register_dev",
                                        baseURL: "https://userservice.kugou.com",
                                        method: "POST",
                                        params: ["part": "1", "platid": "1", "p": p],
                                        bodyRaw: Data(aes.base64.utf8))
            guard let plain = Self.aesDecryptJSON(res.raw.base64EncodedString(), key: aes.key),
                  Self.upstreamStatus(plain) == 1,
                  let dfid = cdDict(plain, "data")["dfid"] as? String, !dfid.isEmpty else {
                let plainLog = Self.aesDecryptJSON(res.raw.base64EncodedString(), key: aes.key)
                AppLog.warn("酷狗", "注册设备回包异常 http=\(res.httpStatus) 字节=\(res.raw.count) 解密=\(plainLog != nil) status=\(Self.upstreamStatus(plainLog)) error_code=\(Self.upstreamErrorCode(plainLog)) dfid长度=\((cdDict(plainLog ?? [:], "data")["dfid"] as? String)?.count ?? 0) token长度=\(login.token.count) userid长度=\(login.userid.count)")
                Self.lastRegisterFailureAt[platform] = Date()
                return false
            }
            saveDfid(dfid)
            AppLog.info("酷狗", "注册设备成功，dfid 已保存 dfid长度=\(dfid.count) status=\(Self.upstreamStatus(plain)) error_code=\(Self.upstreamErrorCode(plain))")
            return true
        } catch {
            // 取消不是失败：不进 10 分钟冷却，下次立即能重试。
            if (error as? URLError)?.code == .cancelled || error is CancellationError {
                AppLog.warn("酷狗", "注册设备请求被取消（不记失败冷却）")
                return false
            }
            AppLog.warn("酷狗", "注册设备失败：\(error.localizedDescription)")
            Self.lastRegisterFailureAt[platform] = Date()
            return false
        }
    }

    // MARK: - 归一化

    private static func firstSongArray(_ json: [String: Any]?) -> [[String: Any]] {
        let keys = ["song_list", "songlist", "songList", "songs", "audios", "list", "lists", "info", "items"]
        guard let json else { return [] }
        for holder in [json["data"], json] {
            guard let d = holder as? [String: Any] else { continue }
            for k in keys {
                if let arr = d[k] as? [[String: Any]], !arr.isEmpty { return arr }
            }
        }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        return []
    }

    private static func coverOf(_ raw: [String: Any]) -> String {
        var value = ""
        if let albumInfo = raw["album_info"] as? [String: Any] {
            value = cdFirstStr(albumInfo, "sizable_cover", "cover")
        }
        if value.isEmpty, let albumInfo = raw["albumInfo"] as? [String: Any] {
            value = cdFirstStr(albumInfo, "sizable_cover", "cover")
        }
        if value.isEmpty {
            for key in ["audio_info", "audioInfo"] {
                if let ai = raw[key] as? [String: Any],
                   let tp = (ai["trans_param"] as? [String: Any]) ?? (ai["transParam"] as? [String: Any]) {
                    value = cdStr(tp, "union_cover")
                    if !value.isEmpty { break }
                }
            }
        }
        if value.isEmpty, let tp = (raw["trans_param"] as? [String: Any]) ?? (raw["transParam"] as? [String: Any]) {
            value = cdStr(tp, "union_cover")
        }
        if value.isEmpty {
            // imgurl/flexible_cover 排在 pic 前：精选歌单行里 pic 是酷狗
            // 图标（kugouicon），真封面在 imgurl/flexible_cover
            // （2026-12-11 实测），先读 pic 会把图标当歌单封面。
            value = cdFirstStr(raw, "sizable_cover", "Image", "image", "img", "imgurl", "img_url", "flexible_cover", "list_pic", "playlist_pic", "cover_pic", "pic_240", "pic240", "avatar", "user_pic", "pic", "picUrl", "cover", "coverUrl", "sizable_avatar")
        }
        guard !value.isEmpty else { return "" }
        let cover = value.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "{size}", with: "640")
        let lower = cover.lowercased()
        let isBareFile = (lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
                          || lower.hasSuffix(".png") || lower.hasSuffix(".webp"))
            && cover.count >= 8 && cover.prefix(8).allSatisfy({ $0.isNumber })
            && !cover.contains("/")
        if isBareFile {
            return "https://c1.kgimg.com/stdmusic/640/\(cover.prefix(8))/\(cover)"
        }
        if cover.hasPrefix("//") { return "https:" + cover }
        if cover.hasPrefix("http://") { return "https://" + cover.dropFirst("http://".count) }
        return cover
    }

    private static func artistsOf(_ raw: [String: Any]) -> [String] {
        for key in ["Singers", "singers", "singerinfo", "authors", "artists"] {
            if let arr = raw[key] as? [[String: Any]] {
                return arr.compactMap { a in
                    let base = (a["base"] as? [String: Any]) ?? a
                    let n = cdFirstStr(base, "name", "author_name", "singername")
                    return n.isEmpty ? nil : n
                }
            }
        }
        if let arr = raw["Singers"] as? [String] { return arr.filter { !$0.isEmpty } }
        if let arr = raw["singers"] as? [String] { return arr.filter { !$0.isEmpty } }
        let names = cdFirstStr(raw, "SingerName", "singername", "author_name", "Singer")
        guard !names.isEmpty else { return [] }
        return names.components(separatedBy: CharacterSet(charactersIn: "、,&/"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func kugouTrack(_ raw: [String: Any], requireCover: Bool = true) -> Track? {
        let base = cdDict(raw, "base")
        let audioInfo = (raw["audio_info"] as? [String: Any]) ?? (raw["audioInfo"] as? [String: Any]) ?? [:]
        let hash = cdFirstStr(raw, "FileHash", "fileHash", "hash", "Hash", "audio_hash", "audioHash", "kgHash").uppercased()
        let hash2 = cdFirstStr(audioInfo, "hash", "hash_128").uppercased()
        let finalHash = hash.isEmpty ? hash2 : hash
        guard !finalHash.isEmpty else { return nil }
        // 封面规则（SPEC.md）：无真实封面的歌不进 recommend/search 列表。
        // 云盘列表例外（requireCover=false）：用户自己的文件没封面也要能看能播，
        // 界面用渐变占位，不拿假封面顶。
        let cover = Self.coverOf(raw)
        if requireCover {
            guard !cover.isEmpty, URL(string: cover) != nil else { return nil }
        }
        var rawTitle = cdFirstStr(raw, "SongName", "songname", "songName", "ori_audio_name", "oriAudioName",
                                  "OriSongName", "ori_song_name", "oriSongName", "FileName", "filename", "fileName",
                                  "name", "audio_name")
        if rawTitle.isEmpty { rawTitle = cdFirstStr(audioInfo, "ori_audio_name", "oriAudioName", "audio_name", "audioName") }
        if rawTitle.isEmpty { rawTitle = cdFirstStr(base, "SongName", "songname", "songName", "audio_name", "audioName") }
        var artists = Self.artistsOf(raw)
        var title = rawTitle
        if artists.isEmpty, let dash = rawTitle.range(of: " - ") {
            let left = String(rawTitle[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
            let right = String(rawTitle[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !left.isEmpty && !right.isEmpty {
                artists = left.components(separatedBy: CharacterSet(charactersIn: "、,&/"))
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                title = right
            }
        }
        let nestedAlbum = (raw["album_info"] as? [String: Any]) ?? (raw["albumInfo"] as? [String: Any])
            ?? (raw["albuminfo"] as? [String: Any]) ?? (raw["album"] as? [String: Any]) ?? [:]
        var albumName = cdFirstStr(raw, "AlbumName", "album_name", "albumName", "albumname")
        if albumName.isEmpty { albumName = cdFirstStr(nestedAlbum, "name", "album_name", "albumName") }
        if albumName.isEmpty { albumName = cdFirstStr(base, "album_name", "albumName") }
        var duration = cdFirstInt(raw, "Duration", "duration", "timelen", "timeLength", "timelength", "time_length")
        if duration == 0 { duration = cdFirstInt(audioInfo, "duration", "timelength", "duration_128") }
        if duration > 0 && duration < 10000 { duration *= 1000 }
        // 异常时长（负数/天文数字）钳住：下游 Int(duration * 1000) 等
        // 转换遇到 inf/超界会直接 trap 崩进程。
        if duration < 0 || duration > 24 * 3600 * 1000 { duration = 0 }
        var track = Track(
            sid: finalHash, platform: platform,
            title: title.isEmpty ? "未知歌曲" : title,
            artist: artists.isEmpty ? "未知歌手" : artists.joined(separator: " / "),
            album: albumName,
            coverURL: cover.isEmpty ? nil : URL(string: cover),
            duration: TimeInterval(duration) / 1000
        )
        // mixsongid（=album_audio_id）评论/取链要用，行里有就存下。
        let mix = cdFirstInt(raw, "MixSongID", "mixsongid", "mix_song_id",
                             "album_audio_id", "albumAudioId")
        let mix2 = mix == 0 ? cdFirstInt(audioInfo, "album_audio_id", "mixsongid") : mix
        let mix3 = mix2 == 0 ? cdFirstInt(base, "album_audio_id", "mixsongid") : mix2
        if mix3 > 0 { track.extraId = String(mix3) }
        // album_id 取链要用（song_url 标准参数）：行/嵌套专辑/base 三处找，
        // 与 Folia kugouTrack 同口径；找不到留 nil，取链时发 0。
        var albumId = cdFirstInt(raw, "AlbumID", "album_id", "albumId")
        if albumId == 0 { albumId = cdFirstInt(nestedAlbum, "album_id", "albumId") }
        if albumId == 0 { albumId = cdFirstInt(base, "album_id", "albumId") }
        if albumId > 0 { track.albumId = String(albumId) }
        return track
    }

    // MARK: - 搜索

    private func anonymousSearch(keyword: String, page: Int = 1, pagesize: Int = 30) async throws -> [Track] {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let sec = ms / 1000
        var params: [String: String] = [
            "sorttype": "0", "keyword": keyword, "pagesize": String(pagesize), "page": String(page),
            "userid": "0", "appid": Self.liteAppid, "token": "", "clienttime": String(sec),
            "iscorrection": "1", "uuid": "-", "mid": ColderCrypto.md5Hex(String(ms)),
            "dfid": "-", "clientver": "11070", "platform": "AndroidFilter",
        ]
        params["signature"] = ColderCrypto.md5Hex(Self.androidLiteSalt + Self.sortedParamString(params) + Self.androidLiteSalt)
        var comps = URLComponents(string: "https://complexsearch.kugou.com/v2/search/song")
        comps?.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps?.url else { return [] }
        let headers: [String: String] = [
            "User-Agent": Self.anonSearchUA, "KG-Rec": "1", "KG-RC": "1",
            "KG-CLIENTTIMEMS": String(ms), "mid": params["mid"] ?? "",
            "x-router": "complexsearch.kugou.com",
        ]
        let (data, _) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 20)
        guard let json = ColderHTTP.jsonObject(data) else { return [] }
        return Self.firstSongArray(json).compactMap { kugouTrack($0) }
    }

    /// 榜单补封面专用：匿名搜索小页（5 条），不走登录网关，避免 500 首逐首打登录态。
    func searchForChartCover(_ query: String) async -> [Track] {
        (try? await anonymousSearch(keyword: query, pagesize: 5)) ?? []
    }

    func createPlaylist(name: String) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，先登录") }
        if device.dfid == "-" { _ = await registerDevice() }
        // v1.0.37 真机：/cloudlist.service/v5/add_list 带 x-router
        // 回 http=404（加歌同款教训：带 x-router 时路径不带服务
        // 前缀，/v6/add_song 才通）。多路依次试、逐路记
        // http/status/err/msg：无前缀+x-router、带前缀不带
        // x-router（Folia 构造）、userid 字符串版 body。
        func body(useridAsString: Bool) -> JVal {
            .o([("userid", useridAsString ? .s(login.userid) : .i(Int(login.userid) ?? 0)),
                ("token", .s(login.token)), ("total_ver", .i(0)),
                ("name", .s(name)), ("type", .i(0)), ("source", .i(1)),
                ("is_pri", .i(0)), ("from_shupinmv", .i(0)),
                ("list_create_userid", .s(login.userid)),
                ("list_create_listid", .s("0")), ("list_create_gid", .s(""))])
        }
        let attempts: [(String, String?, Bool)] = [
            ("/v5/add_list", "cloudlist.service.kugou.com", false),
            ("/cloudlist.service/v5/add_list", nil, true),
            ("/v5/add_list", "cloudlist.service.kugou.com", true),
        ]
        var lastErr = ""
        for (path, router, uidStr) in attempts {
            do {
                let res = try await gateway(path: path, method: "POST",
                    params: ["last_time": String(Int(Date().timeIntervalSince1970)),
                             "last_area": "gztx",
                             "userid": login.userid, "token": login.token],
                    body: body(useridAsString: uidStr), xRouter: router)
                let status = Self.upstreamStatus(res.json)
                let err = Self.upstreamErrorCode(res.json)
                let msg = cdFirstStr(res.json ?? [:], "error", "error_msg", "msg")
                AppLog.info("歌单", "酷狗新建歌单《\(name)》\(path) x-router=\(router ?? "无") userid字符串=\(uidStr) http=\(res.httpStatus) status=\(status) err=\(err) msg=\(msg.isEmpty ? "无" : msg)")
                if res.httpStatus == 200, status == 1 { return }
                lastErr = "\(path) http=\(res.httpStatus) status=\(status) err=\(err)\(msg.isEmpty ? "" : " msg=\(msg)")"
            } catch {
                lastErr = "\(path) \(error.localizedDescription)"
                AppLog.warn("歌单", "酷狗新建歌单 \(path) 请求失败：\(error.localizedDescription)")
            }
        }
        throw colderError("\(platformName)新建歌单失败（\(lastErr)）")
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，先登录") }
        if playlist.name.contains("我喜欢") || playlist.name.contains("默认收藏") {
            throw colderError("《\(playlist.name)》是酷狗系统歌单，不能删除")
        }
        if device.dfid == "-" { _ = await registerDevice() }
        var listId = playlist.kugouListId
        if listId.isEmpty || listId == "0" {
            let parts = playlist.sid.split(separator: "_")
            if parts.count >= 4 { listId = String(parts[3]) }
        }
        guard let lid = Int(listId), lid > 0 else {
            throw colderError("\(platformName)歌单缺 listid，刷新我的歌单后再删")
        }
        // 删除参数构造再核（2026-12-14 日志）：明文 JSON body
        // {userid,token,listid,total_ver,type,source} 三路全回
        // err=20010——delete_list 与云盘同族，body 必须是 AES 密文、
        // params 带 RSA 加密的 {aes,uid,token}（大写 hex p），
        // x-router cloudlist.service.kugou.com，回包 AES 解密。
        // 20006 根因（2026-12-19 真机《开车》）：旧构造 query 写
        // 标准族 appid 1005/clientver 20489 + 标准族 signParamsKey，
        // 网关 signature 却用 lite 盐签——族别混用，上游回
        // 20006 err signature（Folia 同款混族、从未真机验过；同文件
        // 新建/加歌/云盘走 lite 族全通，云盘标准族曾 20010）。
        // 修法：两族各试一遍且族内一致（appid/clientver/key 盐/
        // signature 盐同族），lite 先行、标准兜底，逐路记日志。
        let clienttime = Int(Date().timeIntervalSince1970)
        let dataJSON = Self.jsonString(.o([
            ("listid", .i(lid)),
            ("total_ver", .i(0)),
            ("type", .i(1)),
        ]))
        guard let aes = Self.aesEncryptJSON(dataJSON) else {
            throw colderError("\(platformName)删除歌单请求加密失败")
        }
        let pJSON = Self.jsonString(.o([
            ("aes", .s(aes.key)),
            ("uid", .i(Int(login.userid) ?? 0)),
            ("token", .s(login.token)),
        ]))
        guard let p = rsaPKCS1EncryptHex(pJSON)?.uppercased() else {
            throw colderError("\(platformName)删除歌单请求加密失败")
        }
        // body 形态：playlist_del 参考构造是 AES 密文 base64 文本。
        // 两族尝试共用同一份 AES/RSA，只换 query 族别与签名盐；
        // 注意 p 用的是概念版 RSA 公钥（云盘概念族同款已验），
        // 标准族兜底若回非 20006 的解密类错误，看日志再补标准公钥。
        let families: [(label: String, appid: String, clientver: String, salt: String)] = [
            ("概念", Self.liteAppid, Self.liteClientver, Self.androidLiteSalt),
            ("标准", "1005", "20489", Self.androidStdSalt),
        ]
        var lastErr = ""
        for fam in families {
            let params: [String: String] = [
                "clienttime": String(clienttime),
                // key=signParamsKey(秒)：MD5(appid+族盐+clientver+秒)，
                // 与本族 appid/clientver/签名盐同族，不再混用。
                "key": ColderCrypto.md5Hex(fam.appid + fam.salt + fam.clientver + String(clienttime)),
                "last_area": "gztx",
                "clientver": fam.clientver,
                "appid": fam.appid,
                "last_time": String(clienttime),
                "p": p,
            ]
            do {
                let res = try await gateway(path: "/v2/delete_list", method: "POST",
                                            params: params, bodyRaw: Data(aes.base64.utf8),
                                            xRouter: "cloudlist.service.kugou.com",
                                            signatureSalt: fam.salt)
                let decrypted = Self.aesDecryptJSON(res.raw.base64EncodedString(), key: aes.key)
                let plain = decrypted ?? res.json
                let status = Self.upstreamStatus(plain)
                let err = Self.upstreamErrorCode(plain)
                let msg = plain.map { cdFirstStr($0, "error", "error_msg", "msg", "errmsg") } ?? ""
                AppLog.info("歌单", "酷狗删除歌单《\(playlist.name)》/v2/delete_list \(fam.label)族 appid=\(fam.appid) AES+RSA body=base64文本 http=\(res.httpStatus) status=\(status) err=\(err) msg=\(msg.isEmpty ? "无" : msg) 回包解密=\(decrypted != nil) 字节=\(res.raw.count)")
                if res.httpStatus == 200, status == 1 { return }
                lastErr = "/v2/delete_list \(fam.label)族 http=\(res.httpStatus) status=\(status) err=\(err)\(msg.isEmpty ? "" : " msg=\(msg)")"
                // 20006=签名/族别问题，换另一族再试；其余业务码
                // （如歌单不存在）换族也不会好，停。
                if err != 20006 && err != 20010 && err != 0 { break }
            } catch {
                if (error as? URLError)?.code == .cancelled || error is CancellationError {
                    throw error
                }
                lastErr = "/v2/delete_list \(fam.label)族 \(error.localizedDescription)"
                AppLog.warn("歌单", "酷狗删除歌单 \(fam.label)族请求失败：\(error.localizedDescription)")
                break
            }
        }
        throw colderError("\(platformName)删除歌单失败（\(lastErr)）")
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let s = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return [] }
        if isLoggedIn {
            do {
                let res = try await gateway(path: "/v3/search/song", method: "GET",
                                            params: ["albumhide": "0", "iscorrection": "1",
                                                     "keyword": s, "nocollect": "0",
                                                     "page": String(page + 1), "pagesize": "30",
                                                     "platform": "AndroidFilter"],
                                            xRouter: "complexsearch.kugou.com")
                let tracks = Self.firstSongArray(res.json).compactMap { kugouTrack($0) }
                if !tracks.isEmpty { return tracks }
                // 登录态第 1 页回空：退回匿名。
            } catch { /* 登录态搜索抛错时退回匿名 */ }
        }
        return try await anonymousSearch(keyword: s, page: page + 1)
    }

    // MARK: - 推荐

    func recommend() async throws -> [Track] {
        // 三路并池（单曲卡片/每日推荐/新歌速递）：旧版首路成功就返回
        // 前 30，天天那几首；并池后发现页按日期切批才有得换。
        var pool: [Track] = []
        var seen = Set<String>()
        func merge(_ tracks: [Track]) {
            for tr in tracks where seen.insert(tr.id).inserted { pool.append(tr) }
        }
        if let res = try? await gateway(path: "/youth/v1/song/single_card_recommend", method: "POST",
                                        params: ["card_id": "3005", "area_code": "1", "platform": "ios",
                                                 "module_id": "1", "ver": "v2", "pagesize": "60"],
                                        body: .o([("tagid", .s("")), ("u_info", .s("")), ("source_mixsong", .s(""))])) {
            merge(Self.firstSongArray(res.json).compactMap { kugouTrack($0) })
        }
        if let res = try? await gateway(path: "/everyday_song_recommend", method: "POST",
                                        params: ["platform": "ios"],
                                        xRouter: "everydayrec.service.kugou.com") {
            merge(Self.firstSongArray(res.json).compactMap { kugouTrack($0) })
        }
        if pool.count < 30,
           let res = try? await gateway(path: "/musicadservice/container/v1/newsong_publish", method: "POST",
                                        body: .o([("rank_id", .i(21608))])) {
            merge(Self.firstSongArray(res.json).compactMap { kugouTrack($0) })
        }
        if !pool.isEmpty { return Array(pool.prefix(100)) }
        return try await search("周杰伦")
    }

    /// 猜你喜欢/私人漫游：persnfm personal_recommend 连取几批；
    /// 接口空时退每日推荐池（recommend 同源真实推荐），都不通如实抛错。
    func roamTracks() async throws -> [Track] {
        var pool: [Track] = []; var seen = Set<String>()
        for _ in 0..<4 {
            guard let res = try? await gateway(
                path: "/v2/personal_recommend", method: "POST",
                params: ["action": "play", "mode": "normal", "platform": "ios",
                         "area_code": "1", "m_type": "1", "remain_songcnt": "0"],
                xRouter: "persnfm.service.kugou.com") else { break }
            let batch = Self.firstSongArray(res.json).compactMap { kugouTrack($0) }
            if batch.isEmpty { break }
            for tr in batch where seen.insert(tr.id).inserted { pool.append(tr) }
            if pool.count >= 30 { break }
        }
        if pool.isEmpty {
            AppLog.info("漫游", "酷狗 personal_recommend 空，退每日推荐池")
            pool = try await recommend()
        }
        AppLog.info("漫游", "酷狗猜你喜欢取到 \(pool.count) 首")
        if pool.isEmpty { throw colderError("\(platformName)猜你喜欢接口返回空") }
        return Array(pool.prefix(60))
    }

    // MARK: - 取链

    private static func qualityTiers(_ q: String?) -> [String] {
        switch (q ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "128", "128k", "standard": return ["128"]
        // 酷狗 /v5/url 无 192 档（只有 128/320/flac/high）：播放层
        // 高品质 192k 映射到酷狗高品质 320，拿不到降 128。旧版
        // 192k 不在表里、落 default 直接要 flac，档位名不副实。
        case "192", "192k", "320", "320k", "higher", "exhigh": return ["320", "128"]
        case "master", "atmos": return ["high", "flac", "320", "128"]
        case "flac", "lossless": return ["flac", "320", "128"]
        case "high", "hires", "flac24bit": return ["high", "flac", "320", "128"]
        default: return ["flac", "320", "128"]
        }
    }

    private static func servedQualityLabel(_ served: String?, requested: String) -> String {
        guard let s = served, !s.isEmpty else { return requestedLabel(requested) }
        switch s.lowercased() {
        case "flac", "lossless", "high", "hires": return "flac"
        case "320": return "320k"
        default: return "128k"
        }
    }

    private static func requestedLabel(_ tier: String) -> String {
        switch tier {
        case "flac", "high": return "flac"
        case "320": return "320k"
        default: return "128k"
        }
    }

    private static func audioUrlOf(_ raw: Any?) -> String? {
        guard let raw else { return nil }
        let values: [String]
        if let arr = raw as? [String] { values = arr }
        else if let s = raw as? String { values = [s] }
        else { return nil }
        for v in values {
            for part in v.components(separatedBy: ",") {
                let c = part.trimmingCharacters(in: .whitespaces)
                guard (c.hasPrefix("http://") || c.hasPrefix("https://")), URL(string: c) != nil else { continue }
                return c
            }
        }
        return nil
    }

    /// /v5/url 一次尝试。回 (url, authRequired, servedQuality,
    /// privilegeRefused)。privilegeRefused=status 2 权益拒绝
    /// （实测形态 priv_status=0 + fail_process + 无 url：歌存在、
    /// 这一档当前账号拿不到；2026-12-19 真机非会员 128 档 30/36
    /// 次 status=2、同参数 6 次 status=1 成功，证明 token/dfid/
    /// 签名没问题，是逐曲权益，不是登录失效）。
    private func fetchSongURL(hash: String, quality: String,
                              albumId: Int, albumAudioId: Int) async throws -> (url: String?, authRequired: Bool, servedQuality: String?, privilegeRefused: Bool) {
        // album_id / album_audio_id 是 song_url 标准参数，旧版整
        // 个没发（注释写 album_id=0、代码里没有），权益判定少了
        // 专辑上下文。albumAudioId 即 Track.extraId（mixsongid）。
        let params: [String: String] = [
            "album_id": String(albumId), "area_code": "1", "hash": hash.lowercased(),
            "ssa_flag": "is_fromtrack", "version": "11430", "page_id": "967177915",
            "quality": quality, "album_audio_id": String(albumAudioId), "behavior": "play",
            "pid": "411", "cmd": "26", "pidversion": "3001", "IsFreePart": "0",
            "ppage_id": "356753938,823673182,967485191", "cdnBackup": "1",
            "module": "", "clientver": "11430",
        ]
        let res = try await withRegisterRetry {
            try await gateway(path: "/v5/url", method: "GET", params: params,
                              xRouter: "trackercdn.kugou.com", encryptKey: true)
        }
        if res.httpStatus == 401 || res.httpStatus == 403 || Self.upstreamErrorCode(res.json) == 152 {
            AppLog.warn("酷狗取链", "/v5/url quality=\(quality) 需登录 http=\(res.httpStatus) error_code=\(Self.upstreamErrorCode(res.json))")
            return (nil, true, nil, false)
        }
        if Self.needsVerify(res.json) {
            AppLog.warn("酷狗取链", "/v5/url quality=\(quality) 风控需验证 error_code=\(Self.upstreamErrorCode(res.json))")
            // register_dev 重试后仍是 20028：直接认需要登录，不再降档。
            return (nil, true, nil, false)
        }
        let rawData = res.json?["data"]
        var payload: [String: Any] = [:]
        if let arr = rawData as? [[String: Any]], let first = arr.first { payload = first }
        else if let d = rawData as? [String: Any] { payload = d }
        else if let d = res.json { payload = d }
        // 试听标记：payload 带 trial/is_trial/free_part 等字段时
        // 不接受该链（降档/转 LX），并把键名记日志便于定位。
        let trialFlag = cdInt(payload, "trial") > 0 || cdInt(payload, "is_trial") > 0
            || cdInt(payload, "free_part") > 0 || cdInt(payload, "is_free_part") > 0
        if trialFlag {
            AppLog.warn("酷狗取链", "/v5/url quality=\(quality) 是试听链 键=\(payload.keys.sorted().joined(separator: ","))，不接受")
            return (nil, false, nil, false)
        }
        let served = cdFirstStr(payload, "quality", "audio_quality", "quality_level")
        let servedQuality: String? = served.isEmpty ? nil : served
        if let url = Self.audioUrlOf(payload["play_url"] ?? payload["playUrl"] ?? payload["url"]) {
            AppLog.info("酷狗取链", "/v5/url quality=\(quality) 成功 served=\(servedQuality ?? "?") 地址=\(AppLog.safeURLString(url)) 长度=\(url.count)")
            return (url, false, servedQuality, false)
        }
        if let arr = rawData as? [[String: Any]], let first = arr.first,
           let url = Self.audioUrlOf(first["url"] ?? first["play_url"]) {
            let firstServed = cdFirstStr(first, "quality", "audio_quality", "quality_level")
            AppLog.info("酷狗取链", "/v5/url quality=\(quality) 成功(数组) 地址=\(AppLog.safeURLString(url)) 长度=\(url.count)")
            return (url, false, firstServed.isEmpty ? servedQuality : firstServed, false)
        }
        // 无地址诊断：status/priv_status/fail_process/键名全记，
        // 下次日志能直接分清权益拒绝（status=2）与参数问题。
        // 只记键名与状态字段，不记地址/token。
        let status = Self.upstreamStatus(res.json)
        let privStatus = payload["priv_status"] != nil ? cdInt(payload, "priv_status")
            : (res.json.map { cdInt($0, "priv_status") } ?? -1)
        let errMsg = cdFirstStr(res.json ?? [:], "error", "error_msg", "msg", "errmsg")
        AppLog.warn("酷狗取链", "/v5/url quality=\(quality) album_id=\(albumId) album_audio_id=\(albumAudioId) 无地址 http=\(res.httpStatus) status=\(status) error_code=\(Self.upstreamErrorCode(res.json)) priv_status=\(privStatus) fail_process=\(payload["fail_process"] != nil || res.json?["fail_process"] != nil) msg=\(errMsg.isEmpty ? "无" : errMsg) 键=\(payload.keys.sorted().joined(separator: ","))")
        return (nil, false, nil, status == 2)
    }

    /// legacy playInfo（m.kugou.com，浏览器 UA）。
    private func legacyPlayInfo(hash: String) async -> String? {
        AppLog.info("酷狗取链", "legacy playInfo 开始")
        guard let url = URL(string: "https://m.kugou.com/app/i/getSongInfo.php?cmd=playInfo&hash=\(hash)") else { return nil }
        do {
            let (data, _) = try await ColderHTTP.fetch(
                url: url,
                headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"],
                timeout: 15)
            guard let json = ColderHTTP.jsonObject(data) else {
                AppLog.warn("酷狗取链", "legacy playInfo 回包非 JSON 字节=\(data.count)")
                return nil
            }
            let url = Self.audioUrlOf(json["url"] ?? json["backup_url"])
            AppLog.info("酷狗取链", "legacy playInfo \(url == nil ? "无地址" : "成功 地址=" + AppLog.safeURLString(url!))")
            return url
        } catch {
            AppLog.warn("酷狗取链", "legacy playInfo 失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 网页 getdata（wwwapi.kugou.com，hash 大写；实际档位未知，回 ""）。
    private func webPlayURL(hash: String) async -> String? {
        AppLog.info("酷狗取链", "网页 getdata 开始")
        var comps = URLComponents(string: "https://wwwapi.kugou.com/yy/index.php")
        comps?.queryItems = [
            URLQueryItem(name: "r", value: "play/getdata"),
            URLQueryItem(name: "hash", value: hash.uppercased()),
            URLQueryItem(name: "appid", value: "1014"),
            URLQueryItem(name: "platid", value: "4"),
        ]
        guard let url = comps?.url else { return nil }
        do {
            let (data, _) = try await ColderHTTP.fetch(url: url, timeout: 15)
            guard let json = ColderHTTP.jsonObject(data) else {
                AppLog.warn("酷狗取链", "网页 getdata 回包非 JSON 字节=\(data.count)")
                return nil
            }
            let d = cdDict(json, "data")
            let url = Self.audioUrlOf(d["play_url"] ?? d["play_backup_url"] ?? d["url"])
            AppLog.info("酷狗取链", "网页 getdata \(url == nil ? "无地址" : "成功 地址=" + AppLog.safeURLString(url!))")
            return url
        } catch {
            AppLog.warn("酷狗取链", "网页 getdata 失败：\(error.localizedDescription)")
            return nil
        }
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        let hash = track.sid.uppercased()
        AppLog.info("酷狗取链", "开始《\(track.title)》hash长度=\(hash.count) hash前缀=\(String(hash.prefix(8))) 档位=\(Self.qualityTiers(track.quality).joined(separator: ">")) 登录态=\(login.token.isEmpty ? "未登录" : "已登录")")
        guard !hash.isEmpty else {
            AppLog.error("酷狗取链", "hash 为空，无法取链")
            throw colderError("\(platformName)歌曲 hash 无效")
        }
        var sawAuthRequired = false
        var sawPrivilegeRefused = false
        // 每档先带 album_id/album_audio_id（extraId），无地址再
        // hash-only（0,0）补一试（Folia ladder 同款）；两个 id
        // 都没有时只试一次，不重复打。status=2 权益拒绝同样降档，
        // 128 已是最低档时降无可降，走 legacy/网页/LX。
        let albumId = Int(track.albumId ?? "") ?? 0
        let albumAudioId = Int(track.extraId ?? "") ?? 0
        var variants: [(Int, Int)] = [(albumId, albumAudioId)]
        if albumId != 0 || albumAudioId != 0 { variants.append((0, 0)) }
        AppLog.info("酷狗取链", "album_id=\(albumId) album_audio_id=\(albumAudioId) 变体数=\(variants.count)")
        for tier in Self.qualityTiers(track.quality) {
            for v in variants {
                do {
                    AppLog.debug("酷狗取链", "试档位 \(tier) album_id=\(v.0) album_audio_id=\(v.1)")
                    let r = try await fetchSongURL(hash: hash, quality: tier,
                                                   albumId: v.0, albumAudioId: v.1)
                    if r.authRequired { sawAuthRequired = true; AppLog.debug("酷狗取链", "档位 \(tier) 需登录，继续降档"); break }
                    if r.privilegeRefused { sawPrivilegeRefused = true }
                    if let urlStr = r.url, let url = URL(string: urlStr) {
                        return StreamInfo(url: url, quality: Self.servedQualityLabel(r.servedQuality, requested: tier), fromLX: false)
                    }
                    AppLog.debug("酷狗取链", "档位 \(tier) 无地址\(r.privilegeRefused ? "（status=2 权益拒绝）" : "")，换变体/降档")
                } catch {
                    AppLog.warn("酷狗取链", "档位 \(tier) 抛错：\(error.localizedDescription)，降档")
                    break
                }
            }
        }
        AppLog.info("酷狗取链", "官方档位走完，试 legacy → 网页")
        // 兜底：legacy → 网页。实际档位未知，quality 回 ""（绝不谎报）。
        // authRequired 不再首档直接抛：官方三条路走完才认需要登录，
        // LX 兜底是最后手段而不是唯一手段。
        if let urlStr = await legacyPlayInfo(hash: hash), let url = URL(string: urlStr) {
            return StreamInfo(url: url, quality: "", fromLX: false)
        }
        if let urlStr = await webPlayURL(hash: hash), let url = URL(string: urlStr) {
            return StreamInfo(url: url, quality: "", fromLX: false)
        }
        AppLog.error("酷狗取链", "官方三条路全灭 sawAuthRequired=\(sawAuthRequired) sawPrivilegeRefused=\(sawPrivilegeRefused)，抛错给上层走 LX")
        // status=2 是逐曲权益拒绝（非会员/付费曲），不是登录失效，
        // 如实报权益，上层照常转云盘/LX 兜底。
        throw colderError(sawAuthRequired ? "\(platformName)登录已失效，请到「我的」重新扫码登录"
                          : sawPrivilegeRefused ? "酷狗该曲需会员权益（status=2），官方无地址"
                          : "酷狗取链失败")
    }

    // MARK: - 歌词

    private func lyricRequest(path: String, params: [String: String], timeout: TimeInterval = 15) async throws -> [String: Any] {
        var all = params
        all["appid"] = Self.liteAppid
        all["clientver"] = "11070"
        all["signature"] = ColderCrypto.md5Hex(Self.androidLiteSalt + Self.sortedParamString(all) + Self.androidLiteSalt)
        var comps = URLComponents(string: "https://lyrics.kugou.com" + path)
        comps?.queryItems = all.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps?.url else { throw colderError("\(platformName)歌词请求构造失败") }
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let headers: [String: String] = [
            "User-Agent": Self.lyricUA, "KG-Rec": "1", "KG-RC": "1",
            "KG-CLIENTTIMEMS": String(ms), "mid": ColderCrypto.md5Hex(String(ms)),
        ]
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: timeout)
        guard resp.statusCode == 200, let json = ColderHTTP.jsonObject(data) else {
            throw colderError("\(platformName)歌词上游错误")
        }
        return json
    }

    /// KRC 解码：base64 → 跳过 krc1 头 4 字节 → XOR 16 字节密钥 → zlib 解压。
    private static func krcDecode(_ base64: String) -> String? {
        guard var bytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        // Data.dropFirst 是切片、startIndex 仍是 4，下面按 0..<count
        // 下标读 bytes[i] 会越界 trap（SIGTRAP signal=5）：酷狗点歌后
        // 歌词并行下载解码，约 200ms 后崩，日志看似崩在 /v5/url 请求后，
        // 实为这里（2026-12-12 真机日志四次崩溃同型）。必须重基成新 Data。
        if bytes.count >= 4, bytes.prefix(4) == Data("krc1".utf8) { bytes = Data(bytes.dropFirst(4)) }
        AppLog.debug("歌词", "KRC 解码开始 字节=\(bytes.count)")
        var out = Data(count: bytes.count)
        for i in 0..<bytes.count {
            out[i] = bytes[i] ^ krcKey[i % krcKey.count]
        }
        guard let inflated = colderZlibInflate(out) else { return nil }
        return String(data: inflated, encoding: .utf8)
    }

    func lyrics(for track: Track) async throws -> [LyricLine] {
        let hash = track.sid.uppercased()
        guard !hash.isEmpty else { return [] }
        do {
            let searchParams: [String: String] = [
                "duration": String(Int(min(max(track.duration, 0), 86400) * 1000)),
                "lrctxt": "1", "man": "no",
                "hash": hash, "keyword": "\(track.artist) \(track.title)",
            ]
            AppLog.debug("歌词", "酷狗歌词搜索开始")
            let search = try await lyricRequest(path: "/v1/search", params: searchParams)
            AppLog.debug("歌词", "酷狗歌词搜索完成")
            var candidates = (search["candidates"] as? [[String: Any]]) ?? []
            if candidates.isEmpty, let d = search["data"] as? [String: Any] {
                candidates = (d["candidates"] as? [[String: Any]]) ?? []
            }
            guard !candidates.isEmpty else {
                AppLog.warn("歌词", "酷狗歌词搜索无候选 《\(track.title)》")
                return []
            }
            // 候选不盲选第一个：按歌手/歌名包含 + 时长接近打分
            // （现场版/翻唱版候选常排前面，逐字时间轴对不上）。
            func candidateScore(_ c: [String: Any]) -> Int {
                var score = 0
                let singer = cdStr(c, "singer")
                let song = cdStr(c, "song")
                if !singer.isEmpty, track.artist.contains(singer) || singer.contains(track.artist) { score += 30 }
                if !song.isEmpty, track.title.contains(song) || song.contains(track.title) { score += 30 }
                let durMs = cdInt(c, "duration")
                if durMs > 0, track.duration > 0 {
                    let diff = abs(Double(durMs) / 1000 - track.duration)
                    if diff <= 3 { score += 20 } else if diff <= 8 { score += 10 }
                    else if diff > 20 { score -= 30 }
                }
                return score
            }
            let ranked = candidates.sorted { candidateScore($0) > candidateScore($1) }
            let first = ranked[0]
            AppLog.info("歌词", "酷狗歌词候选 \(candidates.count) 个 选歌手=\(cdStr(first, "singer")) 歌名=\(cdStr(first, "song")) 时长ms=\(cdInt(first, "duration")) 分数=\(candidateScore(first))")
            let id = cdStrOrNum(first, "id")
            let accesskey = cdStr(first, "accesskey")
            guard !id.isEmpty, !accesskey.isEmpty else { return [] }
            AppLog.debug("歌词", "酷狗歌词下载开始")
            let download = try await lyricRequest(path: "/download", params: [
                "ver": "1", "client": "mobi", "id": id, "accesskey": accesskey,
                "fmt": "krc", "charset": "utf8",
            ])
            let d = cdDict(download, "data")
            let content = cdStr(d, "content").isEmpty ? cdStr(download, "content") : cdStr(d, "content")
            guard !content.isEmpty else { return [] }
            // 解码分支（Folia decodeKugouDownloadedLyric 同款）：content 两种
            // 情况都是 base64；先解码，contenttype == 2 或解码后无 krc1 头
            // 才是明文，否则走 KRC 解码。
            guard let bytes = Data(base64Encoded: content, options: .ignoreUnknownCharacters) else { return [] }
            let contentType = cdInt(download, "contenttype") == 0 ? cdInt(d, "contenttype") : cdInt(download, "contenttype")
            let hasKrcHeader = bytes.count >= 4 && bytes.prefix(4) == Data("krc1".utf8)
            if contentType == 2 || !hasKrcHeader {
                guard let text = String(data: bytes, encoding: .utf8), !text.isEmpty else { return [] }
                let krc = parseKRC(text)
                return krc.isEmpty ? parseLRC(text) : krc
            }
            guard let decoded = Self.krcDecode(content) else {
                // KRC 解码失败（真机 1700 字节同型反复失败）退 fmt=lrc 明文。
                AppLog.warn("歌词", "KRC 解码失败，退 fmt=lrc")
                if let lrcDL = try? await lyricRequest(path: "/download", params: [
                    "ver": "1", "client": "mobi", "id": id,
                    "accesskey": accesskey, "fmt": "lrc", "charset": "utf8",
                ]) {
                    let ld = cdDict(lrcDL, "data")
                    let lc = cdStr(ld, "content").isEmpty ? cdStr(lrcDL, "content") : cdStr(ld, "content")
                    if let lb = Data(base64Encoded: lc, options: .ignoreUnknownCharacters),
                       let lt = String(data: lb, encoding: .utf8), !lt.isEmpty {
                        let lines = parseLRC(lt)
                        if !lines.isEmpty { return lines }
                    } else if !lc.isEmpty {
                        let lines = parseLRC(lc)
                        if !lines.isEmpty { return lines }
                    }
                }
                return []
            }
            AppLog.debug("歌词", "KRC 解码完成")
            let lines = parseKRC(decoded)
            AppLog.info("歌词", "酷狗 KRC 逐字 \(lines.count) 行")
            return lines.isEmpty ? parseLRC(krcToLrc(decoded)) : lines
        } catch {
            if isCancellationError(error) || Task.isCancelled {
                AppLog.debug("歌词", "酷狗歌词已取消（切歌）")
            } else {
                AppLog.warn("歌词", "酷狗歌词失败：\(error.localizedDescription) 《\(track.title)》")
            }
            return []
        }
    }

    // MARK: 歌单（端点见 Lizi FoliaKugou.swift topPlaylists/userPlaylists/
    // playlistTracks，只学流程）

    /// 标准版签名盐（top_playlist 等 body 的 key 用，与 body 的
    /// appid 1005 / clientver 20489 同族）。
    private static let androidStdSalt = "OIlwieks28dk2k092lksi2UIkp"

    /// signParamsKey：MD5(appid + 盐 + clientver + data)。
    private static func signParamsKey(data: String) -> String {
        ColderCrypto.md5Hex("1005" + androidStdSalt + "20489" + data)
    }

    /// 从回包里找第一支通用列表（歌单用）：先 data 字典、再顶层，
    /// 按给定键顺序找非空数组；data 本身是数组时直接用。
    private static func firstListArray(_ json: [String: Any]?, keys: [String]) -> [[String: Any]] {
        guard let json else { return [] }
        for holder in [json["data"], json] {
            guard let d = holder as? [String: Any] else { continue }
            for k in keys {
                if let arr = d[k] as? [[String: Any]], !arr.isEmpty { return arr }
            }
        }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        return []
    }

    /// 酷狗歌单行归一化：id 取 global_collection_id（详情取曲用）/
    /// specialid / id；封面走 coverOf（{size} 换尺寸、http 升 https）；
    /// 曲数取 song_count/count/m_count/total/music_num。
    private func kugouPlaylist(_ raw: [String: Any]) -> Playlist? {
        var sid = cdStrOrNum(raw, "global_collection_id")
        if sid.isEmpty { sid = cdStrOrNum(raw, "globalCollectionId") }
        if sid.isEmpty { sid = cdStrOrNum(raw, "specialid") }
        if sid.isEmpty { sid = cdStrOrNum(raw, "specialId") }
        if sid.isEmpty { sid = cdStrOrNum(raw, "id") }
        guard !sid.isEmpty else { return nil }
        let name = cdFirstStr(raw, "name", "listname", "specialname")
        var creator = cdFirstStr(raw, "nickname", "username", "creator_name", "list_create_username")
        if creator.isEmpty { creator = Self.artistsOf(raw).joined(separator: " / ") }
        // 精选歌单行曲数在 percount（2026-12-12 本地实测 special_list 行），
        // 我的歌单行在 count；都收。
        let trackCount = cdFirstInt(raw, "song_count", "count", "percount", "per_count", "m_count", "total", "music_num")
        // 歌单行封面只要小图：{size} 档从 640 降到 240（本地实测
        // 240 档 200、约 108KB，640 档约 547KB；大图在列表里加载慢、
        // AsyncImage 失败又不重试，真机大片蓝占位就是这么来的）。
        let cover = Self.coverOf(raw).replacingOccurrences(of: "/640/", with: "/240/")
        // 备用封面：pic 字段（精选行里是酷狗图标、我的歌单行里可能是
        // 真封面），主封面加载失败时界面退它，不直接蓝占位。
        var fallback = cdFirstStr(raw, "pic", "picUrl")
            .replacingOccurrences(of: "{size}", with: "240")
        if fallback.hasPrefix("//") { fallback = "https:" + fallback }
        if fallback.hasPrefix("http://") { fallback = "https://" + fallback.dropFirst("http://".count) }
        return Playlist(
            sid: sid, platform: platform,
            name: name.isEmpty ? "未命名歌单" : name,
            coverURL: cover.isEmpty ? nil : URL(string: cover),
            coverFallbackURL: (fallback.isEmpty || fallback == cover) ? nil : URL(string: fallback),
            trackCount: trackCount,
            creator: creator,
            kugouListId: {
                let direct = cdStrOrNum(raw, "listid")
                if !direct.isEmpty, direct != "0" { return direct }
                let created = cdStrOrNum(raw, "list_create_listid")
                if !created.isEmpty, created != "0" { return created }
                // global_collection_id 形如 collection_3_<userid>_<listid>_0
                let parts = sid.split(separator: "_")
                return parts.count >= 4 ? String(parts[3]) : ""
            }()
        )
    }

    /// 歌单接口失败原因：带接口路径 + http + 上游业务码 + 上游文案，
    /// 记 AppLog「酷狗歌单」并存进 ColderLoadErrors 给界面显示，
    /// 不再回空列表装「暂无歌单」。不记凭证。
    /// loginHint=true（我的歌单）时 http 200 + 上游拒 = 登录失效
    /// （本地实测：无 token 业务码 20010、假 token 20017，均 status=0）。
    private func playlistFailure(_ interface: String, kind: ColderLoadErrors.Kind,
                                 res: KGResponse, loginHint: Bool = false) -> NSError {
        let code = Self.upstreamErrorCode(res.json)
        let upstreamMsg = res.json.map { cdFirstStr($0, "errmsg", "error_msg", "error", "msg") } ?? ""
        let reason: String
        if loginHint && res.httpStatus == 200 {
            reason = "\(platformName)登录已失效，请到「我的」重新扫码登录"
        } else if !upstreamMsg.isEmpty {
            reason = upstreamMsg
        } else if res.json == nil {
            reason = "\(platformName)回包无法解析"
        } else {
            reason = "\(platformName)上游拒绝请求"
        }
        let text = "\(reason)（接口 \(interface)，http=\(res.httpStatus)，业务码=\(code)）"
        AppLog.error("酷狗歌单", text)
        ColderLoadErrors.record(text, platform: platform, kind: kind)
        return colderError(text, code: code == 0 ? 2 : code)
    }

    /// 网络层抛错（无 http/业务码）：同样带接口名记日志+存界面原因。
    private func playlistNetworkFailure(_ interface: String, kind: ColderLoadErrors.Kind,
                                        error: Error) -> NSError {
        // 任务取消（切平台/离页）不是失败：不记界面错误、不报失败。
        if (error as? URLError)?.code == .cancelled || error is CancellationError {
            AppLog.debug("酷狗歌单", "请求已取消（接口 \(interface)），不报失败")
            return colderError("cancelled", code: NSURLErrorCancelled)
        }
        let text = "\(platformName)歌单请求失败（接口 \(interface)）：\(error.localizedDescription)"
        AppLog.error("酷狗歌单", text)
        ColderLoadErrors.record(text, platform: platform, kind: kind)
        return colderError(text)
    }

    /// 推荐歌单（精选歌单）：POST 网关 /v2/special_recommend，
    /// x-router specialrec.service.kugou.com；body 为标准族
    /// appid 1005 / clientver 20489，key = signParamsKey(秒时间戳)，
    /// special_recommend 子对象带 withtag/withsong/sort 等；
    /// 回包歌单在 data.special_list。
    /// （Lizi 另有 yueku 热门歌单一条 http 明文路，iOS ATS 默认拦 http，
    /// 这里不走，只用网关 https 这条。）
    /// 本地实测（2026-12-12，无登录态原样复刻）：http 200、status=1、
    /// special_list 35 条；带假 token/假 Cookie 也不拒。失败一律抛错
    /// 并把业务码留给界面，不再静默回空。
    func recommendedPlaylists() async throws -> [Playlist] {
        let interface = "/v2/special_recommend"
        ColderLoadErrors.clear(platform: platform, kind: .recommendedPlaylists)
        let dev = device
        let sec = String(Int(Date().timeIntervalSince1970))
        let body: JVal = .o([
            ("appid", .i(1005)),
            ("mid", .s(dev.mid)),
            ("clientver", .i(20489)),
            ("platform", .s("android")),
            ("clienttime", .s(sec)),
            ("userid", .i(Int(login.userid) ?? 0)),
            ("module_id", .i(1)),
            ("page", .i(1)),
            ("pagesize", .i(30)),
            ("key", .s(Self.signParamsKey(data: sec))),
            ("special_recommend", .o([
                ("withtag", .i(1)), ("withsong", .i(1)), ("sort", .i(1)),
                ("ugc", .i(1)), ("is_selected", .i(0)), ("withrecommend", .i(1)),
                ("area_code", .i(1)), ("categoryid", .i(0)),
            ])),
            ("req_multi", .i(1)),
            ("retrun_min", .i(5)),
            ("return_special_falg", .i(1)),
        ])
        let res: KGResponse
        do {
            res = try await gateway(path: interface, method: "POST",
                                    body: body, xRouter: "specialrec.service.kugou.com")
        } catch {
            throw playlistNetworkFailure(interface, kind: .recommendedPlaylists, error: error)
        }
        guard Self.upstreamStatus(res.json) == 1 else {
            throw playlistFailure(interface, kind: .recommendedPlaylists, res: res)
        }
        let items = Self.firstListArray(res.json, keys: ["special_list", "list", "lists"])
        let playlists = items.compactMap { kugouPlaylist($0) }
        AppLog.info("酷狗歌单", "推荐歌单 \(interface) 原始=\(items.count) 解析=\(playlists.count)")
        guard !playlists.isEmpty else {
            let text = items.isEmpty
                ? "\(platformName)推荐歌单上游返回空列表（接口 \(interface)，业务码=\(Self.upstreamErrorCode(res.json))）"
                : "\(platformName)推荐歌单解析失败：原始 \(items.count) 条无一可用（接口 \(interface)）"
            AppLog.error("酷狗歌单", text)
            ColderLoadErrors.record(text, platform: platform, kind: .recommendedPlaylists)
            throw colderError(text)
        }
        return playlists
    }

    /// 我的歌单：POST 网关 /v7/get_all_list，x-router
    /// cloudlist.service.kugou.com；body {userid, token, total_ver 979,
    /// type 2, page, pagesize}，params {plat 1, userid, token}。
    /// 未登录回空（界面提示去登录）；已登录但上游拒（token 失效，
    /// 本地实测业务码 20010/20017）抛错带业务码，界面显示重登提示，
    /// 不再回空装「暂无歌单」。
    /// 行里 source == 2 或 musiclib_id 有真值的是收藏专辑，不是歌单，
    /// 滤掉；musiclib_id 只是带个 0/空值时不算专辑（旧写法
    /// `item["musiclib_id"] != nil` 会把带 0 值的普通歌单整批误杀）。
    func myPlaylists() async throws -> [Playlist] {
        guard isLoggedIn else { return [] }
        let interface = "/v7/get_all_list"
        ColderLoadErrors.clear(platform: platform, kind: .myPlaylists)
        guard !login.userid.isEmpty else {
            let text = "\(platformName)登录信息不完整（缺 userid），请重新登录（接口 \(interface)）"
            AppLog.error("酷狗歌单", text)
            ColderLoadErrors.record(text, platform: platform, kind: .myPlaylists)
            throw colderError(text)
        }
        // 凭证与“我的”页同一份（Keychain 经 CredentialBridge 读出）；
        // 只记有无和长度，不记值。dfid 为 "-" 时先注册设备再请求
        // （Coda 歌单操作前 preparePlaylistDevice 同款）。
        let dev0 = device
        AppLog.info("酷狗歌单", "我的歌单请求前 token长度=\(login.token.count) userid长度=\(login.userid.count) dfid=\(dev0.dfid == "-" ? "未注册" : "已注册") mid长度=\(dev0.mid.count)")
        if dev0.dfid == "-" {
            let ok = await registerDevice()
            AppLog.info("酷狗歌单", "dfid 未注册，先注册设备 结果=\(ok ? "成功" : "失败")")
        }
        var res = try await myPlaylistsRequest(interface)
        if Self.upstreamStatus(res.json) != 1 {
            // 上游拒先别误报失效：注册设备（刷新 dfid）后原样重试一次。
            let code = Self.upstreamErrorCode(res.json)
            AppLog.warn("酷狗歌单", "我的歌单首试被拒 业务码=\(code)，注册设备后重试一次")
            _ = await registerDevice()
            res = try await myPlaylistsRequest(interface)
        }
        guard Self.upstreamStatus(res.json) == 1 else {
            // 重试仍拒：调 user_verify 分清真失效还是接口拒绝。
            // 登录本身有效时不许显示“登录已失效”。
            let code = Self.upstreamErrorCode(res.json)
            let valid = await verifyLoginValid()
            AppLog.error("酷狗歌单", "我的歌单重试仍被拒 业务码=\(code) user_verify=\(valid.map { $0 ? "有效" : "失效" } ?? "未知")")
            let text: String
            if valid == false {
                text = "酷狗登录已失效，请重新登录（接口 \(interface)，http=\(res.httpStatus)，业务码=\(code)）"
            } else if valid == true {
                text = "酷狗歌单接口拒绝请求（业务码=\(code)），登录本身有效，请点重试或导出日志（接口 \(interface)）"
            } else {
                text = "酷狗我的歌单获取失败（接口 \(interface)，http=\(res.httpStatus)，业务码=\(code)），请点重试"
            }
            ColderLoadErrors.record(text, platform: platform, kind: .myPlaylists)
            throw colderError(text, code: code == 0 ? 2 : code)
        }
        let items = Self.firstListArray(res.json, keys: ["info", "list", "lists"])
        var filteredAlbums = 0
        var playlists = items.compactMap { item -> Playlist? in
            let musiclibId = cdStrOrNum(item, "musiclib_id").isEmpty
                ? cdStrOrNum(item, "musicLibId") : cdStrOrNum(item, "musiclib_id")
            if cdInt(item, "source") == 2 || (!musiclibId.isEmpty && musiclibId != "0") {
                filteredAlbums += 1
                return nil
            }
            return kugouPlaylist(item)
        }
        AppLog.info("酷狗歌单", "我的歌单 \(interface) 原始=\(items.count) 滤掉专辑=\(filteredAlbums) 解析=\(playlists.count) 无封面=\(playlists.filter { $0.coverURL == nil }.count) 行键=\(items.first?.keys.sorted().joined(separator: ",") ?? "无")")
        // 「我的喜欢」等行里常没封面字段：拿歌单第一首的封面补头像，
        // 不留蓝占位。只补无封面的（最多几个），失败留空不挡列表。
        for i in playlists.indices where playlists[i].coverURL == nil {
            if Task.isCancelled { break }
            if let first = (try? await playlistTracks(playlists[i]))?.first,
               let cover = first.coverURL {
                playlists[i].coverURL = cover
                AppLog.info("酷狗歌单", "歌单《\(playlists[i].name)》无封面，已用首曲封面补")
            }
        }
        if !items.isEmpty && playlists.isEmpty && filteredAlbums < items.count {
            let text = "\(platformName)我的歌单解析失败：原始 \(items.count) 条无一可用（接口 \(interface)）"
            AppLog.error("酷狗歌单", text)
            ColderLoadErrors.record(text, platform: platform, kind: .myPlaylists)
            throw colderError(text)
        }
        return playlists
    }

    /// get_all_list 单次请求，构造逐项照 Coda userPlaylists：
    /// body userid 为 Int、pagesize 200；query 参数带
    /// total_ver/type/page/pagesize/userid/token（旧写法 plat=1 +
    /// body userid 字符串与 Coda 不一致，已登录也被拒 20017）。
    /// 网关默认参数（dfid/mid/uuid/appid 3116/clientver 11440/
    /// clienttime/token/userid）+ android 签名 + Cookie 整罐同 gateway()。
    private func myPlaylistsRequest(_ interface: String) async throws -> KGResponse {
        let body: JVal = .o([
            ("total_ver", .i(979)),
            ("type", .i(2)),
            ("page", .i(1)),
            ("pagesize", .i(200)),
            ("userid", .i(Int(login.userid) ?? 0)),
            ("token", .s(login.token)),
        ])
        do {
            return try await gateway(path: interface, method: "POST",
                params: ["total_ver": "979", "type": "2", "page": "1",
                         "pagesize": "200", "userid": login.userid,
                         "token": login.token],
                body: body, xRouter: "cloudlist.service.kugou.com")
        } catch {
            throw playlistNetworkFailure(interface, kind: .myPlaylists, error: error)
        }
    }

    /// 登录有效性校验（Coda loginValidity 同款）：GET 网关
    /// /v1/user_verify，module_id=51，x-router trackercdngz；
    /// data.valid 1=有效 0=失效，查不到回 nil=未知（不当失效）。
    func verifyLoginValid() async -> Bool? {
        do {
            let res = try await gateway(path: "/v1/user_verify", method: "GET",
                params: ["module_id": "51"],
                xRouter: "trackercdngz.kugou.com")
            // 本地实测假 token：status=0、error_code=35005「token invalid」，
            // 这是明确失效，不是未知。
            if Self.upstreamErrorCode(res.json) == 35005 { return false }
            guard Self.upstreamStatus(res.json) == 1,
                  let data = res.json?["data"] as? [String: Any],
                  let valid = data["valid"] else { return nil }
            let flag = (valid as? NSNumber)?.intValue ?? (valid as? String).flatMap(Int.init)
            switch flag {
            case 1: return true
            case 0: return false
            default: return nil
            }
        } catch {
            AppLog.warn("酷狗歌单", "user_verify 请求失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 歌单歌曲：GET 网关 /pubsongs/v2/get_other_list_file_nofilt，
    /// params 带 global_collection_id（即歌单 sid）/ begin_idx / pagesize；
    /// 每页 100 首，最多翻 10 页，歌曲行走 firstSongArray + kugouTrack。
    /// 本地实测（2026-12-12，无登录态）：推荐歌单首条 gid 取曲
    /// http 200、status=1、data.songs 35 首、35 首全有 hash 与 cover。
    /// 详情是用户点开的歌单，无封面的歌不丢（requireCover=false，
    /// 界面渐变占位；封面规则只管 recommend/search 列表）。
    /// 第一页上游拒/网络失败抛错带业务码；已拿到歌后翻页失败只记
    /// 日志、保留已拿到的，不整页变空。
    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        let interface = "/pubsongs/v2/get_other_list_file_nofilt"
        ColderLoadErrors.clear(platform: platform, kind: .playlistTracks)
        guard !playlist.sid.isEmpty else {
            let text = "\(platformName)歌单 id 为空，无法取曲（接口 \(interface)）"
            AppLog.error("酷狗歌单", text)
            ColderLoadErrors.record(text, platform: platform, kind: .playlistTracks)
            throw colderError(text)
        }
        var tracks: [Track] = []
        var seen = Set<String>()
        for page in 0..<10 {
            let res: KGResponse
            do {
                res = try await gateway(
                    path: interface, method: "GET",
                    params: ["area_code": "1", "begin_idx": String(page * 100),
                             "plat": "1", "type": "1", "mode": "1", "personal_switch": "1",
                             "extend_fields": "abtags,hot_cmt,popularization",
                             "pagesize": "100",
                             "global_collection_id": playlist.sid])
            } catch {
                if tracks.isEmpty {
                    throw playlistNetworkFailure(interface, kind: .playlistTracks, error: error)
                }
                if (error as? URLError)?.code == .cancelled || error is CancellationError {
                    AppLog.debug("酷狗歌单", "歌单歌曲 \(interface) 第\(page + 1)页已取消，保留已取 \(tracks.count) 首")
                } else {
                    AppLog.warn("酷狗歌单", "歌单歌曲 \(interface) 第\(page + 1)页请求失败，保留已取 \(tracks.count) 首：\(error.localizedDescription)")
                }
                break
            }
            guard Self.upstreamStatus(res.json) == 1 else {
                if tracks.isEmpty {
                    throw playlistFailure(interface, kind: .playlistTracks, res: res)
                }
                AppLog.warn("酷狗歌单", "歌单歌曲 \(interface) 第\(page + 1)页上游拒 业务码=\(Self.upstreamErrorCode(res.json))，保留已取 \(tracks.count) 首")
                break
            }
            let rows = Self.firstSongArray(res.json)
            if rows.isEmpty {
                if page == 0 && playlist.trackCount > 0 {
                    let text = "\(platformName)歌单歌曲上游返回空列表（歌单标称 \(playlist.trackCount) 首，接口 \(interface)，业务码=\(Self.upstreamErrorCode(res.json))）"
                    AppLog.error("酷狗歌单", text)
                    ColderLoadErrors.record(text, platform: platform, kind: .playlistTracks)
                    throw colderError(text)
                }
                break
            }
            var parsedThisPage = 0
            for row in rows {
                if let track = kugouTrack(row, requireCover: false), !seen.contains(track.id) {
                    seen.insert(track.id)
                    tracks.append(track)
                    parsedThisPage += 1
                }
            }
            AppLog.info("酷狗歌单", "歌单歌曲 \(interface) 第\(page + 1)页 原始=\(rows.count) 解析=\(parsedThisPage) 累计=\(tracks.count)")
            if rows.count < 100 { break }
        }
        if tracks.isEmpty && playlist.trackCount > 0 {
            let text = "\(platformName)歌单歌曲解析失败：歌单标称 \(playlist.trackCount) 首但无一可用（接口 \(interface)）"
            AppLog.error("酷狗歌单", text)
            ColderLoadErrors.record(text, platform: platform, kind: .playlistTracks)
            throw colderError(text)
        }
        return tracks
    }
}


// MARK: - 酷狗云盘（我的云盘，网盘功能 2026-12-12）
//
// 流程照 lizikun 网盘做法（FoliaKugou user_cloud / user_cloud_url，只学
// 流程/接口）：
// - 列表：POST mcloudservice.kugou.com/v1/get_list，与 playlist_del 同一套
//   AES+RSA——body 是 AES 密文原始字节（不是 base64 串），params 带 RSA
//   PKCS1 大写 hex 的 p 与 signParamsKey(秒时间戳，标准 appid 1005 /
//   clientver 20489)；clearDefault 且不签名；回包 AES 解密。
// - 取链：GET 网关 /bsstrackercdngz/v2/query_musicclound_url，
//   key=signCloudKey（MD5("musicclound" + hash小写 + pid + 盐)）。
// 编排/匹配/缓存见 API/CloudDisk.swift；这里只提供单页列表与单首取链。

/// 云盘行：Track 之外还要 album_audio_id / audio_id，云盘取链要用，
/// Track 模型没有这两个字段，由 CloudDiskResolver 旁路缓存。
struct KugouCloudSong {
    var track: Track
    var albumAudioId: Int
    var audioId: Int
}

extension KugouAPIService {
    /// 云盘 key 盐（signCloudKey）。
    private static var signCloudKeySalt: String { "ebd1ac3134c880bda6a2194537843caa0162e2e7" }

    private static func signCloudKey(hash: String, pid: Int) -> String {
        ColderCrypto.md5Hex("musicclound" + hash + String(pid) + signCloudKeySalt)
    }

    /// 云盘列表一页（pagesize 上限 50）。未登录直接抛错（调用方先查登录态，
    /// 这里再守一道，不拿空 token 去打上游）。回包解不开/状态不对也抛错，
    /// 界面如实显示，不回空列表装没歌。
    func cloudSongs(page: Int, pagesize: Int = 50) async throws -> [KugouCloudSong] {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，云盘不可用") }
        // dfid 未注册时云盘必拒 20017（与会员/歌单同根）：先注册。
        if device.dfid == "-" {
            AppLog.info("云盘", "酷狗 dfid 未注册，先注册设备再拉云盘")
            _ = await registerDevice()
        }
        let clienttime = Int(Date().timeIntervalSince1970)
        let dataJSON = Self.jsonString(.o([
            ("page", .i(max(1, page))),
            ("pagesize", .i(min(max(pagesize, 1), 50))),
            ("getkmr", .i(1)),
        ]))
        guard let aes = Self.aesEncryptJSON(dataJSON) else {
            throw colderError("\(platformName)云盘请求加密失败")
        }
        let pJSON = Self.jsonString(.o([
            ("aes", .s(aes.key)),
            ("uid", .i(Int(login.userid) ?? 0)),
            ("token", .s(login.token)),
        ]))
        guard let p = rsaPKCS1EncryptHex(pJSON)?.uppercased(),
              let cipherBytes = Data(base64Encoded: aes.base64, options: .ignoreUnknownCharacters) else {
            throw colderError("\(platformName)云盘请求加密失败")
        }
        // 云盘双族依次试：扫码 token 发行 appid 与云盘族别真机未定
        // （标准族曾 20010、概念族 20017），两族都试并日志记业务码，
        // 任一成功即用；都失败报最后一族错误码。
        var families: [(appid: String, clientver: String, salt: String, name: String)] = [
            ("1005", "20489", "OIlwieks28dk2k092lksi2UIkp", "标准"),
            ("3116", "11440", Self.androidLiteSalt, "概念"),
        ]
        // 记住上次成功族别优先试：旧逻辑每页先打错族（20010）再打
        // 对族，云盘 423 首翻页请求翻倍、取链等云盘等到被切歌取消
        // （2026-12-13 日志）。
        if let good = UserDefaults.standard.string(forKey: "colder.\(platform.rawValue).cloudFamily"),
           let idx = families.firstIndex(where: { $0.name == good }), idx > 0 {
            families.swapAt(0, idx)
        }
        var plain: [String: Any] = [:]
        var lastErr = 0
        for fam in families {
            let params: [String: String] = [
                "clienttime": String(clienttime),
                "mid": device.mid,
                "key": ColderCrypto.md5Hex(fam.appid + fam.salt + fam.clientver + String(clienttime)),
                "clientver": fam.clientver,
                "appid": fam.appid,
                "p": p,
            ]
            let res = try await gateway(path: "/v1/get_list",
                                        baseURL: "https://mcloudservice.kugou.com",
                                        method: "POST", params: params,
                                        bodyRaw: cipherBytes,
                                        clearDefault: true, skipSignature: true)
            let candidate: [String: Any]?
            if let decrypted = Self.aesDecryptJSON(res.raw.base64EncodedString(), key: aes.key) {
                candidate = decrypted
            } else { candidate = res.json }
            guard let cand = candidate else {
                AppLog.error("云盘", "酷狗云盘\(fam.name)族回包解不开 http=\(res.httpStatus) 字节=\(res.raw.count)")
                continue
            }
            let st = Self.upstreamStatus(cand)
            let ec = Self.upstreamErrorCode(cand)
            AppLog.info("云盘", "酷狗云盘\(fam.name)族 status=\(st) error_code=\(ec) dfid=\(device.dfid == "-" ? "未注册" : "已注册") token长度=\(login.token.count)")
            plain = cand
            lastErr = ec
            if st == 1 {
                UserDefaults.standard.set(fam.name, forKey: "colder.\(platform.rawValue).cloudFamily")
                break
            }
        }
        guard Self.upstreamStatus(plain) == 1 else {
            throw colderError("\(platformName)云盘加载失败（error_code=\(lastErr)，登录可能已过期，请重新扫码）")
        }
        let rows = Self.firstSongArray(plain)
        let songs = rows.compactMap { row -> KugouCloudSong? in
            guard let track = kugouTrack(row, requireCover: false) else { return nil }
            let audioInfo = (row["audio_info"] as? [String: Any]) ?? (row["audioInfo"] as? [String: Any]) ?? [:]
            var albumAudioId = cdFirstInt(row, "album_audio_id", "albumAudioId", "album_audioId")
            if albumAudioId == 0 { albumAudioId = cdFirstInt(audioInfo, "album_audio_id", "albumAudioId") }
            var audioId = cdFirstInt(row, "audio_id", "audioId")
            if audioId == 0 { audioId = cdFirstInt(audioInfo, "audio_id", "audioId") }
            return KugouCloudSong(track: track, albumAudioId: albumAudioId, audioId: audioId)
        }
        AppLog.info("云盘", "酷狗云盘列表第 \(page) 页：上游 \(rows.count) 行，归一化 \(songs.count) 首")
        return songs
    }

    /// 云盘取链：hash + album_audio_id + audio_id + 歌名。
    /// 云盘文件实际档位未知，调用方 quality 回空串，不硬编 flac。
    func cloudStreamURL(hash: String, name: String, albumAudioId: Int, audioId: Int) async throws -> URL {
        let h = hash.lowercased()
        guard !h.isEmpty else { throw colderError("\(platformName)云盘歌曲 hash 为空") }
        let params: [String: String] = [
            "hash": h, "ssa_flag": "is_fromtrack", "version": "20102", "ssl": "0",
            "album_audio_id": String(albumAudioId), "pid": "20026",
            "audio_id": String(audioId),
            "kv_id": "2", "key": Self.signCloudKey(hash: h, pid: 20026),
            "bucket": "musicclound", "name": name, "with_res_tag": "0",
        ]
        let res = try await withRegisterRetry {
            try await gateway(path: "/bsstrackercdngz/v2/query_musicclound_url",
                              method: "GET", params: params)
        }
        var payload = cdDict(res.json ?? [:], "data")
        if payload.isEmpty { payload = res.json ?? [:] }
        guard let urlStr = Self.audioUrlOf(payload["url"] ?? payload["play_url"]),
              let url = URL(string: urlStr) else {
            AppLog.error("云盘", "酷狗云盘取链无地址 http=\(res.httpStatus) status=\(Self.upstreamStatus(res.json)) error_code=\(Self.upstreamErrorCode(res.json))")
            throw colderError("\(platformName)云盘取链失败")
        }
        AppLog.info("云盘", "酷狗云盘取链成功 地址=\(AppLog.safeURLString(urlStr)) 长度=\(urlStr.count)")
        return url
    }
}

// MARK: - 评论（网关 /mcomment/v1/cmtlist，须 mixsongid）
extension KugouAPIService {
    func comments(for track: Track) async throws -> [SongComment] { try await comments(for: track, page: 0) }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        // 主路：mcomment 旧接口 extdata=歌曲 hash（=sid），匿名实测通
        // （2026-12-13 本地实测回 list）。网关 cmtlist 真机回 15 字节
        // 空包 status=0，只作兜底。
        if track.sid.count == 32,
           let url = URL(string: "https://mcomment.kugou.com/index.php?r=commentsv2/getCommentWithLike&code=fc4be23b4e972707f36b8a828a93ba8a&extdata=\(track.sid)&p=\(page + 1)&pagesize=50"),
           let (data, resp) = try? await ColderHTTP.fetch(url: url, headers: [
               "Referer": "https://www.kugou.com/", "User-Agent": "Mozilla/5.0"], timeout: 15),
           resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) {
            let out = Self.extractComments(cdArr(obj, "list"))
            AppLog.info("酷狗", "评论取到 \(out.count) 条（旧接口）page=\(page)")
            if !out.isEmpty { return out }
            // 翻页到尾回空表是正常结束，不抛错（真机「加载更多
            // 失败：酷狗评论 HTTP 200」，2026-12-13 日志）。
            if page > 0 { return [] }
        }
        var mix = track.extraId ?? ""
        if mix.isEmpty {
            // 旧队列/云盘歌没存 mixsongid：按歌名+歌手搜一遍，hash 对上取。
            let found = (try? await anonymousSearch(
                keyword: "\(track.title) \(track.artist)", pagesize: 10)) ?? []
            mix = found.first { $0.sid.uppercased() == track.sid.uppercased() }?.extraId
                ?? found.first?.extraId ?? ""
        }
        guard !mix.isEmpty else {
            throw colderError("\(platformName)评论：没拿到 mixsongid，这首歌暂时看不了评论")
        }
        let res = try await gateway(path: "/mcomment/v1/cmtlist", method: "POST",
            params: ["ver": "6", "mixsongid": mix, "need_show_image": "1",
                     "p": String(page + 1), "pagesize": "50", "show_classify": "1",
                     "show_hotword_list": "1", "extdata": "0",
                     "code": "fc4be23b4e972707f36b8a828a93ba8a"],
            xRouter: "mcomment.kugou.com")
        guard let json = res.json else {
            if page > 0 { return [] }
            throw colderError("\(platformName)评论 HTTP \(res.httpStatus)")
        }
        let out = Self.extractComments(json)
        AppLog.info("酷狗", "评论取到 \(out.count) 条 status=\(Self.upstreamStatus(json)) error_code=\(Self.upstreamErrorCode(json))")
        if out.isEmpty && Self.upstreamStatus(json) == 0 {
            throw colderError("\(platformName)评论被拒（error_code \(Self.upstreamErrorCode(json))）")
        }
        return out
    }

    private static func commentTime(_ d: [String: Any]) -> TimeInterval {
        let n = cdFirstInt(d, "time", "create_time")
        if n > 0 { return TimeInterval(n) }
        let s = cdStr(d, "addtime")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: s)?.timeIntervalSince1970 ?? 0
    }

    /// 回包层级各版本不一：递归找带 content+昵称的字典归一化。
    private static func extractComments(_ obj: Any) -> [SongComment] {
        var out: [SongComment] = []; var seen = Set<String>()
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                let content = cdFirstStr(d, "content", "comment_content", "msg")
                let nick = cdFirstStr(d, "user_name", "nickname", "username", "nick")
                if !content.isEmpty && !nick.isEmpty && seen.insert(nick + content).inserted {
                    let like = cdDict(d, "like")
                    out.append(SongComment(
                        id: cdFirstStr(d, "id", "comment_id", "cid").isEmpty
                            ? nick + content : cdFirstStr(d, "id", "comment_id", "cid"),
                        nickname: nick,
                        avatarURL: URL(string: cdFirstStr(d, "user_pic", "avatar", "user_img", "pic")),
                        content: content,
                        likedCount: max(cdFirstInt(d, "like_count", "praise_count", "count"),
                                        cdInt(like, "count")),
                        time: Self.commentTime(d),
                        hot: cdInt(d, "is_hot") == 1))
                }
                for child in d.values { walk(child) }
            } else if let a = v as? [Any] {
                for child in a { walk(child) }
            }
        }
        walk(obj)
        return out
    }

    func postComment(for track: Track, content: String) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，登录后才能发评论") }
        guard track.sid.count == 32 else { throw colderError("\(platformName)发评论：这首歌没有 hash") }
        var comps = URLComponents(string: "https://mcomment.kugou.com/index.php")!
        comps.queryItems = [
            ("r", "commentsv2/addcomment"),
            ("code", "fc4be23b4e972707f36b8a828a93ba8a"),
            ("extdata", track.sid.lowercased()), ("content", content), ("mixsongid", track.extraId ?? ""),
            ("userid", login.userid), ("token", login.token),
            ("clienttime", String(Int(Date().timeIntervalSince1970))),
            ("mid", device.mid), ("appid", Self.liteAppid),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps.url else { throw colderError("\(platformName)发评论请求构造失败") }
        var headers = ["Referer": "https://www.kugou.com/", "User-Agent": "Mozilla/5.0"]
        if let cookie = webCookieHeader { headers["Cookie"] = cookie }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("\(platformName)发评论 HTTP \(resp.statusCode)")
        }
        let status = Self.upstreamStatus(obj)
        AppLog.info("酷狗", "发评论 status=\(status) err=\(Self.upstreamErrorCode(obj)) msg=\(cdStr(obj, "msg"))")
        guard status == 1 else {
            throw colderError("\(platformName)发评论失败\(cdStr(obj, "msg").isEmpty ? "" : "：\(cdStr(obj, "msg"))")（err \(Self.upstreamErrorCode(obj))）")
        }
    }

    /// report_history 失败熔断：真机 http=502 反复重试只会刷请求
    /// （2026-12-14 日志 43 次），失败后 30 分钟内不再发。
    private static var lastReportHistoryFailureAt: Date?

    func reportListening(track: Track, seconds: Int) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，听歌时长不上报") }
        // 熔断已删（2026-12-16 日志熔断 27 次秒数全丢）：失败由
        // ListeningSyncStore 待同步队列保留 + 10 分钟退避重试。
        // 播放历史上报（persnfm profile sync）：client_playlist 行
        // A=3 长播(>120s)/A=4 短播。旧构造三处错（对照公开
        // kugou_sdk recommend/request.rs 的 ReportHistoryRequest）：
        // ① 路径 /persnfm/v1/report_history + x-router 指回网关
        //    自身，网关无此路由恒 http=502；带 x-router 时路径不
        //    带服务前缀（cloudlist 同款教训），应 /v1/report_history
        //    + x-router persnfm.service.kugou.com，兜底带前缀
        //    /persnfm.service/v1/report_history 不带 x-router。
        // ② 行字段 s 是播放来源位集不是秒数，旧版把收听秒数塞进
        //    s；正确行是 A/h/m(数字)/T(周桶)/C=1，s/f 省略。
        // ③ body 缺 action=sync/mode/playlist_ver/complete 与
        //    appid/clientver/platform/mid/area_code，userid 应为
        //    数字。body 的 key 字段公式未核实，不编造、省略，
        //    网关 query 签名照常带。
        let action = seconds > 120 ? 3 : 4
        do {
            try await persnfmReportHistory(row: Self.clientPlaylistRow(
                action: action, track: track, flag: nil), seconds: seconds)
            Self.lastReportHistoryFailureAt = nil
        } catch {
            Self.lastReportHistoryFailureAt = Date()
            throw error
        }
    }

    /// client_playlist 行：A 动作 / h hash / m mixsongid（数字，
    /// 无则省略）/ T 周桶（(nowMs-1514131200001)/604800000）/
    /// C 次数=1 / f 标记（我喜欢=32，播放行省略）。
    private static func clientPlaylistRow(action: Int, track: Track, flag: Int?) -> JVal {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let weekBucket = max(0, Int((nowMs - 1_514_131_200_001) / 604_800_000))
        var row: [(String, JVal)] = [("A", .i(action)), ("h", .s(track.sid))]
        if let mix = Int(track.extraId ?? ""), mix > 0 { row.append(("m", .i(mix))) }
        row.append(("T", .i(weekBucket)))
        row.append(("C", .i(1)))
        if let flag { row.append(("f", .i(flag))) }
        return .o(row)
    }

    private func persnfmReportHistory(row: JVal, seconds: Int) async throws {
        let clienttime = Int(Date().timeIntervalSince1970)
        // body 必须带 key=sign_params_key(lite 族)：旧版省略，
        // 真机恒 err=200101（2026-12-16 日志）。公式与标准族
        // signParamsKey 同形，换 lite appid/盐/clientver。
        let key = ColderCrypto.md5Hex(
            Self.liteAppid + Self.androidLiteSalt + Self.liteClientver + String(clienttime))
        let body: JVal = .o([
            ("appid", .i(Int(Self.liteAppid) ?? 3116)),
            ("clientver", .i(Int(Self.liteClientver) ?? 11440)),
            ("clienttime", .i(clienttime)),
            ("platform", .s("android")), ("mid", .s(device.mid)),
            ("area_code", .s("1")), ("key", .s(key)),
            ("userid", .i(Int(login.userid) ?? 0)), ("token", .s(login.token)),
            ("action", .s("sync")), ("mode", .s("normal")),
            ("playlist_ver", .i(2)), ("complete", .i(1)),
            ("client_playlist", .a([row])),
        ])
        let routes: [(String, String?)] = [
            ("/v1/report_history", "persnfm.service.kugou.com"),
            ("/persnfm.service/v1/report_history", nil),
        ]
        var lastError: Error?
        for (path, router) in routes {
            do {
                let res = try await gateway(path: path, method: "POST",
                                            params: [:], body: body, xRouter: router)
                let status = Self.upstreamStatus(res.json)
                let err = Self.upstreamErrorCode(res.json)
                let msg = cdFirstStr(res.json ?? [:], "error", "error_msg", "msg")
                AppLog.info("酷狗", "听歌时长上报 \(seconds)s \(path) x-router=\(router ?? "无") http=\(res.httpStatus) status=\(status) err=\(err)\(msg.isEmpty ? "" : " msg=\(msg)")")
                if res.httpStatus == 200, status == 1 { return }
                lastError = colderError("\(platformName)听歌时长上报失败（http \(res.httpStatus) err \(err)）")
            } catch {
                lastError = error
                AppLog.warn("酷狗", "听歌时长上报 \(path) 请求失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? colderError("\(platformName)听歌时长上报失败")
    }


    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，先登录") }
        if device.dfid == "-" { _ = await registerDevice() }
        var listId = playlist.kugouListId
        if listId.isEmpty || listId == "0" {
            let parts = playlist.sid.split(separator: "_")
            if parts.count >= 4 { listId = String(parts[3]) }
        }
        guard let lid = Int(listId), lid > 0 else { throw colderError("\(platformName)歌单缺 listid，刷新后再加") }
        let song: JVal = .o([("number", .i(1)), ("hash", .s(track.sid.lowercased())),
                             ("mixsongid", .i(Int(track.extraId ?? "") ?? 0)),
                             ("name", .s("\(track.artist) - \(track.title)")),
                             ("size", .i(0)), ("sort", .i(0)), ("timelen", .i(0)),
                             ("bitrate", .i(0)), ("album_id", .i(0))])
        var lastErr = 0
        for path in ["/v6/add_song", "/v5/add_song"] {
            let body: JVal = .o([("userid", .i(Int(login.userid) ?? 0)), ("token", .s(login.token)),
                                 ("listid", .i(lid)), ("list_ver", .i(0)), ("type", .i(0)),
                                 ("slow_upload", .i(1)), ("scene", .s("false;null")),
                                 ("data", .a([song]))])
            do {
                let res = try await gateway(path: path, method: "POST",
                    params: ["last_time": String(Int(Date().timeIntervalSince1970)),
                             "last_area": "gztx", "userid": login.userid, "token": login.token],
                    body: body, xRouter: "cloudlist.service.kugou.com")
                let status = Self.upstreamStatus(res.json)
                lastErr = Self.upstreamErrorCode(res.json)
                AppLog.info("歌单", "酷狗加入歌单《\(playlist.name)》\(path) http=\(res.httpStatus) status=\(status) err=\(lastErr)")
                if res.httpStatus == 200, status == 1 { return }
            } catch { AppLog.warn("歌单", "酷狗加入歌单 \(path) 失败：\(error.localizedDescription)") }
        }
        throw colderError("\(platformName)加入歌单失败 err=\(lastErr)")
    }

    func setLiked(track: Track, liked: Bool) async throws {
        guard isLoggedIn else { throw colderError("\(platformName)未登录，喜欢同步不了，先登录") }
        // 先找「我喜欢」歌单 listid；旧路径 /cloudlist/v1/add_song
        // 真机 http=404（2026-12-13 日志）。cloudlist 服务正确前缀
        // 是 /cloudlist.service/v5/（add_list 同款），多路径依次试，
        // 逐路记 http/status/err；全灭时喜欢走收藏上报兜底。
        if device.dfid == "-" { _ = await registerDevice() }
        var listId = ""
        if let mine = try? await myPlaylists(),
           let fav = mine.first(where: { $0.name.contains("我喜欢") || $0.name.contains("默认收藏") }) {
            // sid 是 global_collection_id（collection_3_…），Int() 必失败变 0，
            // 真机 err=30203 就是 listid=0；必须用数字 listid。
            listId = fav.kugouListId
            if listId.isEmpty || listId == "0" {
                let parts = fav.sid.split(separator: "_")
                if parts.count >= 4 { listId = String(parts[3]) }
            }
            AppLog.info("酷狗", "喜欢同步目标歌单《\(fav.name)》listid已拿到=\(!listId.isEmpty && listId != "0") 首数=\(fav.trackCount)")
        }
        var lastErr = 0
        if !listId.isEmpty {
            // Coda 构造：/v6/add_song（删 /v4/delete_songs），
            // body 带 list_ver/type/slow_upload/scene，资源行带
            // number/size/sort/timelen/bitrate。旧 /cloudlist.service
            // 前缀真机 404、/v5 err=20010（2026-12-13 日志）。
            let paths = liked ? ["/v6/add_song", "/v5/add_song"]
                              : ["/v4/delete_songs", "/v5/del_song"]
            let song: JVal = .o([("number", .i(1)),
                                 ("hash", .s(track.sid.lowercased())),
                                 ("mixsongid", .i(Int(track.extraId ?? "") ?? 0)),
                                 ("name", .s("\(track.artist) - \(track.title)")),
                                 ("size", .i(0)), ("sort", .i(0)),
                                 ("timelen", .i(0)),
                                 ("bitrate", .i(0)), ("album_id", .i(0))])
            for path in paths {
                let body: JVal = .o([("userid", .i(Int(login.userid) ?? 0)),
                                     ("token", .s(login.token)),
                                     ("listid", .i(Int(listId) ?? 0)),
                                     ("list_ver", .i(0)), ("type", .i(0)),
                                     ("slow_upload", .i(1)),
                                     ("scene", .s("false;null")),
                                     ("data", .a([song]))])
                do {
                    let res = try await gateway(path: path, method: "POST",
                        params: ["last_time": String(Int(Date().timeIntervalSince1970)),
                                 "last_area": "gztx",
                                 "userid": login.userid, "token": login.token],
                        body: body, xRouter: "cloudlist.service.kugou.com")
                    let status = Self.upstreamStatus(res.json)
                    lastErr = Self.upstreamErrorCode(res.json)
                    AppLog.info("酷狗", "喜欢同步 \(path) liked=\(liked) http=\(res.httpStatus) status=\(status) err=\(lastErr)")
                    if res.httpStatus == 200, status == 1 {
                        if let mine = try? await myPlaylists(),
                           let fav = mine.first(where: { $0.name.contains("我喜欢") }) {
                            AppLog.info("酷狗", "喜欢同步后我喜欢首数=\(fav.trackCount)")
                        }
                        return
                    }
                } catch {
                    AppLog.warn("酷狗", "喜欢同步 \(path) 请求失败：\(error.localizedDescription)")
                }
            }
        }
        if liked {
            // 收藏上报 A=1 f|=32（我喜欢标记）兜底；路由/行构造
            // 与听歌时长共用 persnfmReportHistory（旧 /persnfm/…
            // 路径恒 502）。
            do {
                try await persnfmReportHistory(row: Self.clientPlaylistRow(
                    action: 1, track: track, flag: 32), seconds: 0)
                AppLog.info("酷狗", "喜欢收藏上报成功")
                return
            } catch {
                AppLog.warn("酷狗", "喜欢收藏上报失败：\(error.localizedDescription)")
            }
        }
        throw colderError("\(platformName)喜欢同步失败（err \(lastErr)）")
    }
    // MARK: - 概念版听歌领会员（只供 .kugouLite 登录后调用）

    private static func conceptFindInt(_ obj: Any?, keys: [String]) -> Int? {
        if let d = obj as? [String: Any] {
            for k in keys where d[k] != nil {
                let v = cdNum(d[k])
                if v != 0 || (d[k] as? NSNumber)?.intValue == 0 { return v }
            }
            for v in d.values {
                if let found = conceptFindInt(v, keys: keys) { return found }
            }
        } else if let a = obj as? [Any] {
            for v in a {
                if let found = conceptFindInt(v, keys: keys) { return found }
            }
        }
        return nil
    }

    private static func conceptKeys(_ json: [String: Any]?) -> String {
        guard let json else { return "无" }
        var keys = Set(json.keys)
        if let data = json["data"] as? [String: Any] {
            keys.formUnion(data.keys.map { "data.\($0)" })
        }
        return keys.sorted().joined(separator: ",")
    }

    private func conceptStep(_ step: String, _ res: KGResponse) -> ConceptVipStepResult {
        let status = Self.upstreamStatus(res.json)
        var err = Self.upstreamErrorCode(res.json)
        if err == 0, let data = res.json?["data"] as? [String: Any] {
            err = Self.upstreamErrorCode(data)
        }
        var msg = cdFirstStr(res.json ?? [:], "error_msg", "error", "msg", "message")
        if msg.isEmpty, let data = res.json?["data"] as? [String: Any] {
            msg = cdFirstStr(data, "error_msg", "error", "msg", "message")
        }
        let ok = res.httpStatus == 200 && status == 1 && err == 0
        AppLog.info("概念版会员", "接口=\(step) http=\(res.httpStatus) status=\(status) err=\(err) msg=\(msg) 回包键=\(Self.conceptKeys(res.json))")
        return ConceptVipStepResult(step: step, ok: ok, http: res.httpStatus,
                                    status: status, err: err, msg: msg,
                                    keys: Self.conceptKeys(res.json))
    }

    // grade 上游是 userinfo.user.kugou.com/v2/get_grade_info，
    // 不是 KuGouMusicApi 本地路由名 /user/grade/info（旧版误当上游
    // 路径，恒打错）。query 只有 dfid，clearDefault+skipSignature，
    // 业务字段全在 body；p=RSA 无填充右补零大写 hex，
    // key=MD5("3116"+lite盐+"10597"+clienttime)。
    private func conceptGradeRequest(diffSec: Int?, baselineDSec: Int) async throws -> KGResponse {
        let clienttime = Int(Date().timeIntervalSince1970)
        let userid = Int(login.userid) ?? 0
        let plain: String
        if let diffSec {
            let md5 = ColderCrypto.md5Hex("\(baselineDSec)\(diffSec)00")
            plain = Self.jsonString(.o([("token", .s(login.token)), ("md5", .s(md5))]))
        } else {
            plain = Self.jsonString(.o([("clienttime", .i(clienttime)), ("userid", .i(userid))]))
        }
        guard let p = rsaRawRightPaddedHex(plain) else {
            throw colderError("概念版 grade 参数加密失败")
        }
        var pairs: [(String, JVal)] = [
            ("mid", .s(device.mid)), ("type", .i(1)), ("uuid", .s("-")),
            ("userid", .i(userid)),
        ]
        if let diffSec {
            pairs += [("d_sec", .i(baselineDSec)), ("diff_sec", .i(diffSec)),
                      ("y_type", .i(0)), ("m_type", .i(0))]
        }
        pairs += [("p", .s(p)), ("appid", .s("3116")), ("clientver", .s("10597")),
                  ("clienttime", .i(clienttime)),
                  ("key", .s(ColderCrypto.md5Hex("3116" + Self.androidLiteSalt + "10597" + String(clienttime))))]
        let thash = String(format: "%07x", Int.random(in: 0...0xFFFFFFF))
        return try await gateway(
            path: "/v2/get_grade_info", baseURL: "http://userinfo.user.kugou.com",
            method: "POST", params: ["dfid": device.dfid], body: .o(pairs),
            clearDefault: true, skipSignature: true,
            extraHeaders: [
                "Content-Type": "text/plain;charset=ISO-8859-1",
                "User-Agent": "Android15-1070-10597-201-0-get_user_grade_info-wifi",
                "KG-THash": thash, "KG-Rec": "1", "KG-RC": "1",
            ])
    }

    private func conceptGradeInfo(_ res: KGResponse) -> ConceptGradeInfo {
        ConceptGradeInfo(
            dSec: Self.conceptFindInt(res.json, keys: ["d_sec", "dSec"]),
            level: Self.conceptFindInt(res.json, keys: ["p_grade", "level", "grade", "lv"]),
            keys: Self.conceptKeys(res.json))
    }

    /// 服务端听歌累计/等级查询：POST userinfo /v2/get_grade_info。
    func conceptGradeQuery() async throws -> ConceptGradeInfo {
        // 概念版听歌进度 + 酷狗/概念版平台等级（p_grade）共用；
        // 主号走同一 get_grade_info，查不到由调用方如实不显示。
        guard platform == .kugouLite || platform == .kugou, isLoggedIn else {
            throw colderError("酷狗未登录，听歌进度查不了")
        }
        if device.dfid == "-" { _ = await registerDevice() }
        let res = try await conceptGradeRequest(diffSec: nil, baselineDSec: 0)
        let status = Self.upstreamStatus(res.json)
        let err = Self.upstreamErrorCode(res.json)
        AppLog.info("概念版会员", "接口=grade查询 http=\(res.httpStatus) status=\(status) err=\(err) d_sec=\(Self.conceptFindInt(res.json, keys: ["d_sec", "dSec"]).map(String.init) ?? "无") p_grade=\(Self.conceptFindInt(res.json, keys: ["p_grade"]).map(String.init) ?? "无") 回包键=\(Self.conceptKeys(res.json))")
        guard res.httpStatus == 200, status == 1 else {
            throw colderError("概念版听歌进度查询失败（http \(res.httpStatus) err \(err)）")
        }
        return conceptGradeInfo(res)
    }

    /// 上报真实播放增量：先查询取 d_sec 基线，再同接口带
    /// d_sec/diff_sec 上报；酷狗曲目另做听歌打卡+播放历史关联。
    func conceptGradeReport(diffSec: Int, track: Track?) async throws -> ConceptGradeInfo {
        guard platform == .kugouLite, isLoggedIn else {
            throw colderError("酷狗概念版未登录，听歌时长不上报")
        }
        guard diffSec > 0 else { return try await conceptGradeQuery() }
        if device.dfid == "-" { _ = await registerDevice() }
        let baseline = try await conceptGradeQuery().dSec ?? 0
        let res = try await conceptGradeRequest(diffSec: diffSec, baselineDSec: baseline)
        let status = Self.upstreamStatus(res.json)
        let err = Self.upstreamErrorCode(res.json)
        AppLog.info("概念版会员", "接口=grade上报 基线d_sec=\(baseline) diff_sec=\(diffSec) http=\(res.httpStatus) status=\(status) err=\(err) d_sec=\(Self.conceptFindInt(res.json, keys: ["d_sec", "dSec"]).map(String.init) ?? "无") 回包键=\(Self.conceptKeys(res.json))")
        guard res.httpStatus == 200, status == 1, err == 0 else {
            throw colderError("概念版听歌时长上报失败（http \(res.httpStatus) err \(err)）")
        }
        if let track, track.platform == .kugou,
           let mix = Int(track.extraId ?? ""), mix > 0 {
            // 听歌打卡（有酷狗 mixsongid 时）：err 130012=今日已领，
            // 视为已打卡成功态，只记日志不推翻时长上报。
            if let chk = try? await gateway(
                path: "/youth/v2/report/listen_song", method: "POST",
                params: ["clientver": "10566"],
                body: .o([("mixsongid", .i(mix))])) {
                var step = conceptStep("听歌打卡", chk)
                if step.err == 130012 {
                    step.ok = true
                    AppLog.info("概念版会员", "接口=听歌打卡 err=130012 今日已领，视为已打卡")
                }
            }
            // 播放历史 upload_songs：plat=3、userid 字符串。
            let song: JVal = .o([("mxid", .i(mix)), ("op", .i(1)),
                                 ("ot", .i(Int(Date().timeIntervalSince1970))),
                                 ("pc", .i(1))])
            if let hist = try? await gateway(
                path: "/playhistory/v1/upload_songs", method: "POST",
                body: .o([("plat", .i(3)),
                          ("userid", .s(login.userid)),
                          ("token", .s(login.token)),
                          ("songs", .a([song]))])) {
                _ = conceptStep("播放历史关联", hist)
            }
        }
        return conceptGradeInfo(res)
    }

    /// 听歌打卡：POST /youth/v2/report/listen_song，body mixsongid。
    /// 与 grade 时长上报解耦——grade 失败不能连带挡住打卡/领取
    /// （2026-12-19 用户报领取失败，旧版打卡只在 grade 成功后
    /// 且带酷狗曲目时才跑）。err 130012=今日已打卡，成功态。
    func conceptListenCheckin(mixsongid: Int) async -> ConceptVipStepResult {
        guard platform == .kugouLite, isLoggedIn, mixsongid > 0 else {
            return ConceptVipStepResult(step: "听歌打卡", ok: false, http: 0,
                                         status: 0, err: 0, msg: "无酷狗曲目可打卡", keys: "无")
        }
        if device.dfid == "-" { _ = await registerDevice() }
        do {
            let res = try await withRegisterRetry {
                try await gateway(path: "/youth/v2/report/listen_song", method: "POST",
                                  params: ["clientver": "10566"],
                                  body: .o([("mixsongid", .i(mixsongid))]))
            }
            var step = conceptStep("听歌打卡", res)
            if step.err == 130012 {
                step.ok = true
                step.msg = "今日已打卡"
                AppLog.info("概念版会员", "接口=听歌打卡 err=130012 今日已打卡，视为成功态")
            }
            return step
        } catch {
            AppLog.warn("概念版会员", "接口=听歌打卡 请求失败：\(AppLog.scrub(error.localizedDescription))")
            return ConceptVipStepResult(step: "听歌打卡", ok: false, http: 0,
                                         status: 0, err: 0, msg: error.localizedDescription, keys: "无")
        }
    }

    /// 官方听歌领取：参数全在 query、无 body、form-urlencoded 头。
    /// receive source_id=90139（上游现行值，旧版误写 90137 会被拒）、
    /// receive_day=当日，err 131001=今日已领（成功态）；
    /// 升级 query kugouid+ad_type=1，只在领取成功后跑。
    /// 成功判定只看领取步，升级失败不推翻领取、升级成功不冒充领取。
    func conceptClaimListenVip(receiveDay: String) async -> [ConceptVipStepResult] {
        guard platform == .kugouLite, isLoggedIn else {
            return [ConceptVipStepResult(step: "听歌领取一天VIP", ok: false, http: 0,
                                         status: 0, err: 0, msg: "概念版未登录", keys: "无")]
        }
        if device.dfid == "-" { _ = await registerDevice() }
        AppLog.info("概念版会员", "领取准备 dfid已注册=\(device.dfid != "-") receive_day=\(receiveDay) source_id=90139")
        let form = ["Content-Type": "application/x-www-form-urlencoded"]
        var steps: [ConceptVipStepResult] = []
        do {
            let res = try await withRegisterRetry {
                try await gateway(
                    path: "/youth/v1/recharge/receive_vip_listen_song", method: "POST",
                    params: ["source_id": "90139", "receive_day": receiveDay],
                    extraHeaders: form)
            }
            var step = conceptStep("听歌领取一天VIP", res)
            if step.err == 131001 {
                step.ok = true
                step.msg = "今日已领取"
                AppLog.info("概念版会员", "接口=听歌领取一天VIP err=131001 今日已领，视为成功态")
            }
            steps.append(step)
        } catch {
            AppLog.warn("概念版会员", "接口=听歌领取一天VIP 请求失败：\(AppLog.scrub(error.localizedDescription))")
            steps.append(ConceptVipStepResult(step: "听歌领取一天VIP", ok: false, http: 0,
                                              status: 0, err: 0, msg: error.localizedDescription, keys: "无"))
        }
        guard steps.first?.ok == true else { return steps }
        do {
            let res = try await withRegisterRetry {
                try await gateway(
                    path: "/youth/v1/listen_song/upgrade_vip_reward", method: "POST",
                    params: ["kugouid": login.userid, "ad_type": "1"],
                    extraHeaders: form)
            }
            steps.append(conceptStep("升级畅听VIP", res))
        } catch {
            AppLog.warn("概念版会员", "接口=升级畅听VIP 请求失败：\(AppLog.scrub(error.localizedDescription))")
            steps.append(ConceptVipStepResult(step: "升级畅听VIP", ok: false, http: 0,
                                              status: 0, err: 0, msg: error.localizedDescription, keys: "无"))
        }
        return steps
    }

    /// 当月已领取天数+今日是否已领：GET /youth/v1/activity/get_month_vip_record
    /// latest_limit=100，数本月（Asia/Shanghai）记录日期去重；
    /// 记录含今日日期=该账号今日已领（换号判领取状态以服务端为准）。
    func conceptMonthClaimRecord() async -> (days: Int, claimedToday: Bool)? {
        guard platform == .kugouLite, isLoggedIn else { return nil }
        guard let res = try? await gateway(
            path: "/youth/v1/activity/get_month_vip_record", method: "GET",
            params: ["latest_limit": "100"]) else {
            AppLog.warn("概念版会员", "接口=当月已领 请求失败")
            return nil
        }
        let record = Self.conceptMonthDays(res.json)
        AppLog.info("概念版会员", "接口=当月已领 http=\(res.httpStatus) status=\(Self.upstreamStatus(res.json)) err=\(Self.upstreamErrorCode(res.json)) 本月天数=\(record.map { String($0.days) } ?? "无") 今日已领=\(record?.claimedToday ?? false) 回包键=\(Self.conceptKeys(res.json))")
        return record
    }

    private static func conceptMonthDays(_ obj: Any?) -> (days: Int, claimedToday: Bool)? {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        f.dateFormat = "yyyy-MM"
        let month = f.string(from: Date())
        var found = Set<String>()
        var sawRecord = false
        func walk(_ o: Any?) {
            if let d = o as? [String: Any] {
                for k in ["date", "day", "receive_day", "record_date", "create_time",
                          "createtime", "time", "timestamp", "receive_time"] {
                    guard let v = d[k] else { continue }
                    if let s = v as? String, s.count >= 10 {
                        let day = String(s.prefix(10))
                        if day.hasPrefix(month) { found.insert(day); sawRecord = true }
                    } else if let n = v as? NSNumber, n.doubleValue > 1_000_000_000 {
                        var ts = n.doubleValue
                        if ts > 10_000_000_000 { ts /= 1000 }
                        let df = DateFormatter()
                        df.calendar = f.calendar; df.locale = f.locale
                        df.timeZone = f.timeZone; df.dateFormat = "yyyy-MM-dd"
                        let day = df.string(from: Date(timeIntervalSince1970: ts))
                        if day.hasPrefix(month) { found.insert(day); sawRecord = true }
                    }
                }
                for v in d.values { walk(v) }
            } else if let a = o as? [Any] {
                for v in a { walk(v) }
            }
        }
        walk(obj)
        if sawRecord {
            let df = DateFormatter()
            df.calendar = f.calendar; df.locale = f.locale
            df.timeZone = f.timeZone; df.dateFormat = "yyyy-MM-dd"
            return (found.count, found.contains(df.string(from: Date())))
        }
        if let days = conceptFindInt(obj, keys: ["days", "day_count", "receive_days"]) {
            return (days, false)
        }
        return nil
    }

}

