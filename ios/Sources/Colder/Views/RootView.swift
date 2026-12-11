import SwiftUI

/// 根视图：底部 tab 首页 / 发现 / 歌单 / 最近 / 我的（搜索在顶部搜索栏进，不占 tab）。
/// 最近 = 播放历史（最近播放的歌曲）。状态栏在 ColderApp 根视图统一隐藏。
struct RootView: View {
    @EnvironmentObject private var state: ColderState
    @State private var tab = 0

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
