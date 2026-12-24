import Foundation
import CryptoKit

/// 本地缓存（照 lizikun DiskCache 规则）：歌曲音频 + 封面图片共用
/// 一个池、一个上限；壁纸全量目录另行持久化（WallpaperService）。
/// 上限档位照 lizikun：512MB / 1GB / 2GB / 4GB / 8GB / 16GB，
/// 默认 16GB，重启保留；超限先清过期（封面/音频 30 天），再按
/// 最后访问时间从旧到新清到上限 80%。位置 Library/Caches/colder。
enum ColderDiskCache {
    static let defaultLimitMB = 16384
    static let minLimitMB = 512
    static let maxLimitMB = 16384
    static let limitOptionsMB = [512, 1024, 2048, 4096, 8192, 16384]
    static let limitKey = "colder.coverDiskCacheLimitMB"
    static let enabledKey = "colder.cache.enabled"
    static let ttl: TimeInterval = 30 * 24 * 3600
    static let pruneTargetRatio = 0.8

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: enabledKey)
        AppLog.info("缓存", "缓存开关=\(on ? "开" : "关")")
    }
    static func limitMB() -> Int {
        let raw = UserDefaults.standard.object(forKey: limitKey) as? Int
        return min(max(raw ?? defaultLimitMB, minLimitMB), maxLimitMB)
    }
    static func setLimitMB(_ mb: Int) {
        let clamped = min(max(mb, minLimitMB), maxLimitMB)
        UserDefaults.standard.set(clamped, forKey: limitKey)
        AppLog.info("缓存", "缓存上限设为 \(limitText(clamped))，立即按 LRU 清理")
        pruneIfNeeded()
    }
    static func limitText(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }
    static func limitBytes() -> Int64 { Int64(limitMB()) * 1024 * 1024 }

    enum Kind: String {
        case cover, audio
        var dirName: String { self == .cover ? "covers" : "audio" }
    }

    private static let lock = NSLock()

    static func rootDir() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("colder/disk-cache", isDirectory: true)
    }
    private static func dir(for kind: Kind) -> URL {
        rootDir().appendingPathComponent(kind.dirName, isDirectory: true)
    }
    static func coverKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    static func audioKey(platform: String, id: String, quality: String) -> String {
        "audio-\(sanitized(platform))-\(sanitized(id))-\(sanitized(quality))"
    }
    private static func sanitized(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return s.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
    }
    private static func fileURL(kind: Kind, key: String) -> URL {
        dir(for: kind).appendingPathComponent(key)
    }

    /// 命中且未过期返回文件地址并刷新访问时间；过期删掉当 miss。
    static func cachedFile(kind: Kind, key: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        let url = fileURL(kind: kind, key: key)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              (attrs[.size] as? NSNumber)?.int64Value ?? 0 > 0 else { return nil }
        if Date().timeIntervalSince(mtime) > ttl {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }
    /// 缓存文件年龄（秒），不存在回无穷大。
    static func age(kind: Kind, key: String) -> TimeInterval {
        let url = fileURL(kind: kind, key: key)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return .infinity }
        return Date().timeIntervalSince(mtime)
    }

    static func data(kind: Kind, key: String) -> Data? {
        guard let url = cachedFile(kind: kind, key: key) else { return nil }
        return try? Data(contentsOf: url)
    }
    static func store(_ data: Data, kind: Kind, key: String, force: Bool = false) {
        guard (isEnabled || force), !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: dir(for: kind), withIntermediateDirectories: true)
        try? data.write(to: fileURL(kind: kind, key: key), options: [.atomic])
        pruneLocked()
    }
    static func storeFile(at src: URL, kind: Kind, key: String) {
        guard isEnabled else { return }
        // 音频缓存必须带扩展名且文件头是真音频：无扩展名本地文件
        // AVPlayer 直接 Cannot Open -11828（《成全》实测）；403 页/
        // 截断文件头不对直接不存。
        var ext = ""
        if kind == .audio {
            guard let detected = audioExtension(ofFileAt: src) else {
                AppLog.warn("缓存", "音频缓存文件头不是真音频，丢弃不存 key=\(key)")
                return
            }
            ext = "." + detected
        }
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: dir(for: kind), withIntermediateDirectories: true)
        let dst = fileURL(kind: kind, key: key + ext)
        try? FileManager.default.removeItem(at: dst)
        try? FileManager.default.moveItem(at: src, to: dst)
        pruneLocked()
    }

    /// 按文件头认音频格式，认不出回 nil。
    static func audioExtension(ofFileAt url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 16)) ?? Data()
        guard head.count >= 4 else { return nil }
        let b = [UInt8](head)
        if b.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return "flac" }        // fLaC
        if b.starts(with: [0x49, 0x44, 0x33]) { return "mp3" }               // ID3
        if b[0] == 0xFF, b[1] & 0xE0 == 0xE0 { return "mp3" }                // MPEG 帧同步
        if b.starts(with: [0x4F, 0x67, 0x67, 0x53]) { return "ogg" }         // OggS
        if b.starts(with: [0x52, 0x49, 0x46, 0x46]) { return "wav" }         // RIFF
        if head.count >= 8, String(bytes: b[4..<8], encoding: .ascii) == "ftyp" { return "m4a" }
        return nil
    }

    /// 音频缓存命中：带扩展名才给 AVPlayer；旧版无扩展名文件按文件头
    /// 改名补扩展名；文件头不对删掉当 miss（重新取链）。
    static func cachedAudioFile(key: String) -> URL? {
        for ext in ["flac", "mp3", "m4a", "aac", "ogg", "wav"] {
            if let url = cachedFile(kind: .audio, key: key + "." + ext) {
                if audioExtension(ofFileAt: url) != nil { return url }
                try? FileManager.default.removeItem(at: url)
                AppLog.warn("缓存", "音频缓存文件头损坏，已删 key=\(key)")
                return nil
            }
        }
        if let legacy = cachedFile(kind: .audio, key: key) {
            guard let ext = audioExtension(ofFileAt: legacy) else {
                try? FileManager.default.removeItem(at: legacy)
                AppLog.warn("缓存", "旧音频缓存文件头损坏，已删 key=\(key)")
                return nil
            }
            let renamed = legacy.appendingPathExtension(ext)
            try? FileManager.default.removeItem(at: renamed)
            do {
                try FileManager.default.moveItem(at: legacy, to: renamed)
                AppLog.info("缓存", "旧音频缓存补扩展名 .\(ext) key=\(key)")
                return renamed
            } catch { return nil }
        }
        return nil
    }

    static func remove(kind: Kind, key: String) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: fileURL(kind: kind, key: key))
    }

    static func removeAudio(key: String) {
        lock.lock(); defer { lock.unlock() }
        for ext in ["", ".flac", ".mp3", ".m4a", ".aac", ".ogg", ".wav"] {
            try? FileManager.default.removeItem(at: fileURL(kind: .audio, key: key + ext))
        }
    }
    static func totalBytes() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return totalBytesLocked()
    }
    static func bytes(kind: Kind) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return dirBytes(dir(for: kind))
    }
    private static func dirBytes(_ dir: URL) -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
    private static func totalBytesLocked() -> Int64 {
        dirBytes(dir(for: .cover)) + dirBytes(dir(for: .audio))
    }
    @discardableResult
    static func clearAll() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let freed = totalBytesLocked()
        try? FileManager.default.removeItem(at: rootDir())
        AppLog.info("缓存", "已清理全部缓存 释放=\(freed)字节")
        return freed
    }
    static func pruneIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        pruneLocked()
    }
    private static func pruneLocked() {
        let target = Int64(Double(limitBytes()) * pruneTargetRatio)
        let now = Date()
        var all: [(url: URL, mtime: Date, size: Int)] = []
        for kind in [Kind.cover, Kind.audio] {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir(for: kind),
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            for f in files {
                guard let vals = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let mtime = vals.contentModificationDate else { continue }
                if now.timeIntervalSince(mtime) > ttl {
                    try? FileManager.default.removeItem(at: f)
                } else {
                    all.append((f, mtime, vals.fileSize ?? 0))
                }
            }
        }
        var total = all.reduce(Int64(0)) { $0 + Int64($1.size) }
        guard total > target else { return }
        all.sort { $0.mtime < $1.mtime }
        var removed = 0
        for entry in all where total > target {
            try? FileManager.default.removeItem(at: entry.url)
            total -= Int64(entry.size)
            removed += 1
        }
        AppLog.info("缓存", "超限 LRU 清理 删除=\(removed)个 现占用=\(total)字节 上限=\(limitText(limitMB()))")
    }
    static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1024 / 1024
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return "\(bytes / 1024) KB"
    }
}
