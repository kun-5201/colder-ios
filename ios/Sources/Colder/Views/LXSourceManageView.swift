import SwiftUI
import UniformTypeIdentifiers
import Compression

/// 落雪自定义源管理页（“我”页 → 落雪自定义源）。
/// 内置 pdone 全部 17 个免费源作默认列表（URL 现拉导入、启动自动
/// 更新、按最后更新时间最新优先，可禁用/删除，删后不复活）；用户
/// 也可自己加 URL 或本地 .js 文件导入。脚本存在本地，不打进包。
/// URL 源启动自动检查更新；本地源同名再次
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
                    Label("从文件导入 .js / .zip（可多选，一次全导入）", systemImage: "doc.badge.plus")
                }
                .disabled(isImporting)
                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在导入校验…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(3).truncationMode(.tail)
                }
            } header: {
                Text("添加自定义源")
            } footer: {
                Text("宿主版本 lx.version \(LXScriptRuntime.hostVersion)（lx-music 最新协议，桌面 2.12.7 / 移动 1.9.4 同款；2.0.0 是协议版号不是旧版）。URL 导入的源启动自动检查更新；本地 .js 文件导入的源重启保留，同名再次导入自动原地更新，也可点该行「更新」选新文件替换（保留启用状态）。内置 17 个免费源按最后更新时间最新优先排，取链先试最新活着的；可禁用/删除，删掉重启不复活。最多 \(LXSourceStore.maxSources) 个，单脚本 1MB。源脚本只存本机。")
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
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(detailLine(meta))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if !meta.platforms.isEmpty {
                                Text("覆盖：" + meta.platforms.map(platformLabel).joined(separator: "、"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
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
                        Toggle("", isOn: Binding(
                            get: { meta.enabled },
                            set: { LXSourceRegistry.shared.setEnabled(id: meta.id, enabled: $0); reload() }
                        ))
                        .labelsHidden()
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            LXSourceRegistry.shared.delete(id: meta.id)
                            message = "已删除：\(meta.name)"
                            reload()
                        } label: {
                            Label("删除", systemImage: "trash")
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
                    for i in indexSet { LXSourceRegistry.shared.delete(id: sources[i].id) }
                    reload()
                }
            } header: {
                Text("已加的源（\(sources.count)/\(LXSourceStore.maxSources)）")
            }
        }
        .navigationTitle("落雪自定义源")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload(); Task { await LXSourceRegistry.shared.ensureBuiltin(); await LXSourceRegistry.shared.refreshImportedSources(); reload() } }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: Self.scriptContentTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFilePick(result)
        }
    }

    /// .js / 文本文件。微信/文件 App 里 .js 常被标成纯文本或源码类型，
    /// 一并放行；选错文件由导入校验如实报错，不静默吞。
    private static var scriptContentTypes: [UTType] {
        var types: [UTType] = [.javaScript, .plainText, .text, .sourceCode, .zip]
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
            guard !urls.isEmpty else {
                message = "没选到文件"
                return
            }
            importLocalFiles(urls: urls, replacingId: targetId)
        }
    }

    /// 批量导入（用户 2026-12-26 定音源一次全导入）：可多选 .js，
    /// 也可直接选 .zip（包内全部 .js 逐个导入，同名原地更新）。
    /// 脚本只存本机，不打进 App 包。逐个校验，失败的如实计数，
    /// 不因一个坏源中断其余。
    private func importLocalFiles(urls: [URL], replacingId: String?) {
        isImporting = true
        message = nil
        Task {
            var scripts: [String] = []
            var readFailures: [String] = []
            for url in urls {
                do {
                    let data = try await Self.readPickedFile(url)
                    if url.pathExtension.lowercased() == "zip" {
                        let extracted = try Self.extractJSScripts(fromZip: data)
                        if extracted.isEmpty {
                            readFailures.append("\(url.lastPathComponent)：包内没有 .js")
                        }
                        scripts.append(contentsOf: extracted)
                    } else {
                        guard data.count <= LXSourceStore.maxScriptBytes * 2 else {
                            throw colderError("文件过大（源脚本上限 1MB）")
                        }
                        guard let decoded = LXSourceStore.decodeScriptData(data) else {
                            throw colderError("文件解码失败（不是 UTF-8/GB18030 文本）")
                        }
                        scripts.append(decoded)
                    }
                } catch {
                    readFailures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            var okNames: [String] = []
            var failures = readFailures
            for (i, script) in scripts.enumerated() {
                do {
                    let outcome: (meta: LXSourceMeta, replaced: Bool) =
                        try await Task.detached(priority: .userInitiated) {
                            try LXSourceRegistry.shared.importScriptFile(
                                script, replacingId: scripts.count == 1 ? replacingId : nil)
                        }.value
                    okNames.append(outcome.meta.name)
                } catch {
                    failures.append("第 \(i + 1) 个源：\(error.localizedDescription)")
                }
                message = "正在导入… \(i + 1)/\(scripts.count)"
                reload()
            }
            if scripts.count == 1, failures.isEmpty, let name = okNames.first {
                message = replacingId == nil
                    ? "已从文件导入：\(name)（重启保留）"
                    : "已更新本地源：\(name)（重启保留）"
            } else {
                var parts = ["导入完成：成功 \(okNames.count) 个"]
                if !failures.isEmpty {
                    parts.append("失败 \(failures.count) 个（\(failures.prefix(3).joined(separator: "；"))\(failures.count > 3 ? "…" : "")）")
                }
                message = parts.joined(separator: "，")
            }
            AppLog.info("LX源", "批量导入 成功=\(okNames.count) 失败=\(failures.count) 文件数=\(urls.count)")
            reload()
            isImporting = false
        }
    }

    /// security-scoped + 文件协调读（iCloud 未下载先触发下载）。
    private static func readPickedFile(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            var coordError: NSError?
            var readData: Data?
            var readError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
                do { readData = try Data(contentsOf: readURL) } catch { readError = error }
            }
            if let readData { return readData }
            if let readError { throw colderError("文件读取失败：\(readError.localizedDescription)") }
            if let coordError { throw colderError("文件读取失败：\(coordError.localizedDescription)") }
            return try Data(contentsOf: url)
        }.value
    }

    /// 最小 zip 解包：只取 .js 条目（stored/deflate），单条上限
    /// 1MB、总条数上限 100，防 zip 炸弹。文件名编码不影响内容，
    /// 源名以脚本 @name 为准。
    private static func extractJSScripts(fromZip data: Data) throws -> [String] {
        func u16(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
        }
        func u32(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
                | Int(data[off + 2]) << 16 | Int(data[off + 3]) << 24
        }
        // 找 End of Central Directory（签名 PK\x05\x06，尾部回扫）。
        guard data.count > 22 else { throw colderError("zip 文件太小") }
        var eocd = -1
        var i = data.count - 22
        while i >= max(0, data.count - 22 - 65536) {
            if data[i] == 0x50, data[i + 1] == 0x4B, data[i + 2] == 0x05, data[i + 3] == 0x06 {
                eocd = i; break
            }
            i -= 1
        }
        guard eocd >= 0 else { throw colderError("不是有效的 zip 文件") }
        let total = u16(eocd + 10)
        var off = u32(eocd + 16)
        var scripts: [String] = []
        for _ in 0..<min(total, 200) {
            guard off + 46 <= data.count,
                  data[off] == 0x50, data[off + 1] == 0x4B,
                  data[off + 2] == 0x01, data[off + 3] == 0x02 else { break }
            let method = u16(off + 10)
            let compSize = u32(off + 20)
            let rawSize = u32(off + 24)
            let nameLen = u16(off + 28)
            let extraLen = u16(off + 30)
            let commentLen = u16(off + 32)
            let localOff = u32(off + 42)
            let nameStart = off + 46
            guard nameStart + nameLen <= data.count else { break }
            let name = String(decoding: data[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            off = nameStart + nameLen + extraLen + commentLen
            guard name.lowercased().hasSuffix(".js"),
                  !name.contains("__MACOSX"),
                  rawSize > 0, rawSize <= LXSourceStore.maxScriptBytes,
                  scripts.count < 100 else { continue }
            // 本地头：PK\x03\x04 + 26 字节定长 + 文件名 + extra。
            guard localOff + 30 <= data.count,
                  data[localOff] == 0x50, data[localOff + 1] == 0x4B,
                  data[localOff + 2] == 0x03, data[localOff + 3] == 0x04 else { continue }
            let lNameLen = u16(localOff + 26)
            let lExtraLen = u16(localOff + 28)
            let dataStart = localOff + 30 + lNameLen + lExtraLen
            guard dataStart + compSize <= data.count else { continue }
            let comp = data[dataStart..<(dataStart + compSize)]
            let raw: Data?
            switch method {
            case 0:
                raw = Data(comp)
            case 8:
                raw = inflateRawDeflate(Data(comp), expectedSize: rawSize)
            default:
                raw = nil
            }
            if let raw, let script = LXSourceStore.decodeScriptData(raw) {
                scripts.append(script)
            }
        }
        return scripts
    }

    /// raw deflate 解压：补 zlib 头尾后走 Compression 框架。
    private static func inflateRawDeflate(_ comp: Data, expectedSize: Int) -> Data? {
        var zlib = Data([0x78, 0x9C])
        zlib.append(comp)
        // Adler-32 占位尾：解压端校验失败也已产出全部字节，
        // 以产出长度为准，不依赖校验结果。
        zlib.append(Data([0, 0, 0, 1]))
        var dst = [UInt8](repeating: 0, count: expectedSize)
        let produced = zlib.withUnsafeBytes { src -> Int in
            guard let base = src.baseAddress else { return 0 }
            return compression_decode_buffer(
                &dst, expectedSize,
                base.assumingMemoryBound(to: UInt8.self), zlib.count,
                nil, COMPRESSION_ZLIB)
        }
        guard produced == expectedSize else { return nil }
        return Data(dst)
    }
}
