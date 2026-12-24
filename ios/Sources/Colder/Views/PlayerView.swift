import SwiftUI
import AVFoundation
import CoreImage
import UIKit

/// 播放页（酷狗截图规格）：封面全屏铺满；左上酷狗式下箭头返回，
/// 右上只留舞台入口图标、无文字；中间两行歌词（当前行专辑色逐字、
/// 下一行灰）；歌名一个、紧挨歌手正上方；下载/喜欢/评论一排；
/// 细进度条下左时间、中蓝牙设备、右总时长；模式/上一首/播放/
/// 下一首/队列。无广告、无会员条，不多加。
struct PlayerView: View {
    @EnvironmentObject private var state: ColderState
    var body: some View { PlayerContentView(engine: state.player, platforms: state.platforms, wallpapers: state.wallpapers) }
}

private struct PlayerContentView: View {
    @ObservedObject private var state = ColderState.shared
    @ObservedObject var engine: PlaybackStore
    let platforms: PlatformRegistry
    /// 首页壁纸池（仅作数据传入，播放器背景不取其海报）。
    var wallpapers: [WallpaperVideo] = []
    @Environment(\.dismiss) private var dismiss
    @StateObject private var bridge = StageBridge()
    @State private var showQueue = false
    @State private var showStagePage = false
    @State private var showComments = false
    @State private var showAddToPlaylist = false
    @State private var showQuality = false
    @State private var pendingAddToPlaylist = false
    @State private var addMessage: String?
    /// 汽水加入歌单需网页登录：记下目标歌单，补登录后自动重试。
    @State private var addNeedsWebLogin = false
    @State private var pendingAddPlaylist: Playlist?
    @State private var showArtist = false
    @State private var stageEnabled = true
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var albumColor = Color(red: 1, green: 0.92, blue: 0.45)
    /// 歌手写真：只用于歌手主页头图，不作播放器背景
    /// （用户 2026-12-18 定歌手写真不接，背景直接用壁纸）；
    /// 打开歌手主页才取，不与壁纸抢带宽。
    @State private var artistPhotoURL: URL?
    /// 播放器背景：静态壁纸（竖屏优先竖屏壁纸池，全屏完整
    /// 显示不裁剪，现有横屏池兜底）。
    @State private var haoStatic: WallpaperVideo?
    @State private var haoStaticTrackKey = ""
    /// 正在取壁纸的歌曲 id：同歌并发调用直接复用，不重复取。
    @State private var haoStaticLoadingKey = ""
    /// 壁纸全源已确认拿不到才退封面垫底。
    @State private var haoStaticFailed = false
    @State private var usedHaoStatic: Set<URL> = []
    @State private var playerLandscape = false
    /// 播放页当时可用尺寸（分屏/旋转以窗口为准选壁纸比例）。
    @State private var playerSize: CGSize = UIScreen.main.bounds.size
    @State private var lyricsOn = LyricsSettings.enabled
    /// 歌词展开多行版（点歌词切换，平时两行）。
    @State private var lyricsExpanded = false
    @State private var lyricSource = LyricsSettings.sourceRaw
    @State private var routeName = ""
    @State private var routeIsBluetooth = false
    @State private var downloadState = 0 // 0 未下 1 下载中 2 已下载
    @State private var showDownloadMenu = false
    @State private var showDownloadQuality = false
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @AppStorage("colder.player.liked") private var likedIDs = ""
    @State private var audioQuality = AudioQuality.current

