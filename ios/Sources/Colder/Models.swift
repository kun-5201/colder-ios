import Foundation

// MARK: - 平台
enum Platform: String, CaseIterable, Identifiable, Codable {
    case netease, qq, kugou, kugouLite, qishui, bodian, apple, lx, dj

    var id: String { rawValue }

    /// 首页壁纸横幅上显示的平台名
    var displayName: String {
        switch self {
        case .netease: return "网易云音乐"
        case .qq: return "QQ音乐"
        case .kugou: return "酷狗音乐"
        case .kugouLite: return "酷狗概念版"
        case .qishui: return "汽水音乐"
        case .bodian: return "波点音乐"
        case .apple: return "Apple Music"
        case .lx: return "落雪自定义源"
        case .dj: return "DJ串烧"
        }
    }

    /// 未登录游客也能拉推荐/搜歌的平台
    var guestAllowed: Bool { true }

    /// 内容平台（首页推荐/壁纸轮换/发现/歌单/歌词来源优先级）：
    /// 酷狗概念版 2026-12-19 用户定只保留「我的」登录+听歌领会员，
    /// 不再作为独立平台出现；枚举保留只为凭证/设备隔离与旧数据解码。
    /// DJ串烧 2026-12-24 接入：只进排行榜分类卡片+搜索+登录，
    /// 不进内容平台（不占首页壁纸轮换/推荐/歌词优先级），
    /// ChartsView/SearchView 显式追加 .dj。
    static let contentPlatforms: [Platform] = [.netease, .qq, .kugou, .qishui, .bodian, .apple]
    var isContentPlatform: Bool { Self.contentPlatforms.contains(self) }
    /// 账号平台（「我的」登录列表，含只登录领会员的概念版与 DJ串烧）。
    static let accountPlatforms: [Platform] = [.netease, .qq, .kugou, .kugouLite, .qishui, .bodian, .apple, .dj]
    /// 平台开关（用户 2026-12-24 定）：「我的-账号」里每平台一个开关，
    /// 关掉的平台在首页/发现/排行榜/歌单不显示（搜索不受影响）。
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "colder.platform.enabled.\(rawValue)") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.platform.enabled.\(rawValue)") }
    }
    static func visible(_ list: [Platform]) -> [Platform] { list.filter { $0.isEnabled } }
}

// MARK: - 歌曲
struct Track: Identifiable, Hashable, Codable {
    var id: String { "\(platform.rawValue):\(sid)" }
    var sid: String
    var platform: Platform
    var title: String
    var artist: String
    var album: String
    var coverURL: URL?
    var duration: TimeInterval
    /// 取链时源声明的最高质量，如 "flac" / "320k" / "128k"
    var quality: String?
    /// 平台附加 id（酷狗 mixsongid=album_audio_id；DJ串烧 songurl 播放相对路径）；其余平台 nil。
    var extraId: String? = nil
    /// 酷狗专辑 id（/v5/url 的 album_id）；其余平台 nil。旧缓存无此键时解码为 nil。
    var albumId: String? = nil

    init(sid: String, platform: Platform, title: String, artist: String, album: String = "", coverURL: URL? = nil, duration: TimeInterval = 0, quality: String? = nil) {
        self.sid = sid
        self.platform = platform
        self.title = title
        self.artist = artist
        self.album = album
        self.coverURL = coverURL
        self.duration = duration
        self.quality = quality
    }
}

// MARK: - 歌词
struct LyricWord: Hashable {
    var text: String
    var start: Double
    var duration: Double
}

struct LyricLine: Identifiable, Hashable {
    var id: Double { time }
    var time: Double
    var text: String
    /// 逐字时间（yrc/qrc/krc/TTML syllable）；行级歌词为空。
    var words: [LyricWord] = []
    /// 翻译行（平台有翻译接口才填，没有留空不编）。
    var translation: String = ""
}

