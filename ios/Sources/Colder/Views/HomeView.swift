import SwiftUI

/// 首页（按确认图 mockup.png 1:1 做）：
/// - 顶部品牌名 colder 大标题（44pt 粗体，左对齐），顶部不显示时间
/// - 全宽搜索栏（深色圆角，placeholder“搜索歌曲、歌手、歌单”，无红色四宫格按钮），点一下进搜索页
/// - 动态壁纸横幅 190pt、圆角 20（平台切换器，见 WallpaperBannerView）
/// - “推荐”栏目：推荐歌曲（不是专辑），每张显示歌曲封面、歌名、歌手；
///   首屏 9 张，每行 3 张、共 3 行，卡片之间留间距；下滑继续加载更多推荐歌曲
///   （分页：先亮出已加载的下一批，滑到底自动再拉一批去重追加）；
///   点卡片只播歌（state.play），不进播放器页
/// - 可下滑滚动（ScrollView）；无频道行；文字先显示、封面后渲染；
///   界面里不写构建日期、版本号
/// - 无数据时显示文案占位，加载失败显示“加载失败，点一下重试”
struct HomeView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showSearch = false

    /// 概念图：竖屏卡片 3 个一排、横屏 6 个一排（固定列数，不用
    /// adaptive——横屏实测只排了 5 个）。
    private var columnCount: Int { verticalSizeClass == .compact ? 6 : 3 }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14), count: columnCount)
    }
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
                    // 概念图：竖屏 colder 左对齐、搜索框在下全宽；
                    // 横屏 colder 与搜索框同一排，搜索框占右大半。
                    if verticalSizeClass == .compact {
                        HStack(alignment: .center, spacing: 16) {
                            Text("colder")
                                .font(.system(size: 34, weight: .bold))
                            searchBar
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    } else {
                        Text("colder")
                            .font(.system(size: 40, weight: .bold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.top, 8)
                        searchBar
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }

                        .font(.system(size: 15))
                        .foregroundStyle(Color(white: 0.35))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .colderGlass(cornerRadius: 24)
                        // 整条搜索框都是点击区域：点任意位置进搜索页，
                        // 不只点图标/文字附近（Spacer 区域默认不吃点击）。
                        .contentShape(RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    }

                    // 动态壁纸横幅（平台切换器）
                    WallpaperBannerView()
                        .padding(.horizontal, 20)
                        .padding(.top, 16)

                    // “推荐”栏目头
                    HStack(alignment: .lastTextBaseline) {
                        Text("推荐歌曲")
                            .font(.system(size: 19, weight: .bold))
                        Spacer()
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
                            columns: columns,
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

                    // 底部留出迷你播放器+tab 栏高度，滑到底卡片/歌名
                    // 不被压住（横屏同排浮动栏更高留白）。
                    Spacer()
                        .frame(height: verticalSizeClass == .compact ? 110 : 90)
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

    private var searchBar: some View {
        Button { showSearch = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                Text("搜索歌曲、歌手、歌单")
                Spacer()
            }
            .font(.system(size: 15))
            .foregroundStyle(Color(white: 0.35))
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 24))
            .contentShape(RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
    }

    /// 加载中占位：先出文字，封面位置放灰色骨架，不空白闪烁。
    private var loadingPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("正在加载推荐…")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: columns,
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


    /// 下滑加载更多：先亮出已加载的下一批；已亮完就再拉一批推荐去重追加。
    private func loadMore() async {
        guard !isLoading, !isLoadingMore, !tracks.isEmpty else { return }
        if visibleCount < tracks.count {
            visibleCount = min(visibleCount + columnCount * 3, tracks.count)
            return
        }
        guard !loadExhausted else { return }
        isLoadingMore = true
        let added = await state.loadMoreRecommendations(for: state.currentPlatform)
        isLoadingMore = false
        if added > 0 {
            visibleCount = min(visibleCount + columnCount * 3, tracks.count)
        } else {
            loadExhausted = true
        }
    }

    private func reload() async {
        visibleCount = columnCount * 3
        loadExhausted = false
        isLoading = true
        loadFailed = false
        await state.loadRecommendations(for: state.currentPlatform)
        isLoading = false
        loadFailed = (state.recommendations[state.currentPlatform] ?? []).isEmpty
    }
}