    private var track: Track? { engine.currentTrack }
    private var liked: Bool {
        guard let track else { return false }
        return likedIDs.split(separator: ",").contains(Substring(track.id))
    }

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let inset = geo.safeAreaInsets
            ZStack {
                if landscape {
                    landscapeLayout(width: geo.size.width, height: geo.size.height,
                                    inset: inset)
                } else {
                    coverBackground
                    VStack(spacing: 0) {
                        topRow
                        if lyricsExpandedOn {
                            // 展开态（用户参考图）：歌名歌手置顶居中，
                            // 多行歌词占中部，下方小箭头收回；底部
                            // 控制区原位不动（歌名区让位给歌词区）。
                            expandedLyricHeader
                            lyricBlock(compact: false,
                                       screenHeight: geo.size.height,
                                       areaTop: 14 + inset.top + 44 + 62)
                            collapseChevron
                        } else {
                            Spacer(minLength: 24)
                            lyricBlock(compact: false,
                                       screenHeight: geo.size.height,
                                       areaTop: 0)
                        }
                        Color.clear.frame(height: 28)
                        bottomBlock(compact: false)
                    }
                    .padding(.leading, 24 + inset.leading)
                    .padding(.trailing, 24 + inset.trailing)
                    .padding(.top, 14 + inset.top)
                    .padding(.bottom, 26 + inset.bottom)
                }
                if showQueue {
                    QueuePanelView(engine: engine) { showQueue = false }
                        .padding(.horizontal, 16)
                        .frame(maxHeight: geo.size.height * 0.62)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, landscape ? 76 : 118)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .onChange(of: landscape) { newLandscape in
                // 同一首歌横竖屏复用同一张壁纸，不重新调取；
                // 显示端按新尺寸完整 fit 重算，不裁剪。
                playerLandscape = newLandscape
                playerSize = geo.size
                AppLog.info("歌词", "歌词位置锚定 屏=\(Int(geo.size.width))x\(Int(geo.size.height)) 横屏=\(newLandscape) 展开=\(lyricsExpanded)")
            }
            .onAppear { playerLandscape = landscape; playerSize = geo.size }
        }
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .navigationBarHidden(true)
        .statusBarHidden(true)
        .onAppear {
            downloadState = track.map { DownloadStore.shared.isDownloaded($0) ? 2 : 0 } ?? 0
            audioQuality = AudioQuality.current
            bridge.attach(engine: engine)
            bridge.onSpaceKey = { engine.toggle() }
            updateRoute()
            loadAlbumColor()
            loadHaoStatic()
        }
        .onDisappear { bridge.detach() }
        .onChange(of: track?.id) { _ in
            downloadState = track.map { DownloadStore.shared.isDownloaded($0) ? 2 : 0 } ?? 0
            artistPhotoURL = nil
            loadAlbumColor()
            loadHaoStatic()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in updateRoute() }
        .sheet(isPresented: $showQuality, onDismiss: {
            if pendingAddToPlaylist {
                pendingAddToPlaylist = false
                showAddToPlaylist = true
            }
        }) {
            qualitySheet
        }
         .sheet(isPresented: $showAddToPlaylist) {
            NavigationStack {
                List {
                    if let addMessage { Text(addMessage).foregroundStyle(.secondary) }
                    if addNeedsWebLogin, let pending = pendingAddPlaylist {
                        QishuiWebLoginPrompt(
                            message: "加入歌单需要网页登录补全，登录后会自动重试加入《\(pending.name)》") {
                            addNeedsWebLogin = false
                            guard let track else { return }
                            Task { @MainActor in
                                do {
                                    try await platforms.addTrack(track, to: pending)
                                    addMessage = "已加入《\(pending.name)》"
                                    pendingAddPlaylist = nil
                                } catch {
                                    addMessage = error.localizedDescription
                                    addNeedsWebLogin = QishuiAPIService.isWebLoginRequired(error)
                                }
                            }
                        }
                    }
                    let mine = track.map { state.myPlaylists[$0.platform] ?? [] } ?? []
                    if mine.isEmpty {
                        Text("暂无我的歌单，先去歌单页新建或登录后刷新")
                    }
                    ForEach(mine) { pl in
                        Button(pl.name) {
                            guard let track else { return }
                            Task { @MainActor in
                                do {
                                    try await platforms.addTrack(track, to: pl)
                                    addMessage = "已加入《\(pl.name)》"
                                    addNeedsWebLogin = false
                                    pendingAddPlaylist = nil
                                } catch {
                                    addMessage = error.localizedDescription
                                    addNeedsWebLogin = pl.platform == .qishui
                                        && QishuiAPIService.isWebLoginRequired(error)
                                    pendingAddPlaylist = addNeedsWebLogin ? pl : nil
                                }
                            }
                        }
                    }
                }
                .navigationTitle("加入歌单")
            }
            .task { if let track { await state.loadPlaylists(for: track.platform) } }
        }
        .fullScreenCover(isPresented: $showStagePage) {
            StagePageView(engine: engine, bridge: bridge, stageEnabled: $stageEnabled)
        }
        .sheet(isPresented: $showShare) {
            ActivityShareSheet(items: shareItems)
        }
        .sheet(isPresented: $showDownloadQuality) {
            NavigationStack {
                DownloadQualityPickerView { quality in
                    downloadState = 1
                    engine.downloadCurrent(quality: quality) { ok in
                        downloadState = ok ? 2 : 0
                    }
                }
            }
        }
        .confirmationDialog("已下载", isPresented: $showDownloadMenu, titleVisibility: .visible) {
            Button("导出这首") {
                guard let track, let record = DownloadStore.shared.record(for: track) else { return }
                if let url = DownloadStore.shared.exportURL(for: record) {
                    shareItems = [url]
                    showShare = true
                } else {
                    likeError = "导出失败：文件不存在或已损坏，已记日志"
                    downloadState = 0
                }
            }
            Button("重新下载（选音质）") {
                showDownloadQuality = true
            }
            Button("删除下载", role: .destructive) {
                guard let track, let record = DownloadStore.shared.record(for: track) else { return }
                DownloadStore.shared.remove(record)
                downloadState = 0
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这首已下载，可导出到文件。")
        }
        .sheet(isPresented: $showComments) {
            CommentsSheet(track: track, platforms: platforms)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showArtist) {
            if let track {
                ArtistSheet(track: track, photoURL: artistPhotoURL,
                            platforms: platforms, engine: engine)
                    .presentationDetents([.large])
                    .onAppear { loadArtistPhoto() }
            }
        }
    }

    // MARK: - 背景：封面全屏

    /// 背景图：永远壁纸（用户 2026-12-18 定歌手写真不接）。
    /// 壁纸未到/全源失败只退封面垫底，也不取首页池海报
    /// （低清且会跳图）。
    private var backgroundURL: URL? {
        if let haoStatic { return haoStatic.url }
        return track?.coverURL
    }

    /// 歌手写真只供歌手主页，打开主页时才取（不抢壁纸带宽）。
    private func loadArtistPhoto() {
        guard let track, artistPhotoURL == nil else { return }
        let id = track.id
        Task { @MainActor in
            let url = await platforms.artistPhoto(for: track)
            if self.track?.id == id {
                artistPhotoURL = url
                AppLog.info("播放页", url == nil
                    ? "无歌手写真，歌手主页用封面 《\(track.artist)》"
                    : "歌手写真已取（只用于歌手主页，不作播放器背景）《\(track.artist)》")
            }
        }
    }

    private func loadHaoStatic() {
        guard let track else { return }
        // 一首歌只调取一次壁纸：已取到/正在取都直接复用，
        // 重进播放器、转屏不重复拉取下载，切下一首才换新。
        let key = track.id
        if haoStaticTrackKey == key, haoStatic != nil {
            AppLog.info("播放页", "背景壁纸复用当前歌曲已取那张 像素=\(haoStatic?.width ?? 0)x\(haoStatic?.height ?? 0)，不重新调取")
            return
        }
        if haoStaticLoadingKey == key { return }
        haoStaticLoadingKey = key
        haoStaticFailed = false
        let landscape = playerLandscape
        Task { @MainActor in
            let picked = await WallpaperService.shared.fetchPlayerStaticWallpaper(
                landscape: landscape, excluding: usedHaoStatic, trackKey: key,
                surfaceAspect: Double(playerSize.width / max(playerSize.height, 1)))
            if haoStaticLoadingKey == key { haoStaticLoadingKey = "" }
            // 切歌后旧任务的结果丢弃，不盖新歌的壁纸。
            guard self.track?.id == key else {
                AppLog.info("播放页", "旧歌曲壁纸结果已过期丢弃，不覆盖当前歌曲背景")
                return
            }
            if let picked {
                usedHaoStatic.insert(picked.url)
                if usedHaoStatic.count > 200 { usedHaoStatic = [picked.url] }
                haoStatic = picked
                haoStaticTrackKey = key
                haoStaticFailed = false
                AppLog.info("播放页", "背景用壁纸 来源=\(WallpaperService.staticSourceKey(host: picked.posterURL?.host ?? picked.url.host)) 像素=\(picked.width)x\(picked.height) 复用=新取")
            } else {
                // 全源失败：有上一张壁纸就继续用它垫底，没有才
                // 退封面；背景只用壁纸。
                haoStaticFailed = haoStatic == nil
                AppLog.warn("播放页", haoStatic == nil
                    ? "壁纸全源拿不到，背景退封面垫底"
                    : "新壁纸拿不到，继续用上一张壁纸垫底")
            }
        }
    }