/// 歌词开关 + 来源平台（用户定：开关默认开、持久化；来源可选
/// 跟随当前平台或指定平台跨平台取词）。舞台与播放器共用开关。
enum LyricsSettings {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "colder.lyrics.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.enabled") }
    }
    /// "follow" 或 Platform.rawValue。
    static var sourceRaw: String {
        get { UserDefaults.standard.string(forKey: "colder.lyrics.source") ?? "follow" }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.source") }
    }
    /// 歌词系统：amll（Apple Music Like Lyrics 式逐字渲染）/ default。
    static var style: String {
        get { UserDefaults.standard.string(forKey: "colder.lyrics.style") ?? "amll" }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.style") }
    }
    static var wordEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "colder.lyrics.word") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.word") }
    }
    static var translationEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "colder.lyrics.translation") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.translation") }
    }
    /// 歌词来源优先级（Platform.rawValue 数组，可排序持久化）。
    static var priority: [String] {
        get {
            let saved = UserDefaults.standard.stringArray(forKey: "colder.lyrics.priority") ?? []
            let all = Platform.contentPlatforms.map { $0.rawValue }
            return saved.filter { all.contains($0) } + all.filter { !saved.contains($0) }
        }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.priority") }
    }
    static var currentFirst: Bool {
        get { UserDefaults.standard.object(forKey: "colder.lyrics.currentFirst") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "colder.lyrics.currentFirst") }
    }
}

// MARK: - 播放地址（带质量说明）
struct StreamInfo {
    var url: URL
    /// 如 "flac" / "320k" / "128k"，按源声明质量播
    var quality: String
    /// 来自 LX 自定义源时为 true
    var fromLX: Bool
    /// 试听链标记（30/60 秒片段）：播放层见此标记不直接播，
    /// 先走云盘/LX 兜底拿整首，兜底也失败才如实报错。
    var isTrial: Bool = false
}

// MARK: - 歌单
struct Playlist: Identifiable, Hashable, Codable {
    var id: String { "\(platform.rawValue):\(sid)" }
    var sid: String
    var platform: Platform
    var name: String
    var coverURL: URL?
    /// 主封面加载失败时的备用封面（如酷狗 pic 字段）；无则 nil。
    var coverFallbackURL: URL? = nil
    var trackCount: Int
    var creator: String
    /// 汽水歌单详情要 owner_id，其余平台不用。
    var ownerId: String
    /// 汽水歌单 base_info.type（1=我喜欢，详情须带 type 1）；其余 0。
    var qishuiType: Int = 0
    /// 酷狗数字 listid（add_song 用；sid 是 global_collection_id 不能当 listid）。
    var kugouListId: String = ""

    init(sid: String, platform: Platform, name: String, coverURL: URL? = nil,
         coverFallbackURL: URL? = nil,
         trackCount: Int = 0, creator: String = "", ownerId: String = "", qishuiType: Int = 0, kugouListId: String = "") {
        self.sid = sid
        self.platform = platform
        self.name = name
        self.coverURL = coverURL
        self.coverFallbackURL = coverFallbackURL
        self.trackCount = trackCount
        self.creator = creator
        self.ownerId = ownerId
        self.qishuiType = qishuiType
        self.kugouListId = kugouListId
    }
}

