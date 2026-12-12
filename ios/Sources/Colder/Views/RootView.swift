import SwiftUI
import UIKit

/// 根视图：底部 tab 首页 / 发现 / 歌单 / 排行榜 / 我的（搜索在顶部搜索栏进，不占 tab）。
/// 排行榜 = 各平台音乐排行榜（2026-12-12 用户定，替换原「最近」）。状态栏在 ColderApp 根视图统一隐藏。
struct RootView: View {
    @EnvironmentObject private var state: ColderState
    @State private var tab = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init() {
        // tab 栏底改实：默认玻璃太透，后面列表文字透出来和 tab 文字
        // 叠字（2026-12-12 真机截图），与迷你播放器同标准——系统背景色
        // 0.95 不透明 + 模糊。scrollEdgeAppearance 一并设，滑到底也不透。
        let appearance = UITabBarAppearance()
        appearance.configureWithOpaqueBackground()
        // 完全不透明实底：0.95+模糊在 iOS 26 玻璃 tab 栏上仍透字
        // （2026-12-12 真机截图），改 alpha 1、无模糊材质。
        appearance.backgroundColor = UIColor.systemBackground
        appearance.backgroundEffect = nil
        appearance.shadowColor = UIColor.separator
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some View {
        // iOS 26 系统 tab 栏是浮动玻璃胶囊，UITabBarAppearance/
        // toolbarBackground 实底不生效、卡片封面透过可见（真机截图）。
        // 改自绘底部栏：完全不透明系统背景 + 顶部分隔线，页面保活切换。
        VStack(spacing: 0) {
            ZStack {
                HomeView().opacity(tab == 0 ? 1 : 0).allowsHitTesting(tab == 0)
                DiscoverView(isActive: tab == 1).opacity(tab == 1 ? 1 : 0).allowsHitTesting(tab == 1)
                PlaylistsView().opacity(tab == 2 ? 1 : 0).allowsHitTesting(tab == 2)
                ChartsView().opacity(tab == 3 ? 1 : 0).allowsHitTesting(tab == 3)
                MeView().opacity(tab == 4 ? 1 : 0).allowsHitTesting(tab == 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if verticalSizeClass == .compact {
                // 横屏按概念图：迷你播放器收窄靠左，与 tab 栏同一排，
                // tab 图标+文字横排；滚动区在上方完整显示不被压。
                HStack(spacing: 12) {
                    if state.player.currentTrack != nil {
                        MiniPlayerBar(compact: true)
                            .frame(width: 340)
                    }
                    HStack(spacing: 0) {
                        tabButton(0, "首页", "house.fill", horizontal: true)
                        tabButton(1, "发现", "safari.fill", horizontal: true)
                        tabButton(2, "歌单", "music.note.list", horizontal: true)
                        tabButton(3, "排行榜", "chart.bar.fill", horizontal: true)
                        tabButton(4, "我的", "person.fill", horizontal: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(Color(.systemBackground))
                .colderGlass(cornerRadius: 24)
            } else {
                HStack(spacing: 0) {
                    tabButton(0, "首页", "house.fill")
                    tabButton(1, "发现", "safari.fill")
                    tabButton(2, "歌单", "music.note.list")
                    tabButton(3, "排行榜", "chart.bar.fill")
                    tabButton(4, "我的", "person.fill")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                // 液态玻璃铺满底部栏整条：实底垫在下面防透字，玻璃只做质感
                .background(Color(.systemBackground))
                .colderGlass(cornerRadius: 24)
            }
        }
        .background(Color(.systemBackground))
        .overlay {
            if state.showSplash {
                SplashView()
                    .environmentObject(state)
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .fullScreenCover(isPresented: $state.showPlayer) {
            PlayerView()
                .environmentObject(state)
        }
    }

    private func tabButton(_ index: Int, _ title: String, _ icon: String, horizontal: Bool = false) -> some View {
        Button { tab = index } label: {
            Group {
                if horizontal {
                    HStack(spacing: 4) {
                        Image(systemName: icon).font(.custom("Kun2017-Regular", size: 16))
                        Text(title).font(.custom("Kun2017-Regular", size: 13))
                    }
                } else {
                    VStack(spacing: 2) {
                        Image(systemName: icon).font(.custom("Kun2017-Regular", size: 20))
                        Text(title).font(.custom("Kun2017-Regular", size: 11))
                    }
                }
            }
            .foregroundStyle(tab == index ? Color.accentColor : Color.secondary)
            // 选中态宽胶囊铺满该 tab 整格（旧写法背景在 frame 之前，
            // 只包住图标文字成竖窄小椭圆）；玻璃铺满整条底栏。
            .frame(maxWidth: .infinity)
            .frame(height: horizontal ? 38 : 46)
            .background {
                if tab == index {
                    Capsule().fill(Color.accentColor.opacity(0.14))
                        .colderGlass(cornerRadius: 23)
                        .padding(.horizontal, 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
