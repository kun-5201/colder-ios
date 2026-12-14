import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 多源壁纸固定顺序（用户 2026-12-14 定，不竞速）
// Looksets 主路线真正优先：池子够用就只用 Looksets，根本
// 不调 MoeWalls/MyLiveWallpapers；Looksets 池不足才依次补
// MoeWalls、MyLiveWallpapers；哲风账号已冻结，只作最后
// 兜底、界面不显示、只用本地落盘缓存，不调原图接口。
// 播放器静态同序：Looksets 海报/视频帧优先。某源本轮失败
// （海报不足 2K 且抽帧不可用/抽帧连败）立即熔断跳过该源，
// 直接下一源/哲风缓存，不再逐张重试同一失败源（2026-12-14
// 日志：MoeWalls 海报 728x410 不足 2K 106 次、抽帧失败
// 106 次，每首歌重试 3 张才落到哲风缓存）。界面不显示来源
// 标签，日志记来源/像素/复用（不记敏感值）。分类固定
// 动漫 > 人物 > 风景。
//
// 实抓证据（2026-12-14，kun 机器只读探测）：
// - MoeWalls：/resolution/3840x2160/ 与 /2560x1440/ 列表免
//   登录；详情页 #moe-download 的 data-url 是加密串，原文件
//   直链 = https://go.moewalls.com/download.php?video=<data-url>，
//   Range 回 206、Content-Disposition .mp4、ftyp isom、avc1
//   （H.264 可播）；4K 文件约 50MB、moov 在尾，靠 Range 流播；
//   预览 .webm 不当正片。
// - MyLiveWallpapers：wp-json 公开（类目 4k-3840x2160 等），
//   预览 PREVIEW-*.mp4 只有 720p 不当正片，原文件在详情
//   content 的下载链接里；站前有 Sucuri JS 挑战，机房 IP 被
//   拦回挑战页——App 内撞挑战就跳过该源、走下一源并记日志。
// - MoeWalls 海报实测只有 728x410（不足 2K），且视频直链
//   是 octet-stream 附件头，AVAssetImageGenerator 直连抽帧
//   必失败——静态路对该源一次判定即熔断，不逐张重试。

private final class ExtWallpaperCache {
    static let shared = ExtWallpaperCache()
    private let lock = NSLock()
    private var pools: [String: (Date, [WallpaperVideo])] = [:]
    private var refreshing: Set<String> = []
    private var lastFailure: [String: Date] = [:]
    private var raceCache: [String: (Date, [WallpaperVideo])] = [:]
    /// 本轮熔断：key=源标识，value=熔断到期时间。失败源在
    /// 到期前整源跳过，不再逐条重试（日志只记跳过一次/轮）。
    private var brokenUntil: [String: Date] = [:]
    private var failureCounts: [String: Int] = [:]

    func markBroken(_ key: String, seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        brokenUntil[key] = Date().addingTimeInterval(seconds)
    }
    func isBroken(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = brokenUntil[key] else { return false }
        if Date() >= until { brokenUntil[key] = nil; failureCounts[key] = nil; return false }
        return true
    }
    /// 记一次失败，连败达阈值熔断并返回 true。
    func noteFailure(_ key: String, threshold: Int, seconds: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let n = (failureCounts[key] ?? 0) + 1
        failureCounts[key] = n
        if n >= threshold {
            brokenUntil[key] = Date().addingTimeInterval(seconds)
            return true
        }
        return false
    }
    func clearFailure(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        failureCounts[key] = nil
    }

