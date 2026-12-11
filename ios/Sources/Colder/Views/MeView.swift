import SwiftUI

/// “我”页：账号区（5 个平台各一行：平台名、昵称或“未登录”、会员标签；
/// 落雪自定义源不用登录，不进账号列表，只在下面“音源”区管理），
/// 点一行弹出登录组的 LoginSheet；下面是“落雪自定义源”入口和“关于 colder”。
/// 注意：LoginSheet（登录组提供，ios/Sources/Colder/Auth/LoginSheet.swift，
/// struct LoginSheet: View { init(platform: Platform) }）和
/// LXSourceManageView（平台组提供）这两个文件还没出现，这里先按约定名字调用，
/// 文件一到就能编过；没到之前整个模块编不过，见汇报。
struct MeView: View {
    @EnvironmentObject private var state: ColderState
    @State private var loginPlatform: Platform?

    /// 账号登录只算五平台（落雪不用登录，不算进平台数）。
    private var loginPlatforms: [Platform] {
        Platform.allCases.filter { $0 != .lx }
    }

    private var loggedInCount: Int {
        loginPlatforms.filter { state.auth.accounts[$0] != nil }.count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(loginPlatforms) { platform in
                        Button { loginPlatform = platform } label: {
                            accountRow(platform)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if state.auth.isLoggedIn(platform) {
                                Button("退出登录", role: .destructive) {
                                    ColderCredentialBridge.logout(platform, auth: state.auth)
                                }
                            }
                        }
                    }
                } header: {
                    Text("账号 · 已登录 \(loggedInCount) / \(loginPlatforms.count) 个平台")
                } footer: {
                    Text("点一行登录该平台账号；已登录的账号左滑可退出登录。")
                }

                Section {
                    NavigationLink {
                        LXSourceManageView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "snowflake")
                                .foregroundStyle(.teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("落雪自定义源")
                                Text("管理自定义音源")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("音源")
                }

                Section {
                    NavigationLink {
                        LogView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("日志")
                                Text("查看、复制、导出运行日志")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                            Text("关于 colder")
                        }
                    }
                }
            }
            .navigationTitle("我的")
            .sheet(item: $loginPlatform) { platform in
                LoginSheet(platform: platform)
            }
        }
        .withMiniPlayerBar()
    }

    @ViewBuilder
    private func accountRow(_ platform: Platform) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(platformColor(platform))
                .frame(width: 10, height: 10)
            Text(platform.displayName)
            Spacer()
            if let account = state.auth.accounts[platform] {
                if let vip = account.vipLabel, !vip.isEmpty {
                    Text(vip)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.red.opacity(0.12))
                        .foregroundStyle(.red)
                        .clipShape(Capsule())
                }
                Text(account.nickname)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if state.auth.stalePlatforms.contains(platform) {
                Text("登录已过期")
                    .foregroundStyle(.orange)
            } else {
                Text("未登录")
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

/// 关于页：只写 App 名，不写版本号、构建日期。
private struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("colder")
                .font(.system(size: 44, weight: .bold, design: .serif))
            Text("音乐")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .navigationTitle("关于 colder")
        .navigationBarTitleDisplayMode(.inline)
    }
}
