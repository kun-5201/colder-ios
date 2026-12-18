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

    /// 卡片列数按可用宽度自适应（SongCardGrid 共用逻辑，
    /// 2026-12-18 用户定适配全部机型包括平板）：iPhone 竖屏
    /// 仍 3 列、横屏约 6 列，iPad 加列数不撑大卡片。
    /// 网格量到宽度后回调这里，分页按整行推进。
    @State private var columnCount = 3
    @State private var didMeasureGrid = false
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
                                .font(.custom("Kun2017-Regular", size: 34))
                            searchBar
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    } else {
                        Text("colder")
                            .font(.custom("Kun2017-Regular", size: 40))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.top, 8)
                        searchBar
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                    }


                    // 动态壁纸横幅（平台切换器）
                    WallpaperBannerView()
                        .padding(.horizontal, 20)
                        .padding(.top, 16)

                    // “推荐”栏目头
                    HStack(alignment: .lastTextBaseline) {
                        Text("推荐歌曲")
                            .font(.custom("Kun2017-Regular", size: 19))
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
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        }
                        .buttonStyle(.plain)
                    } else {
                        SongCardGrid(onColumnCountChange: gridColumnCountChanged) {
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
                                    .font(.custom("Kun2017-Regular", size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 16)
                        }
                    }

                    // 底部留出迷你播放器+tab 栏高度，滑到底卡片/歌名
                    // 不被压住（横屏同排浮动栏更高留白）。
                    Spacer()
                        .frame(height: verticalSizeClass == .compact ? 130 : 170)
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
            .font(.custom("Kun2017-Regular", size: 15))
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
                .font(.custom("Kun2017-Regular", size: 14))
                .foregroundStyle(.secondary)
            SongCardGrid(onColumnCountChange: gridColumnCountChanged) {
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


    /// 网格列数回调：首次量到真实宽度时把首屏补满整行
    /// （iPad 列数多，首屏不止 9 张）；之后只记列数供分页用，
    /// 旋转/分屏不重置已亮出的歌曲。
    private func gridColumnCountChanged(_ count: Int) {
        columnCount = count
        if !didMeasureGrid {
            didMeasureGrid = true
            if visibleCount < count * 3 {
                visibleCount = count * 3
            }
        }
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
        await state.loadRecommendations(for: state.currentPlatform, force: true, nextBatch: true)
        isLoading = false
        loadFailed = (state.recommendations[state.currentPlatform] ?? []).isEmpty
    }
}
