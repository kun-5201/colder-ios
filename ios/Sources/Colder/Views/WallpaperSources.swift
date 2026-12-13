import AVFoundation
import Foundation
import ImageIO

// MARK: - 多源壁纸竞速（用户 2026-12-14 定）
// 首页动态：MoeWalls + MyLiveWallpapers + Looksets 并行调取，
// 哪个速度快先用哪个、慢的兜底，记录各源耗时（EMA 落
// UserDefaults）动态排序；哲风账号已冻结，只作最后兜底且
// 尽量不调——其他源全失败才走哲风，且只用本地缓存/匿名
// 列表，禁止频繁请求原图接口。控制器静态：动态源海报帧，
// 哲风静态只用落盘缓存最后兜底。界面不显示来源标签，
// 日志记各源池数量/耗时/选中分辨率（不记敏感值）。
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
//   拦回挑战页——App 内撞挑战就跳过该源竞速兜底并记日志。
// - bizhi99 已删（用户 2026-12-14 定），不再调取。

private final class ExtWallpaperCache {
    static let shared = ExtWallpaperCache()
    private let lock = NSLock()
    private var pools: [String: (Date, [WallpaperVideo])] = [:]
    private var refreshing: Set<String> = []
    private var lastFailure: [String: Date] = [:]
    private var raceCache: [String: (Date, [WallpaperVideo])] = [:]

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

    // MARK: 源速度记录（EMA，下次优先快的）

    nonisolated static func recordSourceSpeed(_ source: String, ms: Int, count: Int) {
        let key = "colder.wallpaper.speed.\(source)"
        let old = UserDefaults.standard.double(forKey: key)
        let ema = old > 0 ? old * 0.6 + Double(ms) * 0.4 : Double(ms)
        UserDefaults.standard.set(ema, forKey: key)
        AppLog.info("壁纸", "源竞速 \(source) 耗时=\(ms)ms 条数=\(count) 平均耗时=\(Int(ema))ms")
    }

    nonisolated static func sourceSpeedMs(_ source: String) -> Double {
        let v = UserDefaults.standard.double(forKey: "colder.wallpaper.speed.\(source)")
        return v > 0 ? v : 4000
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

    /// 有缓存先用缓存（竞速天然快），过期后台刷新；无缓存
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

    // MARK: 播放器静态图下载验像素（动态源海报帧）
    // bizhi99 已删（用户 2026-12-14 定）：播放器静态壁纸改用
    // 动态源（MoeWalls/Looksets）海报帧，哲风缓存最后兜底，
    // 日志不再出现 bizhi99。

    nonisolated static func downloadStaticImage(_ item: WallpaperVideo,
                                                poster: URL) async -> WallpaperVideo? {
        let name = poster.lastPathComponent.isEmpty ? "img" : poster.lastPathComponent
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("player-static", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            var req = URLRequest(url: poster, timeoutInterval: 60)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            do {
                let (tmp, resp) = try await URLSession.shared.download(for: req)
                let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard http == 200 else {
                    AppLog.warn("壁纸", "播放器静态图下载 http=\(http)，走兜底")
                    return nil
                }
                try? FileManager.default.removeItem(at: dest)
                guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else { return nil }
            } catch {
                AppLog.warn("壁纸", "播放器静态图下载失败：\(error.localizedDescription)，走兜底")
                return nil
            }
        }
        var out = item
        out.url = dest
        out.posterURL = dest
        if let src = CGImageSourceCreateWithURL(dest as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
           let pw = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
           let ph = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue {
            AppLog.info("壁纸", "播放器静态图已下载 来源=\(poster.host ?? "-") 实际像素=\(pw)x\(ph)")
            out.width = pw
            out.height = ph
        }
        return out
    }

    // MARK: 动态多源竞速组装

    /// MoeWalls / MyLiveWallpapers / Looksets 并行调取，按
    /// 实测耗时排序混排（快的占比高、慢的兜底在后）；全失败
    /// 返回空，调用方才走哲风最后兜底。
    func raceDynamicPool(landscape: Bool, scene: String,
                         looksets: [WallpaperVideo]) async -> [WallpaperVideo] {
        // 竞速结果缓存 30 分钟：池子顺序稳定，切歌序号推进
        // 才真换一张；不再每 20 秒重排导致切歌换到同一张。
        let raceKey = "\(scene)-\(landscape)"
        if let cached = ExtWallpaperCache.shared.raceGet(raceKey), !cached.isEmpty {
            return cached
        }
        let start = Date()
        async let moeTask: [WallpaperVideo] = moePool()
        async let mlwTask: [WallpaperVideo] = mlwPool()
        // Looksets 是本地已解析池，耗时按本地读计。
        let lookStart = Date()
        let lookPool = looksets
        let lookMs = max(1, Int(Date().timeIntervalSince(lookStart) * 1000))
        let moe = await moeTask
        let moeMs = Int(Date().timeIntervalSince(start) * 1000)
        let mlw = await mlwTask
        let mlwMs = Int(Date().timeIntervalSince(start) * 1000)
        if !moe.isEmpty { Self.recordSourceSpeed("moewalls", ms: moeMs, count: moe.count) }
        if !mlw.isEmpty { Self.recordSourceSpeed("mylivewallpapers", ms: mlwMs, count: mlw.count) }
        if !lookPool.isEmpty { Self.recordSourceSpeed("looksets", ms: lookMs, count: lookPool.count) }

        var segments: [(String, [WallpaperVideo])] = []
        if !moe.isEmpty { segments.append(("moewalls", moe.shuffled())) }
        if !mlw.isEmpty { segments.append(("mylivewallpapers", mlw.shuffled())) }
        if !lookPool.isEmpty { segments.append(("looksets", lookPool.shuffled())) }
        segments.sort { Self.sourceSpeedMs($0.0) < Self.sourceSpeedMs($1.0) }
        AppLog.info("壁纸", "\(scene)多源竞速 顺序=\(segments.map { "\($0.0)(\($0.1.count)条/平均\(Int(Self.sourceSpeedMs($0.0)))ms)" }.joined(separator: " > "))，哲风最后兜底未调")
        guard !segments.isEmpty else { return [] }
        // 混排：最快源每轮取 3、次快取 2、最慢取 1，切歌
        // 轮换时快的出现多、慢的也在池里兜底，不重复。
        let weights = [3, 2, 1]
        var queues = segments.map { $0.1 }
        var merged: [WallpaperVideo] = []
        var seen = Set<URL>()
        var remaining = queues.reduce(0) { $0 + $1.count }
        while remaining > 0 {
            for i in queues.indices {
                let take = min(weights[min(i, weights.count - 1)], queues[i].count)
                for _ in 0..<take {
                    let v = queues[i].removeFirst()
                    remaining -= 1
                    if seen.insert(v.url).inserted { merged.append(v) }
                }
            }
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
    private var totals: [String: Int64] = [:]
    private let lock = NSLock()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config)
    }()

    func proxyURL(for original: URL) -> URL {
        let id = UUID().uuidString
        lock.lock(); jobs[id] = original; lock.unlock()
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
        let length = Int64(dataRequest.requestedLength)
        var req = URLRequest(url: original, timeoutInterval: 30)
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