    func get(_ key: String) -> (Date, [WallpaperVideo])? {
        lock.lock(); defer { lock.unlock() }
        return pools[key]
    }
    func set(_ key: String, _ videos: [WallpaperVideo]) {
        lock.lock(); defer { lock.unlock() }
        pools[key] = (Date(), videos)
    }
    /// 抢后台刷新名额（同源同时只刷一轮）。
    func beginRefresh(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if refreshing.contains(key) { return false }
        refreshing.insert(key)
        return true
    }
    func endRefresh(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        refreshing.remove(key)
    }
    func markFailure(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        lastFailure[key] = Date()
    }
    func recentlyFailed(_ key: String, within: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = lastFailure[key] else { return false }
        return Date().timeIntervalSince(t) < within
    }
    func raceGet(_ key: String) -> [WallpaperVideo]? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = raceCache[key], Date().timeIntervalSince(hit.0) < 1800 else { return nil }
        return hit.1
    }
    func raceSet(_ key: String, _ videos: [WallpaperVideo]) {
        lock.lock(); defer { lock.unlock() }
        raceCache[key] = (Date(), videos)
    }
}

private struct ExtPoolEntry: Codable {
    var url: String
    var poster: String?
    var width: Int
    var height: Int
}

extension WallpaperService {

    /// 源熔断标识：静态路按视频/海报域名归源。
    nonisolated static func staticSourceKey(host: String?) -> String {
        let h = host ?? "-"
        if h.hasSuffix("moewalls.com") { return "moewalls" }
        if h.hasSuffix("looksets.com") { return "looksets" }
        if h.hasSuffix("mylivewallpapers.com") { return "mylivewallpapers" }
        return h
    }
    nonisolated static func staticSourceBroken(host: String?) -> Bool {
        ExtWallpaperCache.shared.isBroken("static:" + staticSourceKey(host: host))
    }
    /// 稳定哈希（Swift hashValue 每启动随机，缓存文件名不能用它，
    /// 否则抽帧/海报缓存跨启动永远命中不了、反复重下重抽）。
    nonisolated static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    /// 只读图片头像素（不整图解码），验 2K 用。
    nonisolated static func imagePixelSize(_ file: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let w = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
        else { return nil }
        return (w, h)
    }

    // MARK: 通用抓取（带 Referer/UA，撞挑战页识别）

