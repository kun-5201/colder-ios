import SwiftUI
import UniformTypeIdentifiers

/// 落雪自定义源管理页（“我”页 → 落雪自定义源）。
/// 源脚本由用户自己加 URL 或本地 .js 文件导入，存在本地，不包进 App，
/// 不内置任何第三方源脚本。URL 源启动自动检查更新；本地源同名再次
/// 导入自动原地更新，也可点每行「更新」选新文件替换（保 id/启用）。
struct LXSourceManageView: View {
    @State private var sources: [LXSourceMeta] = []
    @State private var urlText = ""
    @State private var message: String?
    @State private var isImporting = false
    @State private var showFileImporter = false
    /// 非 nil = 这次选文件是更新这一行本地源；nil = 新导入（同名自动更新）。
    @State private var updateTargetId: String?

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
                Button {
                    updateTargetId = nil
                    showFileImporter = true
                } label: {
                    Label("从文件导入 .js", systemImage: "doc.badge.plus")
                }
                .disabled(isImporting)
                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在导入校验…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("添加自定义源")
            } footer: {
                Text("宿主版本 lx.version \(LXScriptRuntime.hostVersion)（lx-music 最新协议，桌面 2.12.7 / 移动 1.9.4 同款；2.0.0 是协议版号不是旧版）。URL 导入的源启动自动检查更新；本地 .js 文件导入的源重启保留，同名再次导入自动原地更新，也可点该行「更新」选新文件替换（保留启用状态）。最多 20 个，单脚本 1MB。源脚本只存本机。")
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
                            Text(detailLine(meta))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !meta.platforms.isEmpty {
                                Text("覆盖：" + meta.platforms.map(platformLabel).joined(separator: "、"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if meta.origin == "local" {
                            Button("更新") {
                                updateTargetId = meta.id
                                showFileImporter = true
                            }
                            .font(.caption)
                            .disabled(isImporting)
                        }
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
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !meta.isBuiltin {
                            Button(role: .destructive) {
                                LXSourceRegistry.shared.delete(id: meta.id)
                                message = "已删除：\(meta.name)"
                                reload()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        if meta.origin == "local" {
                            Button {
                                updateTargetId = meta.id
                                showFileImporter = true
                            } label: {
                                Label("更新", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .tint(.blue)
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
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.scriptContentTypes,
            allowsMultipleSelection: false
        ) { result in
            handleFilePick(result)
        }
    }

    /// .js / 文本文件。微信/文件 App 里 .js 常被标成纯文本或源码类型，
    /// 一并放行；选错文件由导入校验如实报错，不静默吞。
    private static var scriptContentTypes: [UTType] {
        var types: [UTType] = [.javaScript, .plainText, .text, .sourceCode]
        if let js = UTType(filenameExtension: "js") { types.append(js) }
        if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
        return types
    }

    private func detailLine(_ meta: LXSourceMeta) -> String {
        var parts: [String] = []
        if !meta.version.isEmpty { parts.append("v\(meta.version)") }
        if !meta.author.isEmpty { parts.append(meta.author) }
        parts.append(originLabel(meta))
        return parts.joined(separator: " · ")
    }

    private func originLabel(_ meta: LXSourceMeta) -> String {
        switch meta.origin {
        case "local": return "本地文件"
        case "url": return "URL 导入"
        case "builtin": return "内置"
        default: return meta.origin
        }
    }

    private func platformLabel(_ code: String) -> String {
        switch code {
        case "wy": return "网易云(wy)"
        case "tx": return "QQ音乐(tx)"
        case "kg": return "酷狗(kg)"
        case "kw": return "酷我(kw)"
        case "mg": return "咪咕(mg)"
        case "qs": return "汽水(qs)"
        case "bd": return "波点(bd)"
        default: return code
        }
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
                message = "已导入：\(meta.name)\(meta.version.isEmpty ? "" : " v\(meta.version)")"
                urlText = ""
                reload()
            } catch {
                message = "导入失败：\(error.localizedDescription)"
            }
            isImporting = false
        }
    }

    private func handleFilePick(_ result: Result<[URL], Error>) {
        let targetId = updateTargetId
        updateTargetId = nil
        switch result {
        case .failure(let error):
            // 用户取消不算失败，不弹错误。
            if let cocoa = error as? CocoaError, cocoa.code == .userCancelled { return }
            message = "选文件失败：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else {
                message = "没选到文件"
                return
            }
            importLocalFile(url: url, replacingId: targetId)
        }
    }

    private func importLocalFile(url: URL, replacingId: String?) {
        isImporting = true
        message = nil
        Task {
            do {
                // security-scoped 读取 + UTF-8/GB18030 解码（复用下载同款解码）。
                let script: String = try await Task.detached(priority: .userInitiated) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    // iCloud/文件 App 里的 .js 可能还没下载到本地：
                    // 先触发下载，再用文件协调读，拿到完整内容再校验。
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    let data: Data
                    do {
                        var coordError: NSError?
                        var readData: Data?
                        var readError: Error?
                        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
                            do { readData = try Data(contentsOf: readURL) } catch { readError = error }
                        }
                        if let readData {
                            data = readData
                        } else if let readError {
                            throw readError
                        } else if let coordError {
                            throw coordError
                        } else {
                            data = try Data(contentsOf: url)
                        }
                    } catch {
                        throw colderError("文件读取失败：\(error.localizedDescription)")
                    }
                    guard data.count <= LXSourceStore.maxScriptBytes * 2 else {
                        throw colderError("文件过大（源脚本上限 1MB）")
                    }
                    guard let decoded = LXSourceStore.decodeScriptData(data) else {
                        throw colderError("文件解码失败（不是 UTF-8/GB18030 文本，确认选的是 .js 源脚本）")
                    }
                    return decoded
                }.value
                // 校验要跑脚本（最长等 inited 5 秒），放后台不卡界面。
                let outcome: (meta: LXSourceMeta, replaced: Bool) = try await Task.detached(priority: .userInitiated) {
                    try LXSourceRegistry.shared.importScriptFile(script, replacingId: replacingId)
                }.value
                let meta = outcome.meta
                let versionText = meta.version.isEmpty ? "" : " v\(meta.version)"
                message = outcome.replaced
                    ? "已更新本地源：\(meta.name)\(versionText)（覆盖 \(meta.platforms.joined(separator: "、"))，重启保留）"
                    : "已从文件导入：\(meta.name)\(versionText)（覆盖 \(meta.platforms.joined(separator: "、"))，重启保留）"
                reload()
            } catch {
                message = replacingId == nil
                    ? "本地导入失败：\(error.localizedDescription)"
                    : "更新失败，旧版保留：\(error.localizedDescription)"
                reload()
            }
            isImporting = false
        }
    }
}
