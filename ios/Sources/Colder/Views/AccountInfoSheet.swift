import SwiftUI

/// 账号信息页：已登录时点“我”页账号行打开这个，不再出二维码。
/// 显示平台图标、头像、昵称、会员等级/到期日（读 MembershipStore 快照，
/// 没有就如实显示未知/查询中，不编），可刷新会员状态、退出登录。
/// 只有未登录/登录失效才走 LoginSheet 扫码（走向在 MeView 决定，
/// LoginSheet 里还有一道已登录拦截兜底）。
struct AccountInfoSheet: View {
    let platform: Platform

    @EnvironmentObject private var state: ColderState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var membership = MembershipStore.shared
    @State private var confirmingLogout = false
    /// 汽水网页登录补全（ticket 登录态不认榜单/歌单写操作，
    /// 已登录也要能补网页 cookie，不能逼用户退出重登）。
    @State private var showQishuiWebLogin = false
    @State private var qishuiWebSupplemented = false

    private var account: AuthStore.Account? { state.auth.accounts[platform] }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        avatarView
                        VStack(alignment: .leading, spacing: 4) {
                            Text(account?.nickname ?? "未登录")
                                .font(.headline)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                PlatformIconView(platform: platform, size: 18)
                                Text(platform.displayName)
                                    .font(.custom("Kun2017-Regular", size: 13))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }

                if let account {
                    Section("会员") {
                        let badge = membership.badge(for: platform, fallback: account.vipLabel)
                        HStack {
                            Text("会员等级")
                            Spacer()
                            Text(badge.text)
                                .foregroundStyle(badge.isMember ? Color.red : Color.secondary)
                        }
                        if let level = membership.snapshots[platform]?.level, level > 0 {
                            HStack {
                                Text("平台等级")
                                Spacer()
                                Text("Lv.\(level)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let expiry = membership.snapshots[platform]?.expiry,
                           membership.snapshots[platform]?.isMember == true {
                            HStack {
                                Text("到期日")
                                Spacer()
                                Text(Self.expiryText(expiry))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            AppLog.info("登录", "账号信息页刷新会员状态 平台=\(platform.displayName)")
                            membership.refresh(platform: platform, force: true)
                        } label: {
                            HStack(spacing: 8) {
                                Text("刷新会员状态")
                                if membership.checking.contains(platform) {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(membership.checking.contains(platform))
                    }

                    if platform == .kugouLite {
                        Section("听歌领取会员") {
                            Text("概念版只保留登录和听歌领会员，今日进度与领取在「我的」页酷狗概念版会员区。")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                    Section("听歌时长同步") {
                        if platform == .dj, let mins = account.listenMinutes {
                            HStack {
                                Text("DJ 官方总听歌")
                                Spacer()
                                Text(ListeningSyncStore.formatDuration(mins * 60))
                                    .foregroundStyle(.secondary)
                            }
                            HStack {
                                Text("DJ 官方今日听歌")
                                Spacer()
                                Text(ListeningSyncStore.formatDuration((account.todayListenMinutes ?? 0) * 60))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Text("colder 累计收听")
                            Spacer()
                            Text(Self.listeningText(platform))
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("平台同步")
                            Spacer()
                            Text(Self.syncText(platform))
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    }
                    if platform == .qishui {
                        Section("网页登录补全") {
                            HStack {
                                Text("网页登录状态")
                                Spacer()
                                Text(qishuiWebSupplemented || QishuiAPIService.hasStoredWebSession
                                     ? "已补全" : "未补全")
                                    .foregroundStyle(.secondary)
                            }
                            Text("扫码登录只能听歌和看我的歌单；排行榜、自建歌单详情、新建/删除歌单还要网页登录。补全后不用退出当前账号。")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                            Button("网页登录汽水（补全）") {
                                AppLog.info("登录-汽水", "账号信息页打开网页登录补全 已有网页cookie=\(QishuiAPIService.hasStoredWebSession)")
                                showQishuiWebLogin = true
                            }
                        }
                    }

                    Section {
                        NavigationLink {
                            ListeningStatsView(platform: platform)
                        } label: {
                            HStack {
                                Text("听歌足迹")
                                Spacer()
                                Text(ListeningSyncStore.formatDuration(
                                    ListeningSyncStore.totalSeconds(platform)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section {
                        Button("退出登录", role: .destructive) {
                            confirmingLogout = true
                        }
                    }
                } else {
                    // 打开后账号没了（别处登出/失效）：如实显示，不出二维码，
                    // 关掉后在账号行重新点即走扫码登录。
                    Section {
                        Text(state.auth.stalePlatforms.contains(platform)
                             ? "登录已过期，关闭后点账号行重新扫码登录。"
                             : "当前未登录，关闭后点账号行扫码登录。")
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("账号信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showQishuiWebLogin) {
                QishuiWebLoginView(auth: state.auth) {
                    qishuiWebSupplemented = true
                    AppLog.info("登录-汽水", "账号信息页网页登录补全成功")
                    membership.refresh(platform: .qishui, force: true)
                }
            }
            .confirmationDialog("退出\(platform.displayName)登录？",
                                isPresented: $confirmingLogout,
                                titleVisibility: .visible) {
                Button("退出登录", role: .destructive) {
                    AppLog.info("登录", "账号信息页退出登录 平台=\(platform.displayName)")
                    ColderCredentialBridge.logout(platform, auth: state.auth)
                    membership.clear(platform)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear {
                AppLog.info("登录", "打开账号信息页 平台=\(platform.displayName) 已登录=\(account != nil)")
                if account != nil {
                    membership.refresh(platform: platform)
                }
            }
        }
    }

    /// 平台同步真实秒数：累计已同步（平台确认成功才记）+
    /// 待同步（失败保留重试的秒数），不再只显示最后一批。
    private static func syncText(_ platform: Platform) -> String {
        ListeningSyncStore.refreshStatus(platform)
        return UserDefaults.standard.string(
            forKey: ListeningSyncStore.statusKey(platform))
            ?? "播放满 10 秒自动同步"
    }

    private static func listeningText(_ platform: Platform) -> String {
        let total = UserDefaults.standard.integer(
            forKey: "colder.listening.total.\(platform.rawValue)")
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return "\(total / 60) 分钟" }
        return String(format: "%.1f 小时", Double(total) / 3600)
    }

    @ViewBuilder
    private var avatarView: some View {
        if let url = account?.avatarURL {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    avatarPlaceholder
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())
        } else {
            avatarPlaceholder
                .frame(width: 56, height: 56)
                .clipShape(Circle())
        }
    }

    private var avatarPlaceholder: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            Image(systemName: "person.fill")
                .font(.custom("Kun2017-Regular", size: 24))
                .foregroundStyle(.secondary)
        }
    }

    private static func expiryText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}
