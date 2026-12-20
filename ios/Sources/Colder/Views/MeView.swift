import SwiftUI

/// “我的”页：我的下载、日志、关于（版本号在关于行右侧外面，
/// 不用点进去）+ 账号列表。账号行恢复显示（用户 2026-12-20
/// 09:40 附账号截图定「vip 后面显示平台等级」）：每行平台名、
/// VIP/非会员徽章、徽章后平台等级（Lv.x，官方接口真实值，
/// 拿不到不显示）、昵称；点已登录行进账号信息页，未登录扫码。
struct MeView: View {
    @EnvironmentObject private var state: ColderState
    @ObservedObject private var membership = MembershipStore.shared
    @State private var accountSheet: Platform?
    @State private var loginSheet: Platform?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        DownloadsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.down.circle")
                                .foregroundStyle(.teal)
                            Text("我的下载")
                            Spacer()
                            Text("\(DownloadStore.shared.records.count) 首")
                                .foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        LogView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .foregroundStyle(.secondary)
                            Text("日志")
                        }
                    }
                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                            Text("关于 colder")
                            Spacer()
                            // 版本号在关于行右侧外面（不用点进去），
                            // 读 Bundle 版本自动跟随新版。
                            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        ListeningStatsView(platform: nil)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "chart.bar")
                                .foregroundStyle(.red)
                            Text("听歌足迹")
                            Spacer()
                            Text(ListeningSyncStore.formatDuration(
                                Platform.accountPlatforms.reduce(0) {
                                    $0 + ListeningSyncStore.totalSeconds($1)
                                }))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    ForEach(Platform.accountPlatforms) { platform in
                        accountRow(platform)
                    }
                } header: {
                    Text("账号 · 已登录 \(state.auth.accounts.count) / \(Platform.accountPlatforms.count) 个平台")
                } footer: {
                    Text("点一行登录该平台账号；已登录的点开看账号信息。徽章后是平台等级，拿不到的平台不显示。")
                }
            }
            .navigationTitle("我的")
            .onAppear { membership.refresh(auth: state.auth) }
            .sheet(item: $accountSheet) { platform in
                AccountInfoSheet(platform: platform)
            }
            .sheet(item: $loginSheet) { platform in
                LoginSheet(platform: platform)
            }
        }
        .withMiniPlayerBar()
    }

    private func accountRow(_ platform: Platform) -> some View {
        let account = state.auth.accounts[platform]
        return Button {
            if account != nil {
                accountSheet = platform
            } else {
                loginSheet = platform
            }
        } label: {
            HStack(spacing: 12) {
                PlatformIconView(platform: platform, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(platform.displayName)
                        .foregroundStyle(.primary)
                    // 等级旁听歌时长：colder 内该平台真实累计总时长
                    Text("总听歌 \(ListeningSyncStore.formatDuration(ListeningSyncStore.totalSeconds(platform)))")
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let account {
                    // VIP 徽章 + 徽章后平台等级（badge 文案已含 Lv.x）
                    let badge = membership.badge(for: platform, fallback: account.vipLabel)
                    Text(badge.text)
                        .font(.custom("Kun2017-Regular", size: 12))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(badge.isMember
                                           ? Color.red.opacity(0.12)
                                           : Color.secondary.opacity(0.12)))
                        .foregroundStyle(badge.isMember ? Color.red : Color.secondary)
                    Text(account.nickname)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(state.auth.stalePlatforms.contains(platform) ? "登录已过期" : "未登录")
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// 关于页：显示版本号，其他页面不加。
private struct AboutView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("colder")
                .font(.custom("Kun2017-Regular", size: 44))
            Text("音乐")
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.secondary)
            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .navigationTitle("关于 colder")
        .navigationBarTitleDisplayMode(.inline)
    }
}
