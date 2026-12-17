import Foundation
import SwiftUI
import UIKit

/// 显式下载（用户 2026-12-17 定「新增下载导出」）：
/// 播放页点下载的歌单独落 Documents/Downloads 并记一条记录，
/// 和自动歌曲缓存（Library/Caches）分开——清理缓存/超限 LRU
/// 不动下载，自动缓存也不冒充用户下载进列表。
/// Apple Music DRM 不进这里（下载处如实拒绝）。
struct DownloadRecord: Codable, Identifiable, Hashable {
    var track: Track
    /// Downloads 目录内的文件名（歌手 - 歌名.真实扩展名，重名带后缀）。
    var fileName: String
    /// 实际音质文本（取链实际档优先，没有才用所选档，不冒充）。
    var quality: String
    /// 真实格式（按文件头认：mp3/flac/m4a/ogg/wav/aac）。
    var format: String
    var size: Int64
    var date: Date
    /// 是否落雪兜底取链下载（列表里标来源，不藏）。
    var fromLX: Bool
    var id: String { track.id }
}

@MainActor
final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()
    @Published private(set) var records: [DownloadRecord] = []

    private init() { load() }

    static func dir() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Downloads", isDirectory: true)
    }
    private var recordsURL: URL { Self.dir().appendingPathComponent("records.json") }

    func fileURL(for record: DownloadRecord) -> URL {
        Self.dir().appendingPathComponent(record.fileName)
    }
    func record(for track: Track) -> DownloadRecord? {
        records.first { $0.track.id == track.id }
    }
    func isDownloaded(_ track: Track) -> Bool {
        guard let r = record(for: track) else { return false }
        return FileManager.default.fileExists(atPath: fileURL(for: r).path)
    }
    var totalBytes: Int64 { records.reduce(0) { $0 + $1.size } }

    private func load() {
        guard let data = try? Data(contentsOf: recordsURL),
              let saved = try? JSONDecoder().decode([DownloadRecord].self, from: data) else {
            records = []
            return
        }
        // 文件没了的记录清掉，不留点不开的假条目。
        var kept: [DownloadRecord] = []
        for r in saved {
            if FileManager.default.fileExists(atPath: fileURL(for: r).path) {
                kept.append(r)
            } else {
                AppLog.warn("下载", "下载记录文件已不存在，清理记录 《\(r.track.title)》")
            }
        }
        records = kept.sorted { $0.date > $1.date }
        if kept.count != saved.count { persist() }
        AppLog.info("下载", "下载列表载入 \(records.count) 首 共 \(ColderDiskCache.formatBytes(totalBytes))")
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: Self.dir(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: recordsURL, options: [.atomic])
        }
    }

    /// 导出文件名「歌手 - 歌名.扩展名」，非法字符换下划线，空歌手只留歌名。
    static func exportName(track: Track, format: String, quality: String = "") -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let clean = { (s: String) in
            s.components(separatedBy: bad).joined(separator: "_")
                .trimmingCharacters(in: .whitespaces)
        }
        let artist = clean(track.artist)
        let title = clean(track.title.isEmpty ? "未命名" : track.title)
        let base = artist.isEmpty ? title : "\(artist) - \(title)"
        let q = clean(quality)
        return q.isEmpty ? "\(base).\(format)" : "\(base) [\(q)].\(format)"
    }

    /// 把已落盘的音频文件登记为显式下载（复制进 Downloads，
    /// 原缓存文件不动）。同歌重下覆盖旧记录与旧文件。
    @discardableResult
    func register(track: Track, sourceFile: URL, quality: String, fromLX: Bool) -> Bool {
        guard track.platform != .apple else {
            AppLog.warn("下载", "Apple Music DRM 不登记下载 《\(track.title)》")
            return false
        }
        guard let format = ColderDiskCache.audioExtension(ofFileAt: sourceFile) else {
            AppLog.error("下载", "登记下载失败：文件头不是真音频 《\(track.title)》")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: Self.dir(), withIntermediateDirectories: true)
            var name = Self.exportName(track: track, format: format, quality: quality)
            var dst = Self.dir().appendingPathComponent(name)
            // 重名但不是同一首：加短后缀，不覆盖别人的文件。
            if FileManager.default.fileExists(atPath: dst.path),
               record(for: track)?.fileName != name {
                let suffix = String(track.id.hashValue.magnitude % 100000)
                name = Self.exportName(track: track, format: format, quality: quality)
                    .replacingOccurrences(of: ".\(format)", with: " (\(suffix)).\(format)")
                dst = Self.dir().appendingPathComponent(name)
            }
            if dst.path != sourceFile.path {
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.copyItem(at: sourceFile, to: dst)
            }
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var mutableDst = dst
            try? mutableDst.setResourceValues(excluded)
            let size = Int64((try? dst.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard size > 0 else {
                AppLog.error("下载", "登记下载失败：落盘大小为 0 《\(track.title)》")
                return false
            }
            if let old = record(for: track), old.fileName != name {
                try? FileManager.default.removeItem(at: fileURL(for: old))
            }
            records.removeAll { $0.track.id == track.id }
            records.insert(DownloadRecord(track: track, fileName: name,
                                          quality: quality, format: format,
                                          size: size, date: Date(), fromLX: fromLX), at: 0)
            persist()
            AppLog.info("下载", "已下载 《\(track.title)》- \(track.artist) 平台=\(track.platform.displayName) 音质=\(quality) 格式=\(format) 大小=\(ColderDiskCache.formatBytes(size)) 来源=\(fromLX ? "落雪兜底" : "官方/云盘")")
            return true
        } catch {
            AppLog.error("下载", "登记下载失败 《\(track.title)》：\(error.localizedDescription)")
            return false
        }
    }

    func remove(_ record: DownloadRecord) {
        try? FileManager.default.removeItem(at: fileURL(for: record))
        records.removeAll { $0.id == record.id }
        persist()
        AppLog.info("下载", "删除下载 《\(record.track.title)》 剩 \(records.count) 首")
    }

    /// 单首导出文件：内部文件名就是导出名，直接给分享面板；
    /// 文件缺失/损坏如实回 nil 并记日志。
    func exportURL(for record: DownloadRecord) -> URL? {
        let url = fileURL(for: record)
        guard FileManager.default.fileExists(atPath: url.path),
              ColderDiskCache.audioExtension(ofFileAt: url) != nil else {
            AppLog.error("导出", "导出失败：文件不存在或损坏 《\(record.track.title)》")
            return nil
        }
        AppLog.info("导出", "单首导出 《\(record.track.title)》 格式=\(record.format) 大小=\(ColderDiskCache.formatBytes(record.size))")
        return url
    }

    /// 批量导出：手写 ZIP 存储格式（不压缩，音频本身已压缩），
    /// 分块读写不爆内存。后台执行，失败抛错给界面提示。
    func makeZip(_ chosen: [DownloadRecord]) async throws -> URL {
        let items: [(name: String, url: URL, size: Int64)] = chosen.compactMap { r in
            let url = fileURL(for: r)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (r.fileName, url, r.size)
        }
        guard !items.isEmpty else {
            throw NSError(domain: "colder.download", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "没有可导出的下载文件"])
        }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmm"
        let zipURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("colder-downloads-\(stamp.string(from: Date())).zip")
        AppLog.info("导出", "批量打包开始 \(items.count) 首")
        try await Task.detached(priority: .userInitiated) {
            try ZipWriter.write(items: items, to: zipURL)
        }.value
        let size = Int64((try? zipURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        AppLog.info("导出", "批量打包完成 \(items.count) 首 zip 大小=\(ColderDiskCache.formatBytes(size))")
        return zipURL
    }
}

/// ZIP 存储格式写入器（local header + central directory，UTF-8 文件名）。
enum ZipWriter {
    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    private static func crc32(_ data: Data, seed: UInt32) -> UInt32 {
        var crc = seed
        for b in data { crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc
    }

    static func write(items: [(name: String, url: URL, size: Int64)], to dst: URL) throws {
        try? FileManager.default.removeItem(at: dst)
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }
        var offset: UInt64 = 0
        var central: [(name: Data, crc: UInt32, size: UInt32, offset: UInt32)] = []
        let now = Date()
        let cal = Calendar.current
        let dosTime = UInt16(cal.component(.hour, from: now) << 11
            | cal.component(.minute, from: now) << 5
            | cal.component(.second, from: now) / 2)
        let dosDate = UInt16(max(0, cal.component(.year, from: now) - 1980) << 9
            | cal.component(.month, from: now) << 5
            | cal.component(.day, from: now))

        func put(_ data: Data) throws {
            try out.write(contentsOf: data)
            offset += UInt64(data.count)
        }
        func u16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

        var usedNames: Set<String> = []
        for item in items {
            guard item.size < 0xFFFF_FFFF else {
                throw NSError(domain: "colder.download", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "单文件超过 4GB，无法打包：\(item.name)"])
            }
            var name = item.name
            var n = 2
            while usedNames.contains(name) {
                let ext = (item.name as NSString).pathExtension
                let base = (item.name as NSString).deletingPathExtension
                name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
                n += 1
            }
            usedNames.insert(name)
            let nameData = Data(name.utf8)
            // 先分块算 CRC（不整首进内存），再分块写数据。
            var crc: UInt32 = 0xFFFF_FFFF
            let reader = try FileHandle(forReadingFrom: item.url)
            while let chunk = try reader.read(upToCount: 262144), !chunk.isEmpty {
                crc = crc32(chunk, seed: crc)
            }
            try? reader.close()
            crc ^= 0xFFFF_FFFF
            let size = UInt32(item.size)
            let localOffset = UInt32(offset)
            try put(u32(0x04034b50)); try put(u16(20)); try put(u16(0x0800))
            try put(u16(0)); try put(u16(dosTime)); try put(u16(dosDate))
            try put(u32(crc)); try put(u32(size)); try put(u32(size))
            try put(u16(UInt16(nameData.count))); try put(u16(0))
            try put(nameData)
            let reader2 = try FileHandle(forReadingFrom: item.url)
            while let chunk = try reader2.read(upToCount: 262144), !chunk.isEmpty {
                try put(chunk)
            }
            try? reader2.close()
            central.append((nameData, crc, size, localOffset))
        }
        let centralStart = offset
        for entry in central {
            try put(u32(0x02014b50)); try put(u16(20)); try put(u16(20))
            try put(u16(0x0800)); try put(u16(0)); try put(u16(dosTime)); try put(u16(dosDate))
            try put(u32(entry.crc)); try put(u32(entry.size)); try put(u32(entry.size))
            try put(u16(UInt16(entry.name.count)))
            try put(u16(0)); try put(u16(0)); try put(u16(0)); try put(u16(0))
            try put(u32(0)); try put(u32(entry.offset))
            try put(entry.name)
        }
        try put(u32(0x06054b50)); try put(u16(0)); try put(u16(0))
        try put(u16(UInt16(central.count))); try put(u16(UInt16(central.count)))
        try put(u32(UInt32(offset - centralStart))); try put(u32(UInt32(centralStart)))
        try put(u16(0))
    }
}

/// 系统分享面板（存到文件/隔空投送/发微信都走它）。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
