import Foundation

/// 各平台登录态：凭证只进 Keychain（见 Auth/KeychainStore.swift），
/// 绝不写明文 cookies.json。登录流实现见 Auth/。
@MainActor
final class AuthStore: ObservableObject {
    struct Account: Hashable {
        var platform: Platform
        var nickname: String
        var avatarURL: URL?
        var vipLabel: String?
        /// 平台官方总听歌时长（分钟，DJ User/Info duration）；无则 nil。
        var listenMinutes: Int? = nil
        /// 平台官方今日听歌时长（分钟，DJ todayduration）；无则 nil。
        var todayListenMinutes: Int? = nil
    }

    /// 已登录的账号（每平台一个）
    @Published private(set) var accounts: [Platform: Account] = [:]
    /// 残留凭证但未登录时标失效（只显示，不当已登录）
    @Published private(set) var stalePlatforms: Set<Platform> = []

    func isLoggedIn(_ platform: Platform) -> Bool { accounts[platform] != nil }

    func setAccount(_ account: Account) {
        accounts[account.platform] = account
        stalePlatforms.remove(account.platform)
    }

    /// 凭证明确失效（user_verify 判死）：撤下已登录显示、标过期，
    /// “我的”页点该行直接走扫码重登，不假装还登录着。
    func markStale(_ platform: Platform) {
        accounts[platform] = nil
        stalePlatforms.insert(platform)
    }

    func logout(_ platform: Platform) {
        accounts[platform] = nil
        stalePlatforms.remove(platform)
    }
}