    /// 背景全屏填满（用户 2026-12-18 真机截图改定：背景
    /// 也要全屏显示，不要模糊条）。背景实际是壁纸
    /// （fetchPlayerStaticWallpaper，竖屏池优先），不是
    /// 歌手写真；选源按表面比例最接近优先（iPhone 优先
    /// 9:19.5 级），比例对不上时填满为准、最小裁剪。
    /// 渐变压暗保歌词与控制可读。
    private func fillBackground(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color(red: 0.02, green: 0.04, blue: 0.10)
            if let url = backgroundURL {
                // 降采样解码（闪退加固）：AsyncImage 全尺寸解码
                // 2592x4608 约 48MB 位图，多层叠加易被系统杀；
                // 背景上限 1600px 足够全屏显示。
                CachedCoverImage(url: url, maxPixel: 1600, logResult: true, fitWhole: true)
                    .frame(width: width, height: height)
                    .clipped()
            }
            LinearGradient(stops: [
                .init(color: .black.opacity(0.28), location: 0),
                .init(color: .clear, location: 0.30),
                .init(color: .black.opacity(0.18), location: 0.58),
                .init(color: .black.opacity(0.45), location: 0.84),
                .init(color: .black.opacity(0.62), location: 1),
            ], startPoint: .top, endPoint: .bottom)
        }
        .frame(width: width, height: height)
        .clipped()
    }

    private var coverBackground: some View {
        GeometryReader { geo in
            fillBackground(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    // MARK: - 顶栏：左酷狗返回，右只舞台图标无文字


    /// 右上角定时关闭按钮（用户定，替代歌词按钮）：点开选
    /// 15/30/45/60/90 分钟或播完当前歌曲，可取消，显示剩余。
    private var sleepTimerMenu: some View {
        Menu {
            ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
                Button("\(minutes) 分钟后关闭") {
                    engine.setSleepTimer(minutes: minutes)
                }
            }
            Button("播完当前歌曲关闭") { engine.setSleepAfterCurrent() }
            if engine.sleepDeadline != nil || engine.sleepAfterCurrent {
                Button("取消定时关闭", role: .destructive) {
                    engine.cancelSleepTimer()
                }
            }
        } label: {
            Image(systemName: (engine.sleepDeadline != nil || engine.sleepAfterCurrent)
                  ? "timer.circle.fill" : "timer")
                .font(.system(size: 20))
                .foregroundStyle((engine.sleepDeadline != nil || engine.sleepAfterCurrent)
                                 ? albumColor : Color.white.opacity(0.85))
                .frame(width: 44, height: 44)
                .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
        }
        .accessibilityLabel("定时关闭")
    }

    private var topRow: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
            }
            .accessibilityLabel("返回")
            Spacer()
            sleepTimerMenu
            .onChange(of: lyricsOn) { on in
                LyricsSettings.enabled = on
                AppLog.info("歌词", "歌词开关=\(on)（播放器与舞台共用）")
                bridge.pushInit(force: true)
            }
            .onChange(of: lyricSource) { raw in
                LyricsSettings.sourceRaw = raw
                AppLog.info("歌词", "歌词来源切换=\(raw)，重拉当前歌")
                engine.reloadLyrics()
            }
            Button { showStagePage = true } label: {
                Image(systemName: "tshirt.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(albumColor)
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
            }
            .accessibilityLabel("打开舞台页")
        }
    }

    // MARK: - 两行歌词：当前专辑色逐字，下一行灰

    /// 当前行逐字高亮：已唱字专辑色、未唱字白 45%；无逐字数据
    /// 整行专辑色。翻译行有才显示在当前行下。
    private func highlightedLine(_ line: LyricLine, size: CGFloat) -> Text {
        guard LyricsSettings.wordEnabled, !line.words.isEmpty else {
            return Text(line.text)
                .font(.custom("Kun2017-Regular", size: size))
                .foregroundColor(albumColor)
        }
        var out = Text("")
        for w in line.words {
            let sung = engine.displayTime >= w.start
            out = out + Text(w.text)
                .font(.custom("Kun2017-Regular", size: size))
                .foregroundColor(sung ? albumColor : Color.white.opacity(0.45))
        }
        return out
    }

    /// 歌词展开态生效中（展开且歌词开着）。
    private var lyricsExpandedOn: Bool { lyricsExpanded && lyricsOn }

    /// 展开态置顶歌名歌手（用户参考图）：居中，样式字号与
    /// 底部歌名歌手一致，只换位置；歌手仍可点进主页。
    private var expandedLyricHeader: some View {
        VStack(spacing: 2) {
            Text(track?.title ?? "未在播放")
                .font(.custom("Kun2017-Regular", size: 22))
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.5)
                .multilineTextAlignment(.center)
            Button { if track != nil { showArtist = true } } label: {
                Text(track?.artist.isEmpty == false ? track!.artist : "—")
                    .font(.custom("Kun2017-Regular", size: 20))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("歌手主页")
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 10)
    }

    /// 展开态下方收回小箭头（用户参考图）。
    private var collapseChevron: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.3)) { lyricsExpanded = false }
            AppLog.info("歌词", "歌词位置 收回两行态（箭头）")
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(Color.white.opacity(0.8))
                .frame(width: 64, height: 32)
                .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
        }
        .accessibilityLabel("收回歌词")
    }

    /// 歌词显示（用户截图规格）：平时居中两行——当前行逐字
    /// 高亮大字、下一行灰白小字；点歌词展开多行版——居中
    /// 多行，当前行逐字高亮（专辑色），上下行灰白按距离渐隐，
    /// 编曲/制作人等 credits 行就在歌词流里随行滚动；再点收回。
    private func lyricBlock(compact: Bool, screenHeight: CGFloat,
                            areaTop: CGFloat) -> some View {
        let current = engine.lyrics.isEmpty ? -1
            : min(max(engine.displayLyricIndex, 0), engine.lyrics.count - 1)
        return Group {
            if !lyricsOn {
                Color.clear.frame(height: compact ? 44 : 64)
            } else if current >= 0 {
                if lyricsExpanded {
                    // 展开态（用户参考图）：多行居中渐隐，行数/行距
                    // 随歌词区高度自适应，当前行锚在屏高约 38% 处
                    // 不跳；iPad 字号不撑大，宽度封顶居中。
                    GeometryReader { area in
                        let rows = expandedRowCount(areaHeight: area.size.height)
                        let pitch = min(64, area.size.height / CGFloat(rows))
                        let small = area.size.height < 260
                        let rowH: CGFloat = small ? 28 : 34
                        let totalH = CGFloat(rows) * rowH
                            + CGFloat(rows - 1) * max(4, pitch - rowH)
                        let anchorPad = min(160, max(0,
                            screenHeight * 0.38 - areaTop - pitch * 2 - rowH / 2))
                        let topPad = min(anchorPad,
                                         max(0, area.size.height - totalH))
                        VStack(spacing: max(4, pitch - rowH)) {
                            ForEach(-2..<(rows - 2), id: \.self) { slot in
                                let idx = current + slot
                                if idx >= 0 && idx < engine.lyrics.count {
                                    lyricFlowRow(idx: idx, current: current,
                                                 currentSize: small ? 23 : 27,
                                                 otherSize: small ? 19 : 23)
                                        .frame(minHeight: rowH)
                                } else {
                                    Color.clear.frame(height: rowH)
                                }
                            }
                        }
                        .padding(.top, topPad)
                        .frame(width: area.size.width,
                               height: area.size.height, alignment: .top)
                    }
                    .frame(maxWidth: 680, minHeight: 160, maxHeight: .infinity)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            lyricsExpanded.toggle()
                        }
                        AppLog.info("歌词", "歌词位置 展开=\(lyricsExpanded) 屏高=\(Int(screenHeight))")
                    }
                    .accessibilityLabel("歌词多行，点按收回两行")
                    .accessibilityAddTraits(.isButton)
                } else {
                VStack(spacing: 10) {
                    Group {
                        highlightedLine(engine.lyrics[current],
                                        size: compact ? 25 : 30)
                            .multilineTextAlignment(.center)
                            .lineLimit(2).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity)
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                        if LyricsSettings.translationEnabled,
                           !engine.lyrics[current].translation.isEmpty {
                            Text(engine.lyrics[current].translation)
                                .font(.custom("Kun2017-Regular", size: 15))
                                .foregroundStyle(Color.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                                .lineLimit(1).minimumScaleFactor(0.55)
                        }
                        Text(current + 1 < engine.lyrics.count
                             ? engine.lyrics[current + 1].text : " ")
                            .font(.custom("Kun2017-Regular", size: compact ? 18 : 22))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .lineLimit(2).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity)
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                    }
                }
                // 两行态（用户参考图）：歌词块底边锚定歌名上方，
                // 内容贴块底，与歌名留 28pt 间距；当前行约屏高
                // 53–55%、下一行紧随其下，全部机型相对位置一致。
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 110, alignment: .bottom)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        lyricsExpanded.toggle()
                    }
                    AppLog.info("歌词", "歌词位置 展开=\(lyricsExpanded) 屏高=\(Int(screenHeight))")
                }
                .accessibilityLabel("歌词两行，点按展开多行")
                .accessibilityAddTraits(.isButton)
                }
            } else {
                Text("暂无歌词")
                    .font(.custom("Kun2017-Regular", size: compact ? 19 : 22))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .frame(minHeight: 110, alignment: .bottom)
            }
        }
    }

    /// 展开版可见行数：按歌词区高度自适应（目标行距约 58pt，
    /// 5–9 行），当前行恒在第 3 槽，credits 行同在流里。
    private func expandedRowCount(areaHeight: CGFloat) -> Int {
        min(9, max(5, Int((areaHeight / 58).rounded())))
    }

    @ViewBuilder
    private func lyricFlowRow(idx: Int, current: Int,
                              currentSize: CGFloat, otherSize: CGFloat) -> some View {
        let distance = abs(idx - current)
        if idx == current {
            VStack(spacing: 6) {
                highlightedLine(engine.lyrics[idx], size: currentSize)
                    .multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
                    .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                if LyricsSettings.translationEnabled,
                   !engine.lyrics[idx].translation.isEmpty {
                    Text(engine.lyrics[idx].translation)
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(1).minimumScaleFactor(0.55)
                }
            }
        } else {
            Text(engine.lyrics[idx].text)
                .font(.custom("Kun2017-Regular", size: otherSize))
                .foregroundStyle(Color.white.opacity(
                    distance == 1 ? 0.72 : distance == 2 ? 0.5 : distance == 3 ? 0.36 : 0.24))
                .blur(radius: distance >= 3 ? 0.8 : 0)
                .multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
                .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
        }
    }

    // MARK: - 下半：歌名紧挨歌手、下载喜欢评论、进度、控制

    private func bottomBlock(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 16) {
            // 展开态歌名歌手已置顶居中，底部不再重复（只出现
            // 一次），歌词区因此变高；按钮/进度/控制原位不动。
            if !lyricsExpandedOn {
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.title ?? "未在播放")
                    .font(.custom("Kun2017-Regular", size: compact ? 24 : 22))
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.5)
                Button { if track != nil { showArtist = true } } label: {
                    Text(track?.artist.isEmpty == false ? track!.artist : "—")
                        .font(.custom("Kun2017-Regular", size: compact ? 15 : 20))
                        .foregroundStyle(Color.white.opacity(0.85))
                        .lineLimit(1).minimumScaleFactor(0.5)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("歌手主页")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = engine.errorMessage {
                Button { engine.retry() } label: {
                    Text(error)
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.red).lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let likeError {
                Text(likeError)
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.red).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            actionRow
            progressBlock
            controlRow(compact: compact)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 0) {
            Button {
                if downloadState == 2 {
                    showDownloadMenu = true
                    return
                }
                guard downloadState == 0 else { return }
                if track?.platform == .apple {
                    // DRM 整首不能下载，如实说明，不假装下载中。
                    likeError = "Apple Music 整首是 DRM，不能下载"
                    AppLog.warn("下载", "Apple Music DRM 不能下载")
                } else {
                    // 全音质下载：先选档（默认最高可得），选完立即下。
                    showDownloadQuality = true
                }
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: downloadState == 2 ? "checkmark.circle"
                          : downloadState == 1 ? "arrow.down.circle"
                          : "arrow.down.to.line")
                        .font(.system(size: 23, weight: .light))
                    Text(downloadState == 2 ? "已下载" : "下载").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel(downloadState == 2 ? "已下载，点按导出" : "下载")
            .disabled(track == nil)
            Button { toggleLike() } label: {
                VStack(spacing: 5) {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 24, weight: .light))
                    Text("喜欢").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(liked ? Color(red: 1, green: 0.45, blue: 0.42)
                                       : .white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            .disabled(track == nil)
            Button { showComments = true } label: {
                VStack(spacing: 5) {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 23, weight: .light))
                    Text("评论").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel("评论")
            .disabled(track == nil)
            Button { showQuality = true } label: {
                VStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.system(size: 20, weight: .light))
                    Text(engine.streamQuality ?? "音质").font(.custom("Kun2017-Regular", size: 13)).lineLimit(1).minimumScaleFactor(0.7)
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 40)
            }
            .accessibilityLabel("音质选择")
        }
    }

    /// 音质面板（用户定：播放器“更多”改音质选择）：7 档一列，
    /// 顶部显示当前实际档（streamQuality，不拿所选档冒充），
    /// 点一档即存档并重取当前歌保进度；“加入歌单”保留在面板里。
    private var qualitySheet: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("当前实际档")
                        Spacer()
                        Text(engine.streamQuality?.isEmpty == false
                             ? engine.streamQuality! : "未知")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("所选档")
                        Spacer()
                        Text(audioQuality.displayName)
                            .foregroundStyle(.secondary)
                    }
                }
                if track?.platform == .dj {
                    // DJ 独立音质：只标准/超高HQ 两档，不跟其他平台共用。
                    Section("DJ音质") {
                        ForEach([false, true], id: \.self) { hq in
                            Button {
                                guard hq != DJClient.qualityHQ else { return }
                                DJClient.qualityHQ = hq
                                AppLog.info("DJ串烧", "音质切换 \(hq ? "超高HQ" : "标准")")
                                engine.reloadCurrentForQualityChange()
                            } label: {
                                HStack {
                                    Text(hq ? "超高HQ" : "标准").foregroundStyle(.primary)
                                    Spacer()
                                    if hq == DJClient.qualityHQ {
                                        Image(systemName: "checkmark").foregroundStyle(.blue)
                                    }
                                }.contentShape(Rectangle())
                            }
                        }
                    }
                }
                if track?.platform != .dj {
                Section("选择音质") {
                    ForEach(AudioQuality.allCases) { q in
                        Button {
                            guard q != audioQuality else { return }
                            audioQuality = q
                            AudioQuality.select(q, source: "播放器音质面板")
                            engine.reloadCurrentForQualityChange()
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(q.displayName)
                                        .foregroundStyle(.primary)
                                    Text(q.detail)
                                        .font(.custom("Kun2017-Regular", size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if q == audioQuality {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.blue)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
                }
                Section("歌词") {
                    Toggle("歌词显示", isOn: $lyricsOn)
                    Picker("歌词来源", selection: $lyricSource) {
                        Text("跟随当前平台").tag("follow")
                        ForEach(Platform.contentPlatforms) { pf in
                            Text(pf.displayName).tag(pf.rawValue)
                        }
                    }
                }
                Section {
                    Button {
                        pendingAddToPlaylist = true
                        showQuality = false
                    } label: {
                        Label("加入歌单", systemImage: "text.badge.plus")
                    }
                    .disabled(track == nil)
                }
            }
            .navigationTitle("音质")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    @State private var likeError: String?

    private func toggleLike() {
        guard let track else { return }
        var ids = likedIDs.split(separator: ",").map(String.init)
        let nowLiked: Bool
        if let i = ids.firstIndex(of: track.id) { ids.remove(at: i); nowLiked = false }
        else { ids.append(track.id); nowLiked = true }
        likedIDs = ids.joined(separator: ",")
        likeError = nil
        // 同步到平台「我喜欢」歌单；失败回滚并显示原因，不假装加上。
        Task { @MainActor in
            do {
                try await platforms.setLiked(track: track, liked: nowLiked)
                AppLog.info("喜欢", "\(track.platform.displayName) 同步成功 liked=\(nowLiked)")
            } catch {
                var cur = likedIDs.split(separator: ",").map(String.init)
                if nowLiked { cur.removeAll { $0 == track.id } }
                else if !cur.contains(track.id) { cur.append(track.id) }
                likedIDs = cur.joined(separator: ",")
                likeError = error.localizedDescription
                AppLog.warn("喜欢", "\(track.platform.displayName) 同步失败：\(error.localizedDescription)")
            }
        }
    }

    private var progressBlock: some View {
        VStack(spacing: 2) {
            SlimSlider(value: Binding(get: { sliderValue },
                                      set: { scrubValue = $0; engine.scrubPreviewTime = $0 }),
                       range: 0...max(engine.effectiveDuration, 1), tint: albumColor,
                       onEditingChanged: { editing in
                           isScrubbing = editing
                           if editing { scrubValue = engine.currentTime }
                           else { engine.seek(to: scrubValue) }
                       })
                .disabled(engine.effectiveDuration <= 0)
                .accessibilityLabel("播放进度")
            HStack(spacing: 8) {
                Text(formatTime(sliderValue))
                    .frame(width: 52, alignment: .leading)
                Spacer()
                if !routeName.isEmpty {
                    HStack(spacing: 4) {
                        if routeIsBluetooth { BluetoothGlyph() }
                        Text(routeName).lineLimit(1)
                    }
                }
                Spacer()
                Text(formatTime(engine.effectiveDuration))
                    .frame(width: 52, alignment: .trailing)
            }
            .font(.custom("Kun2017-Regular", size: 13))
            .foregroundStyle(Color.white.opacity(0.65))
            .monospacedDigit()
        }
    }

    private func controlRow(compact: Bool) -> some View {
        HStack(spacing: 0) {
            Button { cycleMode() } label: {
                VStack(spacing: 5) {
                    Image(systemName: engine.isShuffled ? "shuffle"
                          : engine.repeatMode.iconName)
                        .font(.system(size: 21, weight: .light))
                    Text(engine.isShuffled ? "随机"
                         : engine.repeatMode == .one ? "单曲" : "循环")
                        .font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 56)
            }
            .accessibilityLabel("播放模式")
            Button { engine.previous() } label: {
                VStack(spacing: 5) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 24))
                    Text("上一首").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
            }
            .accessibilityLabel("上一首").disabled(track == nil)
            Button { engine.toggle() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.black)
                    .offset(x: engine.isPlaying ? 0 : 3)
                    .frame(width: 76, height: 76)
                    .background(Circle().fill(Color.white))
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
            }
            .frame(maxWidth: .infinity)
            .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
            .disabled(track == nil)
            Button { engine.next() } label: {
                VStack(spacing: 5) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 24))
                    Text("下一首").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
            }
            .accessibilityLabel("下一首").disabled(track == nil)
            Button { showQueue.toggle() } label: {
                VStack(spacing: 5) {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 21, weight: .light))
                    Text("播放列表").font(.custom("Kun2017-Regular", size: 13))
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, minHeight: 56)
            }
            .accessibilityLabel("播放队列")
        }
    }

    // MARK: - 横屏：左封面，右歌名歌手词曲进度控制（无会员条无假按钮）

    /// 横屏顶栏：左返回，右上最右边只留皮肤（舞台）图标。
    private var landscapeTopRow: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(albumColor)
                    .frame(width: 44, height: 44, alignment: .leading)
            }
            .accessibilityLabel("返回")
            Spacer()
            sleepTimerMenu
            .onChange(of: lyricsOn) { on in
                LyricsSettings.enabled = on
                AppLog.info("歌词", "歌词开关=\(on)（播放器与舞台共用）")
                bridge.pushInit(force: true)
            }
            .onChange(of: lyricSource) { raw in
                LyricsSettings.sourceRaw = raw
                AppLog.info("歌词", "歌词来源切换=\(raw)，重拉当前歌")
                engine.reloadLyrics()
            }
            Button { showStagePage = true } label: {
                Image(systemName: "tshirt.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(albumColor)
                    .frame(width: 44, height: 44, alignment: .trailing)
            }
            .accessibilityLabel("打开舞台页")
        }
    }

    private func landscapeLayout(width: CGFloat, height: CGFloat, inset: EdgeInsets) -> some View {
        let cover = min((height - inset.top - inset.bottom) * 0.78, width * 0.36)
        return ZStack {
            fillBackground(width: width, height: height)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                landscapeTopRow
                HStack(alignment: .center, spacing: 36) {
                    Group {
                        if let url = track?.coverURL {
                            AsyncImage(url: url) { phase in
                                if case .success(let image) = phase {
                                    image.resizable().scaledToFill()
                                } else { Color.white.opacity(0.08) }
                            }
                        } else { Color.white.opacity(0.08) }
                    }
                    .frame(width: cover, height: cover)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(track.map { "\($0.title) - \($0.artist)" } ?? "未在播放")
                            .font(.custom("Kun2017-Regular", size: 25))
                            .foregroundStyle(albumColor)
                            .lineLimit(1).minimumScaleFactor(0.5)
                        Button { if track != nil { showArtist = true } } label: {
                            Text("演唱：\(track?.artist.isEmpty == false ? track!.artist : "—")")
                                .font(.custom("Kun2017-Regular", size: 21))
                                .foregroundStyle(Color.white.opacity(0.75))
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("歌手主页")
                        if !lyricsExpandedOn, let lyricist = credit(prefixes: ["作词", "词"]) {
                            Text("作词：\(lyricist)")
                                .font(.custom("Kun2017-Regular", size: 19))
                                .foregroundStyle(Color.white.opacity(0.6))
                                .lineLimit(1)
                        }
                        if !lyricsExpandedOn, let composer = credit(prefixes: ["作曲", "曲"]) {
                            Text("作曲：\(composer)")
                                .font(.custom("Kun2017-Regular", size: 19))
                                .foregroundStyle(Color.white.opacity(0.45))
                                .lineLimit(1)
                        }
                        landscapeLyrics(height: height)
                        if let error = engine.errorMessage {
                            Button { engine.retry() } label: {
                                Text(error).font(.custom("Kun2017-Regular", size: 13))
                                    .foregroundStyle(.red).lineLimit(2)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        SlimSlider(value: Binding(get: { sliderValue },
                                                  set: { scrubValue = $0; engine.scrubPreviewTime = $0 }),
                                           range: 0...max(engine.effectiveDuration, 1), tint: albumColor,
                                           onEditingChanged: { editing in
                                               isScrubbing = editing
                                               if editing { scrubValue = engine.currentTime }
                                               else { engine.seek(to: scrubValue) }
                                           })
                                    .disabled(engine.effectiveDuration <= 0)
                                    .accessibilityLabel("播放进度")
                                    .padding(.top, 6)
                        landscapeControls
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.leading, 36 + inset.leading)
            .padding(.trailing, 36 + inset.trailing)
            .padding(.top, 10 + inset.top)
            .padding(.bottom, 16 + inset.bottom)
        }
    }

    /// 横屏歌词同规格：平时居中两行，点开多行渐隐；展开行数
    /// 随屏高自适应（矮屏 5 行、iPad 高屏 7–9 行），下方箭头收回。
    private func landscapeLyrics(height: CGFloat) -> some View {
        let current = engine.lyrics.isEmpty ? -1
            : min(max(engine.displayLyricIndex, 0), engine.lyrics.count - 1)
        return Group {
            if !lyricsOn {
                Color.clear.frame(height: 52)
            } else if current >= 0 {
                VStack(spacing: lyricsExpanded ? (height >= 700 ? 14 : 6) : 6) {
                    if lyricsExpanded {
                        let rows = height >= 1000 ? 9 : height >= 700 ? 7 : 5
                        ForEach(-2..<(rows - 2), id: \.self) { slot in
                            let idx = current + slot
                            if idx >= 0 && idx < engine.lyrics.count {
                                lyricFlowRow(idx: idx, current: current,
                                             currentSize: height >= 700 ? 27 : 23,
                                             otherSize: height >= 700 ? 23 : 19)
                            } else {
                                Color.clear.frame(height: height >= 700 ? 34 : 28)
                            }
                        }
                        collapseChevron
                    } else {
                        highlightedLine(engine.lyrics[current], size: 26)
                            .multilineTextAlignment(.center)
                            .lineLimit(2).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity)
                        Text(current + 1 < engine.lyrics.count
                             ? engine.lyrics[current + 1].text : " ")
                            .font(.custom("Kun2017-Regular", size: 19))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        lyricsExpanded.toggle()
                    }
                    AppLog.info("歌词", "歌词位置 横屏展开=\(lyricsExpanded) 屏高=\(Int(height))")
                }
            } else {
                Text("暂无歌词")
                    .font(.custom("Kun2017-Regular", size: 20))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.top, 4)
    }

    /// 词曲只从歌词真实署名行取（全行扫描，兼容同行作词/作曲、
    /// 全角空格），没有就不显示，不编。
    private func credit(prefixes: [String]) -> String? {
        for line in engine.lyrics {
            let text = line.text.replacingOccurrences(of: "\u{3000}", with: " ")
            for prefix in prefixes {
                for sep in ["：", ":"] {
                    guard let r = text.range(of: prefix + sep) else { continue }
                    var name = String(text[r.upperBound...])
                    for stop in ["作词", "作曲", "编曲", "制作", "演唱", "词：", "曲："] {
                        if let sr = name.range(of: stop) {
                            name = String(name[..<sr.lowerBound])
                        }
                    }
                    name = name.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { return name }
                }
            }
        }
        return nil
    }

    private var landscapeControls: some View {
        HStack(spacing: 0) {
            Button { toggleLike() } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(liked ? Color(red: 1, green: 0.45, blue: 0.42)
                                           : albumColor)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
            .disabled(track == nil)
            Button { engine.previous() } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 26)).foregroundStyle(albumColor)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel("上一首").disabled(track == nil)
            Button { engine.toggle() } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 32)).foregroundStyle(albumColor)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel(engine.isPlaying ? "暂停" : "播放")
            .disabled(track == nil)
            Button { engine.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 26)).foregroundStyle(albumColor)
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel("下一首").disabled(track == nil)
            Button { showQuality = true } label: {
                VStack(spacing: 3) {
                    Image(systemName: "waveform")
                        .font(.system(size: 22, weight: .light))
                    Text(engine.streamQuality ?? "音质").font(.custom("Kun2017-Regular", size: 12)).lineLimit(1).minimumScaleFactor(0.7)
                }
                .foregroundStyle(albumColor)
                .frame(maxWidth: .infinity, minHeight: 48)
            }
            .accessibilityLabel("音质选择")
        }
    }

    private func cycleMode() {
        if engine.isShuffled {
            engine.setShuffled(false)
            if engine.repeatMode == .one {
                engine.cycleRepeatMode(); engine.cycleRepeatMode()
            } else if engine.repeatMode == .off {
                engine.cycleRepeatMode()
            }
        } else if engine.repeatMode == .one {
            engine.setShuffled(true)
        } else {
            engine.cycleRepeatMode()
        }
    }

    // MARK: - 专辑色 / 输出设备

    private func loadAlbumColor() {
        guard let url = track?.coverURL else { return }
        let trackID = track?.id
        Task.detached(priority: .utility) {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data),
                  let ci = CIImage(image: image) else { return }
            let filter = CIFilter(name: "CIAreaAverage",
                                  parameters: [kCIInputImageKey: ci,
                                               kCIInputExtentKey: CIVector(cgRect: ci.extent)])
            guard let out = filter?.outputImage else { return }
            var pixel = [UInt8](repeating: 0, count: 4)
            CIContext().render(out, toBitmap: &pixel, rowBytes: 4,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                               format: .RGBA8, colorSpace: nil)
            var r = Double(pixel[0]) / 255, g = Double(pixel[1]) / 255
            var b = Double(pixel[2]) / 255
            // 提亮保可读：太暗的专辑色往亮里拉，色相不动。
            let peak = max(r, g, b)
            if peak > 0.01 && peak < 0.75 {
                let k = 0.85 / peak
                r = min(1, r * k); g = min(1, g * k); b = min(1, b * k)
            }
            await MainActor.run {
                if track?.id == trackID {
                    albumColor = Color(red: r, green: g, blue: b)
                }
            }
        }
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let port = outputs.first else { routeName = ""; return }
        routeName = port.portName
        routeIsBluetooth = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
            .contains(port.portType)
    }

    private var sliderValue: Double {
        isScrubbing ? scrubValue : engine.currentTime
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 细滑块

private struct SlimSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var tint: Color = .white
    var onEditingChanged: ((Bool) -> Void)? = nil
    @State private var dragging = false
    /// 拖动中滑块位置以手指为准（本地状态），不依赖父视图
    /// 状态回流，手指到哪滑块/时间立刻到哪。
    @State private var dragFraction: Double?

    private var fraction: Double {
        if let dragFraction { return dragFraction }
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return min(1, max(0, (value - range.lowerBound) / span))
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let knob: CGFloat = 11
            let x = knob / 2 + (width - knob) * CGFloat(fraction)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.28)).frame(height: 2)
                Capsule().fill(tint).frame(width: max(2, x), height: 2)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .offset(x: x - knob / 2)
            }
            // 视觉细条不变，触摸区加高到 36：26 高太难抓，
            // 手指稍偏就落到歌词/按钮上，表现为拖不动。
            .frame(width: width, height: 36)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { gesture in
                        if !dragging {
                            dragging = true
                            onEditingChanged?(true)
                        }
                        let f = min(1, max(0, gesture.location.x / max(width, 1)))
                        dragFraction = f
                        value = range.lowerBound
                            + f * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { gesture in
                        // 松手按落点定值再 seek，不靠中间状态竞态。
                        let f = min(1, max(0, gesture.location.x / max(width, 1)))
                        value = range.lowerBound
                            + f * (range.upperBound - range.lowerBound)
                        dragging = false
                        dragFraction = nil
                        onEditingChanged?(false)
                    }
            )
        }
        .frame(height: 36)
    }
}

