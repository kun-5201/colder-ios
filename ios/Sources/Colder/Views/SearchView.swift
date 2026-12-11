import SwiftUI

/// 搜索页：顶部搜索框（进页面自动聚焦）、平台选择（默认当前平台，可切）、
/// 结果列表（封面 + 歌名 + 歌手 + 平台名），点一行播歌；空查询显示热门提示。
struct SearchView: View {
    @EnvironmentObject private var state: ColderState
    @FocusState private var focused: Bool
    @State private var searching = false

    private var query: String {
        state.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 热门提示：只是填搜索框的示例关键词，不是假搜索结果。
    private let hotKeywords = ["周杰伦", "林俊杰", "陈奕迅", "Beyond", "五月天", "热门新歌"]

    var body: some View {
        VStack(spacing: 0) {
            // 顶部搜索框
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索歌曲、歌手", text: $state.searchText)
                    .focused($focused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .onSubmit { Task { await doSearch() } }
                if !state.searchText.isEmpty {
                    Button { state.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.top, 8)

            // 平台选择（默认当前平台）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Platform.allCases) { platform in
                        Button {
                            state.searchPlatform = platform
                            Task { await doSearch() }
                        } label: {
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
                                state.searchPlatform == platform
                                    ? Color.accentColor.opacity(0.12)
                                    : Color(.secondarySystemBackground)
                            )
                            .foregroundStyle(
                                state.searchPlatform == platform ? .accentColor : .primary
                            )
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

            // 结果区
            if query.isEmpty {
                hotTips
            } else if searching && state.searchResults.isEmpty {
                ProgressView("搜索中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.searchResults.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("没有找到相关歌曲，换个关键词试试")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(state.searchResults) { track in
                        Button { state.play(track, queue: state.searchResults) } label: {
                            TrackRowView(track: track)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            focused = true
            if state.searchPlatform != state.currentPlatform {
                state.searchPlatform = state.currentPlatform
            }
        }
        .task(id: state.searchText) {
            // 输入防抖 0.4 秒再搜
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await doSearch()
        }
        .withMiniPlayerBar()
    }

    /// 空查询时的热门提示。
    private var hotTips: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("热门搜索")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                spacing: 10
            ) {
                ForEach(hotKeywords, id: \.self) { keyword in
                    Button { state.searchText = keyword } label: {
                        Text(keyword)
                            .font(.system(size: 14))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(Color(.secondarySystemBackground))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("输入歌名或歌手名进行搜索")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func doSearch() async {
        guard !query.isEmpty else {
            state.searchResults = []
            return
        }
        searching = true
        await state.search(query)
        searching = false
    }
}
