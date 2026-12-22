import Foundation
import CryptoKit
import Compression

/// Folium 式模组系统（用户 2026-12-20 定：做成像 Folium 一样的；
/// 自己想要哪个下载哪个，逐个浏览点装，不预装不全量）。
/// 只学协议接口不抄代码：zip 包 + mod.json 清单 + client JS 入口，
/// 市场目录 folium-compound catalog，下载验 SHA256 后解包。
/// iOS 不设动画类过滤，音源模组也能装（与 Folia iOS 的限制不同）。

struct ModManifest: Codable, Identifiable, Hashable {
    var folium: Int?
    var id: String
    var name: String
    var version: String
    var author: String?
    var description: String?
    var client: String?
    var main: String?
    var permissions: [String]?
    var folia: String?
    var sources: [ModSourceDecl]?
    var preview: String?
}
struct ModSourceDecl: Codable, Hashable {
    var id: String
    var requires: [String]?
}

struct InstalledMod: Codable, Identifiable, Hashable {
    var manifest: ModManifest
    var category: String
    var enabled: Bool
    var installedAt: Date
    var id: String { manifest.id }
    var dirName: String { manifest.id }
    /// 显示名：用户定「已发送」改叫 iMessage（模组原名不改，只改显示）。
    var displayName: String { manifest.id == "lizi-imessage-504" ? "iMessage" : manifest.name }
}

extension CatalogMod {
    var displayName: String { id == "lizi-imessage-504" ? "iMessage" : name }
}
struct CatalogMod: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var version: String
    var author: String?
    var description: String?
    var category: String
    var tags: [String]?
    var permissions: [String]?
    var hasMain: Bool?
    var hasClient: Bool?
    var download: Download
    var preview: Preview?
    struct Download: Decodable, Hashable { var url: String; var fileName: String; var size: Int; var sha256: String }
    struct Preview: Decodable, Hashable { var url: String }
}
struct CatalogCategory: Decodable, Identifiable, Hashable {
    var id: String
    var label: [String: String]
    var zhLabel: String { label["zh-CN"] ?? label["en"] ?? id }
}
private struct CatalogFile: Decodable {
    var categories: [CatalogCategory]
    var mods: [CatalogMod]
}

@MainActor
final class ModStore: ObservableObject {
    static let shared = ModStore()
    static let catalogURL = URL(string: "https://folium-compound.cielaniska.top/catalog.json")!
    static let catalogBase = "https://folium-compound.cielaniska.top"

    @Published private(set) var installed: [InstalledMod] = []
    @Published private(set) var catalog: [CatalogMod] = []
    @Published private(set) var categories: [CatalogCategory] = []
    @Published private(set) var catalogLoading = false
    @Published private(set) var installing: Set<String> = []
    @Published var lastError: String?
    /// 当前选作舞台的模组 id（空=内置舞台）。
    @Published var stageModId: String {
        didSet { UserDefaults.standard.set(stageModId, forKey: "colder.mod.stageId") }
    }

