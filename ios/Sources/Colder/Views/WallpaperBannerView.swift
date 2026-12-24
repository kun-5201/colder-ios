import AVFoundation
import CommonCrypto
import CryptoKit
import ImageIO
import SwiftUI
import UIKit

// MARK: - 动态壁纸视频服务（Looksets 全量调取，只用 2K/4K/8K）
// 用户 2026-12-12 定：壁纸要调取全部。实测 Looksets 接口：
//   横屏 kind=live&device=desktop&page=N（30 条/页，约 159 页、
//   四千多条，more=false 为止）；竖屏 kind=live&device=phone 全站
//   只有 3 条且都低于 2K（1080x1920/1130x2000），按 2K 下限不收，
//   竖屏开幕按屏幕比例选源、完整显示不裁剪（同图模糊铺底）+ 内置竖屏种子。
// 全量目录（slug/宽高/封面）分页拉完持久化到 Application Support；
// 直链要逐条进详情页解析，后台分批增量解析入池并落盘，
// 滑平台/切歌/启动从已解析池轮换，池子随后台解析长到全量。
actor WallpaperService {
    static let shared = WallpaperService()

    struct CatalogEntry: Codable {
        var slug: String
        var width: Int
        var height: Int
        var poster: String?
        var preview: String? = nil
        var landscape: Bool
        var url: String?
        var triedAt: Double = 0
    }

    private var catalog: [String: CatalogEntry] = [:]
    private var loaded = false
    private var syncing = false
    private var lastSyncAttempt: Date?
    private static let lastSyncKey = "colder.wallpaper.lastFullSync"

    var catalogFile: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("colder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("wallpaper-catalog.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let file = catalogFile,
              let data = try? Data(contentsOf: file),
              let entries = try? JSONDecoder().decode([CatalogEntry].self, from: data)
        else { return }
        for e in entries { catalog[e.slug] = e }
        let resolved = entries.filter { $0.url != nil }.count
        AppLog.info("壁纸", "全量目录缓存载入 总条数=\(entries.count) 已解析直链=\(resolved)")
    }

    private func persist() {
        guard let file = catalogFile,
              let data = try? JSONEncoder().encode(Array(catalog.values)) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func resolvedVideos(landscape: Bool) -> [WallpaperVideo] {
        let platforms = Platform.contentPlatforms
        let entries = catalog.values
            .filter { $0.landscape == landscape && $0.url != nil }
            .sorted { $0.slug < $1.slug }
        return entries.enumerated().compactMap { i, e in
            // 直链含空格（Death Note 等）须百分号编码再建 URL，
            // 裸空格 AVPlayer 加载会一直不就绪（2026-12-13 日志）。
            guard let url = e.url.flatMap({ Self.encodedURL($0) }) else { return nil }
            return WallpaperVideo(
                url: url,
                posterURL: Self.sanitizedPosterPath(e.poster)
                    .flatMap { URL(string: "https://www.looksets.com" + $0) }
                    .map { Self.hiResPosterURL($0) },
                previewURL: e.preview.flatMap { Self.encodedURL("https://www.looksets.com" + $0) },
                title: e.slug,
                platform: platforms[i % platforms.count],
                width: e.width, height: e.height,
                rlevel: max(e.width, e.height) >= 7680 ? 8 : (max(e.width, e.height) >= 3840 ? 4 : 3))
        }
    }

    /// URL 空格等非法字符百分号编码（已编码的 %XX 不重复编码）。
    nonisolated static func encodedURL(_ s: String) -> URL? {
        if let u = URL(string: s), !s.contains(" ") { return u }
        let enc = s.replacingOccurrences(of: " ", with: "%20")
        return URL(string: enc)
    }

    /// 海报路径清洗：旧版正则贪婪匹配 srcset 整串，海报字段
    /// 存的是 "/media/w/.../thumb-360.webp 360w, .../thumb-1280.webp"
    /// 这种带空格逗号的垃圾串，拼 URL 必失败、海报恒 nil、横幅
    /// 只剩渐变（2026-12-17 真机截图+日志）。从旧串里抠出
    /// 真正的 thumb 路径（优先 1280 档），旧目录不用重拉就修复。
    nonisolated static func sanitizedPosterPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        for tier in ["thumb-1280", "thumb-720", "thumb-540", "thumb-360"] {
            if let m = firstMatch(raw, #"(/media/w/[^\s",]+"# + tier + #"\.webp)"#) { return m }
        }
        if raw.hasPrefix("/media/"), !raw.contains(" "), !raw.contains(",") { return raw }
        return nil
    }

    /// Looksets 池（主路线）：本方向已解析 + 另一方向已解析
    /// + 双方向种子，去重。竖屏目录全站只有 3 条且低于 2K
    /// 被过滤、已解析恒为 0（2026-12-14 日志播放器静态池
    /// looksets 仅 3 条种子、无海报，海报池全落到 MoeWalls
    /// 728px）——竖屏必须并入横屏全量目录完整 fit 显示（不裁剪、模糊铺底），
    /// 池子才真正扩开；后台同步持续解析扩目录。
    private func looksetsPool(landscape: Bool) -> [WallpaperVideo] {
        var seen = Set<URL>()
        let all = resolvedVideos(landscape: landscape)
            + resolvedVideos(landscape: !landscape)
            + Self.seedVideos(landscape: landscape)
            + Self.seedVideos(landscape: !landscape)
        return all.filter { seen.insert($0.url).inserted }
    }


    // MARK: CNB 精选壁纸池（用户 2026-12-17 定用 CNB 加速）
    // 精选子集（动漫>人物>风景、2K/4K 条目）的预览片+海报镜像到
    // CNB Release，清单 JSON 也在 CNB；顶部卡片/开幕/海报优先走
    // CNB 直链，原片仍 Looksets 供播放器抽 2K/4K 帧。清单拉不到
    // 回原固定顺序 Looksets→MoeWalls→MyLiveWallpapers→哲风兜底。
    // 界面不显示来源标签，日志记来源与条数。
    private struct CNBManifest: Codable {
        struct Item: Codable {
            var slug: String; var width: Int; var height: Int
            var cat: Int; var landscape: Bool
            var original: String; var preview: String; var poster: String
        }
        var version: Int; var items: [Item]
    }
    private static let cnbManifestURL = "https://cnb.cool/kun-appstore/kun-appstore/-/releases/download/wallpaper-pool-v1/manifest.json"
    private var cnbCache: (Date, [WallpaperVideo])?

    private var cnbRefreshing = false

    /// CNB 精选池：本地缓存清单优先立即返回（开幕只有几秒，
    /// 旧逻辑先联网拉清单 8 秒超时才回本地，实测清单拉取
    /// 4.5 秒，开幕 1.5 秒预算内恒拿不到池=视频显示不出来）；
    /// 后台刷新清单落盘供下次。无本地清单才联网等一次。
    private func cnbPool() async -> [WallpaperVideo] {
        if let c = cnbCache, Date().timeIntervalSince(c.0) < 1800, !c.1.isEmpty { return c.1 }
        if let local = loadLocalCNBManifest(), local.items.count >= 24 {
            let ordered = Self.cnbVideos(from: local)
            cnbCache = (Date(), ordered)
            AppLog.info("壁纸", "CNB精选池本地清单就绪 \(ordered.count)条（不等待联网，后台刷新）")
            refreshCNBManifestInBackground()
            return ordered
        }
        if let fresh = await fetchCNBManifest(), fresh.items.count >= 24 {
            let ordered = Self.cnbVideos(from: fresh)
            cnbCache = (Date(), ordered)
            AppLog.info("壁纸", "CNB精选池联网清单就绪 \(ordered.count)条（预览片+海报走CNB直链，原片供抽帧）")
            return ordered
        }
        AppLog.warn("壁纸", "CNB精选池清单不可用（无本地缓存且联网失败），回原固定顺序")
        return []
    }

    private func cnbManifestFile() -> URL? {
        catalogFile?.deletingLastPathComponent()
            .appendingPathComponent("cnb-wallpaper-manifest.json")
    }

    private func loadLocalCNBManifest() -> CNBManifest? {
        guard let file = cnbManifestFile(),
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(CNBManifest.self, from: data)
    }

    private func fetchCNBManifest() async -> CNBManifest? {
        guard let url = URL(string: Self.cnbManifestURL) else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? JSONDecoder().decode(CNBManifest.self, from: data)
        else { return nil }
        if let file = cnbManifestFile() {
            try? data.write(to: file, options: .atomic)
        }
        return manifest
    }

    private func refreshCNBManifestInBackground() {
        guard !cnbRefreshing else { return }
        cnbRefreshing = true
        Task {
            let fresh = await self.fetchCNBManifest()
            if let fresh, fresh.items.count >= 24 {
                self.cnbCache = (Date(), Self.cnbVideos(from: fresh))
                AppLog.info("壁纸", "CNB清单后台刷新完成 \(fresh.items.count)条，下次启动用新清单")
            }
            self.cnbRefreshing = false
        }
    }

    private nonisolated static func cnbVideos(from manifest: CNBManifest) -> [WallpaperVideo] {
        let platforms = Platform.contentPlatforms
        let videos = manifest.items.enumerated().compactMap { i, it -> WallpaperVideo? in
            guard let original = Self.encodedURL(it.original) else { return nil }
            return WallpaperVideo(
                url: original,
                posterURL: URL(string: it.poster),
                previewURL: URL(string: it.preview),
                title: it.slug,
                platform: platforms[i % platforms.count],
                width: it.width, height: it.height,
                rlevel: max(it.width, it.height) >= 3840 ? 4 : 3)
        }
        return Self.bannerOrder(videos)
    }

    /// 首页横幅池：CNB 精选池优先，其后 Looksets 主路线，，池不足才补
    /// MoeWalls/MyLiveWallpapers；全失败才走哲风最后兜底
    /// （账号已冻结、界面不显示，只用匿名列表/缓存）。
    func fetchVideos(forceRefresh: Bool = false,
                     surfaceAspect: Double = 362.0 / 190.0) async -> [WallpaperVideo] {
        loadIfNeeded()
        startSyncIfNeeded(force: forceRefresh)
        let cnb = await cnbPool()
        let raced0 = await raceDynamicPool(
            landscape: true, scene: "首页横幅",
            looksets: looksetsPool(landscape: true),
            surfaceAspect: surfaceAspect)
        var seenCNB = Set<URL>()
        // 按横幅当时实际比例选源：接近比例的排前面，完整
        // 显示不裁剪，比例差大的靠同图模糊铺底补空。
        // CNB 镜像加速优先（用户 2026-12-24 定）：CNB 池整段排
        // 最前组内按比例，Looksets 原站其后，不再混排被挤后。
        let cnbFirst = Self.orderedForSurface(
            cnb.filter { seenCNB.insert($0.url).inserted }, surfaceAspect: surfaceAspect)
        let raced = cnbFirst + Self.orderedForSurface(
            raced0.filter { seenCNB.insert($0.url).inserted }, surfaceAspect: surfaceAspect)
        if !raced.isEmpty {
            AppLog.info("壁纸", "横幅池 CNB镜像优先 \(cnbFirst.count)条在前 共\(raced.count)条 目录总条数=\(catalog.count)")
            return raced
        }
        AppLog.warn("壁纸", "横幅多源全失败，走哲风最后兜底")
        let hao = await fetchHaoVideos(landscape: true)
        let merged = hao + Self.seedVideos(landscape: true)
        AppLog.info("壁纸", "横幅池哲风兜底共\(merged.count)条")
        return merged
    }

    /// 开幕池：按方向取已解析池 + 种子；竖屏池无 2K 条目时
    /// 用横屏池完整显示不裁剪。后台全量同步不卡启动。
    func fetchSplashVideos(landscape: Bool,
                           surfaceAspect: Double? = nil) async -> [WallpaperVideo] {
        loadIfNeeded()
        startSyncIfNeeded(force: false)
        // 开幕按机型实际屏幕比例选源，完整显示不裁剪；
        // 竖屏无接近比例素材时同图模糊铺底补空。
        let aspect = surfaceAspect ?? (landscape ? 2.17 : 0.46)
        // 开幕 4K 加速池（CNB 直链）排最前，现有池兜底。
        let splash = await splashCNBPool()
        let cnb = await cnbPool()
        let raced0 = await raceDynamicPool(
            landscape: landscape, scene: "开幕",
            looksets: looksetsPool(landscape: landscape),
            surfaceAspect: aspect)
        var seenCNB = Set<URL>()
        let cnbFirst = Self.orderedForSurface(
            cnb.filter { seenCNB.insert($0.url).inserted }, surfaceAspect: aspect)
        let raced = splash + cnbFirst + Self.orderedForSurface(
            raced0.filter { seenCNB.insert($0.url).inserted }, surfaceAspect: aspect)
        if !raced.isEmpty {
            AppLog.info("开幕", "\(landscape ? "横屏" : "竖屏")混排池 \(raced.count) 条（4K加速池 \(splash.count) 条在前）目录总条数=\(catalog.count)")
            return raced
        }
        AppLog.warn("开幕", "多源全失败，走哲风最后兜底")
        let hao = await fetchHaoVideos(landscape: landscape)
        let merged = hao + Self.seedVideos(landscape: landscape)
        AppLog.info("开幕", "哲风兜底池 \(merged.count) 条")
        return merged
    }

    private func startSyncIfNeeded(force: Bool) {
        guard !syncing else { return }
        // 横幅每 20 秒调 fetchVideos 增量追加，别每次都增量查目录刷网络/日志。
        if !force, let last = lastSyncAttempt, Date().timeIntervalSince(last) < 600 { return }
        lastSyncAttempt = Date()
        syncing = true
        Task { await self.syncAll(force: force) }
    }

    /// 全量同步：两池分页拉完目录（6 小时内拉过只增量查首页新条），
    /// 然后后台分批解析未解析直链，边解析边落盘。
    private func syncAll(force: Bool) async {
        defer { syncing = false }
        let last = UserDefaults.standard.double(forKey: Self.lastSyncKey)
        let fresh = !force && last > 0 && Date().timeIntervalSince1970 - last < 6 * 3600
        // 旧目录没有预览片字段/海报是垃圾串：覆盖率低就全量
        // 重拉目录回填（后台进行，横幅先用已有海报垫底）。
        let resolvedEntries = catalog.values.filter { $0.url != nil }
        let previewCovered = resolvedEntries.filter { $0.preview != nil }.count
        let needBackfill = !resolvedEntries.isEmpty
            && Double(previewCovered) < Double(resolvedEntries.count) * 0.8
        if needBackfill {
            AppLog.info("壁纸", "目录预览片回填 已解析=\(resolvedEntries.count) 有预览=\(previewCovered)，全量重拉目录补预览/海报")
        }
        if fresh && !needBackfill {
            AppLog.info("壁纸", "全量目录 6 小时内已同步，增量查新条 目录总条数=\(catalog.count)")
            _ = await fetchCatalog(landscape: true, maxPages: 1)
            _ = await fetchCatalog(landscape: false, maxPages: 1)
        } else {
            let deskPages = await fetchCatalog(landscape: true, maxPages: 400)
            let phonePages = await fetchCatalog(landscape: false, maxPages: 400)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastSyncKey)
            let desk = catalog.values.filter { $0.landscape }.count
            let phone = catalog.values.filter { !$0.landscape }.count
            AppLog.info("壁纸", "全量目录拉完 横屏\(deskPages)页/\(desk)条 竖屏\(phonePages)页/\(phone)条 总条数=\(catalog.count)（只收2K/4K/8K）")
        }
        persist()
        await resolvePending()
    }

    /// 分页拉一池目录到 more=false/空页为止，返回拉的页数。
    private func fetchCatalog(landscape: Bool, maxPages: Int) async -> Int {
        var page = 1
        var added = 0
        while page <= maxPages {
            // 前台抽帧时暂停分页，不与远程 4K MP4 争带宽
            // （2026-12-14 日志抽帧期间目录分页到第 60 页）。
            await Self.waitWhileForegroundExtraction()
            let device = landscape ? "desktop" : "phone"
            guard let (entries, more) = await Self.fetchFeedPage(
                "https://www.looksets.com/api/feed?kind=live&device=\(device)&page=\(page)",
                landscape: landscape) else {
                AppLog.warn("壁纸", "\(device)池第\(page)页拉取失败，本轮停在目录总条数=\(catalog.count)")
                break
            }
            if entries.isEmpty && !more { break }
            for e in entries {
                if var old = catalog[e.slug] {
                    old.width = e.width; old.height = e.height
                    old.poster = Self.sanitizedPosterPath(e.poster) ?? Self.sanitizedPosterPath(old.poster)
                    old.preview = e.preview ?? old.preview
                    catalog[e.slug] = old
                } else {
                    catalog[e.slug] = e
                    added += 1
                }
            }
            if page % 20 == 0 {
                persist()
                AppLog.info("壁纸", "\(device)池分页进度 第\(page)页 目录总条数=\(catalog.count)")
            }
            if !more { break }
            page += 1
        }
        AppLog.info("壁纸", "\(landscape ? "desktop" : "phone")池目录 本轮新增\(added)条 目录总条数=\(catalog.count)")
        return page
    }

    /// 后台分批解析直链：未解析条目打乱顺序，8 并发进详情页，
    /// 每 64 条落盘，日志记进度；失败条目 24 小时内不重试。
    private func resolvePending() async {
        let now = Date().timeIntervalSince1970
        var pending = catalog.values
            .filter { $0.url == nil && now - $0.triedAt > 24 * 3600 }
            .map { $0.slug }
            .shuffled()
        let total = catalog.count
        var resolved = catalog.values.filter { $0.url != nil }.count
        AppLog.info("壁纸", "直链解析开始 待解析=\(pending.count) 已解析=\(resolved) 目录总条数=\(total)")
        var sincePersist = 0
        while !pending.isEmpty {
            // 前台抽帧时暂停 8 并发详情解析，让带宽给抽帧。
            await Self.waitWhileForegroundExtraction()
            let batch = Array(pending.prefix(8))
            pending.removeFirst(batch.count)
            let results = await withTaskGroup(of: (String, String?).self) { group in
                for slug in batch {
                    group.addTask {
                        guard let detail = await Self.fetchText("https://www.looksets.com/wallpaper/\(slug)"),
                              let path = Self.firstMatch(detail, #"(/media/dh/files/[^"]+\.mp4)"#)
                        else { return (slug, nil) }
                        return (slug, "https://www.looksets.com" + path)
                    }
                }
                var out: [(String, String?)] = []
                for await r in group { out.append(r) }
                return out
            }
            for (slug, url) in results {
                guard var e = catalog[slug] else { continue }
                e.triedAt = Date().timeIntervalSince1970
                if let url, e.url == nil { e.url = url; resolved += 1 }
                catalog[slug] = e
                sincePersist += 1
            }
            if sincePersist >= 64 {
                persist()
                sincePersist = 0
                AppLog.info("壁纸", "直链解析进度 已解析=\(resolved)/\(total) 待解析=\(pending.count)")
            }
        }
        persist()
        AppLog.info("壁纸", "直链解析本轮完成 已解析=\(resolved) 目录总条数=\(total)")
    }

    /// 拉一页 feed：JSON 的 html 字段里是卡片，只收带预览（live）
    /// 且长边 >=2560（2K/4K/8K）的条目。
    private static func fetchFeedPage(_ urlString: String, landscape: Bool) async -> ([CatalogEntry], Bool)? {
        guard let raw = await fetchText(urlString) else { return nil }
        var html = raw
        var more = false
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            html = obj["html"] as? String ?? raw
            more = obj["more"] as? Bool ?? false
        }
        var entries: [CatalogEntry] = []
        var seen = Set<String>()
        for card in html.components(separatedBy: "class=\"card\"") {
            guard card.contains("data-preview"),
                  let w = intAttr(card, "data-w"), let h = intAttr(card, "data-h"),
                  max(w, h) >= 2560,
                  let slug = firstMatch(card, #"/wallpaper/([a-z0-9-]+)"#),
                  seen.insert(slug).inserted
            else { continue }
            entries.append(CatalogEntry(
                slug: slug, width: w, height: h,
                // 海报取 srcset 最大档 thumb-1280（实测无 1920/2560，
                // 404）；旧逻辑只取 src 的 thumb-360，横幅/开幕垫底糊。
                // srcset 里多档连排，正则必须排除空格/逗号，
                // 否则贪婪匹配整串、海报 URL 构造失败恒 nil。
                poster: firstMatch(card, #"(/media/w/[^\s",]+thumb-1280\.webp)"#)
                    ?? firstMatch(card, #"src="(/media/w/[^"]+\.webp)""#),
                preview: firstMatch(card, #"data-preview="([^"]+\.mp4)""#),
                landscape: landscape, url: nil))
        }
        return (entries, more)
    }


    // MARK: 哲风动态壁纸（haowallpaper 匿名直链为主，Looksets 兜底）
    // 列表接口 AES-128-CBC 加密参数（站方公开格式），匿名 ack_ token，
    // 不带、不内置任何用户 cookies。动态条目 videoPath/previewPath
    // 拼 img.haowallpaper.com 即 CDN 直链。匿名文件为预览/缩减档，
    // 不宣称 2K/4K；原图档需站方账号，不做。
    private var haoLastFetch: [Bool: (Date, [WallpaperVideo])] = [:]
    func fetchHaoVideos(landscape: Bool) async -> [WallpaperVideo] {
        if let cached = haoLastFetch[landscape],
           Date().timeIntervalSince(cached.0) < 1800, !cached.1.isEmpty {
            return cached.1
        }
        var out: [WallpaperVideo] = []
        var seen = Set<URL>()
        let platforms = Platform.contentPlatforms
        for page in 1...3 {
            if page > 1 { try? await Task.sleep(nanoseconds: 1_300_000_000) }
            let plain: [String: Any] = ["page": page, "rows": 12, "sortType": 3,
                "wpType": landscape ? "3,4" : "5,6", "lbId": "", "isFavorites": false]
            guard let rows = await Self.haoListRows(plain) else { break }
            for row in rows {
                let path = (row["videoPath"] as? String) ?? (row["previewPath"] as? String) ?? ""
                guard path.hasSuffix(".mp4"),
                      let url = URL(string: "https://img.haowallpaper.com" + path),
                      seen.insert(url).inserted else { continue }
                let w = Int(row["rw"] as? String ?? "") ?? 0
                let h = Int(row["rh"] as? String ?? "") ?? 0
                let thumb = (row["previewPath"] as? String) ?? (row["thumbPath"] as? String)
                out.append(WallpaperVideo(
                    url: url,
                    posterURL: thumb.flatMap { URL(string: "https://img.haowallpaper.com" + $0) },
                    title: "hao", platform: platforms[out.count % platforms.count],
                    width: w, height: h,
                    rlevel: (row["rlevel"] as? NSNumber)?.intValue ?? 0,
                    wtId: Self.haoID(row["wtId"])))
            }
            if rows.isEmpty { break }
        }
        AppLog.info("壁纸", "哲风动态直链 \(landscape ? "横屏" : "竖屏") \(out.count) 条 已填cookies=\(HaoCookieStore.hasCookie) token抠到=\(HaoCookieStore.cookie.flatMap { HaoCookieStore.token(from: $0) } != nil)（未登录为video_reduce预览档，登录后播放前调原图接口）")
        if !out.isEmpty { haoLastFetch[landscape] = (Date(), out) }
        return out
    }

    /// 哲风 4K 静态壁纸（播放器背景，用户定静态不是动态）：
    /// wpType=1 横版静态 / 2 竖版静态。优先原图 4K 档
    /// （长边>=3840 或 rlevel>=4），按设备屏幕适配排序。
    /// 如实：匿名 thumbPath 是约 890px 预览图，不是真 4K
    /// 文件；日志记原图分辨率与预览档，不冒充。用户本机填
    /// cookies 时请求带其账号（只存 Keychain、不记日志）。
    private var haoStaticCache: [Bool: (Date, [WallpaperVideo])] = [:]
    /// 当前歌曲已取的播放器壁纸（按歌+方向）：进播放器/控制器
    /// 复用同一张不重新调取，只有切歌才换新一张。
    private var playerStaticByTrack: [String: WallpaperVideo] = [:]
    /// 同一首歌正在取壁纸的任务：并发调用（进播放器/转屏/
    /// 重进）共享同一任务，只取一次，不重复下载抽帧。
    private var playerStaticInFlight: [String: Task<WallpaperVideo?, Never>] = [:]
    private var playerStaticUsed: Set<URL> = []
    private var haoStaticCatalogTotal: [Bool: Int] = [:]
    /// 哲风静态全目录池：先拉第 1 页拿 total/pages，再从全部
    /// 页数里随机抽页（三种排序轮换）拼大池打乱，避免只看
    /// 前 3 页 36 条、切歌总在几张里转。池子落盘，下次启动
    /// 先用落盘池、后台刷新，不卡播放器。
    func fetchHaoStaticImages(landscape: Bool) async -> [WallpaperVideo] {
        if let cached = haoStaticCache[landscape],
           Date().timeIntervalSince(cached.0) < 1800, cached.1.count >= 200 {
            return cached.1
        }
        if haoStaticCache[landscape] == nil,
           let disk = Self.loadHaoStaticPool(landscape: landscape), disk.count >= 200, disk.contains(where: { !$0.wtId.isEmpty }) {
            haoStaticCache[landscape] = (Date().addingTimeInterval(-1700), disk)
            AppLog.info("壁纸", "哲风静态壁纸落盘池载入 \(landscape ? "横版" : "竖版") \(disk.count) 条，后台刷新全目录")
            Task { _ = await self.refreshHaoStaticPool(landscape: landscape) }
            return disk
        }
        return await refreshHaoStaticPool(landscape: landscape)
    }

    private func refreshHaoStaticPool(landscape: Bool) async -> [WallpaperVideo] {
        let platforms = Platform.contentPlatforms
        func plain(page: Int, sort: Int) -> [String: Any] {
            ["page": page, "rows": 12, "sortType": sort,
             "wpType": landscape ? "1" : "2", "lbId": "", "isFavorites": false]
        }
        guard let first = await Self.haoListPage(plain(page: 1, sort: 3)) else {
            return haoStaticCache[landscape]?.1 ?? []
        }
        let total = first.total
        let pages = max(first.pages, 1)
        haoStaticCatalogTotal[landscape] = total
        // 从全部页随机抽 60 页（目录小则全拉），三种排序轮换扩大覆盖。
        var pageSet: Set<Int> = [1]
        if pages <= 60 {
            pageSet.formUnion(1...pages)
        } else {
            while pageSet.count < 60 { pageSet.insert(Int.random(in: 1...pages)) }
        }
        let pageList = Array(pageSet).shuffled()
        var rows: [[String: Any]] = first.rows
        // 6 并发分批拉，批间稍停，避免打爆站方。
        var idx = 0
        let rest = pageList.filter { $0 != 1 }
        while idx < rest.count {
            let batch = Array(rest[idx..<min(idx + 6, rest.count)])
            idx += batch.count
            let results = await withTaskGroup(of: [[String: Any]].self) { group in
                for (i, page) in batch.enumerated() {
                    group.addTask {
                        await Self.haoListPage(plain(page: page, sort: [3, 1, 2][i % 3]))?.rows ?? []
                    }
                }
                var out: [[String: Any]] = []
                for await r in group { out += r }
                return out
            }
            rows += results
            if idx < rest.count { try? await Task.sleep(nanoseconds: 400_000_000) }
        }
        var out: [WallpaperVideo] = []
        var seen = Set<URL>()
        for row in rows {
            guard let thumb = (row["previewPath"] as? String) ?? (row["thumbPath"] as? String),
                  let url = URL(string: "https://img.haowallpaper.com" + thumb),
                  seen.insert(url).inserted else { continue }
            let w = Int(row["rw"] as? String ?? "") ?? 0
            let h = Int(row["rh"] as? String ?? "") ?? 0
            let rl = (row["rlevel"] as? NSNumber)?.intValue ?? 0
            out.append(WallpaperVideo(
                url: url, posterURL: url, title: "hao-static",
                platform: platforms[out.count % platforms.count],
                width: w, height: h, rlevel: rl, wtId: Self.haoID(row["wtId"])))
        }
        // 全池打乱；挑选时再按 4K/设备适配分档，不恒定前几张。
        let pool = out.shuffled()
        let fourK = pool.filter { max($0.width, $0.height) >= 3840 || $0.rlevel >= 4 }.count
        AppLog.info("壁纸", "哲风静态壁纸全目录 \(landscape ? "横版" : "竖版") 目录总数=\(total) 总页数=\(pages) 抽页=\(pageList.count) 池子=\(pool.count) 条 其中原图4K档=\(fourK) 已填cookies=\(HaoCookieStore.hasCookie)（登录后选中时调getCompleteUrl取原图，未登录回previewPath约1100px档）")
        if pool.count >= 50 {
            haoStaticCache[landscape] = (Date(), pool)
            Self.saveHaoStaticPool(pool, landscape: landscape)
            return pool
        }
        return haoStaticCache[landscape]?.1 ?? pool
    }

    private struct HaoStaticEntry: Codable {
        var url: String; var width: Int; var height: Int; var rlevel: Int; var wtId: String? = nil
    }
    private static func haoStaticPoolFile(landscape: Bool) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("colder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hao-static-\(landscape ? "landscape" : "portrait").json")
    }
    private static func saveHaoStaticPool(_ pool: [WallpaperVideo], landscape: Bool) {
        guard let file = haoStaticPoolFile(landscape: landscape) else { return }
        let entries = pool.map { HaoStaticEntry(url: $0.url.absoluteString, width: $0.width, height: $0.height, rlevel: $0.rlevel, wtId: $0.wtId) }
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: file, options: .atomic) }
    }
    private static func loadHaoStaticPool(landscape: Bool) -> [WallpaperVideo]? {
        guard let file = haoStaticPoolFile(landscape: landscape),
              let data = try? Data(contentsOf: file),
              let entries = try? JSONDecoder().decode([HaoStaticEntry].self, from: data) else { return nil }
        let platforms = Platform.contentPlatforms
        return entries.enumerated().compactMap { i, e in
            guard let url = URL(string: e.url) else { return nil }
            return WallpaperVideo(url: url, posterURL: url, title: "hao-static",
                                  platform: platforms[i % platforms.count],
                                  width: e.width, height: e.height, rlevel: e.rlevel, wtId: e.wtId ?? "")
        }.shuffled()
    }

    /// 横幅池洗牌（v1.0.64 修「还是那几张」）：旧逻辑池序
    /// 固定+截前 240+序号每启动从 0，永远先看同一批。
    /// 改全池参与、人物:动漫:风景=3:2:1 交织洗牌，
    /// 序号持久化续走（ColderState），逐条不重复轮完。
    nonisolated static func shuffledBannerPool(_ pool: [WallpaperVideo]) -> [WallpaperVideo] {
        var queues: [[WallpaperVideo]] = [[], [], []]
        for v in pool.shuffled() {
            queues[min(max(categoryRank(v), 0), 2)].append(v)
        }
        let weights = [3, 2, 1]
        var out: [WallpaperVideo] = []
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

    /// 播放器背景挑一张静态图：Looksets 海报/视频帧主路线，
    /// 条目失败只冷却该条换下一条，整源连败才短暂停，
    /// 哲风只用落盘缓存最后兜底、界面不显示。同一首歌只取
    /// 一次（缓存+进行中任务共享，横竖屏复用同一张），切歌
    /// 换新一张且不重复已用/已失败过的。
    func fetchPlayerStaticWallpaper(landscape: Bool,
                                    excluding: Set<URL> = [],
                                    trackKey: String = "",
                                    surfaceAspect: Double? = nil) async -> WallpaperVideo? {
        // 按播放页当时可用宽高比选源（分屏/旋转以窗口为准，
        // 不用整屏像素）；显示端完整 fit 不裁剪。
        let aspect = surfaceAspect ?? (landscape ? 2.17 : 0.46)
        if !trackKey.isEmpty {
            if let cached = playerStaticByTrack[trackKey] {
                AppLog.info("壁纸", "播放器壁纸复用当前歌曲已取那张 来源=\(Self.staticSourceKey(host: cached.posterURL?.host ?? cached.url.host)) 像素=\(cached.width)x\(cached.height) 复用=同歌缓存，不重新调取")
                return cached
            }
            if let inFlight = playerStaticInFlight[trackKey] {
                AppLog.info("壁纸", "播放器壁纸同歌正在调取，共享同一任务复用，不重复取")
                return await inFlight.value
            }
            // 快速切歌：取消旧歌未完成的调取，不让旧抽帧占闸
            // 抢带宽、新歌排队等它（结果本来也会被丢弃）。
            for (key, old) in playerStaticInFlight where key != trackKey {
                old.cancel()
                playerStaticInFlight[key] = nil
            }
            let task = Task { await self.fetchPlayerStaticOnce(landscape: landscape, excluding: excluding, surfaceAspect: aspect) }
            playerStaticInFlight[trackKey] = task
            let result = await task.value
            if playerStaticInFlight[trackKey] != nil {
                playerStaticInFlight[trackKey] = nil
            }
            if let result, !task.isCancelled { playerStaticByTrack = [trackKey: result] }
            return result
        }
        return await fetchPlayerStaticOnce(landscape: landscape, excluding: excluding, surfaceAspect: aspect)
    }

    private func fetchPlayerStaticOnce(landscape: Bool,
                                       excluding: Set<URL>,
                                       surfaceAspect: Double) async -> WallpaperVideo? {
        loadIfNeeded()
        // 不在这里踢目录同步：旧逻辑进播放器就 startSync，
        // 分页+8 并发解析与抽帧争带宽（2026-12-14 日志抽帧
        // 期间目录分页 20->60 页）。同步由首页/开幕启动，
        // 且前台抽帧期间自动暂停。
        // 按源固定顺序逐源试（不竞速）：Looksets 主、MoeWalls
        // 第二、MyLiveWallpapers 第三、哲风缓存最后兜底。
        // 每源有总时限预算，条目失败只冷却该条换下一条，
        // 整源连败 6 条才短暂停 5 分钟。
        var result: WallpaperVideo?
        if Task.isCancelled { return nil }
        // 竖屏表面优先竖屏壁纸池（Wallhaven 精选 CNB 加速）：
        // 真竖屏比例整张完整显示正好铺满全屏；失败回落原
        // 固定顺序。横屏表面不走竖屏池。
        if surfaceAspect < 0.85,
           let got = await fetchPortraitStatic(excluding: excluding,
                                               surfaceAspect: surfaceAspect) {
            result = got
        } else if let got = await attemptStaticPool(looksetsPool(landscape: landscape), source: "looksets",
                                             limit: 6, budget: 20, landscape: landscape,
                                             excluding: excluding, surfaceAspect: surfaceAspect) {
            result = got
        } else if !Self.staticSourceBroken(host: "go.moewalls.com"),
                  let got = await attemptStaticPool(await moePool(), source: "moewalls",
                                                    limit: 3, budget: 20, landscape: landscape,
                                                    excluding: excluding, surfaceAspect: surfaceAspect) {
            result = got
        } else if !Self.staticSourceBroken(host: "mylivewallpapers.com"),
                  let got = await attemptStaticPool(await mlwPool(), source: "mylivewallpapers",
                                                    limit: 2, budget: 15, landscape: landscape,
                                                    excluding: excluding, surfaceAspect: surfaceAspect) {
            result = got
        } else {
            result = await haoStaticFallback(landscape: landscape, excluding: excluding, surfaceAspect: surfaceAspect)
        }
        if Task.isCancelled { return nil }
        // 预抽下一张 Looksets 帧落盘，切歌直接命中缓存不
        // 现抽（延迟启动+可被前台抢占，不抢当前音频/壁纸）。
        schedulePlayerFramePrefetch(landscape: landscape, excluding: excluding)
        return result
    }

    /// 单源尝试：最多试 limit 条、总时限 budget 秒；候选按
    /// 分类 动漫>人物>风景、4K 优先、落盘帧缓存优先排序，
    /// 已用/已排除/条目冷却中的不选（切歌换新不重复）。
    private func attemptStaticPool(_ pool: [WallpaperVideo], source: String, limit: Int,
                                   budget: TimeInterval,
                                   landscape: Bool, excluding: Set<URL>,
                                   surfaceAspect: Double) async -> WallpaperVideo? {
        let (dw, dh) = Self.deviceScreenPixels(landscape: landscape)
        let fresh = pool.filter {
            !excluding.contains($0.url) && !playerStaticUsed.contains($0.url)
                && !Self.staticItemBroken($0)
                // 元数据已知不足 2K 的不抽帧（抽了也过不了像素门）。
                && (max($0.width, $0.height) == 0 || max($0.width, $0.height) >= 2000)
                && !($0.posterURL.map { excluding.contains($0) || playerStaticUsed.contains($0) } ?? false)
        }
        if Self.staticSourceBroken(host: pool.first?.url.host) {
            // 整源短暂停只停网络抽帧，落盘帧缓存仍可直接复用。
            for picked in Self.playerStaticOrder(fresh, surfaceAspect: surfaceAspect).prefix(limit) {
                if let cached = Self.cachedFrame(picked) {
                    playerStaticUsed.insert(picked.url)
                    AppLog.info("壁纸", "播放器静态源短暂停但命中落盘帧 来源=\(source) 像素=\(cached.width)x\(cached.height) 复用=抽帧缓存")
                    return cached
                }
            }
            AppLog.info("壁纸", "播放器静态源短暂停整源跳过 来源=\(source)，直接下一源")
            return nil
        }
        let started = Date()
        for picked in Self.playerStaticOrder(fresh, surfaceAspect: surfaceAspect).prefix(limit) {
            if Task.isCancelled { return nil }
            let remaining = budget - Date().timeIntervalSince(started)
            guard remaining > 3 else {
                AppLog.warn("壁纸", "播放器静态源预算耗尽 来源=\(source) 预算=\(Int(budget))s，直接下一源")
                break
            }
            // 试过即记已用：失败条目下首歌也不再重试同一张。
            playerStaticUsed.insert(picked.url)
            if let poster = picked.posterURL { playerStaticUsed.insert(poster) }
            if playerStaticUsed.count > 1000 { playerStaticUsed = [picked.url] }
            AppLog.info("壁纸", "播放器静态壁纸 来源=\(source) 池=\(pool.count)条 可选=\(fresh.count)条 设备像素=\(dw)x\(dh) 横屏=\(landscape) 元数据=\(picked.width)x\(picked.height) 分类档=\(Self.categoryRank(picked))")
            let itemDeadline = min(12, remaining)
            let got: WallpaperVideo?
            if let poster = picked.posterURL {
                got = await Self.downloadStaticImage(picked, poster: poster, deadline: itemDeadline)
            } else {
                got = await Self.extractVideoFrame(picked, deadline: itemDeadline)
            }
            if let got { return got }
            if Self.staticSourceBroken(host: picked.url.host) {
                AppLog.info("壁纸", "播放器静态源连败短暂停 来源=\(source)，直接下一源")
                break
            }
        }
        return nil
    }

    private var playerFramePrefetchScheduled = false
    /// 预抽下一张：延迟 20 秒等当前音频/壁纸稳定，只抽一条
    /// Looksets 候选落盘；前台抽帧开始时立即被抢占放弃。
    /// 已有落盘帧/条目冷却/已用过的不预抽，避免重复。
    private func schedulePlayerFramePrefetch(landscape: Bool, excluding: Set<URL>) {
        guard !playerFramePrefetchScheduled else { return }
        playerFramePrefetchScheduled = true
        Task {
            // 延迟 40 秒且横幅视频未就绪时继续等：预抽 4K 帧
            // 是最抢带宽的活，不能与横幅首帧/当前音频抢。
            try? await Task.sleep(nanoseconds: 40_000_000_000)
            var waited = 0
            while ExtWallpaperCache.shared.bannerVideoLoading, waited < 60 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                waited += 2
            }
            await self.prefetchPlayerFrame(landscape: landscape, excluding: excluding)
            self.playerFramePrefetchScheduled = false
        }
    }

    private func prefetchPlayerFrame(landscape: Bool, excluding: Set<URL>) async {
        guard !Self.staticSourceBroken(host: "www.looksets.com") else { return }
        let fresh = looksetsPool(landscape: landscape).filter {
            !excluding.contains($0.url) && !playerStaticUsed.contains($0.url)
                && !Self.staticItemBroken($0)
                && (max($0.width, $0.height) == 0 || max($0.width, $0.height) >= 2000)
        }
        // 排序把有落盘帧的放前面，跳过它们取第一条未缓存的
        // 预抽（只逐条验缓存到第一条未缓存为止，不扫全池）。
        guard let picked = Self.playerStaticOrder(
                fresh, surfaceAspect: landscape ? 2.17 : 0.46)
            .first(where: { Self.cachedFrame($0) == nil }) else {
            AppLog.info("壁纸", "预抽跳过：无未缓存候选（已有落盘帧或都在冷却/已用）")
            return
        }
        AppLog.info("壁纸", "预抽下一张播放器壁纸帧 元数据=\(picked.width)x\(picked.height) 分类档=\(Self.categoryRank(picked))")
        _ = await Self.extractVideoFrame(picked, deadline: 15, prefetch: true)
    }

    /// 哲风缓存最后兜底（界面不显示来源）。
    private func haoStaticFallback(landscape: Bool, excluding: Set<URL>,
                                   surfaceAspect: Double = 0.46) async -> WallpaperVideo? {
        // 哲风最后兜底：只读落盘池，不拉目录、不调原图接口
        // （账号冻结，避免加重；界面不显示来源）。
        guard let haoPool = Self.loadHaoStaticPool(landscape: landscape), !haoPool.isEmpty else {
            AppLog.warn("壁纸", "播放器静态壁纸全源拿不到（Looksets/MoeWalls/MyLiveWallpapers/哲风缓存），背景退封面垫底")
            return nil
        }
        let fresh = haoPool.filter { !excluding.contains($0.url) && !playerStaticUsed.contains($0.url) }
        let candidates = fresh.isEmpty ? haoPool : fresh
        let ranked = Self.sortedForDevice(candidates, landscape: landscape, surfaceAspect: surfaceAspect)
        let picked = Array(ranked.prefix(max(ranked.count / 2, 1))).randomElement() ?? ranked[0]
        AppLog.info("壁纸", "播放器静态壁纸 来源=哲风缓存最后兜底 池=\(haoPool.count)条 像素=\(picked.width)x\(picked.height) 复用=落盘缓存（未调原图接口）")
        playerStaticUsed.insert(picked.url)
        if playerStaticUsed.count > 1000 { playerStaticUsed = [picked.url] }
        return picked
    }

    private static func haoListRows(_ plain: [String: Any]) async -> [[String: Any]]? {
        await haoListPage(plain)?.rows
    }

    private static func haoListPage(_ plain: [String: Any]) async -> (rows: [[String: Any]], total: Int, pages: Int)? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: plain),
              let json = String(data: jsonData, encoding: .utf8),
              let cipher = haoCrypt(Data(json.utf8), encrypt: true) else { return nil }
        let encoded = cipher.base64EncodedString()
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        guard let url = URL(string: "https://haowallpaper.com/link/pc/wallpaper/wallpaperList?data=" + encoded)
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://haowallpaper.com/homeView?isSel=false&page=1", forHTTPHeaderField: "Referer")
        if let cookie = HaoCookieStore.cookie {
            // 用户 App 内自填、只存本机 Keychain；不内置不上传不记日志。
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            if let token = HaoCookieStore.token(from: cookie) {
                req.setValue(token, forHTTPHeaderField: "token")
            } else {
                let millis = Int(Date().timeIntervalSince1970 * 1000)
                req.setValue("ack_\(millis)\(Int.random(in: 0...999_999_999))", forHTTPHeaderField: "token")
            }
        } else {
            let millis = Int(Date().timeIntervalSince1970 * 1000)
            req.setValue("ack_\(millis)\(Int.random(in: 0...999_999_999))", forHTTPHeaderField: "token")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let env = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cipherText = env["data"] as? String,
              let cipherData = Data(base64Encoded: cipherText, options: .ignoreUnknownCharacters),
              let plainData = haoCrypt(cipherData, encrypt: false),
              let obj = try? JSONSerialization.jsonObject(with: plainData)
        else {
            AppLog.warn("壁纸", "哲风列表拉取/解密失败，退 Looksets 兜底")
            return nil
        }
        if let dict = obj as? [String: Any] {
            let total = (dict["total"] as? NSNumber)?.intValue ?? 0
            let pages = (dict["pages"] as? NSNumber)?.intValue ?? 0
            for key in ["list", "rows", "records", "data"] {
                if let rows = dict[key] as? [[String: Any]] {
                    return (rows, total, pages)
                }
            }
            return ([], total, pages)
        }
        let rows = obj as? [[String: Any]] ?? []
        return (rows, rows.count, 1)
    }

    private static func haoCrypt(_ data: Data, encrypt: Bool) -> Data? {
        let key = Data("68zhehao2O776519".utf8)
        let iv = Data("aa176b7519e84710".utf8)
        var buffer = Data(count: data.count + kCCBlockSizeAES128)
        var numBytes = 0
        let status = key.withUnsafeBytes { kp in iv.withUnsafeBytes { ip in
            data.withUnsafeBytes { dp in buffer.withUnsafeMutableBytes { bp in
                CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        kp.baseAddress, key.count, ip.baseAddress,
                        dp.baseAddress, data.count, bp.baseAddress, data.count + kCCBlockSizeAES128, &numBytes)
            } } } }
        guard status == kCCSuccess else { return nil }
        buffer.count = numBytes
        if !encrypt { while buffer.last == 0 { buffer.removeLast() } }
        return buffer
    }


    // MARK: 哲风原图/原视频（登录后 getCompleteUrl，limi 实测同款）
    // 列表 thumbPath=505x890、previewPath=624x1100 都是预览档；
    // 原图必须带登录 token 调 /common/file/getCompleteUrl/<wtId>，
    // 匿名 401，登录先撞 3004 人机验证墙时静默 Altcha 验证后重试。
    // cookies/token 只从 Keychain 读、只进请求头，不记日志。
    nonisolated static func haoID(_ value: Any?) -> String {
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    private static func haoAuthRequest(_ url: URL, method: String = "GET") -> URLRequest? {
        guard let cookie = HaoCookieStore.cookie,
              let token = HaoCookieStore.token(from: cookie) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue(token, forHTTPHeaderField: "token")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://haowallpaper.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        return req
    }

    private enum HaoOriginalError: Error { case needsCheck, failed(String) }

    /// 原图/原视频取链：逐路记 HTTP/业务码/失败原因（不记
    /// cookies/token 值）。成功也记一行，失败原因不再静默。
    private static func fetchHaoOriginalURL(wtId: String) async throws -> URL {
        guard let url = URL(string: "https://haowallpaper.com/link/common/file/getCompleteUrl/\(wtId)") else {
            throw HaoOriginalError.failed("wtId 构造 URL 失败")
        }
        guard let cookie = HaoCookieStore.cookie else {
            throw HaoOriginalError.failed("未填 cookies")
        }
        guard let token = HaoCookieStore.token(from: cookie) else {
            AppLog.warn("壁纸", "哲风原图 token 抠不到 cookies键名=\(HaoCookieStore.cookieNames(cookie).joined(separator: ",")) 长度=\(cookie.count)")
            throw HaoOriginalError.failed("cookies 里抠不到 token（键名见日志）")
        }
        guard let req = haoAuthRequest(url) else {
            throw HaoOriginalError.failed("请求构造失败")
        }
        _ = token
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            let ns = error as NSError
            AppLog.warn("壁纸", "哲风原图接口网络失败 wtId尾=\(wtId.suffix(4)) 错误域=\(ns.domain) 码=\(ns.code) \(error.localizedDescription)")
            throw HaoOriginalError.failed("网络失败 码=\(ns.code)")
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        // 业务码/msg 先抠出来记日志（msg 是站方文案，不含凭证）。
        var bizStatus: Int? = nil
        var bizMsg = ""
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            bizStatus = (json["status"] as? NSNumber)?.intValue
            bizMsg = (json["msg"] as? String) ?? ""
        }
        AppLog.info("壁纸", "哲风原图接口 wtId尾=\(wtId.suffix(4)) http=\(code) 业务码=\(bizStatus.map(String.init) ?? "无") msg=\(bizMsg.isEmpty ? "无" : bizMsg) 字节=\(data.count)")
        if bizStatus == 3004 || bizStatus == 305 || text.contains("3004") {
            throw HaoOriginalError.needsCheck
        }
        if code == 202 || bizStatus == 202 {
            throw HaoOriginalError.failed("原文件生成中 http=202")
        }
        guard code == 200 else {
            throw HaoOriginalError.failed("http=\(code) 业务码=\(bizStatus.map(String.init) ?? "无") msg=\(bizMsg)")
        }
        if let plain = text.trimmingCharacters(in: .whitespacesAndNewlines) as String?,
           plain.hasPrefix("http"), let u = URL(string: plain) { return u }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HaoOriginalError.failed("http=200 但回包不是 JSON 字节=\(data.count)")
        }
        if let status = bizStatus, status != 200 {
            throw HaoOriginalError.failed("业务码=\(status) msg=\(bizMsg)")
        }
        if let dataString = json["data"] as? String {
            if dataString.hasPrefix("hwa1.") {
                throw HaoOriginalError.failed("data 是 hwa1 新格式，解密格式已变")
            }
            let plain = dataString.hasPrefix("http") ? dataString
                : (haoDecryptBase64(dataString) ?? "")
            let candidate = plain.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if candidate.hasPrefix("http"), let u = URL(string: candidate) { return u }
            if let d = candidate.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let u = haoURLFromObject(obj) { return u }
            throw HaoOriginalError.failed("data 解密后不是 URL data长度=\(dataString.count) 解密长度=\(plain.count)")
        }
        if let obj = json["data"] as? [String: Any], let u = haoURLFromObject(obj) { return u }
        throw HaoOriginalError.failed("回包无 data URL 键名=\(json.keys.sorted().joined(separator: ","))")
    }

    private static func haoURLFromObject(_ obj: [String: Any]) -> URL? {
        for key in ["url", "completeUrl", "fileUrl", "downloadUrl"] {
            if let v = obj[key] as? String, v.hasPrefix("http"), let u = URL(string: v) { return u }
        }
        return nil
    }

    private static func haoDecryptBase64(_ text: String) -> String? {
        guard let data = Data(base64Encoded: text, options: .ignoreUnknownCharacters),
              let plain = haoCrypt(data, encrypt: false) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// 静默 Altcha 验证：拿题→算 SHA256(salt+number) 前缀→verify。
    /// 每步记 http/业务码/失败原因（不记 token/cookies 值）。
    private static func haoAutoVerify() async -> Bool {
        guard let url = URL(string: "https://haowallpaper.com/link/pc/certify/challenge"),
              let req = haoAuthRequest(url) else {
            AppLog.warn("壁纸", "哲风静默验证构造失败（cookies/token 缺失）")
            return false
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            AppLog.warn("壁纸", "哲风静默验证拿题网络失败：\(error.localizedDescription)")
            return false
        }
        let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard http == 200 else {
            AppLog.warn("壁纸", "哲风静默验证拿题 http=\(http) 字节=\(data.count)")
            return false
        }
        var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if dict?["challenge"] == nil,
           let cipher = dict?["data"] as? String,
           let plain = haoDecryptBase64(cipher),
           let d = plain.data(using: .utf8) {
            dict = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
        guard let challenge = dict?["challenge"] as? String,
              let salt = dict?["salt"] as? String,
              let signature = dict?["signature"] as? String else {
            AppLog.warn("壁纸", "哲风静默验证拿题回包缺字段 键名=\(dict?.keys.sorted().joined(separator: ",") ?? "无")")
            return false
        }
        let maxNumber = (dict?["maxnumber"] as? NSNumber)?.intValue ?? 1_000_000
        var found: Int? = nil
        for number in 0..<maxNumber {
            let hex = SHA256.hash(data: Data("\(salt)\(number)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            if hex.hasPrefix(challenge) { found = number; break }
            if number % 4096 == 0 { await Task.yield() }
        }
        guard let number = found else {
            AppLog.warn("壁纸", "哲风静默验证算不出 number maxnumber=\(maxNumber)")
            return false
        }
        guard let verifyURL = URL(string: "https://haowallpaper.com/link/pc/certify/verify"),
              var verifyReq = haoAuthRequest(verifyURL, method: "POST") else { return false }
        let payloadObj: [String: Any] = [
            "algorithm": dict?["algorithm"] as? String ?? "SHA-256",
            "challenge": challenge, "number": number,
            "salt": salt, "signature": signature]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj) else { return false }
        verifyReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        verifyReq.httpBody = try? JSONSerialization.data(
            withJSONObject: ["payload": payloadData.base64EncodedString()])
        do {
            let (vdata, vresp) = try await URLSession.shared.data(for: verifyReq)
            let vhttp = (vresp as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: vdata)) as? [String: Any]
            let vstatus = (json?["status"] as? NSNumber)?.intValue
            let verified = json?["verified"] as? Bool
            AppLog.info("壁纸", "哲风静默验证 verify http=\(vhttp) 业务码=\(vstatus.map(String.init) ?? "无") verified=\(verified.map(String.init) ?? "无")")
            if let verified { return verified }
            return vhttp == 200 && vstatus == 200
        } catch {
            AppLog.warn("壁纸", "哲风静默验证 verify 网络失败：\(error.localizedDescription)")
            return false
        }
    }

    private static func haoOriginalURLWithVerify(wtId: String) async -> URL? {
        do { return try await fetchHaoOriginalURL(wtId: wtId) }
        catch HaoOriginalError.needsCheck {
            AppLog.info("壁纸", "哲风原图撞3004验证墙，静默验证后重试")
            guard await haoAutoVerify() else {
                AppLog.warn("壁纸", "哲风静默验证失败，回预览档")
                return nil
            }
            do { return try await fetchHaoOriginalURL(wtId: wtId) }
            catch HaoOriginalError.failed(let reason) {
                AppLog.warn("壁纸", "哲风验证后原图仍失败：\(reason)，回预览档")
                return nil
            } catch {
                AppLog.warn("壁纸", "哲风验证后原图仍撞验证墙，回预览档")
                return nil
            }
        } catch HaoOriginalError.failed(let reason) {
            AppLog.warn("壁纸", "哲风原图取链失败：\(reason)，回预览档")
            return nil
        } catch {
            AppLog.warn("壁纸", "哲风原图取链失败：\(error.localizedDescription)，回预览档")
            return nil
        }
    }

    /// 选中条目换原图/原视频：download=true 下载到 Caches 再用
    /// （签名链5分钟过期），图片验实际像素记日志；失败回 nil。
    static func resolveHaoOriginal(_ item: WallpaperVideo, download: Bool) async -> WallpaperVideo? {
        guard HaoCookieStore.hasCookie, !item.wtId.isEmpty else {
            if !item.wtId.isEmpty {
                AppLog.info("壁纸", "哲风未填cookies，用预览档 元数据=\(item.width)x\(item.height)")
            } else {
                AppLog.warn("壁纸", "哲风条目缺 wtId，用预览档 元数据=\(item.width)x\(item.height)")
            }
            return nil
        }
        // 直链签名 5 分钟过期：4 分钟内复用缓存，不逐条重打接口
        // （横幅池每 20 秒刷新一次，36 条全打会刷爆站方）。
        if !download, let cached = Self.cachedHaoOriginalURL(wtId: item.wtId) {
            var hit = item
            hit.url = cached
            return hit
        }
        guard let remote = await haoOriginalURLWithVerify(wtId: item.wtId) else { return nil }
        if !download { Self.storeHaoOriginalURL(remote, wtId: item.wtId) }
        var out = item
        if !download {
            out.url = remote
            AppLog.info("壁纸", "哲风原图直链已取 元数据=\(item.width)x\(item.height) rlevel=\(item.rlevel) 来源=\(remote.host ?? "-")")
            return out
        }
        let ext = remote.pathExtension.isEmpty ? "bin" : remote.pathExtension
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hao-original", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(item.wtId).\(ext)")
        if !FileManager.default.fileExists(atPath: dest.path) {
            guard var req = haoAuthRequest(remote) else { return nil }
            req.timeoutInterval = 180
            do {
                let (tmp, resp) = try await URLSession.shared.download(for: req)
                let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard http == 200 else {
                    AppLog.warn("壁纸", "哲风原图下载 http=\(http)，回预览档")
                    return nil
                }
                try? FileManager.default.removeItem(at: dest)
                guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else {
                    AppLog.warn("壁纸", "哲风原图下载后落盘失败，回预览档")
                    return nil
                }
            } catch {
                AppLog.warn("壁纸", "哲风原图下载网络失败：\(error.localizedDescription)，回预览档")
                return nil
            }
        }
        out.url = dest
        if let src = CGImageSourceCreateWithURL(dest as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
           let pw = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
           let ph = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue {
            AppLog.info("壁纸", "哲风原图已下载 实际像素=\(pw)x\(ph) 元数据=\(item.width)x\(item.height) rlevel=\(item.rlevel)")
        } else {
            let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
            AppLog.info("壁纸", "哲风原文件已下载 字节=\(size) 元数据=\(item.width)x\(item.height) rlevel=\(item.rlevel)")
        }
        return out
    }

    private static let haoURLCacheLock = NSLock()
    private static var haoURLCache: [String: (Date, URL)] = [:]
    private static func cachedHaoOriginalURL(wtId: String) -> URL? {
        haoURLCacheLock.lock(); defer { haoURLCacheLock.unlock() }
        guard let hit = haoURLCache[wtId],
              Date().timeIntervalSince(hit.0) < 240 else { return nil }
        return hit.1
    }
    private static func storeHaoOriginalURL(_ url: URL, wtId: String) {
        haoURLCacheLock.lock(); defer { haoURLCacheLock.unlock() }
        haoURLCache[wtId] = (Date(), url)
        if haoURLCache.count > 500 {
            haoURLCache = haoURLCache.filter { Date().timeIntervalSince($0.value.0) < 240 }
        }
    }

    /// 首页/开幕哲风动态条目批量换原视频直链（登录才做，6并发）。
    /// 先单条探路：探路失败（token/验证/接口）整批回预览档，
    /// 不对 36 条逐条打失败请求刷日志；探路成功其余并发，
    /// 验证状态在 URLSession.shared cookie 里后续直接过。
    static func resolveHaoOriginalURLs(_ items: [WallpaperVideo], scene: String) async -> [WallpaperVideo] {
        guard HaoCookieStore.hasCookie else {
            AppLog.info("壁纸", "\(scene)哲风原视频直链 0/\(items.count) 条（未填cookies，走video_reduce预览档）")
            return items
        }
        guard let firstIdx = items.firstIndex(where: { !$0.wtId.isEmpty }) else {
            AppLog.warn("壁纸", "\(scene)哲风原视频直链 0/\(items.count) 条（条目全缺wtId）")
            return items
        }
        var out = items
        var ok = 0
        if let first = await resolveHaoOriginal(items[firstIdx], download: false) {
            out[firstIdx] = first
            ok += 1
        } else {
            AppLog.warn("壁纸", "\(scene)哲风原视频探路失败，整批回video_reduce预览档 0/\(items.count) 条（原因见上一行）")
            return items
        }
        let rest = items.indices.filter { $0 != firstIdx && !items[$0].wtId.isEmpty }
        var idx = 0
        while idx < rest.count {
            let batch = Array(rest[idx..<min(idx + 6, rest.count)])
            idx += batch.count
            let resolved = await withTaskGroup(of: (Int, WallpaperVideo?).self) { group in
                for i in batch {
                    group.addTask { (i, await resolveHaoOriginal(items[i], download: false)) }
                }
                var acc: [(Int, WallpaperVideo?)] = []
                for await r in group { acc.append(r) }
                return acc
            }
            for (i, v) in resolved { if let v { out[i] = v; ok += 1 } }
        }
        AppLog.info("壁纸", "\(scene)哲风原视频直链 \(ok)/\(items.count) 条")
        return out
    }

    /// 内置种子池：2026-12-12 本地实测可播的直链（横屏 3840x2160、
    /// 竖屏 phone live），全量池未解析完/拉取失败时兜底，永不空。
    static func seedVideos(landscape: Bool) -> [WallpaperVideo] {
        let wide: [(String, Int, Int)] = [
            ("/media/dh/files/1669906255-1669906255-mitsuri-kanroji-sakura-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906247-1669906247-yelan-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906490-1669906490-tengen-uzui-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669907041-1669907041-puss-in-boots-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669905946-1669905946-viper-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906899-1669906899-obanai-iguro-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906912-1669906912-cat-robot-4k-live-wallpaper.mp4", 3840, 2160),
            ("/media/dh/files/1669906839-1669906839-forger-4k-live-wallpaper.mp4", 3840, 2160),
        ]
        let tall: [(String, Int, Int)] = [
            ("/media/dh/files/1689936883-1689936883-star-guardian-live-wallpaper-for-phone.mp4", 2160, 3840),
            ("/media/dh/files/1674102511-1674102511-silence-short-1130x2000.mp4", 1130, 2000),
            ("/media/dh/files/tn2JIcPRys-wallpaper.mp4", 2160, 3840),
        ]
        let platforms = Platform.contentPlatforms
        return (landscape ? wide : tall).enumerated().compactMap { i, item in
            guard let url = URL(string: "https://www.looksets.com" + item.0) else { return nil }
            return WallpaperVideo(url: url, posterURL: nil, title: "seed",
                                  platform: platforms[i % platforms.count],
                                  width: item.1, height: item.2, rlevel: 4)
        }
    }

    // MARK: 按设备型号/屏幕适配选视频（开幕/横幅/控制器共用）
    // 不同 iPhone 屏幕像素与比例不同（刘海/灵动岛/各档分辨率）：
    // 按 nativeBounds 实际像素选——方向对、比例接近设备比例、
    // 分辨率优先刚好覆盖设备像素的 2K/4K 档，不拿低清硬拉、
    // 也不无脑上 8K 烧流量；完整 fit 显示不裁剪、模糊铺底不留黑边。

    nonisolated static func deviceScreenPixels(landscape: Bool) -> (Int, Int) {
        let b = UIScreen.main.nativeBounds
        let w = Int(b.width), h = Int(b.height)
        // nativeBounds 恒为竖屏方向；横屏交换。
        return landscape ? (max(w, h), min(w, h)) : (min(w, h), max(w, h))
    }

    nonisolated static func deviceScore(_ v: WallpaperVideo, landscape: Bool,
                                        surfaceAspect: Double? = nil) -> Double {
        let (dw, dh) = deviceScreenPixels(landscape: landscape)
        guard v.width > 0, v.height > 0 else { return 50 }
        var score = 0.0
        // 按表面当时可用比例打分（分屏窗口不等于整屏）；
        // 方向不合不再一票否决——完整显示不裁剪，比例
        // 接近程度本身就是判据。
        let target = surfaceAspect ?? (Double(dw) / Double(dh))
        let aspectDiff = abs(log((Double(v.width) / Double(v.height)) / target))
        score += aspectDiff * 4
        let deviceLong = Double(max(dw, dh))
        let videoLong = Double(max(v.width, v.height))
        if videoLong >= deviceLong {
            // 覆盖设备像素：越接近越好（2K/4K 优先于 8K）。
            score += log(videoLong / deviceLong) * 0.6
        } else {
            // 低于设备像素会糊：重罚，宁可换一条。
            score += log(deviceLong / videoLong) * 3
        }
        return score
    }

    nonisolated static func sortedForDevice(_ videos: [WallpaperVideo],
                                            landscape: Bool,
                                            surfaceAspect: Double? = nil) -> [WallpaperVideo] {
        videos.sorted {
            deviceScore($0, landscape: landscape, surfaceAspect: surfaceAspect)
                < deviceScore($1, landscape: landscape, surfaceAspect: surfaceAspect)
        }
    }

    /// 从池里按设备适配挑一条（评分前列里随机，排除已用过的，
    /// 保证换新不重复）；日志记设备像素/选中分辨率/来源。
    nonisolated static func pickForDevice(from videos: [WallpaperVideo], landscape: Bool,
                                          excluding: Set<URL> = [],
                                          scene: String,
                                          surfaceAspect: Double? = nil) -> WallpaperVideo? {
        let fresh = videos.filter { !excluding.contains($0.url) }
        let pool = fresh.isEmpty ? videos : fresh
        guard !pool.isEmpty else { return nil }
        let ranked = sortedForDevice(pool, landscape: landscape,
                                     surfaceAspect: surfaceAspect)
        let picked = Array(ranked.prefix(8)).randomElement() ?? ranked[0]
        let (dw, dh) = deviceScreenPixels(landscape: landscape)
        let aspectText = surfaceAspect.map { String(format: "%.3f", $0) } ?? "-"
        AppLog.info("壁纸", "\(scene)按机型尺寸适配选视频 设备像素=\(dw)x\(dh) 表面比例=\(aspectText) 横屏=\(landscape) 选中=\(picked.width)x\(picked.height) 显示=填满卡片")
        return picked
    }

    /// 控制器壁纸：Looksets 主路线优先（双方向池），池不足
    /// 才补 MoeWalls/MyLiveWallpapers，按设备适配挑一条；
    /// 全失败才哲风最后兜底（界面不显示、只用匿名列表，
    /// 不调原图接口，账号已冻结）。
    func fetchControllerWallpaper(landscape: Bool,
                                  excluding: Set<URL> = [],
                                  surfaceAspect: Double? = nil) async -> WallpaperVideo? {
        loadIfNeeded()
        startSyncIfNeeded(force: false)
        let aspect = surfaceAspect ?? (landscape ? 2.17 : 0.46)
        let raced = await raceDynamicPool(
            landscape: landscape, scene: "控制器",
            looksets: looksetsPool(landscape: landscape),
            surfaceAspect: aspect)
        if let picked = Self.pickForDevice(from: raced, landscape: landscape,
                                           excluding: excluding, scene: "控制器混排",
                                           surfaceAspect: aspect) {
            return picked
        }
        AppLog.warn("壁纸", "控制器多源全失败，走哲风最后兜底 横屏=\(landscape)")
        let hao = await fetchHaoVideos(landscape: landscape)
        return Self.pickForDevice(from: hao, landscape: landscape,
                                  excluding: excluding, scene: "控制器哲风兜底",
                                  surfaceAspect: aspect)
    }

    nonisolated static func pickSplashVideo(from videos: [WallpaperVideo], landscape: Bool,
                                            surfaceAspect: Double? = nil) -> WallpaperVideo? {
        // 按机型实际屏幕比例适配挑（每次启动换一条由
        // SplashView 的上次地址排除保证），完整显示不裁剪。
        pickForDevice(from: videos, landscape: landscape, scene: "开幕",
                      surfaceAspect: surfaceAspect)
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://www.looksets.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                AppLog.warn("壁纸", "拉取失败 http=\(code) \(AppLog.safeURL(url))")
                return nil
            }
            return String(data: data, encoding: .utf8)
        } catch {
            AppLog.warn("壁纸", "拉取失败 \(error.localizedDescription) \(AppLog.safeURL(url))")
            return nil
        }
    }

    private static func intAttr(_ text: String, _ name: String) -> Int? {
        firstMatch(text, name + #"=\\"(\d+)\\""#).flatMap(Int.init)
            ?? firstMatch(text, name + #"="(\d+)""#).flatMap(Int.init)
    }

    private static func firstMatch(_ text: String, _ pattern: String) -> String? {
        allMatches(text, pattern).first
    }

    private static func allMatches(_ text: String, _ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }
}

// MARK: - 循环静音视频播放器（AVPlayerLayer，播完自动回到开头）

/// 承载 AVPlayerLayer 的 UIView：layoutSubviews 里同步 layer 尺寸。
/// 旧写法在 makeUIView/updateUIView 里给 layer.frame = view.bounds，
/// TabView 分页里那时 bounds 还是零，之后没人再改，视频层一直零尺寸，
/// 横幅只剩黑底（真机截图实证）。改成 layout 时同步，尺寸一到就铺满。
final class PlayerLayerView: UIView {
    let playerLayer = AVPlayerLayer()
    /// 顶部视频卡片专用：填满卡片不留模糊边（用户
    /// 2026-12-18 报卡片显示不满）。开幕仍完整 fit 不裁剪。
    var fillCard: Bool = false {
        didSet { playerLayer.videoGravity = fillCard ? .resizeAspectFill : .resizeAspect }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // 默认完整显示不裁剪（开幕）：视频 aspect-fit 整幅
        // 可见，剩余区域由下层同图海报模糊铺底补空。
        // 顶部卡片传 fillCard=true 改填满，卡片高度已按
        // 16:9 算，iPhone 上正好填满基本不裁。
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var loggedNonZeroBounds = false
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
        if !loggedNonZeroBounds && bounds.width > 0 && bounds.height > 0 {
            loggedNonZeroBounds = true
            AppLog.info("壁纸", "视频层 bounds 非零 \(Int(bounds.width))x\(Int(bounds.height))")
        }
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL
    /// 播放器打开时只暂停不拆层：拆了重建要重新缓冲 4K/预览片，
    /// 是横幅反复 15 秒未就绪和滑动卡顿的来源之一。
    var isPaused: Bool = false
    /// 视频确认失败时回调（横幅退回封面图，不黑屏）。
    var onFailed: (() -> Void)? = nil
    /// 首帧就绪回调（横幅视频淡入盖住海报）。
    var onReady: (() -> Void)? = nil
    /// 顶部卡片填满显示（开幕不传，仍完整 fit）。
    var fillCard: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PlayerLayerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.fillCard = fillCard
        load(url: url, into: view, coordinator: context.coordinator)
        return view
    }

    private func load(url: URL, into view: PlayerLayerView, coordinator: Coordinator) {
        // 带 Referer/UA 请求头建 asset（CDN 防盗链时裸 AVPlayer(url:) 会被拒）；
        // 静音 + 不等缓冲攒够就播，ready 后再 play 一次确保真播放。
        let host = url.host ?? ""
        let referer: String
        if host.hasSuffix("haowallpaper.com") { referer = "https://haowallpaper.com/" }
        else if host.hasSuffix("moewalls.com") { referer = "https://moewalls.com/" }
        else if host.hasSuffix("mylivewallpapers.com") { referer = "https://mylivewallpapers.com/" }
        else { referer = "https://www.looksets.com/" }
        // MoeWalls download.php 回 octet-stream+附件头，
        // AVPlayer 直播 Cannot Open；走代理强制 video/mp4。
        let asset: AVURLAsset
        if host == "go.moewalls.com" {
            let proxy = WallpaperProxyLoader.shared.proxyURL(for: url)
            asset = AVURLAsset(url: proxy)
            asset.resourceLoader.setDelegate(WallpaperProxyLoader.shared,
                                             queue: DispatchQueue(label: "colder.wallproxy"))
            AppLog.info("壁纸", "MoeWalls 走代理喂流（octet-stream 转 video/mp4）")
        } else {
            asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": [
                    "Referer": referer,
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                ],
            ])
        }
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false
        item.preferredForwardBufferDuration = 2
        ExtWallpaperCache.shared.noteBannerLoading(true)
        AppLog.info("壁纸", "视频层加载 url=\(AppLog.safeURL(url)) bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
        view.playerLayer.player = player
        coordinator.player = player
        coordinator.onFailed = onFailed
        coordinator.onReady = onReady
        coordinator.isPaused = isPaused
        let videoURL = url
        coordinator.statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    coordinator.watchdog?.cancel()
                    ExtWallpaperCache.shared.noteBannerLoading(false)
                    AppLog.info("壁纸", "壁纸视频开始播放 \(AppLog.safeURL(videoURL))")
                    coordinator.onReady?()
                    if !coordinator.isPaused { player.play() }
                case .failed:
                    coordinator.watchdog?.cancel()
                    ExtWallpaperCache.shared.noteBannerLoading(false)
                    let reason = item.error.map { AppLog.scrub("\($0)") } ?? "未知错误"
                    AppLog.error("壁纸", "壁纸视频播放失败 \(AppLog.safeURL(videoURL))：\(reason)，退回封面")
                    coordinator.onFailed?()
                default:
                    break
                }
            }
        }
        coordinator.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak coordinator] _ in
            player.seek(to: .zero)
            if coordinator?.isPaused != true { player.play() }
        }
        if !isPaused { player.play() }
        coordinator.currentURL = url
        // 看门狗按进度判：预览片只有几十到一百多 KB，6 秒还没
        // 任何已缓冲区间就是这条链路卡死，快速换条不干等；
        // 已有缓冲进度说明在下载，延长到总 14 秒不误杀慢网。
        // 海报在视频下垫底，换条期间画面不空。
        func armWatchdog(after seconds: TimeInterval, final: Bool) {
            let item = DispatchWorkItem { [weak coordinator] in
                guard let coordinator, coordinator.currentURL == videoURL,
                      coordinator.player?.currentItem?.status != .readyToPlay else { return }
                let ranges = coordinator.player?.currentItem?.loadedTimeRanges.count ?? 0
                if !final, ranges > 0 {
                    AppLog.info("壁纸", "视频6秒未就绪但已有缓冲区间=\(ranges)，延长等待 url=\(AppLog.safeURL(videoURL))")
                    armWatchdog(after: 8, final: true)
                    return
                }
                ExtWallpaperCache.shared.noteBannerLoading(false)
                AppLog.warn("壁纸", "视频\(final ? 14 : 6)秒未就绪且无进度 缓冲区间=\(ranges) 错误=\(coordinator.player?.currentItem?.error.map { AppLog.scrub("\($0)") } ?? "无") url=\(AppLog.safeURL(videoURL))，换下一条")
                coordinator.onFailed?()
            }
            coordinator.watchdog = item
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        }
        armWatchdog(after: 6, final: false)
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        uiView.fillCard = fillCard
        context.coordinator.onFailed = onFailed
        context.coordinator.onReady = onReady
        context.coordinator.isPaused = isPaused
        if isPaused { context.coordinator.player?.pause() }
        if context.coordinator.currentURL != url {
            // 切歌换壁纸：新 URL 必须真的换 item，不能只对旧 player 调 play()。
            AppLog.info("壁纸", "壁纸视频切换 \(AppLog.safeURL(context.coordinator.currentURL ?? url)) -> \(AppLog.safeURL(url))")
            context.coordinator.cleanup()
            load(url: url, into: uiView, coordinator: context.coordinator)
            return
        }
        // 只在已就绪、未被要求暂停且暂停时补 play；每次
        // SwiftUI 更新都 play 会反复打断缓冲（卡顿源）。
        if !isPaused,
           context.coordinator.player?.currentItem?.status == .readyToPlay,
           context.coordinator.player?.timeControlStatus == .paused {
            context.coordinator.player?.play()
        }
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: Coordinator) {
        ExtWallpaperCache.shared.noteBannerLoading(false)
        coordinator.cleanup()
    }

    final class Coordinator {
        var currentURL: URL?
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var statusObservation: NSKeyValueObservation?
        var onFailed: (() -> Void)?
        var onReady: (() -> Void)?
        var isPaused = false
        var watchdog: DispatchWorkItem?

        func cleanup() {
            watchdog?.cancel()
            watchdog = nil
            if let observer = endObserver {
                NotificationCenter.default.removeObserver(observer)
                endObserver = nil
            }
            statusObservation?.invalidate()
            statusObservation = nil
            player?.pause()
            player = nil
            currentURL = nil
        }
    }
}

