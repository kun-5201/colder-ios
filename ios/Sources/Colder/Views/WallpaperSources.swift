import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 多源壁纸固定顺序（用户 2026-12-14 定，不竞速）
// Looksets 主路线真正优先：池子够用就只用 Looksets，根本
// 不调 MoeWalls/MyLiveWallpapers；Looksets 池不足才依次补
// MoeWalls、MyLiveWallpapers；哲风账号已冻结，只作最后
// 兜底、界面不显示、只用本地落盘缓存，不调原图接口。
// 播放器静态同序：Looksets 视频帧优先。失败只冷却该条目
// （30 分钟），同源换下一条继续试；整源只在连败 6 条后短
// 暂停 5 分钟（2026-12-14 23:11 日志：Looksets 抽帧失败
// 2 条就整源熔断 30 分钟、MoeWalls 海报 728 一次判定熔断
// 6 小时，3287 条池子直接被跳过落到哲风缓存）。界面不
// 显示来源标签，日志记来源/像素/复用（不记敏感值）。
// 分类固定 动漫 > 人物 > 风景。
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
// - MoeWalls 海报实测只有 728x410（不足 2K），视频直链是
//   octet-stream 附件头不能直连抽帧——改走与播放相同的
//   WallpaperProxyLoader 代理（强制 video/mp4）抽帧，失败
//   只冷却该条目，不再整源熔断 6 小时。
// - Looksets 海报实测（2026-12-14 feed 第 1/60 页）：卡片
//   src=thumb-360.webp，srcset 最大 thumb-1280.webp；
//   thumb-1920/2560 均 404，无更高档。1280 仍不足 2K、
//   竖屏裁切更糊，不能作播放器终图（低于 2K 不选）；
//   海报改写到 1280 只供首页横幅/开幕垫底，播放器静态
//   跳过海报下载直接抽视频原帧，省一次下载抢带宽。
// - 抽帧失败根因（2026-12-14 23:11 日志）：两次抽帧分别
//   耗 19.5s/26.5s 才失败，代码写的 6 秒超时没生效——
//   withTaskGroup 里 group.next() 拿到超时 nil 后，作用域
//   仍要等不响应取消的 gen.image 任务跑完才返回。同期
//   首页视频连滑 6 页加载、音频卡顿、目录分页到第 60 页
//   + 直链解析并发，远程 4K MP4 争带宽。修：真超时竞速
//   （continuation 一次性恢复+取消生成器）、无限容差取
//   最近关键帧、多时间点重试、抽帧全局串行、目录同步在
//   前台抽帧时暂停、播放器打开时首页视频停建。