    nonisolated static var rootDir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("mods", isDirectory: true)
    }
    func modDir(_ id: String) -> URL { Self.rootDir.appendingPathComponent(id, isDirectory: true) }
    private var indexURL: URL { Self.rootDir.appendingPathComponent("installed.json") }

    private init() {
        stageModId = UserDefaults.standard.string(forKey: "colder.mod.stageId") ?? ""
        try? FileManager.default.createDirectory(at: Self.rootDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([InstalledMod].self, from: data) {
            installed = list.filter {
                FileManager.default.fileExists(atPath: modDir($0.id).appendingPathComponent("mod.json").path)
            }
        }
        AppLog.info("模组", "模组系统就绪 已装=\(installed.count) 启用=\(installed.filter(\.enabled).count) 舞台模组=\(stageModId.isEmpty ? "无" : stageModId)")
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(installed) { try? data.write(to: indexURL) }
    }
    func isInstalled(_ id: String) -> Bool { installed.contains { $0.id == id } }
    func installedMod(_ id: String) -> InstalledMod? { installed.first { $0.id == id } }
    var enabledMods: [InstalledMod] { installed.filter(\.enabled) }
    /// 能进舞台的模组：歌词动画/歌词显示/背景类，或清单声明了音源以外的 client。
    var stageMods: [InstalledMod] {
        enabledMods.filter { ["visualizer", "lyrics", "background"].contains($0.category) }
    }
    var sourceMods: [InstalledMod] {
        enabledMods.filter { $0.category == "source" || !($0.manifest.sources ?? []).isEmpty }
    }

    // MARK: 市场
    func loadCatalog() async {
        guard !catalogLoading else { return }
        catalogLoading = true
        defer { catalogLoading = false }
        do {
            var req = URLRequest(url: Self.catalogURL)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let file = try JSONDecoder().decode(CatalogFile.self, from: data)
            catalog = file.mods
            categories = file.categories
            AppLog.info("模组", "市场目录拉取成功 http=\(code) 模组=\(file.mods.count) 分类=\(file.categories.count)")
        } catch {
            lastError = "市场目录拉取失败：\(error.localizedDescription)"
            AppLog.error("模组", "市场目录拉取失败 \(error.localizedDescription)")
        }
    }

    /// 点哪个装哪个：下载单个 zip、验 SHA、解包、校验清单。
    func install(_ item: CatalogMod) async {
        guard !installing.contains(item.id) else { return }
        installing.insert(item.id)
        defer { installing.remove(item.id) }
        do {
            let url = item.download.url.hasPrefix("http")
                ? URL(string: item.download.url)!
                : URL(string: Self.catalogBase + item.download.url)!
            var req = URLRequest(url: url)
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: req)
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard sha.lowercased() == item.download.sha256.lowercased() else {
                throw ModError.message("SHA256 校验不通过，已拒绝安装")
            }
            AppLog.info("模组", "下载完成 \(item.id) \(item.version) 字节=\(data.count) SHA校验通过")
            try installZip(data: data, category: item.category, expectId: item.id)
        } catch {
            lastError = "安装 \(item.name) 失败：\(error.localizedDescription)"
            AppLog.error("模组", "安装失败 \(item.id) \(error.localizedDescription)")
        }
    }

    /// 本地 zip 导入（文件选择器）。
    func importLocal(url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try installZip(data: data, category: "other", expectId: nil)
        } catch {
            lastError = "导入失败：\(error.localizedDescription)"
            AppLog.error("模组", "本地导入失败 \(error.localizedDescription)")
        }
    }

    private func installZip(data: Data, category: String, expectId: String?) throws {
        let entries = try ModZip.read(data)
        guard let manifestEntry = entries.first(where: {
            $0.name.hasSuffix("mod.json") && $0.name.split(separator: "/").count <= 2
        }) else { throw ModError.message("包里没有 mod.json 清单") }
        let manifest = try JSONDecoder().decode(ModManifest.self, from: manifestEntry.data)
        guard !manifest.id.isEmpty, manifest.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }) else {
            throw ModError.message("清单 id 不合法")
        }
        if let expectId, manifest.id != expectId {
            throw ModError.message("清单 id（\(manifest.id)）与市场条目（\(expectId)）不一致，已拒绝")
        }
        guard let client = manifest.client, !client.isEmpty else {
            throw ModError.message("清单没有 client 入口（纯 main 模组 iOS 跑不了）")
        }
        let prefix = manifestEntry.name.dropLast("mod.json".count)
        guard entries.contains(where: { $0.name == prefix + client }) else {
            throw ModError.message("清单声明的入口 \(client) 不在包里")
        }
        let dir = modDir(manifest.id)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for entry in entries where entry.name.hasPrefix(prefix) && !entry.name.hasSuffix("/") {
            let rel = String(entry.name.dropFirst(prefix.count))
            guard !rel.contains("..") else { continue }
            let dest = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try entry.data.write(to: dest)
        }
        let cat = (manifest.sources?.isEmpty == false) ? "source" : category
        let mod = InstalledMod(manifest: manifest, category: cat, enabled: true, installedAt: Date())
        installed.removeAll { $0.id == manifest.id }
        installed.append(mod)
        installed.sort { $0.manifest.name < $1.manifest.name }
        saveIndex()
        AppLog.info("模组", "安装成功 \(manifest.id) \(manifest.name) \(manifest.version) 分类=\(cat) 权限=\((manifest.permissions ?? []).joined(separator: ",")) main=\(manifest.main ?? "无")")
        ModRuntime.shared.reloadMods()
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard let i = installed.firstIndex(where: { $0.id == id }) else { return }
        installed[i].enabled = on
        if !on, stageModId == id { stageModId = "" }
        saveIndex()
        AppLog.info("模组", "\(on ? "启用" : "停用") \(id)")
        ModRuntime.shared.reloadMods()
    }

    func uninstall(_ id: String) {
        try? FileManager.default.removeItem(at: modDir(id))
        installed.removeAll { $0.id == id }
        if stageModId == id { stageModId = "" }
        saveIndex()
        AppLog.info("模组", "卸载 \(id)")
        ModRuntime.shared.reloadMods()
    }
}

