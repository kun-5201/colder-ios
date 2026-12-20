import Foundation
import ImageIO

// MARK: - 静态壁纸池（v1.0.74 用户定：视频全删，只用静态图）
// 首页顶部、开幕、播放页背景、舞台控制器背景全部只用
// CNB 竖屏静态池（3340 张，人物优先、洗牌袋逐张不重复、
// 填满无模糊边）。不再请求任何动态壁纸源、不再下载/
// 解码/抽帧任何壁纸视频。清单与图片全部走 CNB 直链，
// 界面与日志不显示来源标签，只记静态图来源/结果。

/// 静态壁纸缓存：条目失败冷却 + 池缓存。
final class ExtWallpaperCache {
    static let shared = ExtWallpaperCache()
    private let lock = NSLock()
    private var itemBrokenUntil: [String: Date] = [:]
    private var raceCache: [String: (Date, [WallpaperImage])] = [:]

    func markItemBroken(_ key: String, seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        itemBrokenUntil[key] = Date().addingTimeInterval(seconds)
        if itemBrokenUntil.count > 500 {
            let now = Date()
            itemBrokenUntil = itemBrokenUntil.filter { $0.value > now }
        }
    }
    func isItemBroken(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let until = itemBrokenUntil[key] {
            if Date() >= until { itemBrokenUntil[key] = nil } else { return true }
        }
        return false
    }
    func raceGet(_ key: String) -> [WallpaperImage]? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = raceCache[key], Date().timeIntervalSince(hit.0) < 1800 else { return nil }
        return hit.1
    }
    func raceSet(_ key: String, _ images: [WallpaperImage]) {
        lock.lock(); defer { lock.unlock() }
        raceCache[key] = (Date(), images)
    }
}

extension WallpaperService {

    /// 静态图来源标识（日志用，不显示在界面）。
    nonisolated static func staticSourceKey(host: String?) -> String {
        let h = host ?? "-"
        if h.hasSuffix("cnb.cool") { return "cnb静态池" }
        if h.isEmpty || h == "-" { return "本地静态图" }
        return h
    }

    nonisolated static func playerStaticDir() -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("player-static", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 稳定哈希（Swift hashValue 每启动随机，缓存文件名不能用它）。
    nonisolated static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }

