import SwiftUI

/// 落雪自定义源管理页（“我”页 → 落雪自定义源）。
/// 源脚本由用户自己加 URL 导入，存在本地，不包进 App，不内置任何第三方源脚本。
struct LXSourceManageView: View {
    @State private var sources: [LXSourceMeta] = []
    @State private var urlText = ""
    @State private var message: String?
    @State private var isImporting = false

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("粘贴自定义源脚本 URL", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("导入") { importSource() }
                        .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isImporting)
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("添加自定义源")
            } footer: {
                Text("宿主版本 lx.version \(LXScriptRuntime.hostVersion)（lx-music 最新协议，桌面 2.12.7 / 移动 1.9.4 同款；2.0.0 是协议版号不是旧版）。URL 导入的源启动自动检查更新，源管理页显示真实脚本名与版本号。支持 lx-music 自定义源脚本链接（GitHub 链接自动转 raw）。最多 20 个，单脚本 1MB。源脚本只存本机。")
            }

            Section {
                if sources.isEmpty {
                    Text("还没加自定义源。加了源之后，平台取不到播放地址时会按顺序用这些源兜底。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(sources) { meta in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meta.isBuiltin ? "\(meta.name)（内置）" : meta.name)
                            Text("\(meta.version) · \(meta.author)".isEmpty ? meta.version : "\(meta.version) · \(meta.author)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !meta.platforms.isEmpty {
                                Text("覆盖：" + meta.platforms.joined(separator: "、"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if meta.isBuiltin {
                            Text("不可删除").font(.caption).foregroundStyle(.secondary)
                        }
                        Toggle("", isOn: Binding(
                            get: { meta.enabled },
                            set: { LXSourceRegistry.shared.setEnabled(id: meta.id, enabled: $0); reload() }
                        ))
                        .labelsHidden()
                        .disabled(meta.isBuiltin)
                    }
                }
                }
                .onDelete { indexSet in
                    for i in indexSet where !sources[i].isBuiltin { LXSourceRegistry.shared.delete(id: sources[i].id) }
                    reload()
                }
            } header: {
                Text("已加的源（\(sources.count)/20）")
            }
        }
        .navigationTitle("落雪自定义源")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload(); Task { await LXSourceRegistry.shared.ensureBuiltin(); await LXSourceRegistry.shared.refreshImportedSources(); reload() } }
    }

    private func reload() {
        sources = LXSourceRegistry.shared.list()
    }

    private func importSource() {
        let url = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        isImporting = true
        message = nil
        Task {
            do {
                let meta = try await LXSourceRegistry.shared.importFromURL(url)
                message = "已导入：\(meta.name)"
                urlText = ""
                reload()
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
            isImporting = false
        }
    }
}
