import SwiftUI
import UIKit

/// 根视图：底部 tab 首页 / 发现 / 歌单 / 排行榜 / 我的（搜索在顶部搜索栏进，不占 tab）。
/// 排行榜 = 各平台音乐排行榜（2026-12-12 用户定，替换原「最近」）。状态栏在 ColderApp 根视图统一隐藏。
struct RootView: View {
    @EnvironmentObject private var state: ColderState
    @State private var tab = 0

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
        TabView(selection: $tab) {
            HomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(0)
            DiscoverView()
                .tabItem { Label("发现", systemImage: "safari.fill") }
                .tag(1)
            PlaylistsView()
                .tabItem { Label("歌单", systemImage: "music.note.list") }
                .tag(2)
            ChartsView()
                .tabItem { Label("排行榜", systemImage: "chart.bar.fill") }
                .tag(3)
            MeView()
                .tabItem { Label("我的", systemImage: "person.fill") }
                .tag(4)
        }
        .toolbarBackground(Color(.systemBackground), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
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
}
