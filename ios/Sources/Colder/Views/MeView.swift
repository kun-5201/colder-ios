import SwiftUI

/// “我”页：账号区（5 个平台各一行：平台名、昵称或“未登录”、会员标签；
/// 落雪自定义源不用登录，不进账号列表，只在下面“音源”区管理），
/// 点一行：已登录弹 AccountInfoSheet 账号信息，未登录/失效弹 LoginSheet 扫码；
/// 下面是“落雪自定义源”入口和“关于 colder”。
/// 注意：LoginSheet（登录组提供，ios/Sources/Colder/Auth/LoginSheet.swift，
/// struct LoginSheet: View { init(platform: Platform) }）和
/// LXSourceManageView（平台组提供）这两个文件还没出现，这里先按约定名字调用，
/// 文件一到就能编过；没到之前整个模块编不过，见汇报。
struct MeView: View {
    @EnvironmentObject private var state: ColderState
    @ObservedObject private var membership = MembershipStore.shared
    @ObservedObject private var conceptVip = KugouConceptVipStore.shared
    @ObservedObject private var neteaseSign = NeteaseAutoSignStore.shared
    @ObservedObject private var autoClaim = AutoClaimStore.shared
    @State private var loginPlatform: Platform?
    /// 已登录点账号行打开账号信息页（不出二维码）；未登录/失效才走 loginPlatform 扫码。
    @State private var accountPlatform: Platform?
    /// 上次见到的账号表：账号新增/变化（登录成功）时自动查一次会员。
    @State private var lastAccounts: [Platform: AuthStore.Account] = [:]
    /// 默认音质（存 UserDefaults colder.audioQuality，默认高品质；
    /// 进页时和播放器里切过的档同步，见 onAppear）。
    @State private var audioQuality = AudioQuality.current
    @State private var cacheEnabled = ColderDiskCache.isEnabled
    @State private var cacheLimitMB = ColderDiskCache.limitMB()
    @State private var cacheBytes: Int64 = 0
    @State private var lyricStyle = LyricsSettings.style
    @State private var lyricWord = LyricsSettings.wordEnabled
    @State private var lyricTranslation = LyricsSettings.translationEnabled
    @State private var lyricCurrentFirst = LyricsSettings.currentFirst
    @State private var lyricPriority = LyricsSettings.priority
    @State private var playbackMemory = PlaybackMemorySettings.enabled

    /// 账号登录六平台（落雪不用登录，不算进平台数；Apple Music 走系统授权）。
    private var loginPlatforms: [Platform] { Platform.accountPlatforms }

