import Foundation

/// Apple Music（照以前 Lizi 的接入方式）：
/// - 整首播放不在这里取链：PlaybackStore 用 applicationMusicPlayer
///   按 store id 播（见 AppleMusicPlayer.swift）；这里的 streamURL
///   只是系统起播失败/地区无曲时的 30 秒试听回落。
/// - 数据走 api.music.apple.com catalog：开发者 token 三路
///   （用户自贴 > 缓存公开网页 token > 现抠 AMPWebPlay），带 Origin；
///   登录后带 Music-User-Token，资料库/歌词/喜欢才可用。
/// - 地区：设备店面优先，再 cn/tw/hk/us 逐个试；sid 是哪个店面的
///   就记日志，地区无曲不误报签名问题。
/// - Apple Music 没有公开评论接口，如实抛错，不编假评论；
///   DRM 整首不能当普通文件下载（PlaybackStore 下载处说明）。
final class AppleMusicAPIService: PlatformService {
    var platform: Platform { .apple }

    private var auth: AppleMusicAuth { AppleMusicAuth.shared }

    // MARK: - catalog 请求

    /// catalog GET：自贴 token 被 401/403 拒时改公开网页 token 再试一次。
    /// 最近一次 catalog 失败的真实原因（HTTP=0 时区分开发者
    /// token 拿不到/网络错误码/取消，不再只记一个 0）。
    private(set) var lastCatalogError = ""

    private func catalog(_ path: String, method: String = "GET",
                         body: Data? = nil, userTokenRequired: Bool = false,
                         allowAuthRetry: Bool = true,
                         forceWebDevToken: Bool = false)
        async -> (obj: [String: Any]?, status: Int) {
        for attempt in 0..<2 {
            let devToken = await auth.developerToken(
                skipPasted: attempt == 1 || forceWebDevToken)
            guard !devToken.isEmpty else {
                lastCatalogError = "开发者 token 拿不到（公开网页 token 现抠失败）"
                return (nil, 0)
            }
            if attempt == 1, !auth.hasPastedDevToken { return (nil, 401) }
            var headers = ["Authorization": "Bearer \(devToken)",
                           "Origin": "https://music.apple.com"]
            let userToken = auth.userToken
            if !userToken.isEmpty { headers["Music-User-Token"] = userToken }
            if userTokenRequired, userToken.isEmpty {
                lastCatalogError = "缺 Music-User-Token（未登录）"
                return (nil, 401)
            }
            if body != nil { headers["Content-Type"] = "application/json" }
            guard let url = URL(string: "https://api.music.apple.com\(path)") else {
                lastCatalogError = "请求 URL 构造失败"
                return (nil, 0)
            }
            let data: Data
            let resp: HTTPURLResponse
            do {
                (data, resp) = try await ColderHTTP.fetch(
                    url: url, headers: headers, method: method, body: body, timeout: 20)
            } catch {
                let ns = error as NSError
                // -999 cancelled 是上层任务被取消（切歌/搜索被新
                // 请求顶掉），不是网络故障：不记 warn 刷屏，调用方
                // 靠 Task.isCancelled 立刻停，不再逐店面连环重试
                // （日志里 cn/tw/hk/us 四连 cancelled 就是这么来的）。
                if ns.code == NSURLErrorCancelled || Task.isCancelled {
                    lastCatalogError = "cancelled（任务已取消）"
                    AppLog.debug("AppleMusic", "catalog 已取消 \(path.split(separator: "?").first.map(String.init) ?? path)")
                    return (nil, NSURLErrorCancelled)
                }
                lastCatalogError = "网络失败 域=\(ns.domain) 码=\(ns.code) \(error.localizedDescription)"
                AppLog.warn("AppleMusic", "catalog \(path.split(separator: "?").first.map(String.init) ?? path) \(lastCatalogError)")
                return (nil, 0)
            }
            if (resp.statusCode == 401 || resp.statusCode == 403), attempt == 0,
               allowAuthRetry, auth.hasPastedDevToken {
                AppLog.warn("AppleMusic", "自贴开发者 token 被拒 HTTP=\(resp.statusCode)，改公开网页 token 重试")
                continue
            }
            if resp.statusCode != 200 {
                lastCatalogError = "HTTP \(resp.statusCode)"
            } else {
                lastCatalogError = ""
            }
            return (ColderHTTP.jsonObject(data), resp.statusCode)
        }
        return (nil, 0)
    }