final class ExtWallpaperCache {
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
    /// 条目级冷却：key=视频 URL，单条抽帧/下载失败只跳过
    /// 该条，不连累整源其他条目。
    private var itemBrokenUntil: [String: Date] = [:]
    /// 抽帧串行闸：同时只抽一条（远程 4K 并发抽帧互相
    /// 抢带宽、全都超时）；前台抽帧可抢占预抽。
    private var extractionOwner: String? = nil // "fg" / "prefetch"
    private var prefetchGenerator: AVAssetImageGenerator? = nil
    /// 已落盘抽帧文件名的哈希集合（懒扫一次目录），选候选
    /// 时 O(1) 判断哪条有缓存帧可直接复用，不逐条 stat。
    private var cachedFrameHashes: Set<String>? = nil
    /// 首页横幅视频加载中（未就绪）：预抽帧据此让路，不与
    /// 横幅首帧抢带宽（2026-12-17 日志预抽与横幅同抢、
    /// 横幅 15 秒未就绪连败熔断）。
    private var bannerLoadingUntil: Date? = nil
    func noteBannerLoading(_ loading: Bool) {
        lock.lock(); defer { lock.unlock() }
        bannerLoadingUntil = loading ? Date().addingTimeInterval(20) : nil
    }
    var bannerVideoLoading: Bool {
        lock.lock(); defer { lock.unlock() }
        return bannerLoadingUntil.map { $0 > Date() } ?? false
    }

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
        // 持久冷却（确定性失败）：重启不丢，免得同一低清/坏条目
        // 每次启动再抽一遍（2026-12-19 日志帧像素不足 1080x1920
        // 反复出现，内存冷却重启即失效）。只存 FNV 哈希不存 URL。
        let store = UserDefaults.standard.dictionary(forKey: Self.brokenItemsKey) as? [String: Double] ?? [:]
        if let until = store[Self.itemHash(key)], until > Date().timeIntervalSince1970 {
            return true
        }
        return false
    }
    private static let brokenItemsKey = "colder.wallpaper.brokenItems.v1"
    private static func itemHash(_ key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    /// 确定性失败（像素不足/Cannot Decode）持久冷却 30 天：
    /// 原片就这规格，换时间点/重启都不会变好。
    func markItemBrokenPersistent(_ key: String, days: Double = 30) {
        lock.lock(); defer { lock.unlock() }
        var store = UserDefaults.standard.dictionary(forKey: Self.brokenItemsKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        store = store.filter { $0.value > now }
        store[Self.itemHash(key)] = now + days * 86400
        if store.count > 1000 {
            store = Dictionary(uniqueKeysWithValues: store.sorted { $0.value > $1.value }.prefix(1000).map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(store, forKey: Self.brokenItemsKey)
        itemBrokenUntil[key] = Date().addingTimeInterval(days * 86400)
    }
    /// 前台抽帧进行中（目录同步/池刷新据此暂停让带宽）。
    var foregroundExtractionActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return extractionOwner == "fg"
    }
    /// 抢抽帧闸。前台：无主或预抽占着都可进（取消预抽
    /// 生成器）；另一前台占着返回 false 由调用方等待。
    /// 预抽：只有无主才进。
    func tryBeginExtraction(prefetch: Bool) -> Bool {
        lock.lock()
        if prefetch {
            guard extractionOwner == nil else { lock.unlock(); return false }
            extractionOwner = "prefetch"
            lock.unlock()
            return true
        }
        if extractionOwner == "fg" { lock.unlock(); return false }
        let toCancel = extractionOwner == "prefetch" ? prefetchGenerator : nil
        extractionOwner = "fg"
        lock.unlock()
        // 解锁后再取消，避免生成器回调与本锁互等。
        toCancel?.cancelAllCGImageGeneration()
        return true
    }
    func endExtraction(prefetch: Bool) {
        lock.lock(); defer { lock.unlock() }
        // 预抽被前台抢占后收尾不能清掉前台的所有权。
        if extractionOwner == (prefetch ? "prefetch" : "fg") {
            extractionOwner = nil
        }
        if prefetch { prefetchGenerator = nil }
    }
    func registerPrefetchGenerator(_ gen: AVAssetImageGenerator?) {
        lock.lock(); defer { lock.unlock() }
        prefetchGenerator = gen
    }
    /// 预抽是否已被前台抢占（是则立即放弃、不记条目失败）。
    var prefetchPreempted: Bool {
        lock.lock(); defer { lock.unlock() }
        return extractionOwner != "prefetch"
    }
    func noteCachedFrame(_ hash: String) {
        lock.lock(); defer { lock.unlock() }
        cachedFrameHashes?.insert(hash)
    }
    func forgetCachedFrame(_ hash: String) {
        lock.lock(); defer { lock.unlock() }
        cachedFrameHashes?.remove(hash)
    }
    func hasCachedFrame(_ hash: String, dir: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cachedFrameHashes == nil {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            cachedFrameHashes = Set(names.compactMap { name -> String? in
                guard name.hasPrefix("frame-"), name.hasSuffix(".jpg") else { return nil }
                return String(name.dropFirst(6).dropLast(4))
            })
        }
        return cachedFrameHashes?.contains(hash) ?? false
    }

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
    /// 条目是否在失败冷却期（只跳该条，不跳整源）。
    nonisolated static func staticItemBroken(_ item: WallpaperVideo) -> Bool {
        ExtWallpaperCache.shared.isItemBroken(item.url.absoluteString)
    }
    /// Looksets 海报改写到 srcset 最大档 thumb-1280（实测
    /// 1920/2560 为 404，无更高档）；已落盘目录里的旧
    /// thumb-360 条目也靠这里升级。仅供横幅/开幕垫底，
    /// 1280 不足 2K 不作播放器终图。
    nonisolated static func hiResPosterURL(_ poster: URL) -> URL {
        guard poster.host?.hasSuffix("looksets.com") == true else { return poster }
        let s = poster.absoluteString
        guard let re = try? NSRegularExpression(pattern: #"thumb-(360|540|720)\.webp"#) else { return poster }
        let upgraded = re.stringByReplacingMatches(
            in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "thumb-1280.webp")
        return URL(string: upgraded) ?? poster
    }
    nonisolated static func playerStaticDir() -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("player-static", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    nonisolated static func frameDest(_ item: WallpaperVideo) -> URL {
        playerStaticDir().appendingPathComponent("frame-\(stableHash(item.url.absoluteString)).jpg")
    }
    /// 已落盘的抽帧缓存（验像素 >=2K 才算），命中直接复用、
    /// 不下载海报不重抽。跨启动靠稳定哈希文件名命中。
    nonisolated static func cachedFrame(_ item: WallpaperVideo) -> WallpaperVideo? {
        let dest = frameDest(item)
        guard FileManager.default.fileExists(atPath: dest.path) else { return nil }
        guard let (pw, ph) = imagePixelSize(dest), max(pw, ph) >= 2000,
              imageDecodable(dest) else {
            // 坏图/低像素缓存删掉，下次重新抽，不反复命中坏文件。
            try? FileManager.default.removeItem(at: dest)
            ExtWallpaperCache.shared.forgetCachedFrame(stableHash(item.url.absoluteString))
            AppLog.debug("壁纸", "落盘帧缓存不可用已删除 \(dest.lastPathComponent)")
            return nil
        }
        ExtWallpaperCache.shared.noteCachedFrame(stableHash(item.url.absoluteString))
        var out = item
        out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
        return out
    }
    /// 素材与表面比例的接近档（用户 2026-12-18 定：按机型
    /// 尺寸适配、而不是裁剪）：先按表面实际宽高比选接近的
    /// 素材，完整显示时模糊铺底面积最小；实在没有接近比例
    /// 的素材也完整 fit 显示，绝不 aspectFill 硬裁主体。
    /// 档 0：比例差在约 ±28% 内；档 1：±2 倍内；档 2：其余。
    nonisolated static func aspectBucket(_ v: WallpaperVideo,
                                         surfaceAspect: Double) -> Int {
        guard v.width > 0, v.height > 0, surfaceAspect > 0 else { return 2 }
        let diff = abs(log((Double(v.width) / Double(v.height)) / surfaceAspect))
        if diff < 0.25 { return 0 }
        if diff < 0.7 { return 1 }
        return 2
    }

    /// 按表面比例重排（稳定排序，档内保持原有分类/预览优先序）。
    nonisolated static func orderedForSurface(_ pool: [WallpaperVideo],
                                              surfaceAspect: Double) -> [WallpaperVideo] {
        pool.enumerated()
            .sorted {
                let a = aspectBucket($0.element, surfaceAspect: surfaceAspect)
                let b = aspectBucket($1.element, surfaceAspect: surfaceAspect)
                return a != b ? a < b : $0.offset < $1.offset
            }
            .map { $0.element }
    }

    /// 播放器静态候选排序（壁纸全屏适配，用户 2026-12-18
    /// 定）：先按与机型表面比例的接近程度选源——档位粗分后
    /// 档内按比例差连续排序，越接近屏幕比例越先，尽量真正
    /// 铺满全屏；其后分类 动漫>人物>风景、4K 先于 2K、
    /// 有落盘帧缓存先于要现抽的，其余打乱保轮换不重复。
    /// 显示端完整 fit + 同图模糊铺满全屏，裁剪比例为 0、
    /// 不留黑边上下空条。
    nonisolated static func playerStaticOrder(_ pool: [WallpaperVideo],
                                              surfaceAspect: Double = 0.46) -> [WallpaperVideo] {
        let dir = playerStaticDir()
        return pool.shuffled()
            .map { v -> (Int, Int, Int, Int, Int, WallpaperVideo) in
                let long = max(v.width, v.height)
                let tier = long >= 3840 ? 0 : (long >= 2560 ? 1 : 2)
                let cached = ExtWallpaperCache.shared.hasCachedFrame(
                    stableHash(v.url.absoluteString), dir: dir) ? 0 : 1
                // 比例差量化到 0.05 一档，避免同图恒胜不轮换。
                let diff: Double = (v.width > 0 && v.height > 0 && surfaceAspect > 0)
                    ? abs(log((Double(v.width) / Double(v.height)) / surfaceAspect))
                    : 9
                return (aspectBucket(v, surfaceAspect: surfaceAspect),
                        Int(diff / 0.05), categoryRank(v), tier, cached, v)
            }
            .sorted { ($0.0, $0.1, $0.2, $0.3, $0.4) < ($1.0, $1.1, $1.2, $1.3, $1.4) }
            .map { $0.5 }
    }
    /// 稳定哈希（Swift hashValue 每启动随机，缓存文件名不能用它，
    /// 否则抽帧/海报缓存跨启动永远命中不了、反复重下重抽）。
    nonisolated static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
    /// 整图可解码校验：只读头会放过截断图（头在、身子缺），
    /// 显示端才失败。降采样缩略图能生成才算好图。
    nonisolated static func imageDecodable(_ file: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) != nil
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
            if isCancellationError(error) || Task.isCancelled {
                AppLog.debug("壁纸", "外部源拉取已取消")
            } else {
                AppLog.warn("壁纸", "外部源拉取失败 \(error.localizedDescription) \(AppLog.safeURL(url))")
            }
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
        let platforms = Platform.contentPlatforms
        return entries.enumerated().compactMap { i, e in
            guard let url = URL(string: e.url) else { return nil }
            return WallpaperVideo(url: url, posterURL: e.poster.flatMap { URL(string: $0) },
                                  title: name, platform: platforms[i % platforms.count],
                                  width: e.width, height: e.height,
                                  rlevel: max(e.width, e.height) >= 3840 ? 4 : 3)
        }
    }

    /// 前台抽帧时后台任务暂停让带宽（目录分页/直链解析/
    /// 外部源刷新共用）；最多等 90 秒防抽帧异常时永久卡住。
    nonisolated static func waitWhileForegroundExtraction() async {
        var waited: TimeInterval = 0
        while ExtWallpaperCache.shared.foregroundExtractionActive, waited < 90 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            waited += 1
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
                    await Self.waitWhileForegroundExtraction()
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
                    await Self.waitWhileForegroundExtraction()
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
        // 失败退避：无缓存且 10 分钟内刚失败过（如 MLW 撞
        // Sucuri 307 挑战）不再重试，避免每 20 秒刷一轮请求；
        // 旧 1 小时退避太久，挑战一过也整小时跳过该源。
        if cache.recentlyFailed(name, within: 600) {
            return Self.loadExtPool(name) ?? []
        }
        let fresh = await refresh()
        if fresh.count >= minCount {
            cache.set(name, fresh)
            Self.saveExtPool(name, fresh)
        } else {
            cache.markFailure(name)
            AppLog.warn("壁纸", "外部源 \(name) 本轮条数不足（\(fresh.count)），10 分钟内不重试")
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
        let platforms = Platform.contentPlatforms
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
        let platforms = Platform.contentPlatforms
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

    // MARK: 播放器静态图（Looksets 视频帧主路线）
    // 顺序：落盘帧缓存命中直接用；Looksets 海报最大只有
    // thumb-1280、MoeWalls 海报恒 728x410，都不足 2K，跳过
    // 海报下载直接抽视频原帧（旧逻辑先下 360 海报验像素
    // 再抽帧，白耗数秒还与抽帧争带宽，2026-12-14 日志
    // 海报 360x203）；其余源（MLW）海报先下验像素，>=2K
    // 直接用、不足或下载失败都转抽帧，不因海报失败丢条目。

    nonisolated static func downloadStaticImage(_ item: WallpaperVideo,
                                                poster: URL,
                                                deadline: TimeInterval = 24) async -> WallpaperVideo? {
        let source = staticSourceKey(host: item.url.host)
        if let cached = cachedFrame(item) {
            AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(cached.width)x\(cached.height) 复用=抽帧缓存，不下载不重抽")
            return cached
        }
        if source == "looksets" || source == "moewalls" {
            AppLog.info("壁纸", "海报上限不足2K（\(source == "looksets" ? "thumb-1280" : "728x410")）来源=\(source)，跳过海报下载直接抽视频原帧")
            return await extractVideoFrame(item, deadline: deadline)
        }
        let dir = playerStaticDir()
        // 文件名带源+全 URL 稳定哈希，防不同源同名图互相覆盖。
        let name = "\(source)-\(stableHash(poster.absoluteString)).img"
        let dest = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            var req = URLRequest(url: poster, timeoutInterval: min(10, max(3, deadline)))
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            req.setValue("https://mylivewallpapers.com/", forHTTPHeaderField: "Referer")
            do {
                let (tmp, resp) = try await URLSession.shared.download(for: req)
                let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard http == 200 else {
                    AppLog.warn("壁纸", "播放器静态图下载 http=\(http) 来源=\(source)，转抽该条视频原帧")
                    return await extractVideoFrame(item, deadline: deadline)
                }
                try? FileManager.default.removeItem(at: dest)
                guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else {
                    return await extractVideoFrame(item, deadline: deadline)
                }
            } catch {
                AppLog.warn("壁纸", "播放器静态图下载失败 来源=\(source)：\(error.localizedDescription)，转抽该条视频原帧")
                return await extractVideoFrame(item, deadline: deadline)
            }
        }
        // 先验像素+可解码，坏图删掉转抽帧。
        guard let (pw, ph) = imagePixelSize(dest), imageDecodable(dest) else {
            try? FileManager.default.removeItem(at: dest)
            AppLog.warn("壁纸", "播放器静态图读不到像素 来源=\(source)，转抽该条视频原帧")
            return await extractVideoFrame(item, deadline: deadline)
        }
        if max(pw, ph) < 2000 {
            AppLog.info("壁纸", "海报不足2K（\(pw)x\(ph)）来源=\(source)，抽该条视频原帧")
            return await extractVideoFrame(item, deadline: deadline)
        }
        ExtWallpaperCache.shared.clearFailure("static:" + source)
        var out = item
        out.url = dest
        out.posterURL = dest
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
    // 分类固定 人物 > 动漫 > 风景（用户 2026-12-18 改定人物优先），档内打乱。

    nonisolated static func categoryRank(_ v: WallpaperVideo) -> Int {
        // 竖屏池标题以分类名开头，直接认标题（URL 里含
        // portrait 字样，不能拿它判人物，否则全池都成人物）。
        let title = v.title.lowercased()
        if title.hasPrefix("people") { return 0 }
        if title.hasPrefix("anime") { return 1 }
        if title.hasPrefix("landscape") { return 2 }
        let text = (v.url.absoluteString + " " + v.title).lowercased()
        let anime = ["anime", "动漫", "one-piece", "naruto", "demon-slayer",
                     "genshin", "wuthering", "zenless", "frieren", "jujutsu",
                     "attack-on-titan", "spy-x", "chainsaw", "bleach",
                     "one_piece", "dragon-ball", "demon_slayer", "kimetsu",
                     "shingeki", "evangelion", "ghibli", "pokemon", "digimon",
                     "sailor", "inuyasha", "haikyuu", "jjk", "gojo", "sukuna",
                     "luffy", "zoro", "itachi", "sasuke", "goku", "vegeta"]
        let people = ["girl", "woman", "人物", "美女", "model",
                      "cosplay", "singer", "actor"]
        let landscape = ["landscape", "风景", "nature", "mountain", "forest",
                         "ocean", "sea", "sky", "sunset", "waterfall", "lake"]
        if people.contains(where: { text.contains($0) }) { return 0 }
        if anime.contains(where: { text.contains($0) }) { return 1 }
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

    /// 横幅排序：先按横幅表面比例接近档，档内分类
    /// 动漫>人物>风景、有预览片（秒起）> 只有原片、
    /// 有海报 > 无海报，其余打乱。完整显示不裁剪。
    nonisolated static func bannerOrder(_ pool: [WallpaperVideo],
                                        surfaceAspect: Double = 362.0 / 190.0) -> [WallpaperVideo] {
        pool.shuffled()
            .map { v in (aspectBucket(v, surfaceAspect: surfaceAspect),
                         categoryRank(v), v.previewURL == nil ? 1 : 0,
                         v.posterURL == nil ? 1 : 0, v) }
            .sorted { ($0.0, $0.1, $0.2, $0.3) < ($1.0, $1.1, $1.2, $1.3) }
            .map { $0.4 }
    }

    func raceDynamicPool(landscape: Bool, scene: String,
                         looksets: [WallpaperVideo],
                         surfaceAspect: Double = 362.0 / 190.0) async -> [WallpaperVideo] {
        // v5：排序改按表面比例接近档优先（完整显示不裁剪），
        // 旧缓存立即失效不复用；缓存键带比例档，旋转/分屏
        // 换档不复用旧比例排序。
        let aspectKey = Int((surfaceAspect * 10).rounded())
        let raceKey = "v5-\(scene)-\(landscape)-a\(aspectKey)"
        if let cached = ExtWallpaperCache.shared.raceGet(raceKey), !cached.isEmpty {
            return cached
        }
        var segments: [(String, [WallpaperVideo])] = []
        if !looksets.isEmpty { segments.append(("looksets", Self.bannerOrder(looksets, surfaceAspect: surfaceAspect))) }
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

// MARK: - 抽帧结果与真超时竞速
// 旧写法 withTaskGroup + 6 秒超时子任务：group.next() 虽先
// 拿到超时 nil，作用域仍等不响应取消的 gen.image 跑完才
// 返回，实测两次抽帧耗 19.5s/26.5s（2026-12-14 日志）。
// 改 continuation 一次性恢复：超时立即取消生成器并返回，
// 迟到的生成结果直接丢弃，不再堵住换下一条/下一源。
private enum FrameAttemptResult {
    case image(CGImage)
    case failed(String)
    case timeout
}

private final class FrameResumeBox {
    private let lock = NSLock()
    private var done = false
    private var continuation: CheckedContinuation<FrameAttemptResult, Never>?
    private var pending: FrameAttemptResult?
    func attach(_ cont: CheckedContinuation<FrameAttemptResult, Never>) {
        lock.lock()
        if let pending {
            done = true
            self.pending = nil
            lock.unlock()
            cont.resume(returning: pending)
            return
        }
        continuation = cont
        lock.unlock()
    }
    func resume(_ result: FrameAttemptResult) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        guard let cont = continuation else {
            // 取消可能先于 attach 到达，先存结果等 attach。
            if pending == nil { pending = result }
            lock.unlock()
            return
        }
        done = true
        continuation = nil
        lock.unlock()
        cont.resume(returning: result)
    }
}

extension WallpaperService {
    /// 单次生成：真超时竞速，超时取消生成器立即返回。
    nonisolated fileprivate static func generateFrame(_ gen: AVAssetImageGenerator,
                                          at seconds: Double,
                                          timeout: TimeInterval) async -> FrameAttemptResult {
        let box = FrameResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
            box.attach(cont)
            Task {
                do {
                    let image = try await gen.image(
                        at: CMTime(seconds: seconds, preferredTimescale: 600)).image
                    box.resume(.image(image))
                } catch {
                    box.resume(.failed("\(error)".contains("Cannot Decode") ? "Cannot Decode" : AppLog.scrub("\(error)")))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
                gen.cancelAllCGImageGeneration()
                box.resume(.timeout)
            }
            }
        } onCancel: {
            gen.cancelAllCGImageGeneration()
            box.resume(.failed("已取消（切歌）"))
        }
    }

    /// 从动态壁纸视频抽一帧原图作播放器静态背景（真 2K/4K）。
    /// 稳健策略（2026-12-14 日志根因见文件头）：
    /// - 落盘帧缓存命中直接复用；成功帧落盘供下次/预抽复用。
    /// - 全局串行抽帧，前台可抢占预抽；目录同步等后台任务
    ///   在前台抽帧时暂停，不与远程 4K MP4 争带宽。
    /// - 同一 asset 多时间点重试：先无限容差取最近关键帧
    ///   （不用精确 seek 解码，远程最快），失败换 0 秒、
    ///   再换 2.5 秒有限容差；总时限 deadline 内真超时。
    /// - MoeWalls 走代理喂流抽帧（直链 octet-stream 不能直连）。
    /// - 失败只冷却该条目 30 分钟；整源连败 6 条才短暂停
    ///   5 分钟，不再 2 条失败熔断整源 30 分钟/6 小时。
    /// - 长边上限 3840 不降到 2622：横屏帧竖屏 aspectFill
    ///   裁切靠高度，2622 上限把 3840x2160 压成 2622x1475，
    ///   竖屏再放大 1.8 倍必糊；原帧裁切只放大约 1.2 倍。
    nonisolated static func extractVideoFrame(_ item: WallpaperVideo,
                                              deadline: TimeInterval = 24,
                                              prefetch: Bool = false) async -> WallpaperVideo? {
        let source = staticSourceKey(host: item.url.host)
        if let cached = cachedFrame(item) {
            AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(cached.width)x\(cached.height) 复用=抽帧缓存\(prefetch ? "（预抽命中）" : "")")
            return cached
        }
        if !prefetch, ExtWallpaperCache.shared.isBroken("static:" + source) {
            AppLog.info("壁纸", "抽帧源短暂停跳过 来源=\(source)，直接下一源")
            return nil
        }
        // 抢串行闸：前台等另一前台抽完（计入时限），预抽
        // 抢不到直接放弃本轮预抽，不排队抢带宽。
        let gateStart = Date()
        while !ExtWallpaperCache.shared.tryBeginExtraction(prefetch: prefetch) {
            if prefetch || Task.isCancelled { return nil }
            if Date().timeIntervalSince(gateStart) > deadline {
                AppLog.warn("壁纸", "抽帧排队超时 来源=\(source)，不记条目失败，换下一条")
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        defer { ExtWallpaperCache.shared.endExtraction(prefetch: prefetch) }
        // 排队期间可能已被预抽抽好落盘，再查一次缓存。
        if let cached = cachedFrame(item) {
            AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(cached.width)x\(cached.height) 复用=抽帧缓存（排队后命中）")
            return cached
        }

        let asset: AVURLAsset
        if item.url.host == "go.moewalls.com" {
            let proxy = WallpaperProxyLoader.shared.proxyURL(for: item.url)
            asset = AVURLAsset(url: proxy)
            asset.resourceLoader.setDelegate(WallpaperProxyLoader.shared,
                                             queue: DispatchQueue(label: "colder.wallproxy.frame"))
        } else {
            let referer = source == "mylivewallpapers"
                ? "https://mylivewallpapers.com/" : "https://www.looksets.com/"
            asset = AVURLAsset(url: item.url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": [
                    "Referer": referer,
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                ],
                // 不要求精确时长/时序，远程资产少一轮全文件探测。
                AVURLAssetPreferPreciseDurationAndTimingKey: false,
            ])
        }

        let started = Date()
        // (时间点, 容差秒数(nil=无限), 占剩余时限比例上限)
        let attempts: [(Double, Double?, Double)] = [
            (1.0, nil, 0.55),
            (0.0, nil, 0.65),
            (2.5, 2.5, 1.0),
        ]
        var lastFailure = "未知"
        for (index, attempt) in attempts.enumerated() {
            if Task.isCancelled {
                AppLog.info("壁纸", "抽帧已取消（切歌）来源=\(source)，不记条目失败")
                return nil
            }
            if prefetch, ExtWallpaperCache.shared.prefetchPreempted {
                AppLog.info("壁纸", "预抽被前台抽帧抢占，放弃本轮预抽 来源=\(source)，不记条目失败")
                return nil
            }
            let remaining = deadline - Date().timeIntervalSince(started)
            guard remaining > 1 else { lastFailure = "总时限耗尽"; break }
            let budget = min(5, max(2, remaining * attempt.2)) // 单次尝试上限5s快速换条（旧8s拖时）
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 3840, height: 3840)
            if let tol = attempt.1 {
                gen.requestedTimeToleranceBefore = CMTime(seconds: tol, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: tol, preferredTimescale: 600)
            } else {
                // 无限容差：取最近关键帧，不精确 seek、不从
                // 关键帧解码到指定秒，远程 MP4 最快出帧。
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .positiveInfinity
            }
            if prefetch { ExtWallpaperCache.shared.registerPrefetchGenerator(gen) }
            let result = await generateFrame(gen, at: attempt.0, timeout: budget)
            if prefetch { ExtWallpaperCache.shared.registerPrefetchGenerator(nil) }
            let elapsed = Date().timeIntervalSince(started)
            switch result {
            case .image(let cg) where max(cg.width, cg.height) >= 2000:
                let dest = frameDest(item)
                let written = await Task.detached(priority: .utility) { () -> Bool in
                    guard let destRef = CGImageDestinationCreateWithURL(dest as CFURL,
                            "public.jpeg" as CFString, 1, nil) else { return false }
                    CGImageDestinationAddImage(destRef, cg,
                        [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
                    return CGImageDestinationFinalize(destRef)
                }.value
                guard written else {
                    lastFailure = "抽帧落盘失败"
                    break
                }
                ExtWallpaperCache.shared.noteCachedFrame(stableHash(item.url.absoluteString))
                ExtWallpaperCache.shared.clearFailure("static:" + source)
                var out = item
                out.url = dest
                out.posterURL = dest
                out.width = cg.width
                out.height = cg.height
                AppLog.info("壁纸", "播放器静态图 来源=\(source) 像素=\(cg.width)x\(cg.height) 复用=\(prefetch ? "预抽新帧落盘" : "新抽视频原帧") 第\(index + 1)次尝试 耗时=\(String(format: "%.1f", elapsed))s")
                return out
            case .image(let cg):
                lastFailure = "帧像素不足 \(cg.width)x\(cg.height)"
            case .failed(let reason):
                lastFailure = reason
            case .timeout:
                lastFailure = "第\(index + 1)次尝试超时\(String(format: "%.0f", budget))s"
            }
            AppLog.debug("壁纸", "抽帧尝试失败 第\(index + 1)/\(attempts.count)次 时间点=\(attempt.0)s 容差=\(attempt.1.map { "\($0)s" } ?? "无限") 耗时=\(String(format: "%.1f", elapsed))s 原因=\(lastFailure)")
            // 确定性失败换时间点也不会变：像素不足（原片就
            // 1080x1920）、Cannot Decode、落盘失败立刻停，
            // 不再同条重试 3 次拖十几秒（2026-12-19 日志）。
            if lastFailure == "抽帧落盘失败"
                || lastFailure.hasPrefix("帧像素不足")
                || lastFailure.contains("Cannot Decode")
                || lastFailure.contains("-11821") { break }
        }
        if Task.isCancelled {
            AppLog.info("壁纸", "抽帧已取消（切歌）来源=\(source)，不记条目失败")
            return nil
        }
        if prefetch, ExtWallpaperCache.shared.prefetchPreempted {
            AppLog.info("壁纸", "预抽被前台抽帧抢占，放弃本轮预抽 来源=\(source)，不记条目失败")
            return nil
        }
        // 确定性失败（原片像素不足/解码不了，元数据标 2160x3840
        // 实际帧 1080x1920 这类）：持久冷却该条 30 天、不计整源
        // 连败（源没坏，是这条规格不够，低于 2K 不选）；其余
        // （超时/网络）只冷却 30 分钟，整源连败 6 条短暂停 5 分钟。
        let deterministic = lastFailure.hasPrefix("帧像素不足")
            || lastFailure.contains("Cannot Decode")
            || lastFailure.contains("-11821")
        if deterministic {
            ExtWallpaperCache.shared.markItemBrokenPersistent(item.url.absoluteString)
            AppLog.warn("壁纸", "动态视频抽帧失败 原因=\(lastFailure) 元数据=\(item.width)x\(item.height)，该条目持久冷却30天换下一条（不计整源连败）")
            return nil
        }
        ExtWallpaperCache.shared.markItemBroken(item.url.absoluteString, seconds: 1800)
        let tripped = ExtWallpaperCache.shared.noteFailure(
            "static:" + source, threshold: 6, seconds: 300)
        AppLog.warn("壁纸", "动态视频抽帧失败 原因=\(lastFailure)，该条目冷却30分钟换下一条\(tripped ? "；整源连败6条短暂停5分钟" : "")")
        return nil
    }
}



// MARK: - 竖屏壁纸池（Wallhaven，用户 2026-12-18 定接入+加速）
// 精选 60 张（动漫42/人物9/通用9，9:19.5 与 9:16，
// 原图 1440x2560 起 2K/4K 级 JPEG，平均约 1.6MB）镜像到
// CNB wallpaper-portrait-v1，App 优先 CNB 直链（国内加速），
// 清单本地缓存优先不等待联网；全部走 CNB 镜像，
// 清单拿不到回现有横屏池，不直连原站。只作竖屏表面（播放页竖屏/分屏窄窗）静态
// 壁纸，横向表面（开幕/顶部横幅）不走竖屏池。整张完整
// 显示不裁剪、模糊铺满全屏；预取下一张落盘，切歌不等待。
// 界面与日志不显示来源标签。
extension WallpaperService {

    private struct PortraitManifest: Codable {
        struct Item: Codable {
            var slug: String?; var width: Int; var height: Int
            var cat: Int; var file: String
            // 新清单只含 CNB 文件名/尺寸/分类，不放原站地址；
            // 旧字段可选，兼容手机上已缓存的旧清单。
            var original: String?; var thumb: String?; var size: Int?
        }
        var version: Int; var items: [Item]
    }

    private nonisolated static let portraitManifestURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-portrait-v1/manifest.json"
    private nonisolated static let portraitBaseURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-portrait-v1/"

    private func portraitManifestFile() -> URL? {
        catalogFile?.deletingLastPathComponent()
            .appendingPathComponent("portrait-wallpaper-manifest-v2.json")
    }

    private nonisolated static func portraitVideos(
        from manifest: PortraitManifest) -> [WallpaperVideo] {
        let platforms = Platform.contentPlatforms
        let catNames = ["anime", "people", "landscape"]
        var seenFiles = Set<String>()
        let uniqueItems = manifest.items.filter { seenFiles.insert($0.file).inserted }
        return uniqueItems.enumerated().compactMap { i, it in
            guard let cnb = URL(string: portraitBaseURL + it.file) else { return nil }
            return WallpaperVideo(
                url: cnb,
                posterURL: cnb,
                title: "\(catNames[min(max(it.cat, 0), 2)]) \(it.slug ?? it.file)",
                platform: platforms[i % platforms.count],
                width: it.width, height: it.height,
                rlevel: max(it.width, it.height) >= 3840 ? 4 : 3,
                wtId: "")
        }
    }

    /// 竖屏池：本地清单立即返回+后台刷新；无本地才联网拉
    /// CNB 清单；全部走 CNB 镜像，不直连原站。
    func portraitPool() async -> [WallpaperVideo] {
        if let cached = ExtWallpaperCache.shared.raceGet("portrait-pool-v1"),
           !cached.isEmpty {
            return cached
        }
        if let file = portraitManifestFile(),
           let data = try? Data(contentsOf: file),
           let manifest = try? JSONDecoder().decode(PortraitManifest.self, from: data),
           manifest.version >= 2, manifest.items.count >= 1000 {
            let pool = Self.portraitVideos(from: manifest)
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "竖屏壁纸池本地清单就绪 \(pool.count)条（CNB加速直链，后台刷新清单）")
            Task { _ = await self.fetchPortraitManifest() }
            return pool
        }
        if let manifest = await fetchPortraitManifest(), manifest.items.count >= 1000 {
            let pool = Self.portraitVideos(from: manifest)
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "竖屏壁纸池清单联网就绪 \(pool.count)条（CNB加速直链）")
            return pool
        }
        // 全部走 CNB 镜像（用户 2026-12-18 定）：清单拿不到
        // 就回现有横屏池，不直连原站、不留原站直链兜底。
        AppLog.warn("壁纸", "竖屏壁纸 CNB 清单拿不到，回现有横屏池")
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
        let pool = Self.portraitVideos(from: manifest)
        if !pool.isEmpty {
            ExtWallpaperCache.shared.raceSet("portrait-pool-v1", pool)
            AppLog.info("壁纸", "竖屏壁纸池清单已刷新 \(pool.count)条（CNB加速直链）")
        }
        return manifest
    }

    private nonisolated static func portraitDest(_ item: WallpaperVideo) -> URL {
        playerStaticDir().appendingPathComponent(
            "portrait-\(stableHash(item.url.absoluteString)).jpg")
    }

    /// 下载一张竖屏壁纸落盘（只拉 CNB 直链），
    /// 验像素后返回本地图；已落盘直接复用。
    private nonisolated static func downloadPortrait(
        _ item: WallpaperVideo) async -> WallpaperVideo? {
        let dest = portraitDest(item)
        if FileManager.default.fileExists(atPath: dest.path),
           let (pw, ph) = imagePixelSize(dest), pw >= 1000, ph > pw,
           imageDecodable(dest) {
            var out = item
            out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
            AppLog.info("壁纸", "竖屏壁纸命中本地缓存 像素=\(pw)x\(ph)，不下载")
            return out
        }
        // 缓存文件在但不可解码（截断/坏图）：删掉重新下载。
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
            AppLog.debug("壁纸", "竖屏壁纸缓存坏图已删除，重新下载")
        }
        let urls = [item.url]  // 只拉 CNB 直链
        for (index, url) in urls.enumerated() {
            let started = Date()
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
            guard let (tmp, resp) = try? await URLSession.shared.download(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else {
                AppLog.warn("壁纸", "竖屏壁纸下载失败 通道=CNB加速直链")
                continue
            }
            let tmpBytes = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? 0
            guard tmpBytes > 50_000, tmpBytes < 12_000_000 else {
                AppLog.warn("壁纸", "竖屏壁纸大小异常 \(tmpBytes / 1024)KB，丢弃换下一条")
                return nil
            }
            try? FileManager.default.removeItem(at: dest)
            guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil,
                  let (pw, ph) = imagePixelSize(dest), pw >= 1000, ph > pw,
                  pw * ph <= 16_000_000, imageDecodable(dest) else {
                AppLog.warn("壁纸", "竖屏壁纸像素不足，换下一条")
                try? FileManager.default.removeItem(at: dest)
                return nil
            }
            let bytes = (try? FileManager.default.attributesOfItem(
                atPath: dest.path)[.size] as? Int) ?? 0
            let elapsed = Date().timeIntervalSince(started)
            var out = item
            out.url = dest; out.posterURL = dest; out.width = pw; out.height = ph
            AppLog.info("壁纸", "竖屏壁纸取到 像素=\(pw)x\(ph) 大小=\(bytes / 1024)KB 通道=CNB加速直链 耗时=\(String(format: "%.1f", elapsed))s 完整显示不裁剪全屏适配")
            return out
        }
        return nil
    }

    // MARK: 竖屏洗牌袋（v1.0.64 修「还是那几张」）
    // 旧逻辑每首歌按 比例档+分类+4K+已缓存 排序取第一名：
    // 已下载的那几张永远排最前，预取下一张又把它顶进缓存，
    // 3340 张里实际只转一小撮；且已用排除比的是本地文件
    // 地址、池里是 CNB 地址，排除从未生效。改持久化洗牌袋：
    // 全池逐张不重复，播完一轮才重新洗；重启保留进度；
    // 人物:动漫:风景 = 3:2:1 交织，人物优先但三类都轮完，
    // 人物 456 张内部也逐张轮，不只转前几张。
    private static let portraitBagKey = "colder.portraitWallpaper.bag.v2"
    private static let portraitLastKey = "colder.portraitWallpaper.last.v2"

    private func portraitBagOrder(_ pool: [WallpaperVideo]) -> [String] {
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

    /// 竖屏静态壁纸：洗牌袋逐张取（失败条目丢弃换下一张，
    /// 最多试 8 张）；成功后预取袋首下一张落盘不弹出。
    func fetchPortraitStatic(excluding: Set<URL>,
                             surfaceAspect: Double) async -> WallpaperVideo? {
        let pool = await portraitPool()
        guard !pool.isEmpty else { return nil }
        let byFile = Dictionary(pool.map { ($0.url.lastPathComponent, $0) },
                                uniquingKeysWith: { first, _ in first })
        // excluding 里混有本地文件地址与 CNB 地址，统一按文件名比。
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
                AppLog.info("壁纸", "竖屏洗牌袋重新洗牌 全池=\(pool.count)张 人物:动漫:风景=3:2:1交织")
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
                AppLog.info("壁纸", "竖屏选图 编号=\(file) 分类=\(cat) 池=\(pool.count)张 袋剩余=\(bag.count) 重复=false")
                if let nextFile = bag.first, let next = byFile[nextFile] {
                    Task.detached(priority: .utility) {
                        _ = await Self.downloadPortrait(next)
                    }
                }
                return got
            }
            ExtWallpaperCache.shared.markItemBroken(item.url.absoluteString, seconds: 1800)
        }
        AppLog.warn("壁纸", "竖屏壁纸池本轮全失败，回落现有横屏池")
        return nil
    }
}

// MARK: - 开幕 4K 视频加速池（用户 2026-12-18 定）
// 精选 12 条 4K 素材（动漫8/人物2/风景2）转码 3840x2160
// H.264 faststart（每条约 5–8MB，流式首帧不等整包）镜像
// CNB wallpaper-splash-v1，清单本地缓存优先；开幕优先走
// 此池 CNB 直链，海报先显示、视频就绪淡入，本地已下载
// 缓存秒开，预取下一条配合轮换。拿不到回现有池。
extension WallpaperService {

    private struct SplashManifest: Codable {
        struct Item: Codable {
            var slug: String; var width: Int; var height: Int
            var cat: Int; var file: String; var poster: String
            var original: String; var size: Int
        }
        var version: Int; var items: [Item]
    }

    private nonisolated static let splashManifestURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-splash-v1/manifest.json"
    private nonisolated static let splashBaseURL =
        "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-splash-v1/"

    private func splashManifestFile() -> URL? {
        catalogFile?.deletingLastPathComponent()
            .appendingPathComponent("splash-wallpaper-manifest.json")
    }

    private nonisolated static func splashVideos(
        from manifest: SplashManifest) -> [WallpaperVideo] {
        let platforms = Platform.contentPlatforms
        var seenFiles = Set<String>()
        let uniqueItems = manifest.items.filter { seenFiles.insert($0.file).inserted }
        return uniqueItems.enumerated().compactMap { i, it in
            guard let original = URL(string: it.original),
                  let preview = URL(string: splashBaseURL + it.file)
            else { return nil }
            return WallpaperVideo(
                url: original,
                posterURL: URL(string: splashBaseURL + it.poster),
                previewURL: preview,
                title: it.slug,
                platform: platforms[i % platforms.count],
                width: it.width, height: it.height, rlevel: 4)
        }
    }

    /// 开幕加速池：本地清单立即返回+后台刷新；无本地才联网。
    func splashCNBPool() async -> [WallpaperVideo] {
        if let cached = ExtWallpaperCache.shared.raceGet("splash-cnb-v1"),
           !cached.isEmpty {
            return cached
        }
        if let file = splashManifestFile(),
           let data = try? Data(contentsOf: file),
           let manifest = try? JSONDecoder().decode(SplashManifest.self, from: data),
           !manifest.items.isEmpty {
            let pool = Self.splashVideos(from: manifest)
            ExtWallpaperCache.shared.raceSet("splash-cnb-v1", pool)
            AppLog.info("开幕", "开幕4K加速池本地清单就绪 \(pool.count)条（CNB直链，后台刷新）")
            Task { _ = await self.fetchSplashManifest() }
            return pool
        }
        if let manifest = await fetchSplashManifest(), !manifest.items.isEmpty {
            let pool = Self.splashVideos(from: manifest)
            ExtWallpaperCache.shared.raceSet("splash-cnb-v1", pool)
            AppLog.info("开幕", "开幕4K加速池清单联网就绪 \(pool.count)条（CNB直链）")
            return pool
        }
        AppLog.warn("开幕", "开幕4K加速池清单不可用，回现有池")
        return []
    }

    private func fetchSplashManifest() async -> SplashManifest? {
        guard let url = URL(string: Self.splashManifestURL) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? JSONDecoder().decode(SplashManifest.self, from: data)
        else { return nil }
        if let file = splashManifestFile() {
            try? data.write(to: file, options: .atomic)
        }
        return manifest
    }
}