    nonisolated static func extFetchText(_ urlString: String, referer: String,
                                         timeout: TimeInterval = 15) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/json", forHTTPHeaderField: "Accept")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                AppLog.warn("壁纸", "外部源拉取失败 http=\(code) \(AppLog.safeURL(url))")
                return nil
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            if text.contains("sucuri_cloudproxy") || text.contains("You are being redirected") {
                AppLog.warn("壁纸", "外部源撞 JS 挑战页，跳过该源 \(url.host ?? "-")")
                return nil
            }
            return text
        } catch {
            AppLog.warn("壁纸", "外部源拉取失败 \(error.localizedDescription) \(AppLog.safeURL(url))")
            return nil
        }
    }

    nonisolated static func extMatches(_ text: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    // MARK: 池落盘（下次启动先用缓存，后台刷新）

    nonisolated static func extPoolFile(_ name: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("colder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ext-pool-\(name).json")
    }

    nonisolated static func saveExtPool(_ name: String, _ videos: [WallpaperVideo]) {
        guard let file = extPoolFile(name) else { return }
        let entries = videos.map {
            ExtPoolEntry(url: $0.url.absoluteString, poster: $0.posterURL?.absoluteString,
                         width: $0.width, height: $0.height)
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: file, options: .atomic)
        }
    }

    nonisolated static func loadExtPool(_ name: String) -> [WallpaperVideo]? {
        guard let file = extPoolFile(name),
              let data = try? Data(contentsOf: file),
              let entries = try? JSONDecoder().decode([ExtPoolEntry].self, from: data),
              !entries.isEmpty else { return nil }
        let platforms = Platform.allCases.filter { $0 != .lx }
        return entries.enumerated().compactMap { i, e in
            guard let url = URL(string: e.url) else { return nil }
            return WallpaperVideo(url: url, posterURL: e.poster.flatMap { URL(string: $0) },
                                  title: name, platform: platforms[i % platforms.count],
                                  width: e.width, height: e.height,
                                  rlevel: max(e.width, e.height) >= 3840 ? 4 : 3)
        }
    }

    /// 有缓存先用缓存，过期后台刷新；无缓存
    /// 同步拉一轮。refresh 闭包返回新池（空=失败保留旧池）。
    func cachedExtPool(name: String, minCount: Int,
                       refresh: @escaping @Sendable () async -> [WallpaperVideo]) async -> [WallpaperVideo] {
        let cache = ExtWallpaperCache.shared
        if let hit = cache.get(name), hit.1.count >= minCount {
            if Date().timeIntervalSince(hit.0) > 6 * 3600, cache.beginRefresh(name) {
                Task.detached {
                    let fresh = await refresh()
                    if fresh.count >= minCount {
                        cache.set(name, fresh)
                        Self.saveExtPool(name, fresh)
                    }
                    cache.endRefresh(name)
                }
            }
            return hit.1
        }
        if let disk = Self.loadExtPool(name), disk.count >= minCount {
            cache.set(name, disk)
            AppLog.info("壁纸", "外部源落盘池载入 \(name) \(disk.count) 条，后台刷新")
            if cache.beginRefresh(name) {
                Task.detached {
                    let fresh = await refresh()
                    if fresh.count >= minCount {
                        cache.set(name, fresh)
                        Self.saveExtPool(name, fresh)
                    }
                    cache.endRefresh(name)
                }
            }
            return disk
        }
        // 失败退避：无缓存且 1 小时内刚失败过（如 MLW 撞
        // Sucuri 307 挑战）不再重试，避免每 20 秒刷一轮请求。
        if cache.recentlyFailed(name, within: 3600) {
            return Self.loadExtPool(name) ?? []
        }
        let fresh = await refresh()
        if fresh.count >= minCount {
            cache.set(name, fresh)
            Self.saveExtPool(name, fresh)
        } else {
            cache.markFailure(name)
            AppLog.warn("壁纸", "外部源 \(name) 本轮条数不足（\(fresh.count)），1 小时内不重试")
            if !fresh.isEmpty { return fresh }
        }
        return fresh
    }

    // MARK: MoeWalls 动态池（4K/2K）

    func moePool() async -> [WallpaperVideo] {
        await cachedExtPool(name: "moewalls", minCount: 12) {
            await Self.fetchMoePool()
        }
    }

    nonisolated static func fetchMoePool() async -> [WallpaperVideo] {
        let platforms = Platform.allCases.filter { $0 != .lx }
        // 4K 页 + 2K 页各抽随机页，详情并发解析原文件直链。
        var posts: [(String, Int, Int)] = []
        for (res, w, h) in [("3840x2160", 3840, 2160), ("2560x1440", 2560, 1440)] {
            let page = Int.random(in: 1...20)
            let listURL = page == 1
                ? "https://moewalls.com/resolution/\(res)/"
                : "https://moewalls.com/resolution/\(res)/page/\(page)/"
            guard let html = await extFetchText(listURL, referer: "https://moewalls.com/") else { continue }
            var seen = Set<String>()
            for link in extMatches(html, #"href="(https://moewalls\.com/[a-z-]+/[a-z0-9-]+-live-wallpaper/)"#)
            where seen.insert(link).inserted {
                posts.append((link, w, h))
            }
        }
        let picked = Array(posts.shuffled().prefix(24))
        AppLog.info("壁纸", "MoeWalls 列表条目=\(posts.count) 本轮解析详情=\(picked.count)")
        var out: [WallpaperVideo] = []
        var idx = 0
        while idx < picked.count {
            let batch = Array(picked[idx..<min(idx + 6, picked.count)])
            idx += batch.count
            let results = await withTaskGroup(of: WallpaperVideo?.self) { group in
                for (link, w, h) in batch {
                    group.addTask {
                        guard let detail = await extFetchText(link, referer: "https://moewalls.com/"),
                              let dataURL = extMatches(detail, #"id="moe-download"[^>]*data-url="([^"]+)""#).first,
                              let url = URL(string: "https://go.moewalls.com/download.php?video=" + dataURL)
                        else { return nil }
                        let poster = extMatches(detail, #"poster="([^"]+\.jpg)""#).first
                            .map { $0.hasPrefix("http") ? $0 : "https://moewalls.com" + $0 }
                        return WallpaperVideo(
                            url: url, posterURL: poster.flatMap { URL(string: $0) },
                            title: "moewalls", platform: platforms[0],
                            width: w, height: h, rlevel: w >= 3840 ? 4 : 3)
                    }
                }
                var acc: [WallpaperVideo] = []
                for await r in group { if let r { acc.append(r) } }
                return acc
            }
            out += results
        }
        // 与落盘旧池合并去重，池子持续长大（上限 400）。
        if let old = loadExtPool("moewalls") {
            var seen = Set(out.map { $0.url })
            out += old.filter { seen.insert($0.url).inserted }
        }
        let pool = Array(out.shuffled().prefix(400))
        AppLog.info("壁纸", "MoeWalls 动态池 \(pool.count) 条（4K=\(pool.filter { $0.width >= 3840 }.count) 2K=\(pool.filter { $0.width < 3840 }.count)）")
        return pool
    }

    // MARK: MyLiveWallpapers 动态池（4K/2K）

    func mlwPool() async -> [WallpaperVideo] {
        await cachedExtPool(name: "mylivewallpapers", minCount: 8) {
            await Self.fetchMLWPool()
        }
    }

    nonisolated static func fetchMLWPool() async -> [WallpaperVideo] {
        let platforms = Platform.allCases.filter { $0 != .lx }
        // 先拿类目表找 4K/2K 类目 id（slug 含 3840/2560）。
        guard let catText = await extFetchText(
            "https://mylivewallpapers.com/wp-json/wp/v2/categories?per_page=100&_fields=id,slug,count",
            referer: "https://mylivewallpapers.com/"),
              let catData = catText.data(using: .utf8),
              let cats = try? JSONSerialization.jsonObject(with: catData) as? [[String: Any]]
        else {
            AppLog.warn("壁纸", "MyLiveWallpapers 类目拉取失败（可能撞挑战），本轮跳过")
            return loadExtPool("mylivewallpapers") ?? []
        }
        var targets: [(Int, Int, Int)] = []
        for c in cats {
            guard let slug = c["slug"] as? String,
                  let id = (c["id"] as? NSNumber)?.intValue else { continue }
            if slug.contains("3840") { targets.append((id, 3840, 2160)) }
            else if slug.contains("2560") { targets.append((id, 2560, 1440)) }
        }
        AppLog.info("壁纸", "MyLiveWallpapers 4K/2K 类目=\(targets.count)")
        var out: [WallpaperVideo] = []
        for (catId, w, h) in targets.prefix(2) {
            let page = Int.random(in: 1...10)
            let url = "https://mylivewallpapers.com/wp-json/wp/v2/posts?categories=\(catId)&per_page=20&page=\(page)&_fields=link,content"
            guard let text = await extFetchText(url, referer: "https://mylivewallpapers.com/"),
                  let data = text.data(using: .utf8),
                  let posts = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { continue }
            for post in posts {
                let content = ((post["content"] as? [String: Any])?["rendered"] as? String) ?? ""
                // 原文件下载链接：uploads 下非 PREVIEW 的 mp4；
                // 预览 720p 不当正片，拿不到原文件就跳过该条。
                let mp4s = extMatches(content, #"(https://mylivewallpapers\.com/wp-content/uploads/[^"\\ ]+\.mp4)"#)
                    .filter { !$0.contains("PREVIEW-") && !$0.contains("preview") }
                guard let file = mp4s.first, let fileURL = URL(string: file) else { continue }
                let poster = extMatches(content, #"(https://mylivewallpapers\.com/wp-content/uploads/[^"\\ ]+\.jpg)"#).first
                out.append(WallpaperVideo(
                    url: fileURL, posterURL: poster.flatMap { URL(string: $0) },
                    title: "mylivewallpapers", platform: platforms[0],
                    width: w, height: h, rlevel: w >= 3840 ? 4 : 3))
            }
        }
        if let old = loadExtPool("mylivewallpapers") {
            var seen = Set(out.map { $0.url })
            out += old.filter { seen.insert($0.url).inserted }
        }
        let pool = Array(out.shuffled().prefix(400))
        AppLog.info("壁纸", "MyLiveWallpapers 动态池 \(pool.count) 条")
        return pool
    }

    // MARK: 播放器静态图下载验像素（Looksets 海报/视频帧优先）
    // 顺序：先验像素再决定——海报 >=2K 直接用；不足 2K 时
    // Looksets 等直链源抽视频原帧，MoeWalls 海报恒 728x410
    // 且抽帧直连必失败，一次判定整源熔断 6 小时、立即返回
    // 让调用方走下一源/哲风缓存，绝不逐张重试（旧逻辑每首
    // 歌 3 张 728 海报 + 3 次抽帧失败、耗数秒才兜底）。

    nonisolated static func downloadStaticImage(_ item: WallpaperVideo,
                                                poster: URL) async -> WallpaperVideo? {
        let source = staticSourceKey(host: poster.host)
        if ExtWallpaperCache.shared.isBroken("static:" + source) {
            AppLog.info("壁纸", "播放器静态源已熔断跳过 来源=\(source)")
            return nil
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("player-static", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 文件名带源+全 URL 稳定哈希，防不同源同名图互相覆盖。
        let name = "\(source)-\(stableHash(poster.absoluteString)).img"
        let dest = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            var req = URLRequest(url: poster, timeoutInterval: 20)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.looksets.com/", forHTTPHeaderField: "Referer")
            do {
                let (tmp, resp) = try await URLSession.shared.download(for: req)
                let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard http == 200 else {
                    AppLog.warn("壁纸", "播放器静态图下载 http=\(http) 来源=\(source)，走下一源")
                    _ = ExtWallpaperCache.shared.noteFailure("static:" + source, threshold: 2, seconds: 1800)
                    return nil
                }
                try? FileManager.default.removeItem(at: dest)
                guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else { return nil }
            } catch {
                AppLog.warn("壁纸", "播放器静态图下载失败 来源=\(source)：\(error.localizedDescription)，走下一源")
                _ = ExtWallpaperCache.shared.noteFailure("static:" + source, threshold: 2, seconds: 1800)
                return nil
            }
        }
        // 先只读头验像素（旧逻辑先生成缩略图再验，低清图白解码）。
        guard let (pw, ph) = imagePixelSize(dest) else {
            AppLog.warn("壁纸", "播放器静态图读不到像素 来源=\(source)，走下一源")
            return nil
        }
        if max(pw, ph) < 2000 {
            if item.url.host == "go.moewalls.com" {
                // 海报恒低清 + 抽帧直连 octet-stream 必失败：
                // 整源熔断，本轮及 6 小时内不再碰该源静态路。
                ExtWallpaperCache.shared.markBroken("static:" + source, seconds: 6 * 3600)
                AppLog.warn("壁纸", "海报不足2K（\(pw)x\(ph)）且该源抽帧不可用 来源=\(source)，整源熔断直接下一源/哲风缓存，不逐张重试")
                return nil
            }
            AppLog.info("壁纸", "海报不足2K（\(pw)x\(ph)）来源=\(source)，抽该条视频原帧")
            return await extractVideoFrame(item)
        }
        ExtWallpaperCache.shared.clearFailure("static:" + source)
        // 长边超设备像素才降采样到 2622（后台 utility，不堵主线程）。
        var displayDest = dest
        if max(pw, ph) > 2622 {
            let thumbDest = dir.appendingPathComponent("thumb-" + name + ".jpg")
            if FileManager.default.fileExists(atPath: thumbDest.path) {
                displayDest = thumbDest
            } else {
                let made = await Task.detached(priority: .utility) { () -> Bool in
                    guard let src = CGImageSourceCreateWithURL(dest as CFURL, nil),
                          let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                              kCGImageSourceCreateThumbnailFromImageAlways: true,
                              kCGImageSourceThumbnailMaxPixelSize: 2622,
                              kCGImageSourceCreateThumbnailWithTransform: true,
                          ] as CFDictionary),
                          let destRef = CGImageDestinationCreateWithURL(thumbDest as CFURL,
                              "public.jpeg" as CFString, 1, nil) else { return false }
                    CGImageDestinationAddImage(destRef, thumb,
                        [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                    return CGImageDestinationFinalize(destRef)
                }.value
                if made { displayDest = thumbDest }
            }
        }
        var out = item
        out.url = displayDest
        out.posterURL = displayDest
        out.width = pw
        out.height = ph
        AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(pw)x\(ph) 复用=海报缓存文件")
        return out
    }

    // MARK: 动态多源固定顺序（用户 2026-12-14 定：不竞速）
    // Looksets 主路线真正优先：已解析池 >=24 条就只用
    // Looksets，根本不调 MoeWalls/MyLiveWallpapers（旧混排
    // 3:1:1 把 MoeWalls 塞进每 4 条、且每轮都等两源拉池，
    // 代理超时/挑战页拖慢起播）；池不足才依次补 MoeWalls、
    // MyLiveWallpapers，哲风最后兜底（调用方）。结果缓存
    // 30 分钟保池序稳定，切歌序号推进才真换一张。
    // 分类固定 动漫 > 人物 > 风景，档内打乱。

    nonisolated static func categoryRank(_ v: WallpaperVideo) -> Int {
        let text = (v.url.absoluteString + " " + v.title).lowercased()
        let anime = ["anime", "动漫", "one-piece", "naruto", "demon-slayer",
                     "genshin", "wuthering", "zenless", "frieren", "jujutsu",
                     "attack-on-titan", "spy-x", "chainsaw", "bleach",
                     "one_piece", "dragon-ball", "demon_slayer", "kimetsu",
                     "shingeki", "evangelion", "ghibli", "pokemon", "digimon",
                     "sailor", "inuyasha", "haikyuu", "jjk", "gojo", "sukuna",
                     "luffy", "zoro", "itachi", "sasuke", "goku", "vegeta"]
        let people = ["girl", "woman", "人物", "美女", "portrait", "model",
                      "cosplay", "singer", "actor"]
        let landscape = ["landscape", "风景", "nature", "mountain", "forest",
                         "ocean", "sea", "sky", "sunset", "waterfall", "lake"]
        if anime.contains(where: { text.contains($0) }) { return 0 }
        if people.contains(where: { text.contains($0) }) { return 1 }
        if landscape.contains(where: { text.contains($0) }) { return 2 }
        return 1
    }

    nonisolated static func byCategory(_ pool: [WallpaperVideo]) -> [WallpaperVideo] {
        // 排名只算一次/条（比较器里反复算会在 3000+ 条池上
        // 拼几万次字符串、卡切歌）；档内保持打乱序。
        pool.shuffled()
            .map { (rank: categoryRank($0), video: $0) }
            .sorted { $0.rank < $1.rank }
            .map { $0.video }
    }

    func raceDynamicPool(landscape: Bool, scene: String,
                         looksets: [WallpaperVideo]) async -> [WallpaperVideo] {
        // v3：旧缓存是 3:1:1 混排池，换 key 立即失效不复用。
        let raceKey = "v3-\(scene)-\(landscape)"
        if let cached = ExtWallpaperCache.shared.raceGet(raceKey), !cached.isEmpty {
            return cached
        }
        var segments: [(String, [WallpaperVideo])] = []
        if !looksets.isEmpty { segments.append(("looksets", Self.byCategory(looksets))) }
        var total = looksets.count
        if total < 24 {
            let moe = await moePool()
            if !moe.isEmpty { segments.append(("moewalls", Self.byCategory(moe))); total += moe.count }
        }
        if total < 24 {
            let mlw = await mlwPool()
            if !mlw.isEmpty { segments.append(("mylivewallpapers", Self.byCategory(mlw))) }
        }
        AppLog.info("壁纸", "\(scene)固定顺序 动漫>人物>风景 \(segments.map { "\($0.0)(\($0.1.count)条)" }.joined(separator: " > "))\(looksets.count >= 24 ? "，Looksets池充足未调其他源" : "")，哲风最后兜底未调")
        guard !segments.isEmpty else { return [] }
        // 整段顺序：Looksets 全部在前，其后才是补的源，不交错。
        var merged: [WallpaperVideo] = []
        var seen = Set<URL>()
        for (_, pool) in segments {
            for v in pool where seen.insert(v.url).inserted { merged.append(v) }
        }
        ExtWallpaperCache.shared.raceSet(raceKey, merged)
        return merged
    }
}

// MARK: - MoeWalls 视频代理（octet-stream 附件头 AVPlayer 拒播）
// go.moewalls.com/download.php 回 Content-Type:
// application/octet-stream + Content-Disposition: attachment，
// AVPlayer 直接 Cannot Open -11828（2026-12-14 真机日志 5/5
// 全失败）。改走自定义 scheme 资源加载器：URLSession 带
// Referer/UA 拉 Range 分段，内容类型强制 video/mp4 喂给
// AVPlayer。只放行 go.moewalls.com。
final class WallpaperProxyLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = WallpaperProxyLoader()
    static let scheme = "colder-wall"
    private var jobs: [String: URL] = [:]
    private var jobOrder: [String] = []
    private var totals: [String: Int64] = [:]
    private let lock = NSLock()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 45
        return URLSession(configuration: config)
    }()

    func proxyURL(for original: URL) -> URL {
        let id = UUID().uuidString
        lock.lock()
        jobs[id] = original; jobOrder.append(id)
        // 只留最近 32 条映射，旧播放器早已释放，防字典无限涨。
        while jobOrder.count > 32 {
            let old = jobOrder.removeFirst()
            jobs[old] = nil; totals[old] = nil
        }
        lock.unlock()
        var c = URLComponents()
        c.scheme = Self.scheme; c.host = "wall"; c.path = "/\(id).mp4"
        return c.url ?? original
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == Self.scheme else { return false }
        let id = url.deletingPathExtension().lastPathComponent
        lock.lock(); let original = jobs[id]; lock.unlock()
        guard let original, original.host == "go.moewalls.com" else {
            loadingRequest.finishLoading(with: NSError(domain: "ColderWallProxy", code: 403,
                userInfo: [NSLocalizedDescriptionKey: "host not allowed"]))
            return true
        }
        Task { await serve(loadingRequest, original: original, id: id) }
        return true
    }

    private func serve(_ loadingRequest: AVAssetResourceLoadingRequest, original: URL, id: String) async {
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading(with: NSError(domain: "ColderWallProxy", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "no data request"]))
            return
        }
        let offset = dataRequest.requestedOffset
        // 分段上限 256KB：session.data 要整段下完才喂给
        // AVPlayer，1MB 分段在慢网下首帧迟迟不来（代理超时
        // 日志）；256KB 首段快到，后续段 AVFoundation 续请。
        let length = min(Int64(dataRequest.requestedLength), 262_144)
        var req = URLRequest(url: original, timeoutInterval: 12)
        req.setValue("https://moewalls.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue(length > 0 ? "bytes=\(offset)-\(offset + length - 1)" : "bytes=\(offset)-",
                     forHTTPHeaderField: "Range")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                AppLog.warn("壁纸", "MoeWalls 代理上游 HTTP \(code)")
                loadingRequest.finishLoading(with: NSError(domain: "ColderWallProxy", code: code,
                    userInfo: [NSLocalizedDescriptionKey: "upstream HTTP \(code)"]))
                return
            }
            if let contentRequest = loadingRequest.contentInformationRequest {
                lock.lock(); let known = totals[id]; lock.unlock()
                var total = known
                if let range = http.value(forHTTPHeaderField: "Content-Range"),
                   let tail = range.split(separator: "/").last, let n = Int64(tail) {
                    total = n
                } else if http.statusCode == 200,
                          let len = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(len) {
                    total = n
                }
                if let total {
                    contentRequest.contentType = "video/mp4"
                    contentRequest.contentLength = total
                    contentRequest.isByteRangeAccessSupported = true
                    lock.lock(); totals[id] = total; lock.unlock()
                }
            }
            dataRequest.respond(with: data)
            loadingRequest.finishLoading()
        } catch {
            AppLog.warn("壁纸", "MoeWalls 代理取流失败 \(error.localizedDescription)")
            loadingRequest.finishLoading(with: error)
        }
    }
}