    /// 资料库写接口（新建/删除/加歌/喜欢）统一入口：必须带
    /// Music-User-Token；回 401/403 先刷新授权现取新 token 重试
    /// 一次（旧 token 过期或与当前开发者 token 不配对时靠它救），
    /// 仍被拒且有自贴开发者 token 时再换公开网页 token 配对现取
    /// 重试一次。只重试被拒的请求，不会重复建歌单/重复加歌。
    /// 注意删除歌单：Apple 官方 API 本就不支持删资料库歌单，
    /// DELETE 恒回 401（2026-12-19 真机：删除前 5 秒资料库读取
    /// 200、token 有效，删除仍 401），刷新重试是为排除 token
    /// 过期并留日志证据，仍 401 就如实提示去官方 App 删。
    private func libraryWrite(_ path: String, method: String,
                              body: Data? = nil) async -> Int {
        var (_, status) = await catalog(path, method: method, body: body,
                                        userTokenRequired: true,
                                        allowAuthRetry: false)
        guard status == 401 || status == 403 else { return status }
        AppLog.warn("AppleMusic", "写接口 \(method) \(path) HTTP=\(status)，刷新 Music-User-Token 后重试一次")
        if await auth.refreshUserToken() {
            (_, status) = await catalog(path, method: method, body: body,
                                        userTokenRequired: true,
                                        allowAuthRetry: false)
            AppLog.info("AppleMusic", "写接口刷新授权重试 \(method) \(path) HTTP=\(status)")
            guard status == 401 || status == 403 else { return status }
        }
        if auth.hasPastedDevToken {
            AppLog.warn("AppleMusic", "写接口仍 HTTP=\(status)，换公开网页开发者 token 配对刷新后重试一次")
            if await auth.refreshUserToken(skipPastedDevToken: true) {
                (_, status) = await catalog(path, method: method, body: body,
                                            userTokenRequired: true,
                                            allowAuthRetry: false,
                                            forceWebDevToken: true)
                AppLog.info("AppleMusic", "写接口网页 token 路重试 \(method) \(path) HTTP=\(status)")
            }
        }
        return status
    }

    private func storefrontsToTry() async -> [String] {
        var out: [String] = []
        for sf in [await auth.deviceStorefrontCode(), "cn", "tw", "hk", "us"] {
            if let sf, !sf.isEmpty, !out.contains(sf) { out.append(sf) }
        }
        return out
    }

    private func enc(_ s: String) -> String {
        // urlQueryAllowed 不编码 & + = ? /，歌名带这些字符会把
        // term 截断/串参数，搜索与试听 lookup 一起受影响。
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?/")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func artwork(_ attrs: [String: Any], size: Int = 600) -> URL? {
        let raw = cdStr(cdDict(attrs, "artwork"), "url")
        guard !raw.isEmpty else { return nil }
        let url = raw.replacingOccurrences(of: "{w}", with: String(size))
            .replacingOccurrences(of: "{h}", with: String(size))
            .replacingOccurrences(of: "{c}", with: "")
            .replacingOccurrences(of: "{f}", with: "jpg")
        return URL(string: url)
    }

    private func catalogTrack(_ d: [String: Any]) -> Track? {
        let attrs = cdDict(d, "attributes")
        let sid = cdStr(d, "id")
        let title = cdStr(attrs, "name")
        guard !sid.isEmpty, !title.isEmpty else { return nil }
        var t = Track(sid: sid, platform: .apple, title: title,
                      artist: cdStr(attrs, "artistName"),
                      album: cdStr(attrs, "albumName"),
                      coverURL: artwork(attrs),
                      duration: TimeInterval(cdInt(attrs, "durationInMillis")) / 1000)
        // 歌手 id（写真用）：include=artists 时 relationships 里有。
        let rel = cdDict(d, "relationships")
        if let artists = cdArr(cdDict(rel, "artists"), "data").first {
            t.extraId = cdStr(artists, "id")
        }
        return t
    }

    private func itunesTrack(_ it: [String: Any]) -> Track? {
        let sid = cdStrOrNum(it, "trackId")
        let title = cdStr(it, "trackName")
        guard !sid.isEmpty, !title.isEmpty else { return nil }
        var cover = cdStr(it, "artworkUrl100")
        if !cover.isEmpty { cover = cover.replacingOccurrences(of: "100x100", with: "600x600") }
        var t = Track(sid: sid, platform: .apple, title: title,
                      artist: cdStr(it, "artistName"),
                      album: cdStr(it, "collectionName"),
                      coverURL: URL(string: cover),
                      duration: TimeInterval(cdInt(it, "trackTimeMillis")) / 1000)
        let artistId = cdStrOrNum(it, "artistId")
        if !artistId.isEmpty { t.extraId = artistId }
        return t
    }

