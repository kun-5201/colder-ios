import ImageIO
import SwiftUI
import UIKit

// MARK: - 共用小组件（首页 / 搜索页 / 历史页 / “我”页共用）
// 规则：文字先显示、封面后渲染——歌名/歌手是普通 Text 立即出，
// 封面用 AsyncImage 懒加载，加载前显示按歌曲 id 固定取色的渐变底 + 音符。

// MARK: - 封面渐变（按歌曲 id 的字符和固定取色，同一首歌每次同一颜色）
private let coverGradients: [[Color]] = [
    [Color(red: 0.97, green: 0.34, blue: 0.65), Color(red: 1.0, green: 0.35, blue: 0.35)],
    [Color(red: 0.40, green: 0.49, blue: 0.93), Color(red: 0.46, green: 0.29, blue: 0.64)],
    [Color(red: 0.07, green: 0.60, blue: 0.56), Color(red: 0.22, green: 0.94, blue: 0.49)],
    [Color(red: 0.97, green: 0.59, blue: 0.12), Color(red: 1.0, green: 0.82, blue: 0.0)],
    [Color(red: 0.22, green: 0.42, blue: 0.99), Color(red: 0.16, green: 0.28, blue: 1.0)],
    [Color(red: 0.99, green: 0.27, blue: 0.42), Color(red: 0.25, green: 0.37, blue: 0.98)],
    [Color(red: 0.66, green: 0.93, blue: 0.92), Color(red: 0.99, green: 0.84, blue: 0.89)],
    [Color(red: 1.0, green: 0.60, blue: 0.62), Color(red: 0.99, green: 0.81, blue: 0.94)],
]

func gradientForTrack(_ track: Track) -> [Color] {
    let sum = track.id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
    return coverGradients[sum % coverGradients.count]
}