/// 启用清单（scheme handler 在任意线程读文件生成，不碰 MainActor 状态）。
enum ModInstalledList {
    static func enabledManifests() -> [[String: Any]] {
        let index = ModStore.rootDir.appendingPathComponent("installed.json")
        guard let data = try? Data(contentsOf: index),
              let list = try? JSONDecoder().decode([InstalledMod].self, from: data) else { return [] }
        return list.filter(\.enabled).map { mod in
            ["id": mod.manifest.id, "name": mod.manifest.name, "version": mod.manifest.version,
             "client": mod.manifest.client ?? "", "category": mod.category,
             "permissions": mod.manifest.permissions ?? []]
        }
    }
}

enum ModError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}

/// 最小 zip 读取：stored + deflate（Compression 框架 inflate），够装模组包。
enum ModZip {
    struct Entry { var name: String; var data: Data }
    static func read(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        // 找 EOCD
        var eocd = -1
        var i = bytes.count - 22
        while i >= 0 {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ModError.message("不是有效的 zip 包") }
        let count = u16(eocd + 10)
        var off = u32(eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard off + 46 <= bytes.count, u32(off) == 0x02014b50 else { break }
            let method = u16(off + 10)
            let compSize = u32(off + 20)
            let nameLen = u16(off + 28), extraLen = u16(off + 30), commentLen = u16(off + 32)
            let localOff = u32(off + 42)
            let name = String(bytes: bytes[(off + 46)..<(off + 46 + nameLen)], encoding: .utf8) ?? ""
            if localOff + 30 <= bytes.count, u32(localOff) == 0x04034b50 {
                let lName = u16(localOff + 26), lExtra = u16(localOff + 28)
                let start = localOff + 30 + lName + lExtra
                let comp = Data(bytes[start..<min(bytes.count, start + compSize)])
                let raw: Data
                if method == 0 { raw = comp }
                else if method == 8 { raw = try inflate(comp) }
                else { throw ModError.message("zip 压缩方式 \(method) 不支持") }
                out.append(Entry(name: name, data: raw))
            }
            off += 46 + nameLen + extraLen + commentLen
        }
        guard !out.isEmpty else { throw ModError.message("zip 里没有文件") }
        return out
    }
    private static func inflate(_ data: Data) throws -> Data {
        var out = Data()
        let bufferSize = 65536
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { dst.deallocate() }
        var stream = compression_stream(dst_ptr: dst, dst_size: bufferSize,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                                        src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ModError.message("解压初始化失败")
        }
        defer { compression_stream_destroy(&stream) }
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data in
            stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            stream.src_size = data.count
            while true {
                stream.dst_ptr = dst
                stream.dst_size = bufferSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                out.append(dst, count: bufferSize - stream.dst_size)
                if status == COMPRESSION_STATUS_END { break }
                guard status == COMPRESSION_STATUS_OK else { throw ModError.message("解压失败") }
            }
            return out
        }
    }
}