    private var loggedInCount: Int {
        loginPlatforms.filter { state.auth.accounts[$0] != nil }.count
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    List {
                            accountSection
                            platformToggleSection
                    }
                    .navigationTitle("账号")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.crop.circle").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("账号")
                            Text("已登录 \(loggedInCount) / \(loginPlatforms.count) 个平台")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            footprintSection
                            claimSection
                    }
                    .navigationTitle("听歌与领取")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "gift").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("听歌与领取")
                            Text("听歌足迹 · 自动领取")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            cloudSection
                    }
                    .navigationTitle("网盘")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "icloud").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("网盘")
                            Text("网易 / 酷狗 / QQ 云盘")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            lxSection
                            modSection
                    }
                    .navigationTitle("音源与模组")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "puzzlepiece.extension").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("音源与模组")
                            Text("落雪自定义源 · 模组市场")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            playbackSection
                            sleepSection
                            lyricsSection
                    }
                    .navigationTitle("播放与歌词")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "play.circle").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("播放与歌词")
                            Text("音质 · 定时关闭 · 歌词")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            downloadSection
                            cacheSection
                    }
                    .navigationTitle("下载与缓存")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("下载与缓存")
                            Text("已下载歌曲 · 缓存上限")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink {
                    List {
                            logAboutSection
                    }
                    .navigationTitle("日志与关于")
                    .withMiniPlayerBar()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text").foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("日志与关于")
                            Text("运行日志 · 关于 colder")
                                .font(.custom("Kun2017-Regular", size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section { Color.clear.frame(height: 90) }
                    .listRowBackground(Color.clear)
            }
            .navigationTitle("我的")
            .sheet(item: $loginPlatform) { platform in
                LoginSheet(platform: platform)
            }
            .sheet(item: $accountPlatform) { platform in
                AccountInfoSheet(platform: platform)
            }

        }
        .onAppear {
            // 音质可能刚在播放器里切过，进页同步当前档。
            audioQuality = AudioQuality.current
            playbackMemory = PlaybackMemorySettings.enabled
            cacheEnabled = ColderDiskCache.isEnabled
            cacheLimitMB = ColderDiskCache.limitMB()
            cacheBytes = ColderDiskCache.totalBytes()
            // 进“我的”页刷新会员等级（已登录平台各查一次）。
            lastAccounts = state.auth.accounts
            membership.refresh(auth: state.auth)
            conceptVip.refresh()
            neteaseSign.runIfNeeded(reason: "进我的页")
        }
        .onChange(of: state.auth.accounts) { accounts in
            // 登录成功（账号新增或换号）后自动查一次；登出清掉旧标签。
            for platform in loginPlatforms {
                if let account = accounts[platform] {
                    if lastAccounts[platform] != account {
                        membership.refresh(platform: platform, force: true)
                    }
                } else if lastAccounts[platform] != nil {
                    membership.clear(platform)
                }
            }
            lastAccounts = accounts
        }
        .withMiniPlayerBar()
    }


    @ViewBuilder private var accountSection: some View {
    Section {
        ForEach(loginPlatforms) { platform in
            Button { tapAccount(platform) } label: {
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
        Text("点一行登录该平台账号；已登录的点开看账号信息，左滑也可退出登录。")
    }
    }

    @ViewBuilder private var platformToggleSection: some View {
        Section {
            ForEach(loginPlatforms) { platform in
                Toggle(platform.displayName, isOn: Binding(
                    get: { platform.isEnabled },
                    set: { var p = platform; p.isEnabled = $0
                           AppLog.info("平台开关", "\(platform.displayName)=\($0)") }))
            }
        } header: {
            Text("平台开关")
        } footer: {
            Text("用哪个平台打开哪个；关掉的平台在首页/发现/排行榜/歌单不显示，搜索不受影响。")
        }
    }

    @ViewBuilder private var footprintSection: some View {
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
    }

    @ViewBuilder private var claimSection: some View {
    Section {
        Toggle("自动领取", isOn: Binding(
            get: { autoClaim.enabled },
            set: { autoClaim.setEnabled($0) }))
        conceptVipRows
        neteaseSignRows
    } header: {
        Text("自动领取")
    } footer: {
        Text("一个开关管全部：打开软件自动领取，关时点每项按钮手动领取，全部在 colder 内完成不跳转官方。当天已领/已签不重复，未登录跳过。")
    }
    }

    @ViewBuilder private var cloudSection: some View {
    Section {
        // 网盘保留有接口的网易/酷狗/QQ（概念版只登录领会员，不进网盘）；
        // 汽水/波点没有接口，入口删除不显示（用户 2026-12-12 定）。
        ForEach(loginPlatforms.filter { CloudDiskResolver.supports($0) }) { platform in
            NavigationLink {
                CloudDiskView(platform: platform)
            } label: {
                cloudRow(platform)
            }
        }
    } header: {
        Text("网盘")
    } footer: {
        Text("网易/酷狗/QQ 登录后可看云盘里的歌并播放；官方取链失败时也会先到云盘里找这首歌。")
    }
    }

    @ViewBuilder private var lxSection: some View {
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
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    } header: {
        Text("音源")
    }
    }

    @ViewBuilder private var modSection: some View {
    Section {
        NavigationLink {
            ModManageView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension")
                    .foregroundStyle(.purple)
                VStack(alignment: .leading, spacing: 2) {
                    Text("模组")
                    Text("模组市场 · 歌词动画 / 音源，自己挑着装")
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    } header: {
        Text("模组")
    }
    }

    @ViewBuilder private var playbackSection: some View {
    Section {
        NavigationLink {
            AudioQualityPickerView(selection: $audioQuality) { quality in
                AudioQuality.select(quality, source: "我的-默认音质")
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .foregroundStyle(.teal)
                Text("默认音质")
                Spacer()
                Text(audioQuality.displayName)
                    .foregroundStyle(.secondary)
            }
        }
        Toggle("播放记忆", isOn: $playbackMemory)
            .onChange(of: playbackMemory) { state.player.setPlaybackMemoryEnabled($0) }
    } header: {
        Text("播放")
    } footer: {
        Text("之后取链的歌按这一档；播放器里切音质会让当前歌按新档重新取链。播放记忆记住上次歌曲、队列、进度和模式，重启后暂停待播，点播放续播；关掉会清除记忆。")
    }
    }

    @ViewBuilder private var sleepSection: some View {
    Section {
        ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
            Button {
                state.player.setSleepTimer(minutes: minutes)
            } label: {
                HStack {
                    Text("\(minutes) 分钟后关闭")
                    Spacer()
                    if let deadline = state.player.sleepDeadline,
                       abs(deadline.timeIntervalSinceNow - Double(minutes) * 60) < 90 {
                        Text("剩余 \(max(0, Int(deadline.timeIntervalSinceNow / 60))) 分钟")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        Button {
            state.player.setSleepAfterCurrent()
        } label: {
            HStack {
                Text("播完当前歌曲关闭")
                Spacer()
                if state.player.sleepAfterCurrent {
                    Text("已设定").foregroundStyle(.secondary)
                }
            }
        }
        if state.player.sleepDeadline != nil || state.player.sleepAfterCurrent {
            Button("取消定时关闭", role: .destructive) {
                state.player.cancelSleepTimer()
            }
        }
    } header: {
        Text("定时关闭")
    }
    }

    @ViewBuilder private var lyricsSection: some View {
    Section {
        Picker("歌词系统", selection: $lyricStyle) {
            Text("AMLL 逐字").tag("amll")
            Text("默认").tag("default")
        }
        .onChange(of: lyricStyle) { LyricsSettings.style = $0 }
        Toggle("逐字歌词", isOn: $lyricWord)
            .onChange(of: lyricWord) { LyricsSettings.wordEnabled = $0 }
        Toggle("翻译行", isOn: $lyricTranslation)
            .onChange(of: lyricTranslation) { LyricsSettings.translationEnabled = $0 }
        Toggle("当前平台优先", isOn: $lyricCurrentFirst)
            .onChange(of: lyricCurrentFirst) { LyricsSettings.currentFirst = $0 }
        ForEach(lyricPriority, id: \.self) { raw in
            Text(Platform.allCases.first(where: { $0.rawValue == raw })?.displayName ?? raw)
        }
        .onMove { from, to in
            lyricPriority.move(fromOffsets: from, toOffset: to)
            LyricsSettings.priority = lyricPriority
            AppLog.info("歌词", "来源优先级=\(lyricPriority.joined(separator: ">"))")
        }
    } header: {
        HStack {
            Text("歌词设置（来源优先级长按拖动排序）")
            Spacer()
            EditButton()
        }
    }
    }

    @ViewBuilder private var downloadSection: some View {
    Section {
        NavigationLink {
            DownloadsView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("下载")
                    Text("已下载歌曲、导出到文件")
                        .font(.custom("Kun2017-Regular", size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(DownloadStore.shared.records.count) 首")
                    .foregroundStyle(.secondary)
            }
        }
        NavigationLink {
            DownloadQualityPickerView { _ in }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .foregroundStyle(.teal)
                Text("下载音质")
                Spacer()
                Text(DownloadQualitySettings.displayName)
                    .foregroundStyle(.secondary)
            }
        }
    } header: {
        Text("下载")
    } footer: {
        Text("播放页点下载的歌在这里，可单首导出或批量打包导出。下载音质与播放音质分开存，默认最高可得，拿不到逐档往下并显示实际档。Apple Music 整首是 DRM，不能下载导出。")
    }
    }

    @ViewBuilder private var cacheSection: some View {
    Section {
        Toggle("缓存", isOn: $cacheEnabled)
            .onChange(of: cacheEnabled) { ColderDiskCache.setEnabled($0) }
        Picker("缓存上限", selection: $cacheLimitMB) {
            ForEach(ColderDiskCache.limitOptionsMB, id: \.self) { mb in
                Text(ColderDiskCache.limitText(mb)).tag(mb)
            }
        }
        .onChange(of: cacheLimitMB) { mb in
            ColderDiskCache.setLimitMB(mb)
            cacheBytes = ColderDiskCache.totalBytes()
        }
        HStack {
            Text("当前占用")
            Spacer()
            Text(ColderDiskCache.formatBytes(cacheBytes))
                .foregroundStyle(.secondary)
        }
        Button("清理缓存", role: .destructive) {
            ColderDiskCache.clearAll()
            cacheBytes = ColderDiskCache.totalBytes()
        }
    } header: {
        Text("缓存")
    } footer: {
        Text("播过的歌曲和封面自动缓存；上限档位照 lizikun，超限按最久未用自动清理。清理缓存不会删除「下载」里的歌曲。")
    }
    }

    @ViewBuilder private var logAboutSection: some View {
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
                        .font(.custom("Kun2017-Regular", size: 12))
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
                Spacer()
                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.secondary)
            }
        }
    }
    }

    /// 点账号行走向：已登录 → 账号信息页；未登录/登录失效 → 二维码登录。
    /// 以前无条件弹 LoginSheet，已登录也出二维码，就是这个 bug。
    private func tapAccount(_ platform: Platform) {
        if state.auth.isLoggedIn(platform) {
            AppLog.info("登录", "点账号行 平台=\(platform.displayName) 登录态=已登录 走向=账号信息")
            accountPlatform = platform
        } else if state.auth.stalePlatforms.contains(platform) {
            AppLog.info("登录", "点账号行 平台=\(platform.displayName) 登录态=已失效 走向=二维码")
            loginPlatform = platform
        } else {
            AppLog.info("登录", "点账号行 平台=\(platform.displayName) 登录态=未登录 走向=二维码")
            loginPlatform = platform
        }
    }

    @ViewBuilder
    private var conceptVipRows: some View {
        let loggedIn = state.auth.isLoggedIn(.kugouLite)
        let stale = state.auth.stalePlatforms.contains(.kugouLite)
        HStack(spacing: 12) {
            PlatformIconView(platform: .kugouLite, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("听歌领取会员")
                Text(loggedIn ? "已登录，真实播放累计今日时长"
                     : stale ? "登录已过期，点上方酷狗概念版重新扫码"
                     : "未登录，点上方酷狗概念版扫码登录")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(stale ? Color.orange : Color.secondary)
            }
            Spacer()
            if conceptVip.busy { ProgressView() }
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("今日听歌 \(conceptVip.todaySeconds / 60) 分 \(conceptVip.todaySeconds % 60) 秒 / \(KugouConceptVipStore.targetSeconds / 60) 分钟")
                Spacer()
                Text(conceptVip.claimedToday ? "今日已领取"
                     : conceptVip.reachedTarget ? "已达标" : "未达标")
                    .foregroundStyle(conceptVip.reachedTarget ? Color.green : Color.secondary)
            }
            ProgressView(value: Double(min(conceptVip.todaySeconds, KugouConceptVipStore.targetSeconds)),
                         total: Double(KugouConceptVipStore.targetSeconds))
            if let d = conceptVip.serverDSec {
                Text("服务端累计听歌 \(d) 秒\(conceptVip.gradeLevel.map { " · 等级 Lv.\($0)" } ?? "")")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            if let days = conceptVip.monthClaimedDays {
                Text("本月已领取 \(days) 天")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            if let snap = membership.snapshots[.kugouLite] {
                Text("概念版会员：\(snap.label)\(snap.expiry.map { " · 到期 \(Self.conceptDateText($0))" } ?? "")")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            if let snap = membership.snapshots[.kugou] {
                Text("现有酷狗会员：\(snap.label)\(snap.expiry.map { " · 到期 \(Self.conceptDateText($0))" } ?? "")")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            if !conceptVip.message.isEmpty {
                Text(conceptVip.message)
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        HStack(spacing: 12) {
            Button("刷新进度") { conceptVip.refresh() }
                .disabled(conceptVip.busy || !loggedIn)
            Spacer()
            Button(conceptVip.claimedToday ? "今日已领取" : "达标领取会员") {
                conceptVip.claim()
            }
            .disabled(conceptVip.busy || !loggedIn || !conceptVip.reachedTarget || conceptVip.claimedToday)
        }
    }

    private static func conceptDateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    @ViewBuilder
    private var neteaseSignRows: some View {
        let loggedIn = state.auth.isLoggedIn(.netease)
        HStack(spacing: 12) {
            PlatformIconView(platform: .netease, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(neteaseSign.signedToday ? "今日已签到" : "今日未签到")
                Text(loggedIn ? "打开软件自动签到" : "未登录，点上方网易云音乐登录后自动签到")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if neteaseSign.busy { ProgressView() }
        }
        if !neteaseSign.message.isEmpty {
            Text(neteaseSign.message)
                .font(.custom("Kun2017-Regular", size: 12))
                .foregroundStyle(.secondary)
        }
        Button(neteaseSign.signedToday ? "今日已签到" : "立即签到") {
            neteaseSign.signNow()
        }
        .disabled(neteaseSign.busy || !loggedIn || neteaseSign.signedToday)
    }

    private func cloudRow(_ platform: Platform) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "icloud")
                .foregroundStyle(platformColor(platform))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(platform.displayName)网盘")
                Text(state.auth.isLoggedIn(platform) ? "查看云盘歌曲" : "未登录，登录后可用")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 账号行总听歌：DJ 显示官方同步时长（User/Info 分钟），
    /// 其余平台显示 colder 本地累计；DJ 未同步到时回落本地。
    private func accountListenText(_ platform: Platform) -> String {
        if platform == .dj, let mins = state.auth.accounts[.dj]?.listenMinutes {
            let today = state.auth.accounts[.dj]?.todayListenMinutes ?? 0
            return "总听歌 \(ListeningSyncStore.formatDuration(mins * 60)) · 今日 \(ListeningSyncStore.formatDuration(today * 60))"
        }
        return "总听歌 \(ListeningSyncStore.formatDuration(ListeningSyncStore.totalSeconds(platform)))"
    }

    @ViewBuilder
    private func accountRow(_ platform: Platform) -> some View {
        HStack(spacing: 12) {
            PlatformIconView(platform: platform, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(platform.displayName)
                Text(accountListenText(platform))
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let account = state.auth.accounts[platform] {
                // 会员等级标签：以 MembershipStore 查询结果为准
                // （VIP/SVIP/绿钻等细等级、非会员、未知、失败待更新），
                // 登录时粗判定的 vipLabel 只在查到前垫底。
                let badge = membership.badge(for: platform, fallback: account.vipLabel)
                Text(badge.text)
                    .font(.custom("Kun2017-Regular", size: 11))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badge.isMember
                                ? Color.red.opacity(0.12)
                                : Color.secondary.opacity(0.12))
                    .foregroundStyle(badge.isMember ? Color.red : Color.secondary)
                    .clipShape(Capsule())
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
                .font(.custom("Kun2017-Regular", size: 12))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

/// 关于页：显示版本号（用户 2026-12-19 定），其他页面不加。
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
