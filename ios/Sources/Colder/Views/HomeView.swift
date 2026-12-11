import SwiftUI

/// 首页占位：完整实现见 Views/Home/HomeView.swift（分工：UI 组）。
/// 定稿：顶部 colder 大标题（无时间）、全宽搜索栏、190pt 哲风视频壁纸横幅
/// （手动滑一张换一个平台）、“推荐”8 张卡片每行 4 张共 2 行、可下滑滚动。
struct HomeView: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        NavigationStack {
            ScrollView {
                Text("colder")
                    .font(.system(size: 44, weight: .bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
            }
            .navigationBarHidden(true)
        }
        .task { await state.loadRecommendations(for: state.currentPlatform) }
    }
}