    private func fetchJSON(_ urlString: String) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw colderError("Apple Music 请求构造失败")
        }
        let (data, resp) = try await ColderHTTP.fetch(
            url: url, headers: ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"],
            timeout: 20)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("Apple Music 接口 HTTP \(resp.statusCode)")
        }
        return obj
    }

    // MARK: - 推荐 / 排行榜（catalog charts，RSS 兜底）

    func recommend() async throws -> [Track] {
        for sf in await storefrontsToTry() {
            let (obj, status) = await catalog("/v1/catalog/\(sf)/charts?types=songs&limit=50")
            guard status == 200, let obj else { continue }
            let charts = cdArr(cdDict(obj, "results"), "songs")
            let tracks = charts.first.map { cdArr($0, "data").compactMap { catalogTrack($0) } } ?? []
            if !tracks.isEmpty {
                AppLog.info("AppleMusic", "推荐 charts 店面=\(sf) 取到 \(tracks.count) 首")
                return tracks
            }
        }
        // RSS 兜底（中国区最热）+ lookup 补时长。
        let obj = try await fetchJSON(
            "https://rss.applemarketingtools.com/api/v2/cn/music/most-played/50/songs.json")
        let results = cdArr(cdDict(obj, "feed"), "results")
        var tracks: [Track] = results.compactMap { it in
            let sid = cdStr(it, "id")
            guard !sid.isEmpty else { return nil }
            return Track(sid: sid, platform: .apple, title: cdStr(it, "name"),
                         artist: cdStr(it, "artistName"),
                         coverURL: URL(string: cdStr(it, "artworkUrl100")
                             .replacingOccurrences(of: "100x100", with: "600x600")))
        }
        if !tracks.isEmpty {
            let ids = tracks.map(\.sid).joined(separator: ",")
            if let looked = try? await fetchJSON(
                "https://itunes.apple.com/lookup?id=\(ids)&entity=song&country=cn") {
                var byId: [String: Track] = [:]
                for it in cdArr(looked, "results") {
                    if let t = itunesTrack(it) { byId[t.sid] = t }
                }
                tracks = tracks.map { byId[$0.sid] ?? $0 }
            }
        }
        AppLog.info("AppleMusic", "推荐 RSS 兜底取到 \(tracks.count) 首")
        if tracks.isEmpty { throw colderError("Apple Music 推荐返回空") }
        return tracks
    }

    // MARK: - 排行榜（最热歌曲 / 热门专辑 / 热门歌单，真实数据）

    /// 排行榜榜单目录：最热歌曲走 catalog charts（RSS 兜底，同
    /// recommend）；热门专辑/热门歌单走 Apple 官方 RSS most-played。
    /// 封面取榜首图、副标题记条数；专辑/歌单榜取不到就不列，不编。
    func chartBoards() async throws -> [ChartBoard] {
        let songs = try await recommend()
        var boards = [ChartBoard(sid: "most-played", platform: .apple,
                                 name: "最热歌曲",
                                 coverURL: songs.first?.coverURL,
                                 subtitle: "\(songs.count) 首 · Apple Music")]
        let albums = await rssResults("albums", limit: 50)
        if !albums.isEmpty {
            boards.append(ChartBoard(sid: "albums", platform: .apple,
                                     name: "热门专辑",
                                     coverURL: rssArtwork(albums.first),
                                     subtitle: "\(albums.count) 张 · Apple Music"))
        }
        let playlists = (try? await recommendedPlaylists()) ?? []
        if !playlists.isEmpty {
            boards.append(ChartBoard(sid: "playlists", platform: .apple,
                                     name: "热门歌单",
                                     coverURL: playlists.first?.coverURL,
                                     subtitle: "\(playlists.count) 张 · Apple Music"))
        }
        AppLog.info("AppleMusic", "排行榜目录取到 \(boards.count) 个榜（歌曲\(songs.count)/专辑\(albums.count)/歌单\(playlists.count)）")
        return boards
    }

    /// 榜内卡片：歌曲榜是歌曲（点播整首）；专辑/歌单榜卡 sid 带
    /// album:/playlist: 前缀，详情页点开取其歌曲整列播放。
    func chartTracks(boardId: String) async throws -> [Track] {
        switch boardId {
        case "albums":
            let rows = await rssResults("albums", limit: 50)
            let tracks: [Track] = rows.compactMap { it in
                let sid = cdStr(it, "id")
                guard !sid.isEmpty else { return nil }
                return Track(sid: "album:\(sid)", platform: .apple,
                             title: cdStr(it, "name"),
                             artist: cdStr(it, "artistName"),
                             coverURL: rssArtwork(it))
            }
            AppLog.info("AppleMusic", "热门专辑榜取到 \(tracks.count) 张")
            if tracks.isEmpty { throw colderError("Apple Music 热门专辑榜返回空") }
            return tracks
        case "playlists":
            let lists = try await recommendedPlaylists()
            let tracks = lists.map {
                Track(sid: "playlist:\($0.sid)", platform: .apple,
                      title: $0.name, artist: $0.creator, coverURL: $0.coverURL)
            }
            AppLog.info("AppleMusic", "热门歌单榜取到 \(tracks.count) 张")
            if tracks.isEmpty { throw colderError("Apple Music 热门歌单榜返回空") }
            return tracks
        default:
            let tracks = try await recommend()
            AppLog.info("AppleMusic", "最热歌曲榜取到 \(tracks.count) 首")
            return tracks
        }
    }

    /// 专辑歌曲（热门专辑榜点开用）：catalog albums/tracks 优先，
    /// iTunes lookup 兜底。
    func albumTracks(albumId: String) async throws -> [Track] {
        for sf in await storefrontsToTry() {
            let (obj, status) = await catalog(
                "/v1/catalog/\(sf)/albums/\(enc(albumId))/tracks?limit=100")
            guard status == 200, let obj else { continue }
            let tracks = cdArr(obj, "data").compactMap { catalogTrack($0) }
            if !tracks.isEmpty {
                AppLog.info("AppleMusic", "专辑 \(albumId) 店面=\(sf) 取到 \(tracks.count) 首")
                return tracks
            }
        }
        for cc in ["CN", "TW", "HK", "US"] {
            if let obj = try? await fetchJSON(
                "https://itunes.apple.com/lookup?id=\(enc(albumId))&entity=song&country=\(cc)") {
                let tracks = cdArr(obj, "results").dropFirst().compactMap { itunesTrack($0) }
                if !tracks.isEmpty {
                    AppLog.info("AppleMusic", "专辑 \(albumId) iTunes 店面=\(cc) 取到 \(tracks.count) 首")
                    return tracks
                }
            }
        }
        throw colderError("Apple Music 专辑歌曲拉不到（地区曲库可能没有）")
    }

    private func rssResults(_ type: String, limit: Int) async -> [[String: Any]] {
        guard let obj = try? await fetchJSON(
            "https://rss.applemarketingtools.com/api/v2/cn/music/most-played/\(limit)/\(type).json")
        else { return [] }
        return cdArr(cdDict(obj, "feed"), "results")
    }

    private func rssArtwork(_ it: [String: Any]?) -> URL? {
        guard let it else { return nil }
        let raw = cdStr(it, "artworkUrl100")
        guard !raw.isEmpty else { return nil }
        return URL(string: raw.replacingOccurrences(of: "100x100", with: "600x600"))
    }

    // MARK: - 搜索（catalog 优先，iTunes 兜底）

    /// 资料库歌单真实 id：myPlaylists 存 sid="lib:<id>" 防与
    /// catalog 歌单撞，写接口必须剥前缀（旧删除/加歌没剥，
    /// 把 lib:xxx 直接拼进路径，真机恒 401）。
    private func libraryPlaylistId(_ playlist: Playlist) -> String? {
        guard playlist.sid.hasPrefix("lib:") else { return nil }
        let id = String(playlist.sid.dropFirst(4))
        return id.isEmpty ? nil : id
    }

    func createPlaylist(name: String) async throws {
        let body = try JSONSerialization.data(withJSONObject:
            ["attributes": ["name": name]])
        let status = await libraryWrite("/v1/me/library/playlists",
                                        method: "POST", body: body)
        AppLog.info("歌单", "Apple Music 新建歌单《\(name)》HTTP=\(status) 原因=\(lastCatalogError)")
        guard status == 200 || status == 201 else {
            throw colderError("Apple Music 新建歌单失败 HTTP=\(status)\(lastCatalogError.isEmpty ? "" : "（\(lastCatalogError)）")；已刷新授权重试仍失败，请去「我的」重新登录 Apple Music 并确认系统设置已允许访问")
        }
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        // 系统/目录歌单不发请求：资料库歌曲/最近播放/目录歌单
        // 本就不能删，发了只会 401/404 误导。
        guard let id = libraryPlaylistId(playlist) else {
            throw colderError("《\(playlist.name)》不是资料库歌单（系统/目录歌单），不能删除")
        }
        let status = await libraryWrite("/v1/me/library/playlists/\(enc(id))",
                                        method: "DELETE")
        AppLog.info("歌单", "Apple Music 删除歌单《\(playlist.name)》HTTP=\(status) 原因=\(lastCatalogError)")
        guard status == 200 || status == 204 else {
            // 已刷新授权重试仍 401/403：不是没登录/token 过期，
            // 是 Apple 官方 API 不支持删除资料库歌单（只支持
            // 新建/加歌），如实说明并指到官方 App，不假装已删。
            if status == 401 || status == 403 {
                throw colderError("Apple Music 官方接口不支持删除资料库歌单（已刷新授权重试仍 HTTP=\(status)），请在 Apple Music App 内删除《\(playlist.name)》")
            }
            throw colderError("Apple Music 删除歌单失败 HTTP=\(status)\(lastCatalogError.isEmpty ? "" : "（\(lastCatalogError)）")，请在 Apple Music App 内删除")
        }
    }

    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        guard let id = libraryPlaylistId(playlist) else {
            throw colderError("《\(playlist.name)》不是资料库歌单，不能往里加歌")
        }
        let body = try JSONSerialization.data(withJSONObject:
            ["data": [["id": track.sid, "type": "songs"]]])
        let status = await libraryWrite("/v1/me/library/playlists/\(enc(id))/tracks",
                                        method: "POST", body: body)
        AppLog.info("歌单", "Apple Music 加入歌单《\(playlist.name)》HTTP=\(status) 原因=\(lastCatalogError)")
        guard status == 200 || status == 201 || status == 204 else {
            throw colderError("Apple Music 加入歌单失败 HTTP=\(status)\(lastCatalogError.isEmpty ? "" : "（\(lastCatalogError)）")；已刷新授权重试仍失败，请去「我的」重新登录 Apple Music 并确认系统设置已允许访问")
        }
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let q = enc(query)
        for sf in await storefrontsToTry() {
            if Task.isCancelled { return [] }
            let (obj, status) = await catalog(
                "/v1/catalog/\(sf)/search?types=songs&include=artists&term=\(q)&limit=50&offset=\(page * 50)")
            guard status == 200, let obj else { continue }
            let tracks = cdArr(cdDict(cdDict(obj, "results"), "songs"), "data")
                .compactMap { catalogTrack($0) }
            if !tracks.isEmpty {
                AppLog.info("AppleMusic", "搜索 catalog 店面=\(sf) 取到 \(tracks.count) 首")
                return tracks
            }
        }
        for cc in ["CN", "TW", "HK", "US"] {
            if Task.isCancelled { return [] }
            if let obj = try? await fetchJSON(
                "https://itunes.apple.com/search?term=\(q)&country=\(cc)&media=music&entity=song&limit=50&offset=\(page * 50)") {
                let tracks = cdArr(obj, "results").compactMap { itunesTrack($0) }
                if !tracks.isEmpty {
                    AppLog.info("AppleMusic", "搜索 iTunes 店面=\(cc) 取到 \(tracks.count) 首")
                    return tracks
                }
            }
        }
        AppLog.warn("AppleMusic", "搜索无结果 《\(query)》")
        return []
    }

    // MARK: - 歌单（推荐歌单 / 我的资料库）

    func recommendedPlaylists() async throws -> [Playlist] {
        for sf in await storefrontsToTry() {
            let (obj, status) = await catalog("/v1/catalog/\(sf)/charts?types=playlists&limit=30")
            guard status == 200, let obj else { continue }
            let charts = cdArr(cdDict(obj, "results"), "playlists")
            let lists: [Playlist] = (charts.first.map { cdArr($0, "data") } ?? []).compactMap { d in
                let attrs = cdDict(d, "attributes")
                let sid = cdStr(d, "id")
                guard !sid.isEmpty else { return nil }
                return Playlist(sid: sid, platform: .apple, name: cdStr(attrs, "name"),
                                coverURL: artwork(attrs),
                                trackCount: cdInt(cdDict(attrs, "trackCount"), "total"),
                                creator: cdStr(attrs, "curatorName"))
            }
            if !lists.isEmpty {
                AppLog.info("AppleMusic", "推荐歌单 charts 店面=\(sf) 取到 \(lists.count) 张")
                return lists
            }
        }
        let obj = try await fetchJSON(
            "https://rss.applemarketingtools.com/api/v2/cn/music/most-played/30/playlists.json")
        let lists: [Playlist] = cdArr(cdDict(obj, "feed"), "results").compactMap { it in
            let sid = cdStr(it, "id")
            guard !sid.isEmpty else { return nil }
            return Playlist(sid: sid, platform: .apple, name: cdStr(it, "name"),
                            coverURL: URL(string: cdStr(it, "artworkUrl100")
                                .replacingOccurrences(of: "100x100", with: "600x600")))
        }
        AppLog.info("AppleMusic", "推荐歌单 RSS 兜底取到 \(lists.count) 张")
        return lists
    }

    func myPlaylists() async throws -> [Playlist] {
        guard !auth.userToken.isEmpty else {
            ColderLoadErrors.record("先在「我的」登录 Apple Music 后看资料库歌单",
                                    platform: .apple, kind: .myPlaylists)
            return []
        }
        var lists: [Playlist] = [
            Playlist(sid: "library-songs", platform: .apple, name: "资料库歌曲",
                     creator: "Apple Music"),
            Playlist(sid: "recent-played", platform: .apple, name: "最近播放",
                     creator: "Apple Music"),
        ]
        var (obj, status) = await catalog("/v1/me/library/playlists?limit=100",
                                          userTokenRequired: true)
        if status != 200 {
            // 瞬时失败（取消/网络抖动）后台重试一次再判。
            AppLog.warn("AppleMusic", "资料库歌单首试失败 HTTP=\(status) 原因=\(lastCatalogError)，重试一次")
            try? await Task.sleep(nanoseconds: 800_000_000)
            (obj, status) = await catalog("/v1/me/library/playlists?limit=100",
                                          userTokenRequired: true)
        }
        if status == 200, let obj {
            for d in cdArr(obj, "data") {
                let attrs = cdDict(d, "attributes")
                let sid = cdStr(d, "id")
                guard !sid.isEmpty else { continue }
                lists.append(Playlist(sid: "lib:\(sid)", platform: .apple,
                                      name: cdStr(attrs, "name"),
                                      coverURL: artwork(attrs),
                                      creator: "Apple Music"))
            }
            ColderLoadErrors.clear(platform: .apple, kind: .myPlaylists)
        } else {
            // 部分失败不覆盖完整缓存：资料库拉不到时保留上次缓存的
            // 资料库歌单（v1.0.37 真机 4 张被失败结果覆盖成 2 张）。
            let cached = ListDiskCache.load("my-playlists-apple", as: Playlist.self)
                .filter { $0.sid.hasPrefix("lib:") }
            if !cached.isEmpty {
                lists.append(contentsOf: cached)
                AppLog.warn("AppleMusic", "资料库歌单拉取失败 HTTP=\(status) 原因=\(lastCatalogError)，保留缓存 \(cached.count) 张不覆盖")
            } else {
                AppLog.warn("AppleMusic", "资料库歌单拉取失败 HTTP=\(status) 原因=\(lastCatalogError)，无缓存可保留")
            }
            ColderLoadErrors.record("Apple Music 资料库歌单拉取失败 HTTP \(status) \(lastCatalogError)（已保留本地缓存，后台重试）",
                                    platform: .apple, kind: .myPlaylists)
        }
        AppLog.info("AppleMusic", "我的歌单取到 \(lists.count) 张（含资料库/最近播放）")
        return lists
    }

    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        if playlist.sid == "library-songs" || playlist.sid == "recent-played" {
            let path = playlist.sid == "library-songs"
                ? "/v1/me/library/songs?limit=100"
                : "/v1/me/recent/played/tracks?limit=50"
            let (obj, status) = await catalog(path, userTokenRequired: true)
            guard status == 200, let obj else {
                throw colderError("Apple Music \(playlist.name)拉取失败 HTTP \(status)（先登录 Apple Music）")
            }
            let tracks: [Track] = cdArr(obj, "data").compactMap { d in
                // library song 的可播 store id 在 playParams.catalogId；
                // recent played 直接是 catalog song，id 即 store id。
                let attrs = cdDict(d, "attributes")
                let playParams = cdDict(attrs, "playParams")
                let catalogId = cdStr(playParams, "catalogId")
                var row = d
                if !catalogId.isEmpty { row["id"] = catalogId }
                return catalogTrack(row)
            }
            AppLog.info("AppleMusic", "\(playlist.name)取到 \(tracks.count) 首")
            return tracks
        }
        if playlist.sid.hasPrefix("lib:") {
            let id = String(playlist.sid.dropFirst(4))
            let (obj, status) = await catalog(
                "/v1/me/library/playlists/\(enc(id))/tracks?limit=100",
                userTokenRequired: true)
            guard status == 200, let obj else {
                throw colderError("Apple Music 歌单歌曲拉取失败 HTTP \(status)")
            }
            return cdArr(obj, "data").compactMap { d in
                let attrs = cdDict(d, "attributes")
                let catalogId = cdStr(cdDict(attrs, "playParams"), "catalogId")
                var row = d
                if !catalogId.isEmpty { row["id"] = catalogId }
                return catalogTrack(row)
            }
        }
        // catalog 歌单（pl.xxx）走 catalog tracks；纯数字走 iTunes lookup。
        if playlist.sid.hasPrefix("pl.") {
            for sf in await storefrontsToTry() {
                let (obj, status) = await catalog(
                    "/v1/catalog/\(sf)/playlists/\(enc(playlist.sid))/tracks?limit=100")
                guard status == 200, let obj else { continue }
                let tracks = cdArr(obj, "data").compactMap { catalogTrack($0) }
                if !tracks.isEmpty {
                    AppLog.info("AppleMusic", "歌单《\(playlist.name)》店面=\(sf) 取到 \(tracks.count) 首")
                    return tracks
                }
            }
            throw colderError("Apple Music 歌单《\(playlist.name)》歌曲拉不到（地区曲库可能没有）")
        }
        for cc in ["CN", "TW", "HK", "US"] {
            if let obj = try? await fetchJSON(
                "https://itunes.apple.com/lookup?id=\(enc(playlist.sid))&entity=song&country=\(cc)") {
                let tracks = cdArr(obj, "results").dropFirst().compactMap { itunesTrack($0) }
                if !tracks.isEmpty { return tracks }
            }
        }
        throw colderError("Apple Music 歌单《\(playlist.name)》歌曲拉不到")
    }

    // MARK: - 地区可得性 / 试听回落

    /// 这首歌在不在设备地区曲库：true 在、false 明确不在（404）、
    /// nil 查不到（按未知处理，不拦整首尝试）。
    func availability(storeID: String) async -> Bool? {
        guard let sf = await auth.deviceStorefrontCode() else { return nil }
        let (obj, status) = await catalog("/v1/catalog/\(sf)/songs/\(enc(storeID))")
        if status == 404 {
            AppLog.warn("AppleMusic", "地区曲库无此曲 storeID=\(storeID) 店面=\(sf)")
            return false
        }
        guard status == 200, let obj, !cdArr(obj, "data").isEmpty else { return nil }
        return true
    }

    /// 30 秒试听回落（系统整首起播失败/地区无曲时才走这里）。
    func streamURL(for track: Track) async throws -> StreamInfo {
        for sf in await storefrontsToTry() {
            if Task.isCancelled { throw colderError("Apple Music 试听取链已取消") }
            let (obj, status) = await catalog("/v1/catalog/\(sf)/songs/\(enc(track.sid))")
            guard status == 200, let obj,
                  let first = cdArr(obj, "data").first else { continue }
            let previews = cdArr(cdDict(first, "attributes"), "previews")
            if let p = previews.first, let url = URL(string: cdStr(p, "url")),
               !cdStr(p, "url").isEmpty {
                AppLog.info("AppleMusic", "试听链取到 店面=\(sf) storeID=\(track.sid)")
                return StreamInfo(url: url, quality: "试听30秒", fromLX: false)
            }
        }
        for cc in ["CN", "TW", "HK", "US"] {
            if let obj = try? await fetchJSON(
                "https://itunes.apple.com/lookup?id=\(enc(track.sid))&country=\(cc)") {
                for it in cdArr(obj, "results") {
                    let preview = cdStr(it, "previewUrl")
                    if !preview.isEmpty, let url = URL(string: preview) {
                        AppLog.info("AppleMusic", "试听链取到 iTunes 店面=\(cc) storeID=\(track.sid)")
                        return StreamInfo(url: url, quality: "试听30秒", fromLX: false)
                    }
                }
            }
        }
        throw colderError("Apple Music 这首歌没有试听链（地区曲库可能没有这首歌）")
    }

    // MARK: - 官方歌词（syllable-lyrics 逐字优先，行级回落；要登录）

    func lyrics(for track: Track) async throws -> [LyricLine] {
        guard !auth.userToken.isEmpty else {
            throw colderError("Apple Music 官方歌词要先在「我的」登录 Apple Music")
        }
        for kind in ["syllable-lyrics", "lyrics"] {
            for sf in await storefrontsToTry() {
                let (obj, status) = await catalog(
                    "/v1/catalog/\(sf)/songs/\(enc(track.sid))/\(kind)",
                    userTokenRequired: true)
                AppLog.info("AppleMusic", "歌词请求 种类=\(kind) 店面=\(sf) HTTP=\(status)")
                guard status == 200, let obj,
                      let first = cdArr(obj, "data").first else { continue }
                let ttml = cdStr(cdDict(first, "attributes"), "ttml")
                guard !ttml.isEmpty else { continue }
                let lines = Self.parseTTML(ttml)
                if !lines.isEmpty {
                    AppLog.info("AppleMusic", "官方歌词取到 \(lines.count) 行 种类=\(kind) 店面=\(sf)")
                    return lines
                }
            }
        }
        throw colderError("Apple Music 这首歌没有官方歌词（或地区曲库无此曲）")
    }

    /// TTML 行级解析：<p begin="mm:ss.mmm">文本<span>逐字</span></p>，
    /// colder 歌词模型是行级，逐字时间折叠成整行文本，行起点保留。
    static func parseTTML(_ ttml: String) -> [LyricLine] {
        let parser = TTMLLineParser()
        let xml = XMLParser(data: Data(ttml.utf8))
        xml.delegate = parser
        _ = xml.parse()
        return parser.lines.sorted { $0.time < $1.time }
    }

    private final class TTMLLineParser: NSObject, XMLParserDelegate {
        var lines: [LyricLine] = []
        private var curBegin: Double?
        private var curText = ""
        private var curWords: [LyricWord] = []
        private var spanBegin: Double?
        private var spanEnd: Double?
        private var spanText = ""
        /// 嵌套 span 深度与忽略深度（翻译 x-translation /
        /// 和声 x-bg span 的文字不进主行文本与逐字，旧解析
        /// 会把翻译拼进歌词行、嵌套 span 覆盖外层时间）。
        private var spanDepth = 0
        private var ignoreDepth = 0

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            if elementName == "p" {
                curBegin = Self.ttmlSeconds(attributeDict["begin"])
                curText = ""
                curWords = []
                spanDepth = 0; ignoreDepth = 0
                spanBegin = nil; spanEnd = nil; spanText = ""
            } else if elementName == "span", curBegin != nil {
                let role = attributeDict["ttm:role"] ?? ""
                if ignoreDepth > 0 || role.contains("translation") || role.contains("x-bg") {
                    ignoreDepth += 1
                    return
                }
                spanDepth += 1
                if spanDepth == 1 {
                    spanBegin = Self.ttmlSeconds(attributeDict["begin"])
                    spanEnd = Self.ttmlSeconds(attributeDict["end"])
                    spanText = ""
                }
            } else if elementName == "br", curBegin != nil, ignoreDepth == 0 {
                curText += " "
                spanText += " "
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard ignoreDepth == 0 else { return }
            if curBegin != nil { curText += string }
            if spanBegin != nil { spanText += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "span" {
                if ignoreDepth > 0 { ignoreDepth -= 1; return }
                spanDepth = max(0, spanDepth - 1)
                guard spanDepth == 0, let sb = spanBegin else { return }
                let w = spanText
                if !w.isEmpty {
                    curWords.append(LyricWord(text: w, start: sb,
                        duration: max(0.05, (spanEnd ?? sb + 0.3) - sb)))
                }
                spanBegin = nil; spanEnd = nil; spanText = ""
                return
            }
            guard elementName == "p", let begin = curBegin else { return }
            let text = curText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                lines.append(LyricLine(time: begin, text: text, words: curWords))
            }
            curBegin = nil
            curText = ""
            curWords = []
        }

        static func ttmlSeconds(_ raw: String?) -> Double? {
            guard let raw, !raw.isEmpty else { return nil }
            if raw.hasSuffix("s"), let v = Double(raw.dropLast()) { return v }
            let parts = raw.split(separator: ":").map(String.init)
            var total = 0.0
            for p in parts {
                guard let v = Double(p) else { return nil }
                total = total * 60 + v
            }
            return total
        }
    }

    // MARK: - 歌手写真 / 喜欢 / 时长 / 评论

    func artistPhoto(for track: Track) async -> URL? {
        // 有歌手 id 先按 id 取 catalog artist artwork（写真大图）。
        if let artistId = track.extraId, !artistId.isEmpty {
            for sf in await storefrontsToTry() {
                let (obj, status) = await catalog("/v1/catalog/\(sf)/artists/\(enc(artistId))")
                guard status == 200, let obj,
                      let first = cdArr(obj, "data").first,
                      let url = artwork(cdDict(first, "attributes"), size: 1000) else { continue }
                AppLog.info("AppleMusic", "歌手写真取到 《\(track.artist)》 店面=\(sf)")
                return url
            }
        }
        let name = track.artist.components(separatedBy: " / ").first ?? track.artist
        guard !name.isEmpty else { return track.coverURL }
        for sf in await storefrontsToTry() {
            let (obj, status) = await catalog(
                "/v1/catalog/\(sf)/search?types=artists&term=\(enc(name))&limit=5")
            guard status == 200, let obj else { continue }
            let artists = cdArr(cdDict(cdDict(obj, "results"), "artists"), "data")
            let hit = artists.first { cdStr(cdDict($0, "attributes"), "name") == name } ?? artists.first
            if let hit, let url = artwork(cdDict(hit, "attributes"), size: 1000) {
                AppLog.info("AppleMusic", "歌手写真取到 《\(name)》 店面=\(sf)")
                return url
            }
        }
        return track.coverURL
    }

    /// 喜欢同步：Apple Music ratings 接口（PUT 喜欢 / DELETE 取消），
    /// 要登录；失败抛错带状态码，不假装同步。
    func setLiked(track: Track, liked: Bool) async throws {
        guard !auth.userToken.isEmpty else {
            throw colderError("先在「我的」登录 Apple Music 后才能同步喜欢")
        }
        let body = liked
            ? ColderHTTP.jsonData(["type": "rating", "attributes": ["value": 1]])
            : nil
        let status = await libraryWrite("/v1/me/ratings/songs/\(enc(track.sid))",
                                        method: liked ? "PUT" : "DELETE",
                                        body: body)
        AppLog.info("AppleMusic", "喜欢同步 liked=\(liked) HTTP=\(status) storeID=\(track.sid)")
        guard [200, 201, 204].contains(status) else {
            throw colderError("Apple Music 喜欢同步失败 HTTP \(status)（已刷新授权重试仍失败，请去「我的」重新登录 Apple Music）")
        }
    }

    /// 听歌时长：系统播放器播的整首由 Apple Music 自己计入账号，
    /// 没有公开上报接口可再报一份；试听播放不计入，如实抛错。
    func reportListening(track: Track, seconds: Int) async throws {
        if AppleMusicPlaybackState.systemEngineActive {
            AppLog.info("AppleMusic", "听歌时长 \(seconds)s 已由系统播放器计入 Apple Music")
            return
        }
        throw colderError("试听播放不计入 Apple Music 听歌时长（整首播放才计入）")
    }

    func comments(for track: Track) async throws -> [SongComment] {
        throw colderError("Apple Music 没有公开评论接口")
    }

    func postComment(for track: Track, content: String) async throws {
        throw colderError("Apple Music 没有公开评论接口，不能发评论")
    }
}
