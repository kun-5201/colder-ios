import CarPlay
import UIKit

/// CarPlay 音频界面（v1.0.6，用户 2026-12-12 定：像酷狗那样）。
///
/// - 入口由 Info.plist 的 UIApplicationSceneManifest 声明
///   （CPTemplateApplicationSceneSessionRoleApplication → 本类），
///   能力靠 entitlements 里的 com.apple.developer.carplay-audio。
///   该权限是 Apple 按 App ID 单独授权的受限权限：全能签重签的包
///   能否过系统校验、车机上是否出现 colder 图标，真机实测才知，
///   代码层只把模板界面做完整，不声称一定能用。
/// - 数据/播放全部复用现有 ColderState（平台推荐/歌单/歌单歌曲）
///   与 PlaybackStore（取链官方→云盘→落雪、队列、切歌），不另写
///   一套取链。正在播放页用系统 CPNowPlayingTemplate，歌名/封面/
///   进度来自 NowPlayingCoordinator 写的 MPNowPlayingInfoCenter，
///   上下首/播放暂停走 MPRemoteCommandCenter（锁屏同一套）。
/// - 列表按 CarPlay 模板规范：CPListTemplate + 分区，行数封顶
///   （推荐 50、歌单 30、歌单歌曲 100），封面异步补图不阻塞列表。
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private let state = ColderState.shared

    /// 六个平台（落雪是自定义音源不是平台，不进 CarPlay 列表）。
    private static let platforms: [Platform] = [.netease, .qq, .kugou, .kugouLite, .qishui, .bodian, .apple]

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        self.interfaceController = interfaceController
        AppLog.info("CarPlay", "车机已连接，设置根模板")
        configureNowPlaying()
        interfaceController.setRootTemplate(makeRootTemplate(), animated: true, completion: nil)
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController
    ) {
        AppLog.info("CarPlay", "车机已断开")
        self.interfaceController = nil
    }

    // MARK: - 根模板：选平台 + 正在播放

    private func makeRootTemplate() -> CPListTemplate {
        let platformItems = Self.platforms.map { platform -> CPListItem in
            let item = CPListItem(text: platform.displayName, detailText: "推荐 · 歌单")
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.pushPlatform(platform)
                    completion()
                }
            }
            return item
        }
        let nowPlayingItem = CPListItem(text: "正在播放", detailText: nil)
        nowPlayingItem.accessoryType = .disclosureIndicator
        nowPlayingItem.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.pushNowPlaying()
                completion()
            }
        }
        let template = CPListTemplate(title: "colder", sections: [
            CPListSection(items: platformItems, header: "平台", sectionIndexTitle: nil),
            CPListSection(items: [nowPlayingItem], header: "播放", sectionIndexTitle: nil),
        ])
        template.emptyViewTitleVariants = ["暂无内容"]
        template.emptyViewSubtitleVariants = ["请在手机上打开 colder 后重试"]
        return template
    }

    // MARK: - 平台页：推荐歌曲 / 推荐歌单 / 我的歌单

    private func pushPlatform(_ platform: Platform) {
        guard let interfaceController else { return }
        let loading = CPListItem(text: "加载中…", detailText: nil)
        let template = CPListTemplate(title: platform.displayName, sections: [
            CPListSection(items: [loading]),
        ])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
        AppLog.info("CarPlay", "打开平台页 \(platform.displayName)")
        Task { @MainActor in
            async let recommendTask = state.platforms.recommend(for: platform)
            async let playlistsTask = state.platforms.recommendedPlaylists(for: platform)
            async let mineTask = state.platforms.myPlaylists(for: platform)
            let (tracks, playlists, mine) = await (recommendTask, playlistsTask, mineTask)
            AppLog.info("CarPlay", "\(platform.displayName) 推荐 \(tracks.count) 首、推荐歌单 \(playlists.count) 个、我的歌单 \(mine.count) 个")
            var sections: [CPListSection] = []
            if !tracks.isEmpty {
                sections.append(CPListSection(
                    items: Array(tracks.prefix(50)).map { trackItem($0, queue: tracks) },
                    header: "推荐歌曲", sectionIndexTitle: nil))
            }
            if !playlists.isEmpty {
                sections.append(CPListSection(
                    items: Array(playlists.prefix(30)).map { playlistItem($0) },
                    header: "推荐歌单", sectionIndexTitle: nil))
            }
            if !mine.isEmpty {
                sections.append(CPListSection(
                    items: Array(mine.prefix(30)).map { playlistItem($0) },
                    header: "我的歌单", sectionIndexTitle: nil))
            }
            if sections.isEmpty {
                sections = [CPListSection(items: [
                    CPListItem(text: "暂无内容", detailText: "该平台暂未返回数据，或需先在手机上登录"),
                ])]
            }
            template.updateSections(sections)
        }
    }

    // MARK: - 歌单页：歌曲列表，点歌播放

    private func playlistItem(_ playlist: Playlist) -> CPListItem {
        let detail = playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil
        let item = CPListItem(text: playlist.name, detailText: detail)
        item.accessoryType = .disclosureIndicator
        loadImage(playlist.coverURL, into: item)
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.pushPlaylist(playlist)
                completion()
            }
        }
        return item
    }

    private func pushPlaylist(_ playlist: Playlist) {
        guard let interfaceController else { return }
        let loading = CPListItem(text: "加载中…", detailText: nil)
        let template = CPListTemplate(title: playlist.name, sections: [
            CPListSection(items: [loading]),
        ])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
        AppLog.info("CarPlay", "打开歌单《\(playlist.name)》")
        Task { @MainActor in
            let tracks = await state.playlistTracks(playlist)
            AppLog.info("CarPlay", "歌单《\(playlist.name)》\(tracks.count) 首")
            if tracks.isEmpty {
                template.updateSections([CPListSection(items: [
                    CPListItem(text: "暂无歌曲", detailText: "该歌单暂未返回歌曲"),
                ])])
            } else {
                template.updateSections([CPListSection(
                    items: Array(tracks.prefix(100)).map { trackItem($0, queue: tracks) })])
            }
        }
    }

    // MARK: - 歌曲行：点歌播放并进正在播放页

    private func trackItem(_ track: Track, queue: [Track], detail override: String? = nil) -> CPListItem {
        let detail = override ?? (track.album.isEmpty ? track.artist : "\(track.artist) · \(track.album)")
        let item = CPListItem(text: track.title, detailText: detail.isEmpty ? nil : detail)
        loadImage(track.coverURL, into: item)
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                guard let self else { completion(); return }
                AppLog.info("CarPlay", "点歌播放《\(track.title)》\(track.artist)（\(track.platform.displayName)）")
                self.state.play(track, queue: queue)
                self.pushNowPlaying()
                completion()
            }
        }
        return item
    }

    // MARK: - 正在播放（系统模板 + 队列）

    private func configureNowPlaying() {
        let template = CPNowPlayingTemplate.shared
        template.isUpNextButtonEnabled = true
        template.isAlbumArtistButtonEnabled = false
        template.add(self)
    }

    private func pushNowPlaying() {
        guard let interfaceController else { return }
        // 已在栈顶就不重复压（点歌后连点/根模板入口重复进）。
        guard interfaceController.topTemplate !== CPNowPlayingTemplate.shared else { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }

    // MARK: - 封面补图（异步，不阻塞列表；失败留空不占位假图）

    private static var imageCache: [String: UIImage] = [:]

    private func loadImage(_ url: URL?, into item: CPListItem) {
        guard let url else { return }
        let key = url.absoluteString
        if let cached = Self.imageCache[key] {
            item.setImage(cached)
            return
        }
        Task { @MainActor in
            let image = await Task.detached { () -> UIImage? in
                guard let data = try? await URLSession.shared.data(from: url).0,
                      !data.isEmpty, let raw = UIImage(data: data) else { return nil }
                // CarPlay 列表图不需要大图，缩到 120pt 方图省内存。
                let size = CGSize(width: 120, height: 120)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                return UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    raw.draw(in: CGRect(origin: .zero, size: size))
                }
            }.value
            guard let image else { return }
            if Self.imageCache.count > 200 { Self.imageCache.removeAll() }
            Self.imageCache[key] = image
            item.setImage(image)
        }
    }
}

// MARK: - 正在播放页「接下来播放」队列

extension CarPlaySceneDelegate: CPNowPlayingTemplateObserver {
    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        guard let interfaceController else { return }
        let queue = state.player.queue
        let currentId = state.player.currentTrack?.id
        let items = Array(queue.prefix(100)).map { track -> CPListItem in
            trackItem(track, queue: queue,
                      detail: track.id == currentId ? "正在播放 · \(track.artist)" : nil)
        }
        let template = CPListTemplate(title: "接下来播放", sections: [
            CPListSection(items: items.isEmpty
                ? [CPListItem(text: "队列为空", detailText: nil)]
                : items),
        ])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {}
}
