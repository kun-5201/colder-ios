import Combine
import Foundation
import StoreKit

/// Apple Music 登录/授权（照以前 Lizi 的接入方式，适配 colder）：
/// - 整首播放走 MPMusicPlayerController.applicationMusicPlayer 按 store id
///   用设备 Apple ID 的订阅播，不需要 MusicKit entitlement；
/// - 开发者 token 顺序：用户自贴 token 优先，其次缓存/现抠
///   music.apple.com 网页播放器公开 AMPWebPlay JWT；
/// - 登录走 StoreKit 授权并 requestUserToken 取 Music-User-Token。
/// token 只存本机 Keychain，绝不进日志/包/报告；日志只记有无与状态码。
/// 非 MainActor 隔离：catalog 数据层（非主线程）也要读 token/地区；
/// @Published 只在登录/校验（主线程调用）时改，地区文案回主线程写。
final class AppleMusicAuth: ObservableObject, @unchecked Sendable {
    static let shared = AppleMusicAuth()

    private static let userTokenAccount = "applemusic-user-token"
    private static let pastedDevTokenAccount = "applemusic-dev-token"
    private static let webTokenAccount = "applemusic-web-token"
    private static let webTokenExpKey = "colder.applemusic.webtoken.exp"

    @Published private(set) var isLoggedIn = false
    /// 订阅显示文案：订阅有效 / 订阅未确认 / 未登录。false 不等于无订阅
    /// （未签名包 requestCapabilities 可能回空集），文案只写未确认。
    @Published private(set) var subscriptionText = "未登录"
    @Published private(set) var storefrontText = ""

    private var cachedUserToken: String?
    private var cachedStorefront: String?
    private var subscriptionCheckedAt: Date = .distantPast
    private var subscriptionValid = false

    private init() {
        isLoggedIn = !userToken.isEmpty
        if isLoggedIn { subscriptionText = "订阅未确认" }
    }

    // MARK: - token 读取（只读 Keychain，不记值）

    var userToken: String {
        if let cached = cachedUserToken, !cached.isEmpty { return cached }
        let saved = ColderKeychain.loadString(account: Self.userTokenAccount) ?? ""
        if !saved.isEmpty { cachedUserToken = saved }
        return saved
    }

    var hasPastedDevToken: Bool {
        !(ColderKeychain.loadString(account: Self.pastedDevTokenAccount) ?? "").isEmpty
    }