// MARK: - 视频壁纸横幅（平台切换器）
// TabView 横向分页，一页一个平台（网易 / QQ / 酷狗 / 汽水 / 波点 / 落雪共 6 页）。
// 手动滑一张就切换一个平台（调 state.selectPlatform），下面的推荐跟着换。
// 点横幅本身就进播放器页（调 state.openPlayer()）。
// 切歌时 state.wallpaperIndex +1（歌播完、或手动上一首/下一首），当前页的视频换成下一个。
struct WallpaperBannerView: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var pageIndex = 0
    /// 播放失败的视频地址（退回封面图，不再重试建播放器）。
    @State private var failedVideoURLs: Set<URL> = []
    @State private var retryOffset = 0
    /// 连败计数与冷却：连败 3 条停建播放器 60 秒只显示海报，
    /// 不再每 15 秒换一条新视频无限重试抢带宽（日志 601 次
    /// 未就绪）；切歌/滑页重置，允许再试。
    @State private var consecutiveVideoFailures = 0
    @State private var videoCooldownUntil: Date?
    @State private var cooldownToken = UUID()
    /// 音乐播放状态（player 是嵌套 ObservableObject，单独订阅刷新按钮图标）。
    @State private var musicPlaying = false
    @State private var lastWallpaperIndex = 0
    /// 滑页防抖：停稳 350ms 才建新页视频，快速连滑只显示海报。
    @State private var settledPage = 0
    @State private var settleToken = UUID()
    /// 当前视频首帧就绪的地址：就绪前 opacity 0 只露海报，就绪淡入。
    @State private var readyVideoURL: URL?
    /// 横幅可用宽度（已扣首页左右边距 20+20），量到后按比例算高度；
    /// 初值按整屏宽估，分屏窄窗口 onAppear 纠正。
    @State private var bannerWidth: CGFloat = UIScreen.main.bounds.width - 40

    /// 横幅高度（2026-12-18 用户报：上面的卡片显示不满）：
    /// 卡片按视频 16:9 比例算高度，画面正好填满卡片、
    /// 不留模糊边、基本不裁剪（旧 362x190 比例 1.905 比
    /// 视频宽，fit 后左右留模糊区看起来没填满）。iPad/
    /// 大宽度高度封顶 420 不撑成巨大一块，封顶后视频
    /// 填满卡片、上下少量裁剪。iPhone 横屏高度 200，
    /// 填满显示。播放页照片整张不裁剪规则不变，只修
    /// 顶部视频卡片。
    private var bannerHeight: CGFloat {
        if verticalSizeClass == .compact { return 200 }
        return min(max(bannerWidth * 9 / 16, 140), 420)
    }

    private var platforms: [Platform] { Platform.visible(Platform.contentPlatforms) }

    /// 当前页显示的视频：切歌时 wallpaperIndex 变化，切到下一个视频。
    private func video(for page: Int) -> WallpaperVideo? {
        guard !state.wallpapers.isEmpty else { return nil }
        // 有海报的优先（无海报时视频就绪前只剩渐变）。
        for requirePoster in [true, false] {
            for step in 0..<state.wallpapers.count {
                let v = state.wallpapers[(page + state.wallpaperIndex + retryOffset + step) % state.wallpapers.count]
                if failedVideoURLs.contains(v.url) { continue }
                if requirePoster && v.posterURL == nil { continue }
                return v
            }
        }
        return nil
    }

    var body: some View {
        TabView(selection: $pageIndex) {
            ForEach(platforms.indices, id: \.self) { idx in
                bannerPage(index: idx)
                    .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .frame(height: bannerHeight)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { bannerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { bannerWidth = $0 }
            }
        )
        .onChange(of: bannerHeight) { height in
            AppLog.info("壁纸", "横幅尺寸 宽\(Int(bannerWidth.rounded())) 高\(Int(height.rounded())) 显示=填满卡片")
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onAppear {
            pageIndex = platforms.firstIndex(of: state.currentPlatform) ?? 0
            settledPage = pageIndex
        }
        .onChange(of: pageIndex) { newIndex in
            readyVideoURL = nil
            let token = UUID(); settleToken = token
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                if settleToken == token { settledPage = newIndex }
            }
            consecutiveVideoFailures = 0
            videoCooldownUntil = nil
            state.selectPlatform(platforms[newIndex])
            AppLog.info("壁纸", "滑切换平台到 \(platforms[newIndex].displayName)（第 \(newIndex + 1) 页）池\(state.wallpapers.count)条 选中序号\(state.wallpapers.isEmpty ? -1 : (newIndex + state.wallpaperIndex) % state.wallpapers.count)")
        }
        .onChange(of: state.currentPlatform) { newPlatform in
            let idx = platforms.firstIndex(of: newPlatform) ?? 0
            if idx != pageIndex { pageIndex = idx }
        }
        .onChange(of: state.wallpaperIndex) { newIndex in
            consecutiveVideoFailures = 0
            videoCooldownUntil = nil
            // 切歌换视频：记旧/新序号和当前页换上的视频域名路径。
            if let current = video(for: pageIndex) {
                AppLog.info("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex) \(AppLog.safeURL(current.url))")
            } else {
                AppLog.debug("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex)，当前无可用视频走封面/渐变")
            }
            lastWallpaperIndex = newIndex
            readyVideoURL = nil
            settledPage = pageIndex
        }
        .onChange(of: state.showPlayer) { shown in
            AppLog.info("壁纸", shown
                ? "播放器打开，首页壁纸视频只暂停不拆层（关播放器直接恢复不重新缓冲）"
                : "播放器关闭，首页壁纸视频恢复播放")
        }
        .onReceive(state.player.$isPlaying) { musicPlaying = $0 }
        .task {
            let videos = await WallpaperService.shared.fetchVideos(surfaceAspect: Double(bannerWidth / bannerHeight))
            if !videos.isEmpty {
                var seen = Set<URL>()
                let dedup = videos.filter { seen.insert($0.url).inserted }
                // 服务层已按 Looksets 优先+分类排好，不再打乱
                // 前段（旧逻辑把 MoeWalls 洗到最前、代理超时
                // 拖起播）；横幅池上限 400 条够轮换，省内存。
                state.wallpapers = WallpaperService.shuffledBannerPool(dedup)
                let byHost = Dictionary(grouping: state.wallpapers) { $0.url.host ?? "-" }
                    .map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " ")
                AppLog.info("壁纸", "横幅池就绪 条数=\(state.wallpapers.count) 来源分布 \(byHost)")
            } else {
                AppLog.warn("壁纸", "壁纸列表为空，横幅走封面/渐变兜底")
            }
            // 30 秒后刷新一次池（拿预览片回填/CNB 清单后的条目）：
            // 旧逻辑每 20 秒追加数千条（一次 +2892）卡主线程重渲染。
            // 只在有预览片条数明显增加时替换，当前画面不跳。
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            let grown = await WallpaperService.shared.fetchVideos(surfaceAspect: Double(bannerWidth / bannerHeight))
            var seen2 = Set<URL>()
            let dedup2 = WallpaperService.shuffledBannerPool(grown.filter { seen2.insert($0.url).inserted })
            let oldPreview = state.wallpapers.filter { $0.previewURL != nil }.count
            let newPreview = dedup2.filter { $0.previewURL != nil }.count
            if newPreview > oldPreview + 10 {
                state.wallpapers = dedup2
                AppLog.info("壁纸", "横幅池刷新 有预览 \(oldPreview)->\(newPreview) 条，现共 \(state.wallpapers.count) 条")
            }
        }
    }

    @ViewBuilder
    private func bannerPage(index: Int) -> some View {
        let pageVideo = video(for: index)
        ZStack {
            // 底：封面图（有就显示）或渐变；视频只在当前页建播放器，
            // 盖在封面上面真播放；视频失败退回封面，横幅永不黑屏。
            // 海报垫底必须真显示：带缓存/降采样/失败日志的加载器，
            // 海报先出、视频就绪再淡入盖住；渐变只作最后兜底。
            LinearGradient(
                colors: wallpaperGradient(for: index),
                startPoint: .top,
                endPoint: .bottom
            )
            if let posterURL = pageVideo?.posterURL {
                CachedCoverImage(url: posterURL, maxPixel: 1280, logResult: index == pageIndex, fitWhole: false)
                    .clipped()
            } else if index == pageIndex {
                Color.clear.onAppear {
                    AppLog.debug("壁纸", "当前横幅无海报地址，只剩渐变兜底")
                }
            }
            // 播放器打开时首页视频停建（只留海报垫底）：旧逻辑
            // 播放器全屏盖住首页后横幅视频仍在缓冲，与播放器
            // 壁纸抽帧+音频争带宽（2026-12-14 日志抽帧超时、
            // 音频卡顿同期发生）。关播放器后自动重建续播。
            // 播预览片不播 4K 原片（横幅只有 362x190pt）；播放器
            // 打开只暂停不拆层；滑页停稳才建层。就绪前透明露海报。
            if let pageVideo, index == pageIndex, index == settledPage,
               !failedVideoURLs.contains(pageVideo.url),
               videoCooldownUntil.map({ Date() >= $0 }) ?? true {
                let playURL = pageVideo.previewURL ?? pageVideo.url
                GeometryReader { geo in
                    LoopingVideoView(url: playURL, isPaused: state.showPlayer, onFailed: {
                        consecutiveVideoFailures += 1
                        failedVideoURLs.insert(pageVideo.url)
                        if consecutiveVideoFailures >= 3 {
                            // 连败熔断：停 60 秒只显示海报，冷却后
                            // 清连败再试一条，不无限换视频重试。
                            let token = UUID()
                            cooldownToken = token
                            videoCooldownUntil = Date().addingTimeInterval(60)
                            AppLog.warn("壁纸", "壁纸视频连败\(consecutiveVideoFailures)条，熔断冷却60秒只显示海报，不再逐条重试")
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 60_000_000_000)
                                if cooldownToken == token {
                                    consecutiveVideoFailures = 0
                                    videoCooldownUntil = nil
                                    retryOffset += 1
                                }
                            }
                        } else {
                            AppLog.warn("壁纸", "壁纸视频失败换下一条 \(AppLog.safeURL(pageVideo.url)) 已失败=\(failedVideoURLs.count)/\(state.wallpapers.count) 连败=\(consecutiveVideoFailures)/3")
                            retryOffset += 1
                        }
                    }, onReady: {
                        withAnimation(.easeIn(duration: 0.35)) { readyVideoURL = playURL }
                    }, fillCard: true)
                    .opacity(readyVideoURL == playURL ? 1 : 0)
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .id("\(index)-\(state.wallpaperIndex)-\(pageVideo.url.absoluteString)")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .center) {
            // 中央播放/暂停按钮：控制音乐播放/暂停（不是壁纸视频，
            // 视频保持自动播放循环）；图标跟音乐状态同步。
            // 点它只切音乐，不进播放器；点壁纸其他地方才进播放器。
            Button {
                AppLog.info("播放", "壁纸按钮\(musicPlaying ? "暂停" : "继续")音乐")
                state.player.toggle()
            } label: {
                Image(systemName: musicPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 5, y: 1)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(musicPlaying ? "暂停音乐" : "播放音乐")
        }
        // 壁纸画面还是视频，只叠加正在播放的歌名+歌手（切歌跟着换）；
        // 标签/壁纸标题/平台名都不显示，没在播的歌时不显示任何字。
        .overlay(alignment: .bottomLeading) {
            if let track = state.player.currentTrack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.custom("Kun2017-Regular", size: 16))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.custom("Kun2017-Regular", size: 13))
                        .opacity(0.85)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1)
                .padding(.leading, 16)
                .padding(.bottom, 14)
                .padding(.trailing, 90)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 5) {
                ForEach(platforms.indices, id: \.self) { idx in
                    Circle()
                        .fill(idx == pageIndex ? Color.white : Color.white.opacity(0.55))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.trailing, 14)
            .padding(.bottom, 14)
        }
        .onTapGesture { state.openPlayer() }
    }

    /// 渐变兜底：第一页照确认图的蓝天粉霞，其余页各一色。
    private func wallpaperGradient(for index: Int) -> [Color] {
        let gradients: [[Color]] = [
            [Color(red: 0.49, green: 0.78, blue: 0.89),
             Color(red: 0.66, green: 0.85, blue: 0.92),
             Color(red: 0.97, green: 0.78, blue: 0.85),
             Color(red: 0.98, green: 0.66, blue: 0.75)],
            [Color(red: 0.40, green: 0.49, blue: 0.93),
             Color(red: 0.46, green: 0.29, blue: 0.64)],
            [Color(red: 0.07, green: 0.60, blue: 0.56),
             Color(red: 0.22, green: 0.94, blue: 0.49)],
            [Color(red: 0.97, green: 0.59, blue: 0.12),
             Color(red: 1.0, green: 0.82, blue: 0.0)],
            [Color(red: 0.99, green: 0.27, blue: 0.42),
             Color(red: 0.25, green: 0.37, blue: 0.98)],
            [Color(red: 0.66, green: 0.93, blue: 0.92),
             Color(red: 0.99, green: 0.84, blue: 0.89)],
        ]
        return gradients[index % gradients.count]
    }
}
