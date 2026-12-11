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
    }

    /// 已登录的账号（每平台一个）
    @Published private(set) var accounts: [Platform: Account] = [:]
    /// 残留凭证但未登录时标失效（只显示，不当已登录）
    @Published private(set) var stalePlatforms: Set<Platform> = []

    func isLoggedIn(_ platform: Platform) -> Bool { accounts[platform] != nil }

    func setAccount(_ account: Account) { accounts[account.platform] = account }

    func logout(_ platform: Platform) {
        accounts[platform] = nil
        stalePlatforms.remove(platform)
    }
}
