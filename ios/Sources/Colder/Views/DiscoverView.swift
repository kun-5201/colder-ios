import SwiftUI

/// 发现页：顶部标题“发现”+ 平台 chips（6 平台，不含落雪自定义源）；
/// 内容是该平台推荐歌曲（state.recommendations，进页/切平台时
/// loadRecommendations）：先 9 张卡片网格（每行 3 张，TrackCardView），
/// 其余歌曲列表混排（TrackRowView）；点歌 state.play(track, queue: 全部推荐)。
/// 加载中/空/失败重试状态齐全；文字先显示、封面后渲染（组件已保证）；
/// 界面里不写构建日期、版本号。
struct DiscoverView: View {
    /// 是否当前 tab。根视图 ZStack 保活所有页，onAppear/task 只在
    /// 启动跑一次——进页刷新必须靠 isActive 变化触发（旧版发现页
    /// 进多少次都是启动那批，就是这个原因）。
    var isActive: Bool = false
    @EnvironmentObject private var state: ColderState
    @Environment(\.scenePhase) private var scenePhase
    /// 本页选中的平台（默认跟随首页当前平台，落雪时回落网易云）。
    @State private var platform: Platform = .netease
    @State private var didSyncPlatform = false
    @State private var isLoading = true
    @State private var loadFailed = false
    /// 服务层记下的真实失败原因（带接口+业务码时原样显示）。
    @State private var loadError: String?

    private let platforms: [Platform] = [.netease, .qq, .kugou, .qishui, .bodian, .apple]

    private var tracks: [Track] {
        state.recommendations[platform] ?? []
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("发现")
                        .font(.custom("Kun2017-Regular", size: 34))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    // 平台 chips（样式照首页 platformChip）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(platforms) { p in
                                platformChip(p)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 16)

                    HStack(alignment: .lastTextBaseline) {
                        Text("新歌推荐")
                            .font(.custom("Kun2017-Regular", size: 19))
                        Spacer()
                        Text(platform.displayName)
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 20)

                    if isLoading && tracks.isEmpty {
                        loadingPlaceholder
                    } else if tracks.isEmpty {
                        emptyState
                    } else {
                        // 卡片网格：前 9 张，每行 3 张，留间距
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 110), spacing: 14)],
                            spacing: 20
                        ) {
                            ForEach(Array(tracks.prefix(9))) { track in
                                Button { state.play(track, queue: tracks) } label: {
                                    TrackCardView(track: track)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)

                        // 全部推荐区：其余推荐歌曲（卡片网格）
                        if tracks.count > 9 {
                            Text("全部推荐")
                                .font(.custom("Kun2017-Regular", size: 17))
                                .padding(.horizontal, 20)
                                .padding(.top, 24)
                            // 全部推荐也全卡片（用户 2026-12-12 定）：和新歌推荐
                            // 一样的 3 个一排卡片网格，不留列表行。
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 110), spacing: 14)],
                                spacing: 20
                            ) {
                                ForEach(Array(tracks.dropFirst(9))) { track in
                                    Button { state.play(track, queue: tracks) } label: {
                                        TrackCardView(track: track)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                        }
                    }

                    Spacer()
                        .frame(height: 96)
                }
            }
            .refreshable {
                // 下拉换批：推进批次切下一段（同日顺序定死，必换）
                await reload(nextBatch: true)
            }
            .navigationBarHidden(true)
        }
        .withMiniPlayerBar()
        .onAppear {
            if !didSyncPlatform {
                didSyncPlatform = true
                if state.currentPlatform != .lx {
                    platform = state.currentPlatform
                }
            }
        }
        .task(id: platform) {
            // 切平台重拉最新（保活页 task 只随 platform 变触发；
            // 非当前页不预拉，进页时 isActive 再拉）
            guard isActive else { return }
            await reload()
        }
        .onChange(of: isActive) { active in
            // 每次进发现页拉最新：跨天自动换新批，当天同批更新池子
            if active { Task { await reload() } }
        }
        .onChange(of: scenePhase) { phase in
            // App 跨天挂后台回前台且正停在发现页：日期变了自动换
            if phase == .active && isActive { Task { await reload() } }
        }
    }

    /// 平台切换 chip（照首页 platformChip：圆点 + 平台名，选中态 accent）。
    private func platformChip(_ p: Platform) -> some View {
        Button {
            if platform == p {
                // 点当前平台 = 换一批
                Task { await reload(nextBatch: true) }
            } else {
                platform = p
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(platformColor(p))
                    .frame(width: 8, height: 8)
                Text(p.displayName)
                    .font(.custom("Kun2017-Regular", size: 14))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                platform == p
                    ? Color.accentColor.opacity(0.12)
                    : Color(.secondarySystemBackground)
            )
            .foregroundStyle(
                platform == p ? Color.accentColor : Color.primary
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// 加载中占位：先出文字，封面位置放灰色骨架，不空白闪烁。
    private var loadingPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载\(platform.displayName)推荐…")
                    .font(.custom("Kun2017-Regular", size: 14))
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 110), spacing: 14)],
                spacing: 20
            ) {
                ForEach(0..<9, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color(.secondarySystemBackground))
                        .aspectRatio(1, contentMode: .fit)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    /// 空/失败状态：拿不到推荐就明说，点一下重试，不编假歌曲。
    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "safari")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(loadError ?? (loadFailed ? "\(platform.displayName)推荐加载失败" : "暂无推荐歌曲"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Button { Task { await reload() } } label: {
                Text("点一下重试")
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .colderGlass(cornerRadius: 20)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }

    @State private var reloadToken = UUID()

    private func reload(nextBatch: Bool = false) async {
        let target = platform
        let token = UUID()
        reloadToken = token
        isLoading = true
        loadFailed = false
        loadError = nil
        await state.loadRecommendations(for: target, force: true, nextBatch: nextBatch)
        // 期间切了平台/又下拉：旧结果不许覆盖新一轮的界面状态
        guard reloadToken == token, platform == target else { return }
        loadError = ColderLoadErrors.message(platform: target, kind: .recommend)
        isLoading = false
        loadFailed = (state.recommendations[target] ?? []).isEmpty
    }
}
