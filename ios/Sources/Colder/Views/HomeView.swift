import SwiftUI

/// 首页（按确认图 mockup.png 1:1 做）：
/// - 顶部品牌名 colder 大标题（44pt 粗体，左对齐），顶部不显示时间
/// - 全宽搜索栏（深色圆角，placeholder“点击搜索歌曲”，无红色四宫格按钮），点一下进搜索页
/// - 哲风视频壁纸横幅 190pt、圆角 20（平台切换器，见 WallpaperBannerView）
/// - “推荐”栏目：推荐歌曲（不是专辑），每张显示歌曲封面、歌名、歌手；
///   首屏 9 张，每行 3 张、共 3 行，卡片之间留间距；下滑继续加载更多推荐歌曲
///   （分页：先亮出已加载的下一批，滑到底自动再拉一批去重追加）；
///   点卡片只播歌（state.play），不进播放器页
/// - 可下滑滚动（ScrollView）；无频道行；文字先显示、封面后渲染；
///   界面里不写构建日期、版本号
/// - 无数据时显示文案占位，加载失败显示“加载失败，点一下重试”
struct HomeView: View {
    @EnvironmentObject private var state: ColderState
    @State private var showSearch = false
    /// 已亮出的推荐歌曲数：首屏 9 张（3 个一排，4 个太挤），下滑一批批加。
    @State private var visibleCount = 9
    @State private var isLoading = true
    @State private var isLoadingMore = false
    /// 上游拉不到新歌了（去重后 0 新增），停在现有列表不再请求。
    @State private var loadExhausted = false
    @State private var loadFailed = false

    private var tracks: [Track] {
        state.recommendations[state.currentPlatform] ?? []
    }

    private var visibleTracks: [Track] {
        Array(tracks.prefix(visibleCount))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // 品牌名（顶部不显示时间，直接从品牌名开始）
                    // 照确认效果图：品牌名居中大字
                    Text("colder")
                        .font(.system(size: 56, weight: .bold, design: .serif))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                    // 全宽搜索栏（无红色四宫格按钮），点一下进搜索页
                    Button { showSearch = true } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                            Text("点击搜索歌曲")
                            Spacer()
                        }
                        .font(.system(size: 15))
                        .foregroundStyle(Color(white: 0.35))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .colderGlass(cornerRadius: 24)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)

                    // 哲风视频壁纸横幅（平台切换器）
                    WallpaperBannerView()
                        .padding(.horizontal, 20)
                        .padding(.top, 16)

                    // “推荐”栏目头
                    HStack(alignment: .lastTextBaseline) {
                        Text("推荐")
                            .font(.system(size: 19, weight: .bold))
                        Spacer()
                        Button { Task { await loadMore() } } label: {
                            Text("查看更多 >")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color(red: 1.0, green: 0.18, blue: 0.37))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 20)

                    // 推荐卡片：加载中占位 / 加载失败重试 / 9 张卡片（每行 3 张、共 3 行，留间距）
                    if isLoading && tracks.isEmpty {
                        loadingPlaceholder
                    } else if loadFailed && tracks.isEmpty {
                        Button { Task { await reload() } } label: {
                            Text("加载失败，点一下重试")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        }
                        .buttonStyle(.plain)
                    } else {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3),
                            spacing: 20
                        ) {
                            ForEach(visibleTracks) { track in
                                Button { state.play(track) } label: {
                                    TrackCardView(track: track)
                                }
                                .buttonStyle(.plain)
                                .onAppear {
                                    // 滑到最后一张已亮出的歌：自动加载下一批
                                    if track.id == visibleTracks.last?.id {
                                        Task { await loadMore() }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)

                        if isLoadingMore {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在加载更多歌曲…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 16)
                        }
                    }

                    // 切换平台（横幅之外也能切平台）
                    VStack(alignment: .leading, spacing: 10) {
                        Text("切换平台")
                            .font(.system(size: 17, weight: .bold))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Platform.allCases) { platform in
                                    platformChip(platform)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 24)

                    // 最近播放（有历史时才出现，首页往下还有内容）
                    if !state.history.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("最近播放")
                                .font(.system(size: 17, weight: .bold))
                                .padding(.horizontal, 20)
                                .padding(.top, 24)
                            VStack(spacing: 0) {
                                ForEach(Array(state.history.prefix(5))) { track in
                                    Button { state.play(track, queue: state.history) } label: {
                                        TrackRowView(track: track)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 8)
                                    Divider().padding(.leading, 80)
                                }
                            }
                            .padding(.top, 4)
                        }
                    }

                    Spacer()
                        .frame(height: 24)
                }
            }
            .navigationBarHidden(true)
            .navigationDestination(isPresented: $showSearch) {
                SearchView()
            }
        }
        .withMiniPlayerBar()
        .task(id: state.currentPlatform) {
            await reload()
        }
    }

    /// 加载中占位：先出文字，封面位置放灰色骨架，不空白闪烁。
    private var loadingPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("正在加载推荐…")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3),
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


    /// 平台切换 chip（从 body 里抽出来：整段放 body 里编译器推断超时）。
    private func platformChip(_ platform: Platform) -> some View {
        Button { state.selectPlatform(platform) } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(platformColor(platform))
                    .frame(width: 8, height: 8)
                Text(platform.displayName)
                    .font(.system(size: 14))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                state.currentPlatform == platform
                    ? Color.accentColor.opacity(0.12)
                    : Color(.secondarySystemBackground)
            )
            .foregroundStyle(
                state.currentPlatform == platform ? Color.accentColor : Color.primary
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// 下滑加载更多：先亮出已加载的下一批；已亮完就再拉一批推荐去重追加。
    private func loadMore() async {
        guard !isLoading, !isLoadingMore, !tracks.isEmpty else { return }
        if visibleCount < tracks.count {
            visibleCount = min(visibleCount + 9, tracks.count)
            return
        }
        guard !loadExhausted else { return }
        isLoadingMore = true
        let added = await state.loadMoreRecommendations(for: state.currentPlatform)
        isLoadingMore = false
        if added > 0 {
            visibleCount = min(visibleCount + 9, tracks.count)
        } else {
            loadExhausted = true
        }
    }

    private func reload() async {
        visibleCount = 9
        loadExhausted = false
        isLoading = true
        loadFailed = false
        await state.loadRecommendations(for: state.currentPlatform)
        isLoading = false
        loadFailed = (state.recommendations[state.currentPlatform] ?? []).isEmpty
    }
}
