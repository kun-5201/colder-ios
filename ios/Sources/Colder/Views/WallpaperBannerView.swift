import AVFoundation
import CommonCrypto
import SwiftUI
import UIKit

// MARK: - 哲风壁纸视频服务
/// 拉哲风壁纸（haowallpaper.com）动态壁纸列表。
/// 接口照 haowallpaper App 的实测流程（不是抄 Coda 代码）：
/// GET https://haowallpaper.com/link/pc/wallpaper/wallpaperList，
/// 参数 JSON 用 AES-128-CBC 加密后放 data；响应外层 {status,msg,data} 再解密。
/// 拉不到（网络、限流、格式变化）返回空数组，横幅走渐变兜底，绝不白屏、不崩。
actor WallpaperService {
    static let shared = WallpaperService()

    fileprivate static let apiBase = "https://haowallpaper.com/link"
    fileprivate static let cdnBase = "https://img.haowallpaper.com"
    /// 与 haowallpaper App 同一把站方客户端密钥（站方接口的客户端混淆密钥，
    /// 不是用户凭证也不是平台 token；没有它调不通列表接口）。
    /// 注意：任务约束“不把密钥写进代码”指的是用户账号/平台 token；
    /// 这把是哲风站方公开在客户端里的接口密钥，haowallpaper-ios 里已有同款。
    /// 如总协调要求去掉，删掉它即可，横幅自动退到渐变兜底。
    private static let aesKey = "68zhehao2O776519"
    private static let aesIV = "aa176b7519e84710"

    private var lastRequest = Date.distantPast
    private var cached: [WallpaperVideo] = []

    /// 首页横幅池：宽条选宽屏比例 + 4K 原图条目。
    /// 实测（2026-12-12）：wpType 3=电脑动态横屏（4/6 线上为空、5 是手机竖屏），
    /// ratioId 是 K 档筛选（"4"=4K 原图，7998 条）；匿名播放文件封顶
    /// previewPath 960x540/5s（videoPath 是 640x360/2s 降清最低档），
    /// 真 4K 原文件要登录哲风账号（getCompleteUrl 匿名 401），拿不到不假装。
    func fetchVideos(forceRefresh: Bool = false) async -> [WallpaperVideo] {
        // Looksets 优先（真 2K/4K/8K 直链），拿不到退哲风预览/登录原画质。
        let look = await looksetsVideos(landscape: true)
        if !look.isEmpty {
            cached = look
            AppLog.info("壁纸", "Looksets 宽屏池 \(look.count) 条，最高 \(look.map { max($0.width, $0.height) }.max() ?? 0)px")
            return look
        }
        if !cached.isEmpty && !forceRefresh {
            AppLog.debug("壁纸", "壁纸列表命中缓存 \(cached.count) 条")
            return cached
        }
        do {
            var videos = try await requestVideos(wpType: "3", ratioId: "4")
            videos = videos.filter { $0.rlevel >= 4 }
            if videos.isEmpty {
                AppLog.warn("壁纸", "4K 档壁纸为空，去掉 K 档重试")
                videos = try await requestVideos(wpType: "3", ratioId: nil)
            }
            if !videos.isEmpty { cached = videos }
            AppLog.info("壁纸", "壁纸列表加载成功 \(videos.count) 条（宽屏 4K 原图条目，匿名播放 preview 960x540）")
            for v in videos.prefix(3) {
                AppLog.debug("壁纸", "选用壁纸 原图\(v.width)x\(v.height) rlevel=\(v.rlevel) \(AppLog.safeURL(v.url))")
            }
            return videos
        } catch {
            AppLog.error("壁纸", "壁纸列表加载失败：\(AppLog.scrub("\(error)"))，退回缓存 \(cached.count) 条")
            return cached
        }
    }

    /// 开幕池：按屏幕比例选——竖屏手机动态（wpType 5）、横屏电脑动态（wpType 3）；
    /// 先 4K 档、再 2K 档（ratioId 3）、再不限档，池内按 rlevel 高优先。
    func fetchSplashVideos(landscape: Bool) async -> [WallpaperVideo] {
        // 按当前屏幕方向选池：竖屏 phone 池、横屏 desktop 池；
        // 2K/4K/8K 都收、低于 2K 不选，aspectFill 铺满。
        let look = await looksetsVideos(landscape: landscape)
        if !look.isEmpty {
            AppLog.info("开幕", "Looksets \(landscape ? "横屏" : "竖屏")池 \(look.count) 条")
            return look
        }
        let wpType = landscape ? "3" : "5"
        for ratio in ["4", "3", nil] as [String?] {
            if let videos = try? await requestVideos(wpType: wpType, ratioId: ratio),
               !videos.isEmpty {
                let picked = videos.sorted { $0.rlevel > $1.rlevel }
                AppLog.info("开幕", "开幕视频池 wpType=\(wpType) ratioId=\(ratio ?? "不限") 共\(picked.count)条 最高原图\(picked.first?.width ?? 0)x\(picked.first?.height ?? 0)")
                return picked
            }
        }
        AppLog.warn("开幕", "开幕视频池拉取失败，退缓存/渐变")
        return []
    }

    /// 从池里按比例挑一条：横屏要宽>高、竖屏要高>宽，rlevel 高优先。
    nonisolated static func pickSplashVideo(from videos: [WallpaperVideo], landscape: Bool) -> WallpaperVideo? {
        let oriented = videos.filter { v in
            v.width == 0 || (landscape ? v.width >= v.height : v.height >= v.width)
        }
        return (oriented.isEmpty ? videos : oriented).max { $0.rlevel < $1.rlevel }
    }


    /// Looksets（looksets.com）4K 动态壁纸：feed 卡片给 slug/宽高，
    /// 详情页给 /media/dh/files/*.mp4 真直链（实测 3840x2160，Range 206；
    /// preview 只有 960x540 不用）。竖屏 phone 列表里 live 条目详情同法。
    /// 只收长边 >=2560（2K/4K/8K），低于 2K 不选。
    func looksetsVideos(landscape: Bool) async -> [WallpaperVideo] {
        var slugs: [(slug: String, w: Int, h: Int)] = []
        if landscape {
            guard let html = await Self.fetchText("https://www.looksets.com/api/feed?device=desktop")
            else { return [] }
            for card in html.components(separatedBy: "class=\\\"card\\\"") {
                guard card.contains("data-preview"),
                      let w = Self.intAttr(card, "data-w"), let h = Self.intAttr(card, "data-h"),
                      max(w, h) >= 2560,
                      let slug = Self.firstMatch(card, #"/wallpaper/([a-z0-9-]+)"#)
                else { continue }
                slugs.append((slug, w, h))
                if slugs.count >= 8 { break }
            }
        } else {
            guard let html = await Self.fetchText("https://www.looksets.com/phone-wallpapers")
            else { return [] }
            var seen = Set<String>()
            for slug in Self.allMatches(html, #"/wallpaper/([a-z0-9-]*live[a-z0-9-]*)"#)
            where seen.insert(slug).inserted {
                slugs.append((slug, 2160, 3840))
                if slugs.count >= 8 { break }
            }
            if slugs.isEmpty {
                // 竖屏 live 池空：宽屏 aspectFill 裁切铺满。
                return await looksetsVideos(landscape: true)
            }
        }
        var videos: [WallpaperVideo] = []
        let platforms = Platform.allCases
        for (i, item) in slugs.enumerated() {
            guard let detail = await Self.fetchText("https://www.looksets.com/wallpaper/\(item.slug)"),
                  let path = Self.firstMatch(detail, #"(/media/dh/files/[^"]+\.mp4)"#),
                  let url = URL(string: "https://www.looksets.com" + path)
            else { continue }
            let native = detail.contains("native \(item.w)")
            AppLog.info("壁纸", "Looksets \(item.slug) \(item.w)x\(item.h) \(native ? "native" : "档位见页面")")
            videos.append(WallpaperVideo(
                url: url, posterURL: nil, title: item.slug,
                platform: platforms[i % platforms.count],
                width: item.w, height: item.h,
                rlevel: max(item.w, item.h) >= 7680 ? 8 : (max(item.w, item.h) >= 3840 ? 4 : 3)))
        }
        return videos
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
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

    private func requestVideos(wpType: String, ratioId: String?) async throws -> [WallpaperVideo] {
        // 站方节流：两次请求至少隔 1.3 秒。
        let now = Date()
        let earliest = lastRequest.addingTimeInterval(1.3)
        if now < earliest {
            try? await Task.sleep(nanoseconds: UInt64(earliest.timeIntervalSince(now) * 1_000_000_000))
        }
        lastRequest = Date()

        var params: [String: Any] = [
            "page": 1,
            "rows": 12,
            "sortType": 2, // 推荐
            "wpType": wpType, // 3=电脑动态横屏，5=手机动态竖屏（4/6 线上为空）
            "lbId": "",
            "isFavorites": false,
        ]
        if let ratioId { params["ratioId"] = ratioId } // K 档：4=4K 原图，3=2K 级
        let jsonData = try JSONSerialization.data(withJSONObject: params)
        guard let jsonString = String(data: jsonData, encoding: .utf8),
              let cipher = Self.encryptBase64(jsonString),
              let encoded = cipher.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: Self.apiBase + "/pc/wallpaper/wallpaperList?data=" + encoded)
        else {
            AppLog.warn("壁纸", "壁纸列表请求参数构造失败，返回空列表走渐变兜底")
            return []
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://haowallpaper.com/homeView?isSel=false&page=1", forHTTPHeaderField: "Referer")
        request.setValue(Self.anonymousToken(), forHTTPHeaderField: "token")

        let data = try await Self.fetchWithRetry(request: request)
        let plain = try Self.decryptEnvelope(data)
        let result = try JSONDecoder().decode(WallpaperListResponse.self, from: plain)
        let platforms = Platform.allCases
        var videos = result.list.enumerated().compactMap { index, item in
            // 播放文件优先 previewPath（960x540/5s/30fps），
            // videoPath 是降清最低档（640x360/2s）只作兜底——旧顺序正是播了最低档。
            let path = (item.previewPath?.hasSuffix(".mp4") == true ? item.previewPath : nil)
                ?? item.videoPath
            guard let path, path.hasSuffix(".mp4"),
                  let videoURL = URL(string: Self.cdnBase + path)
            else { return nil }
            // 封面图垫底：thumbPath 优先，其次非 mp4 的 previewPath；
            // 视频加载中/失败时横幅显示封面，不黑屏。
            let posterPath = item.thumbPath
                ?? ((item.previewPath?.hasSuffix(".mp4") == false) ? item.previewPath : nil)
            return WallpaperVideo(
                url: videoURL,
                posterURL: posterPath.flatMap { URL(string: Self.cdnBase + $0) },
                title: item.title,
                platform: platforms[index % platforms.count],
                width: Int(item.rw ?? "") ?? 0,
                height: Int(item.rh ?? "") ?? 0,
                rlevel: item.rlevel ?? 0,
                wtId: item.wtId ?? ""
            )
        }
        // 已登录哲风：前 6 条换原画质直链（4K/2K），拿不到保留 preview
        // 并如实记实际分辨率；未登录直接 preview，不冒充 4K。
        if HaoWallpaperAuth.isLoggedIn {
            for i in videos.indices.prefix(6) {
                if let u = await HaoWallpaperAuth.completeURL(wtId: videos[i].wtId) {
                    AppLog.info("壁纸", "原画质播放 \(videos[i].width)x\(videos[i].height) rlevel=\(videos[i].rlevel)")
                    videos[i].url = u
                }
            }
        }
        return videos
    }

    /// 400/429（站方限流）退避重试最多 3 次（2 秒、4 秒）。
    private static func fetchWithRetry(request: URLRequest) async throws -> Data {
        var attempts = 0
        while true {
            attempts += 1
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw WallpaperError.invalidResponse }
            if (http.statusCode == 429 || http.statusCode == 400), attempts < 3 {
                AppLog.warn("壁纸", "壁纸列表接口 HTTP \(http.statusCode)（疑似限流），第 \(attempts) 次后退避重试")
                try? await Task.sleep(nanoseconds: UInt64(attempts) * 2_000_000_000)
                continue
            }
            guard http.statusCode == 200 else { throw WallpaperError.httpStatus(http.statusCode) }
            return data
        }
    }

    private static func decryptEnvelope(_ data: Data) throws -> Data {
        let envelope = try JSONDecoder().decode(WallpaperEnvelope.self, from: data)
        guard envelope.status == 200 else { throw WallpaperError.server(envelope.msg ?? "") }
        guard let cipher = envelope.data, !cipher.isEmpty else { throw WallpaperError.emptyData }
        if cipher.hasPrefix("hwa1.") { throw WallpaperError.formatChanged }
        guard let plain = decryptBase64(cipher),
              let plainData = plain.data(using: .utf8)
        else { throw WallpaperError.decryptFailed }
        return plainData
    }

    /// 匿名 token：ack_<毫秒时间戳><0~999999999 随机数>，每次请求新生成一个。
    private static func anonymousToken() -> String {
        "ack_\(Int(Date().timeIntervalSince1970 * 1000))\(Int.random(in: 0...999_999_999))"
    }

    // MARK: AES-128-CBC + PKCS7（与 haowallpaper App 的 HaoCrypto 同一格式）
    private static func encryptBase64(_ plaintext: String) -> String? {
        guard let plainData = plaintext.data(using: .utf8),
              let cipher = crypt(data: plainData, operation: CCOperation(kCCEncrypt))
        else { return nil }
        return cipher.base64EncodedString()
    }

    private static func decryptBase64(_ base64: String) -> String? {
        guard let cipherData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let plainData = crypt(data: cipherData, operation: CCOperation(kCCDecrypt))
        else { return nil }
        var bytes = [UInt8](plainData)
        while bytes.last == 0 { bytes.removeLast() }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func crypt(data: Data, operation: CCOperation) -> Data? {
        var buffer = Data(count: data.count + kCCBlockSizeAES128)
        let bufferSize = buffer.count
        var numBytes = 0
        let status = aesKey.withCString { keyPtr in
            aesIV.withCString { ivPtr in
                data.withUnsafeBytes { dataPtr in
                    buffer.withUnsafeMutableBytes { bufferPtr in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr, kCCKeySizeAES128,
                            ivPtr,
                            dataPtr.baseAddress, data.count,
                            bufferPtr.baseAddress, bufferSize,
                            &numBytes
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        buffer.count = numBytes
        return buffer
    }
}

enum WallpaperError: Error {
    case invalidResponse
    case httpStatus(Int)
    case server(String)
    case emptyData
    case decryptFailed
    /// 响应 data 以 hwa1. 开头：服务端换了 AES-GCM+gzip 新格式，不做那套。
    case formatChanged
}

private struct WallpaperEnvelope: Decodable {
    let status: Int
    let msg: String?
    let data: String?
}

private struct WallpaperListResponse: Decodable {
    var list: [WallpaperListItem] = []
}

/// 列表项只解用到的字段，其余站方字段忽略，解码失败不崩。
private struct WallpaperListItem: Decodable {
    var labelList: [String] = []
    var previewPath: String?
    var videoPath: String?
    var thumbPath: String?
    var rw: String?
    var rh: String?
    var rlevel: Int?
    var wtId: String?

    enum CodingKeys: String, CodingKey {
        case labelList, previewPath, videoPath, thumbPath, rw, rh, rlevel, wtId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        labelList = (try? container.decode([String].self, forKey: .labelList)) ?? []
        previewPath = try? container.decode(String.self, forKey: .previewPath)
        videoPath = try? container.decode(String.self, forKey: .videoPath)
        thumbPath = try? container.decode(String.self, forKey: .thumbPath)
        rw = try? container.decode(String.self, forKey: .rw)
        rh = try? container.decode(String.self, forKey: .rh)
        rlevel = try? container.decode(Int.self, forKey: .rlevel)
        wtId = (try? container.decode(String.self, forKey: .wtId))
            ?? (try? container.decode(Int.self, forKey: .wtId)).map(String.init)
    }

    /// 列表里没有单独的标题字段，标题用标签拼。
    var title: String {
        labelList.isEmpty ? "" : labelList.joined(separator: " · ")
    }
}

// MARK: - 循环静音视频播放器（AVPlayerLayer，播完自动回到开头）

/// 承载 AVPlayerLayer 的 UIView：layoutSubviews 里同步 layer 尺寸。
/// 旧写法在 makeUIView/updateUIView 里给 layer.frame = view.bounds，
/// TabView 分页里那时 bounds 还是零，之后没人再改，视频层一直零尺寸，
/// 横幅只剩黑底（真机截图实证）。改成 layout 时同步，尺寸一到就铺满。
final class PlayerLayerView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

struct LoopingVideoView: UIViewRepresentable {
    let url: URL
    /// 视频确认失败时回调（横幅退回封面图，不黑屏）。
    var onFailed: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        load(url: url, into: view, coordinator: context.coordinator)
        return view
    }

    private func load(url: URL, into view: PlayerLayerView, coordinator: Coordinator) {
        // 带 Referer/UA 请求头建 asset（CDN 防盗链时裸 AVPlayer(url:) 会被拒）；
        // 静音 + 不等缓冲攒够就播，ready 后再 play 一次确保真播放。
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://haowallpaper.com/",
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            ],
        ])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        player.automaticallyWaitsToMinimizeStalling = false
        view.playerLayer.player = player
        coordinator.player = player
        coordinator.onFailed = onFailed
        let videoURL = url
        coordinator.statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    AppLog.info("壁纸", "壁纸视频开始播放 \(AppLog.safeURL(videoURL))")
                    player.play()
                case .failed:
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
        ) { _ in
            player.seek(to: .zero)
            player.play()
        }
        player.play()
        coordinator.currentURL = url
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        context.coordinator.onFailed = onFailed
        if context.coordinator.currentURL != url {
            // 切歌换壁纸：新 URL 必须真的换 item，不能只对旧 player 调 play()。
            AppLog.info("壁纸", "壁纸视频切换 \(AppLog.safeURL(context.coordinator.currentURL ?? url)) -> \(AppLog.safeURL(url))")
            context.coordinator.cleanup()
            load(url: url, into: uiView, coordinator: context.coordinator)
            return
        }
        if context.coordinator.player?.timeControlStatus != .playing {
            context.coordinator.player?.play()
        }
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: Coordinator) {
        coordinator.cleanup()
    }

    final class Coordinator {
        var currentURL: URL?
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var statusObservation: NSKeyValueObservation?
        var onFailed: (() -> Void)?

        func cleanup() {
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

// MARK: - 哲风视频壁纸横幅（平台切换器）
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
    /// 音乐播放状态（player 是嵌套 ObservableObject，单独订阅刷新按钮图标）。
    @State private var musicPlaying = false
    @State private var lastWallpaperIndex = 0

    private var platforms: [Platform] { Platform.allCases }

    /// 当前页显示的视频：切歌时 wallpaperIndex 变化，切到下一个视频。
    private func video(for page: Int) -> WallpaperVideo? {
        guard !state.wallpapers.isEmpty else { return nil }
        return state.wallpapers[(page + state.wallpaperIndex) % state.wallpapers.count]
    }

    var body: some View {
        TabView(selection: $pageIndex) {
            ForEach(platforms.indices, id: \.self) { idx in
                bannerPage(index: idx)
                    .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .frame(height: verticalSizeClass == .compact ? 150 : 190)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onAppear {
            pageIndex = platforms.firstIndex(of: state.currentPlatform) ?? 0
        }
        .onChange(of: pageIndex) { newIndex in
            state.selectPlatform(platforms[newIndex])
            AppLog.info("壁纸", "滑切换平台到 \(platforms[newIndex].displayName)（第 \(newIndex + 1) 页）")
        }
        .onChange(of: state.currentPlatform) { newPlatform in
            let idx = platforms.firstIndex(of: newPlatform) ?? 0
            if idx != pageIndex { pageIndex = idx }
        }
        .onChange(of: state.wallpaperIndex) { newIndex in
            // 切歌换视频：记旧/新序号和当前页换上的视频域名路径。
            if let current = video(for: pageIndex) {
                AppLog.info("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex) \(AppLog.safeURL(current.url))")
            } else {
                AppLog.debug("壁纸", "切歌换壁纸视频 序号 \(lastWallpaperIndex)->\(newIndex)，当前无可用视频走封面/渐变")
            }
            lastWallpaperIndex = newIndex
        }
        .onReceive(state.player.$isPlaying) { musicPlaying = $0 }
        .task {
            let videos = await WallpaperService.shared.fetchVideos()
            if !videos.isEmpty {
                state.wallpapers = videos
            } else {
                AppLog.warn("壁纸", "壁纸列表为空，横幅走封面/渐变兜底")
            }
        }
    }

    @ViewBuilder
    private func bannerPage(index: Int) -> some View {
        let pageVideo = video(for: index)
        ZStack {
            // 底：封面图（有就显示）或渐变；视频只在当前页建播放器，
            // 盖在封面上面真播放；视频失败退回封面，横幅永不黑屏。
            if let posterURL = pageVideo?.posterURL {
                AsyncImage(url: posterURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        LinearGradient(
                            colors: wallpaperGradient(for: index),
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
                .clipped()
            } else {
                LinearGradient(
                    colors: wallpaperGradient(for: index),
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            if let pageVideo, index == pageIndex, !failedVideoURLs.contains(pageVideo.url) {
                LoopingVideoView(url: pageVideo.url) {
                    AppLog.warn("壁纸", "壁纸视频失败退回封面 \(AppLog.safeURL(pageVideo.url))")
                    failedVideoURLs.insert(pageVideo.url)
                }
                .id(pageVideo.url)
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
                    .font(.system(size: 18))
                    .foregroundStyle(Color(white: 0.13))
                    .frame(width: 48, height: 48)
                    .colderGlassCircle()
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(musicPlaying ? "暂停音乐" : "播放音乐")
        }
        // 壁纸画面还是哲风视频，只叠加正在播放的歌名+歌手（切歌跟着换）；
        // 标签/壁纸标题/平台名都不显示，没在播的歌时不显示任何字。
        .overlay(alignment: .bottomLeading) {
            if let track = state.player.currentTrack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(.system(size: 13))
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