/// 平台配色（“我”页圆点、平台切换 chips 用）。
func platformColor(_ platform: Platform) -> Color {
    switch platform {
    case .netease: return .red
    case .qq: return .green
    case .kugou: return .blue
    case .kugouLite: return .cyan
    case .qishui: return .orange
    case .bodian: return .purple
    case .apple: return .pink
    case .lx: return .teal
    case .dj: return Color(red: 0.55, green: 0.20, blue: 0.95)
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds > 0, seconds < 86400 else { return "" }
    let total = Int(seconds)
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - 封面图
struct CoverImageView: View {
    let track: Track
    var cornerRadius: CGFloat = 12

    var body: some View {
        // 渐变底定尺寸、封面图 overlay 填充并裁剪：AsyncImage scaledToFill
        // 的理想尺寸是原图大小，直接放 ZStack 会溢出网格格子、卡片贴在一起
        // 没间距（首页截图实证），必须 overlay + clipped 锁在格子内。
        LinearGradient(
            colors: gradientForTrack(track),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            if let url = track.coverURL {
                CachedCoverImage(url: url)
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(Color.secondary)
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}


/// 长按卡片菜单（用户 2026-12-19 定）：下一首播放 + 加入歌单，
/// 首页/发现/搜索/排行榜/歌单等全部歌曲卡片/行共用，全平台。
struct TrackLongPressMenu: ViewModifier {
    let track: Track
    // 必须观察 ColderState：弹窗打开时 myPlaylists 可能为空，
    // loadPlaylists 拉到后靠 @Published 刷新列表（此前只读
    // shared 快照不观察，拉到了也不显示「暂无我的歌单」）。
    @ObservedObject private var state = ColderState.shared
    @State private var showAdd = false
    @State private var message: String?
    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button { ColderState.shared.player.playNext(track) } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                Button { showAdd = true } label: {
                    Label("加入歌单", systemImage: "text.badge.plus")
                }
            }
            .sheet(isPresented: $showAdd) {
                NavigationStack {
                    List {
                        if let message { Text(message).foregroundStyle(.secondary) }
                        let mine = state.myPlaylists[track.platform] ?? []
                        if mine.isEmpty { Text("暂无我的歌单，先登录该平台或去歌单页新建") }
                        ForEach(mine) { pl in
                            Button(pl.name) {
                                Task { @MainActor in
                                    do {
                                        try await ColderState.shared.platforms.addTrack(track, to: pl)
                                        message = "已加入《\(pl.name)》"
                                    } catch { message = error.localizedDescription }
                                }
                            }
                        }
                    }
                    .navigationTitle("加入歌单")
                    .task { await state.loadPlaylists(for: track.platform) }
                }
            }
    }
}
extension View {
    func trackLongPressMenu(_ track: Track) -> some View { modifier(TrackLongPressMenu(track: track)) }
}

// MARK: - 推荐卡片（首页网格用：方形封面 + 歌名 + 歌手，封面不压播放按钮）
struct TrackCardView: View {
    let track: Track

    var body: some View {
        // 照确认效果图：方形封面，歌名/歌手在卡片下方居中。
        VStack(alignment: .center, spacing: 0) {
            // 封面方形完整显示，不压播放按钮（用户定：按钮太大盖封面，去掉；
            // 点卡片本身就播）。
            CoverImageView(track: track, cornerRadius: 14)
                .aspectRatio(1, contentMode: .fit)
            // 文字先显示：歌名/歌手是 Text，封面还在加载时也已可见。
            Text(track.title)
                .font(.custom("Kun2017-Regular", size: 14))
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .padding(.top, 7)
            Text(track.artist)
                .font(.custom("Kun2017-Regular", size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
        }
        .trackLongPressMenu(track)
    }
}

// MARK: - 歌曲卡片网格（全部卡片表面共用同一套自适应列数）
//
// 用户 2026-12-18 定：按现在的卡片歌曲比例适配全部机型包括平板；
// iPad 上只显示 3 个卡片、封面太大了。旧逻辑首页/排行榜写死
// 竖屏 3 列、横屏 6 列（靠 verticalSizeClass），iPad 横竖屏都是
// regular，永远 3 列把卡片撑大；发现/歌单详情用 adaptive
// minimum 110，小屏 iPhone 上反而只排 2 列。现统一按可用宽度
// 算列数：目标卡宽贴近现在 iPhone 竖屏 3 列的实际卡宽
// （390pt 屏约 107pt、402pt 屏约 111pt），宽度变大就加列数、
// 不把卡片拉大；封面方形比例、歌名歌手文字层级、间距 14、
// 左右边距 20 全部保持原样，只改列数。最小 3 列保住小屏
// iPhone 与 iPad 分屏窄窗口现在的观感。
enum SongCardGridLayout {
    /// 列间距（与原来各网格一致，不改）。
    static let columnSpacing: CGFloat = 14
    /// 目标卡宽：现在 iPhone 竖屏 3 列卡宽附近。
    static let targetCardWidth: CGFloat = 112

    /// availableWidth 是网格内容区宽度（已扣左右边距 20+20）。
    static func columnCount(availableWidth: CGFloat) -> Int {
        guard availableWidth > 0 else { return 3 }
        let fitted = ((availableWidth + columnSpacing)
                      / (targetCardWidth + columnSpacing)).rounded()
        return max(3, Int(fitted))
    }

    static func columns(availableWidth: CGFloat) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: columnSpacing),
              count: columnCount(availableWidth: availableWidth))
    }

    /// 某可用宽度下的实际卡宽（日志/核对用）。
    static func cardWidth(availableWidth: CGFloat) -> CGFloat {
        let count = CGFloat(columnCount(availableWidth: availableWidth))
        return (availableWidth - columnSpacing * (count - 1)) / count
    }
}

/// 自适应歌曲卡片网格：量自己的可用宽度算列数，旋转、分屏
/// 拉伸窗口都会重算。首页/发现/歌单详情/排行榜/榜单详情共用。
struct SongCardGrid<Content: View>: View {
    var rowSpacing: CGFloat = 20
    /// 列数变化时回调（首页分页按整行推进用）。
    var onColumnCountChange: ((Int) -> Void)? = nil
    @ViewBuilder var content: () -> Content
    /// 初值按整屏宽估（扣左右边距），iPad 首帧就多列不闪 3 列大卡；
    /// 分屏窄窗口 onAppear 量到真实宽度后立即纠正。
    @State private var availableWidth: CGFloat = UIScreen.main.bounds.width - 40

    private var columnCount: Int {
        SongCardGridLayout.columnCount(availableWidth: availableWidth)
    }

    var body: some View {
        LazyVGrid(columns: SongCardGridLayout.columns(availableWidth: availableWidth),
                  spacing: rowSpacing) {
            content()
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { availableWidth = geo.size.width }
                    .onChange(of: geo.size.width) { availableWidth = $0 }
            }
        )
        .onChange(of: columnCount) { count in
            if availableWidth > 0 {
                AppLog.info("卡片布局",
                            "可用宽\(Int(availableWidth.rounded())) 列数\(count) 卡宽\(Int(SongCardGridLayout.cardWidth(availableWidth: availableWidth).rounded()))")
            }
            onColumnCountChange?(count)
        }
        .onAppear { onColumnCountChange?(columnCount) }
    }
}

// MARK: - 列表行（搜索结果 / 历史 / 最近播放用：封面 + 歌名 + 歌手 · 平台）
struct TrackRowView: View {
    let track: Track

    var body: some View {
        HStack(spacing: 12) {
            CoverImageView(track: track, cornerRadius: 8)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .lineLimit(1)
                Text("\(track.artist) · \(track.platform.displayName)")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            let durationText = formatDuration(track.duration)
            if !durationText.isEmpty {
                Text(durationText)
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .trackLongPressMenu(track)
    }
}

/// 封面缓存图：内存 NSCache + 磁盘缓存（ColderDiskCache cover 池），
/// 命中直接显示不联网；miss 联网取图成功后落盘。日志记命中。
/// 壁纸全屏填满（用户 2026-12-18 真机截图改定：卡片
/// 显示不完整、背景也不是全屏，不要模糊边）：选源按
/// 机型比例最接近优先，显示填满全屏、最小裁剪。
struct WholeWallpaperImageView: View {
    let image: Image
    var body: some View {
        // 全屏填满（用户 2026-12-18 真机截图改定：不要模糊
        // 边/模糊条，填满/全屏显示）。选源已按机型比例
        // 最接近优先（iPhone 优先 9:19.5 级竖屏壁纸），
        // 比例仍对不上时填满为准、最小裁剪。
        GeometryReader { geo in
            image.resizable().scaledToFill()
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
    }
}

struct CachedCoverImage: View {
    let url: URL
    /// 降采样上限（像素）：封面卡约 640、海报 1280，避免全尺寸解码卡滑动。
    var maxPixel: Int = 640
    /// 海报垫底用：失败/成功记日志（横幅只剩渐变时能查到海报哪步失败）。
    var logResult: Bool = false
    /// 壁纸表面海报：true 走全屏填满显示。
    /// 歌曲封面卡仍 scaledToFill 方形裁切，不受影响。
    var fitWhole: Bool = false
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image {
                if fitWhole {
                    WholeWallpaperImageView(image: Image(uiImage: image))
                } else {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            } else if logResult {
                Color.clear
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(Color.secondary)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: image != nil)
        .task(id: url) {
            let img = await CoverCacheLoader.shared.image(for: url, maxPixel: maxPixel)
            if Task.isCancelled { return }
            image = img
            if logResult {
                if let img {
                    let pw = Int(img.size.width * img.scale)
                    let ph = Int(img.size.height * img.scale)
                    AppLog.info("壁纸", "图片加载成功 像素=\(pw)x\(ph) \(AppLog.safeURL(url))")
                } else {
                    AppLog.warn("壁纸", "图片加载失败 \(AppLog.safeURL(url))，退垫底图兜底")
                }
            }
        }
    }
}

// MARK: - 封面候选址与证书熔断（歌曲封面 / 歌单封面共用）
//
// img1.kwcdn.kuwo.cn 证书无效（真机日志整片封面先失败一轮才轮到
// 备用址）：kwcdn 域名先换 kuwo.cn 直域 https（img1.kuwo.cn 证书
// 正常、缓存命中实证），原址只作最后兜底；任一 host 证书校验
// 失败即整 host 熔断 30 分钟（只记一次日志），后续封面直接跳过
// 该 host 不再逐张重试。不绕过证书校验：换的是域名/协议，不是
// 放行坏证书；http 候选排最后（ATS 已放行明文，见 project.yml）。
enum CoverHostBreaker {
    private static let lock = NSLock()
    private static var brokenUntil: [String: Date] = [:]

    static func isBroken(scheme: String, host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = brokenUntil["\(scheme)://\(host)"] else { return false }
        if until > Date() { return true }
        brokenUntil.removeValue(forKey: "\(scheme)://\(host)")
        return false
    }

    /// 记证书失败熔断；返回 true 表示本次是新熔断（调用方只记一次日志）。
    @discardableResult
    static func markCertFailed(scheme: String, host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = "\(scheme)://\(host)"
        if let until = brokenUntil[key], until > Date() { return false }
        brokenUntil[key] = Date().addingTimeInterval(30 * 60)
        return true
    }
}

/// 证书类 URLError（不含 cancelled）：同 host 再试必然再失败。
func isCoverCertError(_ error: Error) -> Bool {
    guard let e = error as? URLError else { return false }
    switch e.code {
    case .secureConnectionFailed, .serverCertificateHasBadDate,
         .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
         .serverCertificateNotYetValid, .clientCertificateRejected,
         .clientCertificateRequired:
        return true
    default:
        return false
    }
}

func isCoverCancelled(_ error: Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}

/// 封面候选址顺序：kwcdn 直域 https → 原址 https → 直域 http → 原址 http。
func coverCandidateURLs(for url: URL) -> [URL] {
    var out: [URL] = []
    func add(_ u: URL?) {
        if let u, !out.contains(u) { out.append(u) }
    }
    if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
       let host = comps.host, host.contains("kwcdn.") {
        comps.host = host.replacingOccurrences(of: "kwcdn.", with: "")
        comps.scheme = "https"
        add(comps.url)
        add(url)
        comps.scheme = "http"
        add(comps.url)
        var orig = URLComponents(url: url, resolvingAgainstBaseURL: false)
        orig?.scheme = "http"
        add(orig?.url)
        return out
    }
    add(url)
    if url.scheme == "https",
       var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
        comps.scheme = "http"
        add(comps.url)
    }
    return out
}

actor CoverCacheLoader {
    static let shared = CoverCacheLoader()
    private let memory: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 300
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    /// 失败负缓存：同 URL 10 分钟内不重打（列表来回滑不再刷请求）。
    private var failedUntil: [URL: Date] = [:]

    func image(for url: URL, maxPixel: Int = 640) async -> UIImage? {
        let memKey = "\(url.absoluteString)#\(maxPixel)" as NSString
        if let hit = memory.object(forKey: memKey) { return hit }
        let key = ColderDiskCache.coverKey(for: url)
        // DJ封面一天更新一次（用户 2026-12-24 定）：y2002 封面强制
        // 走磁盘缓存，24 小时内不重复请求，过期才重新拉一次。
        let isDJCover = (url.host ?? "").contains("y2002.com")
        let djFresh = !isDJCover || ColderDiskCache.age(kind: .cover, key: key) < 86400
        if (ColderDiskCache.isEnabled || isDJCover), djFresh,
           let data = ColderDiskCache.data(kind: .cover, key: key),
           let img = Self.downsampled(data, maxPixel: maxPixel) {
            memory.setObject(img, forKey: memKey, cost: Int(img.size.width * img.size.height * 4))
            AppLog.debug("缓存", "封面缓存命中 \(AppLog.safeURL(url))")
            return img
        }
        // 本地文件（静态壁纸落盘图）直接读盘降采样：
        // 旧版把 file:// 当网络请求，URLSession 回包无 HTTP
        // 状态码被判失败，缓存壁纸永远显示不出来（真机日志
        // player-static/portrait-*.jpg 加载失败退垫底图）。
        if url.isFileURL {
            if let data = try? Data(contentsOf: url),
               let img = Self.downsampled(data, maxPixel: maxPixel) {
                memory.setObject(img, forKey: memKey, cost: Int(img.size.width * img.size.height * 4))
                failedUntil.removeValue(forKey: url)
                return img
            }
            // 坏文件删掉，下次调取重新下载，不反复撞坏图。
            try? FileManager.default.removeItem(at: url)
            AppLog.warn("壁纸", "本地壁纸文件读失败或解码失败已删除 \(url.lastPathComponent)")
            return nil
        }
        if let until = failedUntil[url], until > Date() { return nil }
        for candidate in coverCandidateURLs(for: url) {
            let scheme = candidate.scheme ?? "https"
            let host = candidate.host ?? "?"
            if CoverHostBreaker.isBroken(scheme: scheme, host: host) { continue }
            // 每候选址只打一次；5xx/429 才同址重试一次，证书/网络
            // 错误同址重试无用，直接换候选址。
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
                do {
                    var req = URLRequest(url: candidate); req.timeoutInterval = 15
                    let (data, response) = try await URLSession.shared.data(for: req)
                    let http = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if http == 200, let img = Self.downsampled(data, maxPixel: maxPixel) {
                        memory.setObject(img, forKey: memKey, cost: Int(img.size.width * img.size.height * 4))
                        ColderDiskCache.store(data, kind: .cover, key: key, force: isDJCover)
                        failedUntil.removeValue(forKey: url)
                        return img
                    }
                    if (http == 429 || http >= 500), attempt == 0 { continue }
                    break
                } catch {
                    if isCoverCancelled(error) { return nil }
                    if isCoverCertError(error),
                       CoverHostBreaker.markCertFailed(scheme: scheme, host: host) {
                        AppLog.warn("封面", "封面 host=\(host) 证书校验失败，熔断 30 分钟改走备用域名（不绕过证书校验）")
                    }
                    break
                }
            }
        }
        failedUntil[url] = Date().addingTimeInterval(isDJCover ? 86400 : 10 * 60)
        return nil
    }

    /// ImageIO 降采样解码：封面/海报不全尺寸解码，滑动不卡。
    nonisolated static func downsampled(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil // 不全尺寸解码兜底（闪退加固）
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}