    func savePastedDevToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            ColderKeychain.deleteString(account: Self.pastedDevTokenAccount)
            AppLog.info("AppleMusic", "自贴开发者 token 已清除，改用公开网页 token")
        } else {
            ColderKeychain.saveString(t, account: Self.pastedDevTokenAccount)
            AppLog.info("AppleMusic", "自贴开发者 token 已保存到本机钥匙串（优先使用）")
        }
    }

    /// 开发者 token：用户自贴 > 未过期缓存网页 token > 现抠公开 token。
    /// skipPasted=true 时只走网页 token（自贴被 401/403 拒后重试用）。
    func developerToken(skipPasted: Bool = false) async -> String {
        if !skipPasted {
            let pasted = ColderKeychain.loadString(account: Self.pastedDevTokenAccount) ?? ""
            if !pasted.isEmpty { return pasted }
        }
        if let cached = ColderKeychain.loadString(account: Self.webTokenAccount),
           !cached.isEmpty,
           let exp = UserDefaults.standard.object(forKey: Self.webTokenExpKey) as? Date,
           exp > Date().addingTimeInterval(3600) {
            return cached
        }
        guard let (token, exp) = await scrapeWebToken() else {
            AppLog.warn("AppleMusic", "公开网页 token 现抠失败（网络或苹果改版）")
            return ""
        }
        ColderKeychain.saveString(token, account: Self.webTokenAccount)
        UserDefaults.standard.set(exp, forKey: Self.webTokenExpKey)
        AppLog.info("AppleMusic", "公开网页 token 已现抠并缓存 到期=\(Self.dateText(exp))")
        return token
    }

    /// 现抠网页播放器公开 token：GET music.apple.com → /assets/index~*.js
    /// → 按 payload 前缀定位 iss=AMPWebPlay 的 JWT。token 是网页播放器
    /// 公开自带的，任何浏览器打开网页就能拿到，不是用户私密凭证。
    private func scrapeWebToken() async -> (String, Date)? {
        let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
        func fetch(_ url: URL) async -> Data? {
            guard let (data, resp) = try? await ColderHTTP.fetch(
                url: url, headers: ["User-Agent": ua], timeout: 20),
                  resp.statusCode == 200, data.count < 8_000_000 else { return nil }
            return data
        }
        guard let homeURL = URL(string: "https://music.apple.com"),
              let homeData = await fetch(homeURL),
              let home = String(data: homeData, encoding: .utf8),
              let bundleRegex = try? NSRegularExpression(pattern: "/assets/index~[^\"'\\s]*\\.js"),
              let bundleMatch = bundleRegex.firstMatch(in: home, range: NSRange(home.startIndex..., in: home)),
              let bundleRange = Range(bundleMatch.range, in: home),
              let bundleURL = URL(string: "https://music.apple.com" + String(home[bundleRange])),
              let jsData = await fetch(bundleURL),
              let js = String(data: jsData, encoding: .utf8),
              let tokenRegex = try? NSRegularExpression(
                pattern: "eyJ[A-Za-z0-9_-]+\\.eyJpc3MiOiJBTVBXZWJQbGF5[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"),
              let tokenMatch = tokenRegex.firstMatch(in: js, range: NSRange(js.startIndex..., in: js)),
              let tokenRange = Range(tokenMatch.range, in: js) else { return nil }
        let token = String(js[tokenRange])
        guard let exp = Self.jwtExpiry(token) else { return nil }
        return (token, exp)
    }

    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? TimeInterval else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    // MARK: - 登录（StoreKit 授权 + Music-User-Token）

    struct SignInResult {
        var success: Bool
        var subscriptionValid: Bool
        var message: String
    }

    @MainActor func signIn() async -> SignInResult {
        let devToken = await developerToken()
        guard !devToken.isEmpty else {
            return SignInResult(success: false, subscriptionValid: false,
                                message: "拿不到开发者 token（公开网页 token 也抠不到），请检查网络后重试")
        }
        let status = SKCloudServiceController.authorizationStatus()
        AppLog.info("AppleMusic", "登录 StoreKit 授权状态=\(status.rawValue)")
        switch status {
        case .authorized:
            break
        case .notDetermined:
            let granted = await withCheckedContinuation { cont in
                SKCloudServiceController.requestAuthorization { cont.resume(returning: $0) }
            }
            AppLog.info("AppleMusic", "登录 StoreKit 弹框结果=\(granted.rawValue)")
            guard granted == .authorized else {
                return SignInResult(success: false, subscriptionValid: false,
                                    message: "未获得 Apple Music 访问授权，请在系统设置里允许后重试")
            }
        case .denied, .restricted:
            return SignInResult(success: false, subscriptionValid: false,
                                message: "Apple Music 访问已被拒绝，请在系统设置里允许后重试")
        @unknown default:
            return SignInResult(success: false, subscriptionValid: false,
                                message: "Apple Music 授权状态未知，请重试")
        }
        guard await mintAndSaveUserToken(devToken: devToken) else {
            return SignInResult(success: false, subscriptionValid: false,
                                message: "授权通过但没拿到 Music-User-Token，请重试")
        }
        subscriptionCheckedAt = .distantPast
        let sub = await verifySubscription(force: true)
        AppLog.info("AppleMusic", "登录成功 订阅确认=\(sub) 地区=\(await storefront())")
        return SignInResult(success: true, subscriptionValid: sub,
                            message: sub ? "Apple Music 登录成功，订阅有效，可整首播放"
                                         : "Apple Music 登录成功，订阅未确认（点歌会直接试播整首，系统按设备订阅决定整首还是试听）")
    }

    /// 用给定开发者 token 向 StoreKit 现取 Music-User-Token 并存
    /// Keychain（登录与 401 刷新共用）。token 值绝不进日志。
    @MainActor private func mintAndSaveUserToken(devToken: String) async -> Bool {
        let token: String? = await withCheckedContinuation { cont in
            SKCloudServiceController().requestUserToken(forDeveloperToken: devToken) { token, error in
                if let error {
                    AppLog.warn("AppleMusic", "requestUserToken 失败：\(error.localizedDescription)")
                }
                cont.resume(returning: (token?.isEmpty == false) ? token : nil)
            }
        }
        guard let token else { return false }
        cachedUserToken = token
        ColderKeychain.saveString(token, account: Self.userTokenAccount)
        isLoggedIn = true
        return true
    }

    /// 写接口（新建/删除/加歌/喜欢）回 401/403 时刷新授权重试用：
    /// 未决定先弹系统授权框，已授权直接现取新 Music-User-Token
    /// 覆盖旧的（旧 token 过期/与当前开发者 token 不配对时靠它救）。
    /// skipPastedDevToken=true 时改用公开网页 token 现取，与写接口
    /// 的网页 token 重试配对。被拒/受限回 false，调用方提示用户
    /// 去系统设置允许或在「我的」重新登录，不连环弹框。
    @MainActor func refreshUserToken(skipPastedDevToken: Bool = false) async -> Bool {
        let devToken = await developerToken(skipPasted: skipPastedDevToken)
        guard !devToken.isEmpty else {
            AppLog.warn("AppleMusic", "刷新 Music-User-Token 失败：开发者 token 拿不到 网页token路=\(skipPastedDevToken)")
            return false
        }
        let status = SKCloudServiceController.authorizationStatus()
        AppLog.info("AppleMusic", "刷新 Music-User-Token 授权状态=\(status.rawValue) 网页token路=\(skipPastedDevToken)")
        switch status {
        case .authorized:
            break
        case .notDetermined:
            let granted = await withCheckedContinuation { cont in
                SKCloudServiceController.requestAuthorization { cont.resume(returning: $0) }
            }
            AppLog.info("AppleMusic", "刷新授权弹框结果=\(granted.rawValue)")
            guard granted == .authorized else { return false }
        case .denied, .restricted:
            AppLog.warn("AppleMusic", "刷新 Music-User-Token 被授权状态挡住 状态=\(status.rawValue)（denied/restricted，需用户在系统设置允许）")
            return false
        @unknown default:
            AppLog.warn("AppleMusic", "刷新 Music-User-Token 授权状态未知=\(status.rawValue)")
            return false
        }
        let ok = await mintAndSaveUserToken(devToken: devToken)
        AppLog.info("AppleMusic", "刷新 Music-User-Token 结果=\(ok) 网页token路=\(skipPastedDevToken)")
        return ok
    }

    @MainActor func signOut() {
        cachedUserToken = nil
        ColderKeychain.deleteString(account: Self.userTokenAccount)
        isLoggedIn = false
        subscriptionValid = false
        subscriptionText = "未登录"
        subscriptionCheckedAt = .distantPast
        AppLog.info("AppleMusic", "已退出登录（本机 Music-User-Token 已清）")
    }

    // MARK: - 整首播放授权（起播前必查）

    /// applicationMusicPlayer 按 store id 播整首要求已获 Apple Music
    /// 访问授权；未授权时 prepareToPlay/play 静默失败、状态停在
    /// stopped，界面只看到「无法播放」。起播前查：未决定就弹框要，
    /// 被拒回 false 让调用方如实说明并回落试听。日志只记状态码。
    @MainActor func ensurePlaybackAuthorization() async -> Bool {
        let status = SKCloudServiceController.authorizationStatus()
        AppLog.info("AppleMusic", "整首起播前授权状态=\(status.rawValue)")
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await withCheckedContinuation { cont in
                SKCloudServiceController.requestAuthorization { cont.resume(returning: $0) }
            }
            AppLog.info("AppleMusic", "整首起播授权弹框结果=\(granted.rawValue)")
            return granted == .authorized
        case .denied, .restricted:
            AppLog.warn("AppleMusic", "整首起播被授权状态挡住 状态=\(status.rawValue)（denied/restricted）")
            return false
        @unknown default:
            AppLog.warn("AppleMusic", "整首起播授权状态未知=\(status.rawValue)")
            return false
        }
    }

    // MARK: - 订阅校验（只作显示，不作播放门槛）

    /// 本机能力 true 才是定论；false/查不到继续走服务端 library 校验。
    /// 返回 false 只代表未确认，不代表无订阅，绝不拦播放。
    @discardableResult
    @MainActor func verifySubscription(force: Bool = false) async -> Bool {
        if !force, Date().timeIntervalSince(subscriptionCheckedAt) < 300 {
            return subscriptionValid
        }
        let capable: Bool? = await withCheckedContinuation { cont in
            SKCloudServiceController().requestCapabilities { caps, error in
                if let error {
                    AppLog.warn("AppleMusic", "requestCapabilities 失败：\(error.localizedDescription)")
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: caps.contains(.musicCatalogPlayback))
            }
        }
        AppLog.info("AppleMusic", "本机目录播放能力=\(capable.map(String.init(describing:)) ?? "未知")")
        if capable == true {
            subscriptionValid = true
            subscriptionText = "订阅有效"
            subscriptionCheckedAt = Date()
            return true
        }
        guard !userToken.isEmpty else {
            subscriptionText = isLoggedIn ? "订阅未确认" : "未登录"
            return false
        }
        let devToken = await developerToken()
        guard !devToken.isEmpty,
              let url = URL(string: "https://api.music.apple.com/v1/me/library/songs?limit=1"),
              let (_, resp) = try? await ColderHTTP.fetch(url: url, headers: [
                  "Authorization": "Bearer \(devToken)",
                  "Music-User-Token": userToken,
                  "Origin": "https://music.apple.com",
              ], timeout: 15) else {
            subscriptionText = "订阅未确认"
            return false
        }
        AppLog.info("AppleMusic", "服务端订阅校验 library HTTP=\(resp.statusCode)")
        subscriptionValid = resp.statusCode == 200
        subscriptionText = subscriptionValid ? "订阅有效" : "订阅未确认"
        subscriptionCheckedAt = Date()
        return subscriptionValid
    }

    // MARK: - 地区曲库

    /// 设备 Apple ID 地区 → catalog 店面码。拿不到回 nil，调用方按未知处理。
    func deviceStorefrontCode() async -> String? {
        if let cachedStorefront { return cachedStorefront }
        let code: String? = await withCheckedContinuation { cont in
            SKCloudServiceController().requestStorefrontCountryCode { code, _ in
                cont.resume(returning: code)
            }
        }
        guard let code else { return nil }
        let map = ["CHN": "cn", "TWN": "tw", "HKG": "hk", "USA": "us", "JPN": "jp",
                   "KOR": "kr", "GBR": "gb", "DEU": "de", "FRA": "fr", "AUS": "au",
                   "CAN": "ca", "SGP": "sg", "MYS": "my", "THA": "th", "VNM": "vn",
                   "IDN": "id", "PHL": "ph", "IND": "in", "BRA": "br", "MEX": "mx",
                   "RUS": "ru", "ESP": "es", "ITA": "it", "NLD": "nl", "SWE": "se"]
        let sf = map[code] ?? code.lowercased().prefix(2).description
        cachedStorefront = sf
        DispatchQueue.main.async { [weak self] in self?.storefrontText = sf }
        AppLog.info("AppleMusic", "设备地区店面=\(sf)")
        return sf
    }

    /// 数据接口用的店面：设备地区优先，拿不到用 cn。
    func storefront() async -> String {
        await deviceStorefrontCode() ?? "cn"
    }
}