/// 蓝牙符号（SF Symbols 无此图标，自绘酷狗同款笔画）。
private struct BluetoothGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.30, y: h * 0.22))
            path.addLine(to: CGPoint(x: w * 0.72, y: h * 0.38))
            path.addLine(to: CGPoint(x: w * 0.42, y: h * 0.50))
            path.addLine(to: CGPoint(x: w * 0.72, y: h * 0.62))
            path.addLine(to: CGPoint(x: w * 0.30, y: h * 0.78))
            path.addLine(to: CGPoint(x: w * 0.30, y: h * 0.22))
            path.move(to: CGPoint(x: w * 0.30, y: h * 0.50))
            path.addLine(to: CGPoint(x: w * 0.42, y: h * 0.50))
            ctx.stroke(path, with: .color(.white.opacity(0.65)), lineWidth: 1.4)
        }
        .frame(width: 11, height: 15)
    }
}

// MARK: - 评论页（五平台逐个接官方接口；没有的如实显示原因）

private struct CommentsSheet: View {
    let track: Track?
    let platforms: PlatformRegistry
    @State private var comments: [SongComment] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var page = 0
    @State private var hasMore = true
    @State private var loadingMore = false
    @State private var draft = ""
    @State private var posting = false
    @State private var postError: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 4) {
                Text("评论").font(.custom("Kun2017-Regular", size: 18))
                if let track {
                    Text("\(track.title) · \(track.platform.displayName)")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 14)
            Divider()
            if loading {
                Spacer(); ProgressView(); Spacer()
            } else if let errorText {
                Spacer()
                Text(errorText)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                if track?.platform == .qishui, errorText.contains("需网页登录") {
                    QishuiWebLoginPrompt(message: "补全网页登录后会自动重新加载评论") {
                        Task { await load() }
                    }
                }
                Spacer()
            } else if comments.isEmpty {
                Spacer()
                Text("暂无评论").font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                List(comments) { c in
                    HStack(alignment: .top, spacing: 10) {
                        AsyncImage(url: c.avatarURL) { phase in
                            if case .success(let image) = phase {
                                image.resizable().scaledToFill()
                            } else { Color.secondary.opacity(0.2) }
                        }
                        .frame(width: 36, height: 36)
                        .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(c.nickname.isEmpty ? "匿名" : c.nickname)
                                    .font(.custom("Kun2017-Regular", size: 14))
                                    .foregroundStyle(.secondary).lineLimit(1)
                                if c.hot {
                                    Text("热评")
                                        .font(.custom("Kun2017-Regular", size: 11))
                                        .foregroundStyle(.red)
                                }
                                Spacer()
                                if c.likedCount > 0 {
                                    Label("\(c.likedCount)", systemImage: "heart")
                                        .font(.custom("Kun2017-Regular", size: 12))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(c.content)
                                .font(.custom("Kun2017-Regular", size: 15))
                            if c.time > 0 {
                                Text(Date(timeIntervalSince1970: c.time)
                                    .formatted(date: .abbreviated, time: .omitted))
                                    .font(.custom("Kun2017-Regular", size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .onAppear {
                        if c.id == comments.last?.id { Task { await loadMore() } }
                    }
                }
                .listStyle(.plain)
            }
            if let postError {
                Text(postError)
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if track?.platform == .qishui, postError.contains("需网页登录") {
                    QishuiWebLoginPrompt(message: "补全网页登录后会自动重试发送这条评论") {
                        Task { await post() }
                    }
                }
            }
            Divider()
            HStack(spacing: 10) {
                TextField("写评论…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 18)
                        .fill(Color.secondary.opacity(0.12)))
                Button { Task { await post() } } label: {
                    if posting { ProgressView() }
                    else { Text("发送").font(.custom("Kun2017-Regular", size: 15)) }
                }
                .disabled(posting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .task { await load() }
    }

    private func load() async {
        guard let track else { loading = false; errorText = "未在播放"; return }
        page = 0; hasMore = true
        do {
            comments = try await platforms.comments(for: track, page: 0)
            errorText = nil
            hasMore = comments.count >= 20
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }

    private func loadMore() async {
        guard let track, hasMore, !loadingMore, !loading else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let next = try await platforms.comments(for: track, page: page + 1)
            page += 1
            var seen = Set(comments.map { $0.id + $0.content })
            let fresh = next.filter { seen.insert($0.id + $0.content).inserted }
            comments += fresh
            hasMore = !next.isEmpty && !fresh.isEmpty
        } catch {
            hasMore = false
            AppLog.warn("评论", "加载更多失败：\(error.localizedDescription)")
        }
    }

    private func post() async {
        guard let track else { return }
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        posting = true; postError = nil
        defer { posting = false }
        do {
            try await platforms.postComment(for: track, content: content)
            draft = ""
            // 发出后刷新第一页，新评论在最前能看到。
            page = 0; hasMore = true
            if let fresh = try? await platforms.comments(for: track, page: 0),
               !fresh.isEmpty {
                comments = fresh
            }
        } catch {
            postError = error.localizedDescription
        }
    }
}


/// 歌手主页（全平台）：点播放器歌手名打开。写真头图 + 歌手名 +
/// 平台名，下热门歌曲走该平台官方搜索（按歌手名搜、只留歌手
/// 字段含该名的歌），点歌整列作队列播放。没有歌手写真用封面，
/// 搜不到如实显示，不编数据。
private struct ArtistSheet: View {
    let track: Track
    let photoURL: URL?
    let platforms: PlatformRegistry
    let engine: PlaybackStore
    @Environment(\.dismiss) private var dismiss
    @State private var songs: [Track] = []
    @State private var loading = true

    private var artistName: String {
        let raw = track.artist
        for sep in [" / ", "/", "、", " & ", "，", ","] {
            if let first = raw.components(separatedBy: sep).first,
               !first.trimmingCharacters(in: .whitespaces).isEmpty, raw.contains(sep) {
                return first.trimmingCharacters(in: .whitespaces)
            }
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Group {
                            if let url = photoURL ?? track.coverURL {
                                AsyncImage(url: url) { phase in
                                    if case .success(let image) = phase {
                                        image.resizable().scaledToFill()
                                    } else { Color.white.opacity(0.08) }
                                }
                            } else { Color.white.opacity(0.08) }
                        }
                        .frame(width: 72, height: 72)
                        .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(artistName)
                                .font(.custom("Kun2017-Regular", size: 24))
                            Text(track.platform.displayName)
                                .font(.custom("Kun2017-Regular", size: 14))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("热门歌曲") {
                    if loading {
                        HStack { ProgressView(); Text("加载中…") }
                    } else if songs.isEmpty {
                        Text("该平台没搜到这位歌手的歌曲")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(songs) { song in
                            Button {
                                engine.play(song, queue: songs)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Group {
                                        if let url = song.coverURL {
                                            AsyncImage(url: url) { phase in
                                                if case .success(let image) = phase {
                                                    image.resizable().scaledToFill()
                                                } else { Color.white.opacity(0.08) }
                                            }
                                        } else { Color.white.opacity(0.08) }
                                    }
                                    .frame(width: 46, height: 46)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(song.title).lineLimit(1)
                                        Text(song.artist)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if song.id == engine.currentTrack?.id {
                                        Image(systemName: "waveform")
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("歌手主页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                let name = artistName
                let found = await platforms.search(name, platform: track.platform)
                songs = found.filter { $0.artist.contains(name) }
                if songs.isEmpty { songs = found }
                loading = false
                AppLog.info("歌手主页", "\(track.platform.displayName) 《\(name)》 热门歌曲 \(songs.count) 首")
            }
        }
    }
}
