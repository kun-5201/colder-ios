import SwiftUI
import UIKit

/// 根视图：底部 tab 首页 / 发现 / 歌单 / 最近 / 我的（搜索在顶部搜索栏进，不占 tab）。
/// 最近 = 播放历史（最近播放的歌曲）。状态栏在 ColderApp 根视图统一隐藏。
struct RootView: View {
    @EnvironmentObject private var state: ColderState
    @State private var tab = 0

    init() {
        // tab 栏底改实：默认玻璃太透，后面列表文字透出来和 tab 文字
        // 叠字（2026-12-12 真机截图），与迷你播放器同标准——系统背景色
        // 0.95 不透明 + 模糊。scrollEdgeAppearance 一并设，滑到底也不透。
        let appearance = UITabBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.95)
        appearance.backgroundEffect = UIBlurEffect(style: .systemMaterial)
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
            HistoryView()
                .tabItem { Label("最近", systemImage: "clock.fill") }
                .tag(3)
            MeView()
                .tabItem { Label("我的", systemImage: "person.fill") }
                .tag(4)
        }
        .toolbarBackground(Color(.systemBackground).opacity(0.95), for: .tabBar)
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