extension WallpaperService {
    /// 从动态壁纸视频抽一帧原图作播放器静态背景（真 2K/4K，
    /// 海报图低清时用）。带 6 秒超时、抽帧文件缓存复用、
    /// 连败熔断；MoeWalls 直链是 octet-stream 附件头、抽帧
    /// 必失败，直接跳过不试（旧逻辑 106 次全失败还逐张重试）。
    nonisolated static func extractVideoFrame(_ item: WallpaperVideo) async -> WallpaperVideo? {
        let source = staticSourceKey(host: item.url.host)
        if item.url.host == "go.moewalls.com" {
            ExtWallpaperCache.shared.markBroken("static:" + source, seconds: 6 * 3600)
            AppLog.warn("壁纸", "该源视频直连抽帧不可用 来源=\(source)，整源熔断直接下一源/哲风缓存")
            return nil
        }
        if ExtWallpaperCache.shared.isBroken("static:" + source) {
            AppLog.info("壁纸", "抽帧源已熔断跳过 来源=\(source)")
            return nil
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("player-static", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("frame-\(stableHash(item.url.absoluteString)).jpg")
        if FileManager.default.fileExists(atPath: dest.path),
           let (pw, ph) = imagePixelSize(dest), max(pw, ph) >= 2000 {
            var out = item
            out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
            AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(pw)x\(ph) 复用=抽帧缓存")
            return out
        }
        let asset = AVURLAsset(url: item.url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://www.looksets.com/",
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            ],
        ])
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // 长边 2622 = 设备像素，够清晰且解码量远小于 4K 原帧。
        gen.maximumSize = CGSize(width: 2622, height: 2622)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let time = CMTime(seconds: 1, preferredTimescale: 600)
        // 6 秒超时：慢网抽帧不无限等，超时取消生成器走下一源。
        let cg: CGImage? = await withTaskGroup(of: CGImage?.self) { group in
            group.addTask { try? await gen.image(at: time).image }
            group.addTask {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                gen.cancelAllCGImageGeneration()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let cg, max(cg.width, cg.height) >= 2000 else {
            let tripped = ExtWallpaperCache.shared.noteFailure(
                "static:" + source, threshold: 2, seconds: 1800)
            AppLog.warn("壁纸", "动态视频抽帧失败/超时 来源=\(source)\(tripped ? "，连败整源熔断30分钟直接下一源" : "，换下一条")")
            return nil
        }
        ExtWallpaperCache.shared.clearFailure("static:" + source)
        let written = await Task.detached(priority: .utility) { () -> Bool in
            guard let destRef = CGImageDestinationCreateWithURL(dest as CFURL,
                    "public.jpeg" as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(destRef, cg,
                [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            return CGImageDestinationFinalize(destRef)
        }.value
        guard written else { return nil }
        var out = item
        out.url = dest
        out.posterURL = dest
        out.width = cg.width
        out.height = cg.height
        AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(cg.width)x\(cg.height) 复用=新抽视频原帧")
        return out
    }
}
