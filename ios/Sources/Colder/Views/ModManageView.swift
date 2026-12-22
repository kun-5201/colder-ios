import SwiftUI
import UniformTypeIdentifiers

/// 模组市场 + 管理（用户 2026-12-20 定：像 Folium 一样，自己想要
/// 哪个下载哪个，逐个浏览点装，不预装不全量；iOS 音源模组也能装）。
struct ModManageView: View {
    @EnvironmentObject private var state: ColderState
    @ObservedObject private var store = ModStore.shared
    @ObservedObject private var runtime = ModRuntime.shared
    @State private var tab = 0
    @State private var category = "all"
    @State private var query = ""
    @State private var showImporter = false
    @State private var sourceQuery = ""
    @State private var sourceResults: [Track] = []
    @State private var sourceSearching = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("市场").tag(0)
                Text("已安装 \(store.installed.count)").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            if tab == 0 { market } else { installedList }
        }
        .navigationTitle("模组")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showImporter = true } label: { Image(systemName: "folder.badge.plus") }
                    .accessibilityLabel("导入本地模组 zip")
            }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.zip, .data]) { result in
            if case .success(let url) = result { store.importLocal(url: url) }
        }
        .task { if store.catalog.isEmpty { await store.loadCatalog() } }
        .alert("模组", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } })) {
            Button("好", role: .cancel) { store.lastError = nil }
        } message: { Text(store.lastError ?? "") }
    }

    // MARK: 市场（逐个浏览，点哪个装哪个）
    private var filtered: [CatalogMod] {
        store.catalog.filter { m in
            // 手机用不了的（纯桌面 main、无 client）不显示
            m.hasClient != false &&
            (category == "all" || m.category == category) &&
            (query.isEmpty || m.name.localizedCaseInsensitiveContains(query) ||
             (m.description ?? "").localizedCaseInsensitiveContains(query))
        }
    }
    private var market: some View {
        VStack(spacing: 0) {
            TextField("搜索模组", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("all", "全部")
                    ForEach(store.categories) { c in chip(c.id, c.zhLabel) }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            if store.catalogLoading && store.catalog.isEmpty {
                Spacer(); ProgressView("拉取市场目录…"); Spacer()
            } else {
                List(filtered) { item in
                    HStack(alignment: .top, spacing: 12) {
                        if let p = item.preview?.url,
                           let url = URL(string: p.hasPrefix("http") ? p : ModStore.catalogBase + p) {
                            AsyncImage(url: url) { img in
                                img.resizable().scaledToFill()
                            } placeholder: { Color.secondary.opacity(0.2) }
                            .frame(width: 72, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.displayName).font(.headline)
                            Text("\(item.version) · \(item.author ?? "") · \(item.download.size / 1024) KB")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(item.description ?? "")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            if item.hasMain == true {
                                Text("含桌面主进程，手机上该部分不可用")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                            if let perms = item.permissions, !perms.isEmpty {
                                Text("权限：\(perms.joined(separator: "、"))")
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        installButton(item)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }
    private func chip(_ id: String, _ label: String) -> some View {
        Button { category = id } label: {
            Text(label)
                .font(.subheadline)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(category == id ? Color.accentColor : Color.secondary.opacity(0.15),
                            in: Capsule())
                .foregroundStyle(category == id ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
    @ViewBuilder private func installButton(_ item: CatalogMod) -> some View {
        if store.installing.contains(item.id) {
            ProgressView()
        } else if store.isInstalled(item.id) {
            Text("已装").font(.caption).foregroundStyle(.green)
        } else {
            Button("安装") { Task { await store.install(item) } }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    // MARK: 已安装（启停/卸载/设舞台/音源搜索）
    private var installedList: some View {
        List {
            if store.installed.isEmpty {
                Text("还没装模组，去市场挑一个装。").foregroundStyle(.secondary)
            }
            ForEach(store.installed) { mod in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mod.displayName).font(.headline)
                            Text("\(mod.manifest.version) · \(mod.category)\(runtime.loadReport[mod.id].map { " · \($0 == "ok" ? "加载成功" : $0)" } ?? "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { mod.enabled },
                            set: { store.setEnabled(mod.id, $0) }))
                            .labelsHidden()
                    }
                    HStack(spacing: 12) {
                        if ["visualizer", "lyrics", "background"].contains(mod.category), mod.enabled {
                            Button(store.stageModId == mod.id ? "已设为舞台" : "设为舞台") {
                                store.stageModId = store.stageModId == mod.id ? "" : mod.id
                                AppLog.info("模组", "舞台模组=\(store.stageModId.isEmpty ? "内置" : mod.id)")
                            }
                            .font(.caption)
                        }
                        Button("卸载", role: .destructive) { store.uninstall(mod.id) }
                            .font(.caption)
                    }
                }
                .padding(.vertical, 2)
            }
            if !runtime.registeredSources.isEmpty {
                Section("模组音源搜索") {
                    HStack {
                        TextField("在模组音源里搜歌", text: $sourceQuery)
                        Button("搜索") { searchSources() }
                            .disabled(sourceSearching || sourceQuery.isEmpty)
                    }
                    if sourceSearching { ProgressView() }
                    ForEach(sourceResults) { track in
                        Button { state.play(track, queue: sourceResults) } label: {
                            VStack(alignment: .leading) {
                                Text(track.title)
                                Text("\(track.artist) · \(track.extraId ?? "")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }
    private func searchSources() {
        sourceSearching = true
        sourceResults = []
        Task {
            var all: [Track] = []
            for sid in runtime.registeredSources {
                all += await runtime.searchSource(sid, query: sourceQuery)
            }
            sourceResults = all
            sourceSearching = false
            AppLog.info("模组", "音源搜索《\(sourceQuery)》共 \(all.count) 首")
        }
    }
}