// MARK: - 平台服务协议（各平台实现，见 API/）
protocol PlatformService {
    var platform: Platform { get }
    /// 首页推荐歌曲（未登录游客也可）
    func recommend() async throws -> [Track]
    func search(_ query: String) async throws -> [Track]
    /// 搜索分页（page 从 0 起，下拉加载更多直到接口到底）
    func search(_ query: String, page: Int) async throws -> [Track]
    /// 取播放地址：按源声明质量播；取不到时抛错，由调用方走 LX 兜底
    func streamURL(for track: Track) async throws -> StreamInfo
    func lyrics(for track: Track) async throws -> [LyricLine]
    /// 推荐歌单（歌单页；没有官方接口的平台返回空，不编假数据）
    func recommendedPlaylists() async throws -> [Playlist]
    /// 我的歌单（登录后；未登录返回空）
    func myPlaylists() async throws -> [Playlist]
    /// 歌单里的歌曲
    func playlistTracks(_ playlist: Playlist) async throws -> [Track]
    func createPlaylist(name: String) async throws
    func deletePlaylist(_ playlist: Playlist) async throws
    func addTrack(_ track: Track, to playlist: Playlist) async throws
    /// 歌曲评论（没有官方接口的平台抛错如实说明，不编假评论）
    func comments(for track: Track) async throws -> [SongComment]
    /// 评论分页（page 从 0 起，往下翻加载更多；默认只第一页）
    func comments(for track: Track, page: Int) async throws -> [SongComment]
    /// 登录后发表评论；没接通抛错如实说明，不假装发出
    func postComment(for track: Track, content: String) async throws
    /// 听歌时长同步：把实际收听秒数上报平台账号；失败抛错记日志
    func reportListening(track: Track, seconds: Int) async throws
    /// 喜欢同步到平台「我喜欢」歌单（登录后）；失败抛错，不假装同步
    func setLiked(track: Track, liked: Bool) async throws
    /// 歌手写真（只供歌手主页）；没有返回 nil，界面拿封面补。
    func artistPhoto(for track: Track) async -> URL?
}

/// 一条歌曲评论（各平台归一化；字段没有就空/0，不编）。
struct SongComment: Identifiable, Hashable {
    var id: String
    var nickname: String
    var avatarURL: URL?
    var content: String
    var likedCount: Int
    /// 秒级时间戳，0=未知
    var time: TimeInterval
    var hot: Bool = false
}

extension PlatformService {
    func search(_ query: String, page: Int) async throws -> [Track] {
        page == 0 ? try await search(query) : []
    }
    func recommendedPlaylists() async throws -> [Playlist] { [] }
    func myPlaylists() async throws -> [Playlist] { [] }
    func playlistTracks(_ playlist: Playlist) async throws -> [Track] { [] }
    func comments(for track: Track) async throws -> [SongComment] {
        throw colderError("\(platform.displayName)暂无评论接口")
    }
    func artistPhoto(for track: Track) async -> URL? { nil }
    func createPlaylist(name: String) async throws {
        throw colderError("\(platform.displayName)暂无新建歌单接口")
    }
    func deletePlaylist(_ playlist: Playlist) async throws {
        throw colderError("\(platform.displayName)暂无删除歌单接口")
    }
    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        throw colderError("\(platform.displayName)暂无加入歌单接口")
    }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        page == 0 ? try await comments(for: track) : []
    }
    func postComment(for track: Track, content: String) async throws {
        throw NSError(domain: "colder", code: 404,
                      userInfo: [NSLocalizedDescriptionKey: "\(track.platform.displayName)发评论接口未接通"])
    }
    func reportListening(track: Track, seconds: Int) async throws {
        throw NSError(domain: "colder", code: 404,
                      userInfo: [NSLocalizedDescriptionKey: "\(track.platform.displayName)听歌时长上报接口未接通"])
    }
    func setLiked(track: Track, liked: Bool) async throws {
        throw NSError(domain: "colder", code: 404,
                      userInfo: [NSLocalizedDescriptionKey: "\(track.platform.displayName)喜欢同步接口未接通"])
    }

}

// MARK: - 壁纸视频（动态壁纸）
struct WallpaperVideo: Identifiable, Hashable {
    var id: String { url.absoluteString }
    var url: URL
    /// 壁纸封面图（视频加载中/失败时垫底，横幅永不黑屏）。
    var posterURL: URL? = nil
    /// 站方小预览片（Looksets data-preview，约 960x540/几十到一百多 KB）：
    /// 首页横幅只有 362x190pt，播预览片秒起；原片 2K/4K 只供播放器抽帧。
    var previewURL: URL? = nil
    var title: String
    /// 该视频属于哪个平台的壁纸页（手动滑一张换一个平台时跟着切）
    var platform: Platform
    /// 原图宽/高（列表 rw/rh），0=未知。按比例选池用。
    var width: Int = 0
    var height: Int = 0
    /// K 档（列表 rlevel：4=4K 原图、3=2K 级、2=1080、1=720 级）。
    var rlevel: Int = 0
    /// 条目 id。
    var wtId: String = ""
}
