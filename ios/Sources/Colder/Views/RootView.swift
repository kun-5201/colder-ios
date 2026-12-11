import SwiftUI

/// 根视图：底部 tab 只有首页 / 历史 / 我的（搜索在顶部搜索栏进，不占 tab）。
/// 首页 / 搜索页 / 历史页 / “我”页 / 播放页的完整实现见 Views/（各分工文件）。
struct RootView: View {
    @EnvironmentObject private var state: ColderState
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            HomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(0)
            HistoryView()
                .tabItem { Label("历史", systemImage: "clock.fill") }
                .tag(1)
            MeView()
                .tabItem { Label("我的", systemImage: "person.fill") }
                .tag(2)
        }
        .fullScreenCover(isPresented: $state.showPlayer) {
            PlayerView()
                .environmentObject(state)
        }
    }
}