    /// 整图可解码校验：只读头会放过截断图，显示端才失败。
    nonisolated static func imageDecodable(_ file: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) != nil
    }

    /// 只读图片头像素（不整图解码）。
    nonisolated static func imagePixelSize(_ file: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let w = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
        else { return nil }
        return (w, h)
    }

    /// 分类档：人物 > 动漫 > 风景（用户 2026-12-18 定人物优先）。
    nonisolated static func categoryRank(_ v: WallpaperImage) -> Int {
        let title = v.title.lowercased()
        if title.hasPrefix("people") { return 0 }
        if title.hasPrefix("anime") { return 1 }
        if title.hasPrefix("landscape") { return 2 }
        return 1
    }

    /// 横幅池洗牌：全池参与、人物:动漫:风景=3:2:1 交织，
    /// 序号持久化续走（ColderState），逐条不重复轮完。
    nonisolated static func shuffledBannerPool(_ pool: [WallpaperImage]) -> [WallpaperImage] {
        var queues: [[WallpaperImage]] = [[], [], []]
        for v in pool.shuffled() {
            queues[min(max(categoryRank(v), 0), 2)].append(v)
        }
        let weights = [3, 2, 1]
        var out: [WallpaperImage] = []
        out.reserveCapacity(pool.count)
        while queues.contains(where: { !$0.isEmpty }) {
            for rank in 0...2 {
                for _ in 0..<weights[rank] where !queues[rank].isEmpty {
                    out.append(queues[rank].removeFirst())
                }
            }
        }
        return out
    }

    // MARK: CNB 竖屏静态池（3340 张，全部表面共用）

    private struct PortraitManifest: Codable {
        struct Item: Codable {
            var slug: String?; var width: Int; var height: Int
            var cat: Int; var file: String
            var original: String?; var thumb: String?; var size: Int?
        }
        var version: Int; var items: [Item]
    }

    private nonisolated static let portraitManifestURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-portrait-v1/manifest.json"
    private nonisolated static let portraitBaseURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-portrait-v1/"

    private func portraitManifestFile() -> URL? {
        supportDir?.appendingPathComponent("portrait-wallpaper-manifest-v2.json")
    }

    private nonisolated static func portraitImages(
        from manifest: PortraitManifest) -> [WallpaperImage] {
        let platforms = Platform.contentPlatforms
        let catNames = ["anime", "people", "landscape"]
        var seenFiles = Set<String>()
        let uniqueItems = manifest.items.filter { seenFiles.insert($0.file).inserted }
        return uniqueItems.enumerated().compactMap { i, it in
            guard let cnb = URL(string: portraitBaseURL + it.file) else { return nil }
            return WallpaperImage(
                url: cnb,
                posterURL: cnb,
                title: "\(catNames[min(max(it.cat, 0), 2)]) \(it.slug ?? it.file)",
                platform: platforms[i % platforms.count],
                width: it.width, height: it.height,
                rlevel: max(it.width, it.height) >= 3840 ? 4 : 3)
        }
    }

    /// 竖屏静态池：本地清单立即返回+后台刷新；无本地才联网拉 CNB 清单。
    func portraitPool() async -> [WallpaperImage] {
        if let cached = ExtWallpaperCache.shared.raceGet("portrait-pool-v1"),
           !cached.isEmpty {
            return cached
        }
        if let file = portraitManifestFile(),
           let data = try? Data(contentsOf: file),
           let manifest = try? JSONDecoder().decode(PortraitManifest.self, from: data),
           manifest.version >= 2, manifest.items.count >= 1000 {
            let pool = Self.portraitImages(from: manifest)
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "静态壁纸池本地清单就绪 \(pool.count)张（CNB直链，后台刷新清单）")
            Task { _ = await self.fetchPortraitManifest() }
            return pool
        }
        if let manifest = await fetchPortraitManifest(), manifest.items.count >= 1000 {
            let pool = Self.portraitImages(from: manifest)
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "静态壁纸池清单联网就绪 \(pool.count)张（CNB直链）")
            return pool
        }
        AppLog.warn("壁纸", "静态壁纸 CNB 清单拿不到，本轮无静态图走渐变/封面兜底")
        return []
    }

    private func fetchPortraitManifest() async -> PortraitManifest? {
        guard let url = URL(string: Self.portraitManifestURL) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? JSONDecoder().decode(PortraitManifest.self, from: data)
        else { return nil }
        if let file = portraitManifestFile() {
            try? data.write(to: file, options: .atomic)
        }
        let pool = Self.portraitImages(from: manifest)
        if !pool.isEmpty {
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "静态壁纸池清单已刷新 \(pool.count)张（CNB直链）")
        }
        return manifest
    }

    private nonisolated static func portraitDest(_ item: WallpaperImage) -> URL {
        playerStaticDir().appendingPathComponent(
            "portrait-\(stableHash(item.url.absoluteString)).jpg")
    }

    /// 下载一张静态壁纸落盘（只拉 CNB 直链），验像素后返回本地图。
    private nonisolated static func downloadPortrait(
        _ item: WallpaperImage) async -> WallpaperImage? {
        let dest = portraitDest(item)
        if FileManager.default.fileExists(atPath: dest.path),
           let (pw, ph) = imagePixelSize(dest), pw >= 1000, ph > pw,
           imageDecodable(dest) {
            var out = item
            out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
            AppLog.info("壁纸", "静态壁纸命中本地缓存 像素=\(pw)x\(ph)，不下载")
            return out
        }
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
            AppLog.debug("壁纸", "静态壁纸缓存坏图已删除，重新下载")
        }
        let started = Date()
        var req = URLRequest(url: item.url, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        guard let (tmp, resp) = try? await URLSession.shared.download(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            AppLog.warn("壁纸", "静态壁纸下载失败 来源=CNB静态池")
            return nil
        }
        let tmpBytes = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
        guard tmpBytes > 50_000, tmpBytes < 12_000_000 else {
            AppLog.warn("壁纸", "静态壁纸大小异常 \(tmpBytes / 1024)KB，丢弃换下一张")
            return nil
        }
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil,
              let (pw, ph) = imagePixelSize(dest), pw >= 1000, ph > pw,
              pw * ph <= 16_000_000, imageDecodable(dest) else {
            AppLog.warn("壁纸", "静态壁纸像素不足，换下一张")
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        let bytes = (try? FileManager.default.attributesOfItem(
            atPath: dest.path)[.size] as? Int) ?? 0
        let elapsed = Date().timeIntervalSince(started)
        var out = item
        out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
        AppLog.info("壁纸", "静态壁纸取到 像素=\(pw)x\(ph) 大小=\(bytes / 1024)KB 来源=CNB静态池 耗时=\(String(format: "%.1f", elapsed))s 填满显示无模糊边")
        return out
    }

    // MARK: 洗牌袋（逐张不重复）
    private static let portraitBagKey = "colder.portraitWallpaper.bag.v2"
    private static let portraitLastKey = "colder.portraitWallpaper.last.v2"

    private func portraitBagOrder(_ pool: [WallpaperImage]) -> [String] {
        var queues: [[String]] = [[], [], []]
        for v in pool.shuffled() {
            queues[min(max(Self.categoryRank(v), 0), 2)].append(v.url.lastPathComponent)
        }
        let weights = [3, 2, 1]
        var bag: [String] = []
        bag.reserveCapacity(pool.count)
        while queues.contains(where: { !$0.isEmpty }) {
            for rank in 0...2 {
                for _ in 0..<weights[rank] where !queues[rank].isEmpty {
                    bag.append(queues[rank].removeFirst())
                }
            }
        }
        return bag
    }

    /// 静态壁纸：洗牌袋逐张取（失败换下一张，最多试 8 张）；
    /// 成功后预取袋首下一张落盘。开幕/播放页/舞台共用同一袋。
    func fetchPortraitStatic(excluding: Set<URL>,
                             surfaceAspect: Double) async -> WallpaperImage? {
        let pool = await portraitPool()
        guard !pool.isEmpty else { return nil }
        let byFile = Dictionary(pool.map { ($0.url.lastPathComponent, $0) },
                                uniquingKeysWith: { first, _ in first })
        let excludedFiles = Set(excluding.map { $0.lastPathComponent })
        var bag = (UserDefaults.standard.stringArray(forKey: Self.portraitBagKey) ?? [])
            .filter { byFile[$0] != nil }
        let last = UserDefaults.standard.string(forKey: Self.portraitLastKey)
        var tried = 0
        while tried < 8 {
            if bag.isEmpty {
                bag = portraitBagOrder(pool)
                if bag.count > 1, bag.first == last {
                    bag.append(bag.removeFirst())
                }
                AppLog.info("壁纸", "静态洗牌袋重新洗牌 全池=\(pool.count)张 人物:动漫:风景=3:2:1交织")
            }
            let file = bag.removeFirst()
            UserDefaults.standard.set(bag, forKey: Self.portraitBagKey)
            guard let item = byFile[file],
                  !excludedFiles.contains(file),
                  file != last,
                  !ExtWallpaperCache.shared.isItemBroken(item.url.absoluteString)
            else { continue }
            tried += 1
            if Task.isCancelled { return nil }
            if let got = await Self.downloadPortrait(item) {
                UserDefaults.standard.set(file, forKey: Self.portraitLastKey)
                let cat = ["人物", "动漫", "风景"][min(max(Self.categoryRank(item), 0), 2)]
                AppLog.info("壁纸", "静态选图 编号=\(file) 分类=\(cat) 池=\(pool.count)张 袋剩余=\(bag.count) 重复=false")
                if let nextFile = bag.first, let next = byFile[nextFile] {
                    Task.detached(priority: .utility) {
                        _ = await Self.downloadPortrait(next)
                    }
                }
                return got
            }
            ExtWallpaperCache.shared.markItemBroken(item.url.absoluteString, seconds: 1800)
        }
        AppLog.warn("壁纸", "静态壁纸池本轮全失败，退渐变/封面兜底")
        return nil
    }
}
