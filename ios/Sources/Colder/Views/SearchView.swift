import SwiftUI

/// 搜索页：顶部搜索框（进页面自动聚焦）、平台选择（默认当前平台，可切）、
/// 结果列表（封面 + 歌名 + 歌手 + 平台名），点一行播歌；空查询显示热门提示。
struct SearchView: View {
    @EnvironmentObject private var state: ColderState
    @FocusState private var focused: Bool
    @State private var searching = false
    @State private var history: [String] =
        UserDefaults.standard.stringArray(forKey: "colder.search.history") ?? []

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
                    .onSubmit { Task { await doSearch(recordHistory: true) } }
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
            .colderGlass(cornerRadius: 12)
            .padding(.horizontal, 16)
            .padding(.top, 8)

            // 平台选择（默认当前平台）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    // DJ串烧不进内容平台（不占首页轮换），搜索显式追加。
                    ForEach(Platform.contentPlatforms + [.dj]) { platform in
                        Button {
                            state.searchPlatform = platform
                            Task { await doSearch() }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(platformColor(platform))
                                    .frame(width: 8, height: 8)
                                Text(platform.displayName)
                                    .font(.custom("Kun2017-Regular", size: 14))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                state.searchPlatform == platform
                                    ? Color.accentColor.opacity(0.12)
                                    : Color(.secondarySystemBackground)
                            )
                            .foregroundStyle(
                                state.searchPlatform == platform ? Color.accentColor : Color.primary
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
                        .onAppear {
                            if track.id == state.searchResults.last?.id {
                                Task { await state.loadMoreSearch() }
                            }
                        }
                    }
                    if state.searchHasMore {
                        HStack {
                            Spacer()
                            if state.searchLoadingMore {
                                ProgressView()
                            } else {
                                Button("加载更多") { Task { await state.loadMoreSearch() } }
                            }
                            Spacer()
                        }
                        .onAppear { Task { await state.loadMoreSearch() } }
                    } else if !state.searchResults.isEmpty {
                        HStack {
                            Spacer()
                            Text("到底了，共 \(state.searchResults.count) 首")
                                .font(.custom("Kun2017-Regular", size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            cleanHistory()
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

    /// 清理已有搜索历史：去空白/去重，并删掉语音输入留下的碎片词——
    /// 某条是另一条更长历史的前缀（如「周」「周杰」对「周杰伦」）即碎片。
    private func cleanHistory() {
        var seen = Set<String>()
        var words: [String] = []
        for raw in history {
            let w = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty, seen.insert(w.lowercased()).inserted else { continue }
            words.append(w)
        }
        let cleaned = words.filter { w in
            !words.contains { $0.count > w.count && $0.hasPrefix(w) }
        }
        if cleaned != history {
            history = cleaned
            UserDefaults.standard.set(history, forKey: "colder.search.history")
            AppLog.info("搜索", "搜索历史已清理碎片/去重，剩 \(history.count) 条")
        }
    }

    /// 空查询时的热门提示。
    private func saveHistory(_ q: String) {
        let word = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        history.removeAll { $0 == word }
        history.insert(word, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        UserDefaults.standard.set(history, forKey: "colder.search.history")
    }

    private var hotTips: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            if !history.isEmpty {
                HStack {
                    Text("搜索历史")
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全部清空") {
                        history = []
                        UserDefaults.standard.removeObject(forKey: "colder.search.history")
                    }
                    .font(.custom("Kun2017-Regular", size: 13))
                }
                ForEach(history, id: \.self) { word in
                    HStack {
                        Button { state.searchText = word; saveHistory(word) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "clock")
                                    .foregroundStyle(.secondary)
                                Text(word)
                                    .font(.custom("Kun2017-Regular", size: 15))
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                        Button {
                            history.removeAll { $0 == word }
                            UserDefaults.standard.set(history, forKey: "colder.search.history")
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除这条历史")
                    }
                    .padding(.vertical, 4)
                }
            }
            Text("热门搜索")
                .font(.custom("Kun2017-Regular", size: 15))
                .foregroundStyle(.secondary)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 110), spacing: 10)],
                spacing: 10
            ) {
                ForEach(hotKeywords, id: \.self) { keyword in
                    Button { state.searchText = keyword; saveHistory(keyword) } label: {
                        Text(keyword)
                            .font(.custom("Kun2017-Regular", size: 14))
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
                .font(.custom("Kun2017-Regular", size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .padding(16)
        // 底部留足迷你播放器+tab栏高度，热门搜索滑到底完整可见不被挡。
        .padding(.bottom, 140)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    /// recordHistory 只在真正提交搜索时为 true（键盘搜索键/点历史/点热门）；
    /// 输入防抖自动搜、切平台重搜都不记，语音输入的中间碎片词不进历史。
    private func doSearch(recordHistory: Bool = false) async {
        guard !query.isEmpty else {
            state.searchResults = []
            return
        }
        searching = true
        if recordHistory { saveHistory(query) }
        await state.search(query)
        searching = false
    }
}
