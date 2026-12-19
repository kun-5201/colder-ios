import Foundation
import Compression
import CommonCrypto
import CryptoKit
import zlib

// MARK: - QQ 音乐
//
// 路由（Lizi QQ.swift 校验过的通道，只学流程；这里按接口重写）：
// - 搜索：musicu `music.search.SearchCgiService` / DoSearchForQQMusicLite，
//   轻版 comm（tmeAppID=qqmusiclight，cv=1003006），搜歌送 search_type=7
//   （送 0 会回 2001）；登录态反而搜不到，搜索永远走匿名 lite 请求。
// - 推荐：musicu `newsong.NewSongServer` / get_new_song_info（新歌速递，
//   area 5），匿名可读。
// - 取链：vkey 文件名档位表（M500=128k、M800=320k、F000=flac、
//   AI00=母带、Q001/Q000=全景声、RS01=Hi-Res）；登录走 UrlGetVkey，
//   匿名走 UCommon CgiGetVkey；档位从高到低重试，返回实际命中档位。
// - 歌词：musicu `music.musichallSong.PlayLyricInfo` / GetPlayLyricInfo，
//   回包 lyric/trans/roma 是十六进制密文 → QQ 版 3DES 解密 → zlib 解压
//   → QRC 文本 → 行级 LRC。
// 游客态可用；登录后 musickey/uin 进 comm.authst，音质随之上线。
// 凭证（musickey/uin/loginType/整罐 Cookie）只从 ColderCredentials 读。
final class QQMusicAPIService: PlatformService {
    var platform: Platform { .qq }

    private static let musicuURL = "https://u.y.qq.com/cgi-bin/musicu.fcg"
    private static let ucommonSign = "zzannc1o6o9b4i971602f3554385022046ab796512b7012"
    private static let qqUA = "QQMusic 14090008(android 10)"
    private static let qqLiteUA = "okhttp/3.14.9"

    // MARK: 设备与凭证（设备身份存 UserDefaults；账号凭证只读 ColderCredentials）

    private var device: (openUdid: String, androidId: String, fingerprint: String) {
        let udid = ColderDevice.persistedID(key: "colder.qq.openUdid") { qqRandomHex(32) }
        let aid = ColderDevice.persistedID(key: "colder.qq.androidId") { qqRandomHex(16) }
        let fp = ColderDevice.persistedID(key: "colder.qq.fingerprint") {
            "xiaomi/iarim/sagit:10/eomam.200122.001/\(qqRandomDigits(7)):user/release-keys"
        }
        return (udid, aid, fp)
    }

    private var credential: [String: String] { ColderCredentials.fields(for: .qq) }
    private var isLoggedIn: Bool { !(credential["musickey"] ?? "").isEmpty }
    /// tmeLoginType：1=微信、2=QQ 网页扫码、6=QQ 音乐 App 通道。
    /// colder 凭证由网页 QQLogin（comm tmeLoginType=2）换得，旧版误存 6，
    /// 云盘等严格校验登录通道的接口回 500003/860100001。非 1/2 一律按
    /// musickey 前缀归一（W_X_=微信 1，其余 QQ 2），存量凭证免重扫。
    private var qqLoginType: Int {
        let stored = Int(credential["loginType"] ?? "") ?? 0
        if stored == 1 || stored == 2 { return stored }
        return (credential["musickey"] ?? "").hasPrefix("W_X_") ? 1 : 2
    }
    private func qqGtk() -> Int {
        var h = 5381
        for b in (credential["musickey"] ?? "").utf8 { h = ((h << 5) + h + Int(b)) & 0x7fffffff }
        return h
    }

    private func credentialMusicId() -> String {
        for k in ["str_musicid", "musicid"] {
            let v = credential[k] ?? ""
            if !v.isEmpty && v != "0" { return v }
        }
        return credential["uin"] ?? ""
    }

    // MARK: musicu 客户端

    private func androidComm(overrides: [String: Any] = [:]) -> [String: Any] {
        let d = device
        var c: [String: Any] = [
            "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505", "tmeAppID": "qqmusic",
            "QIMEI": "", "QIMEI36": "",
            "OpenUDID": d.openUdid, "udid": d.openUdid, "OpenUDID2": d.openUdid,
            "aid": d.androidId, "os_ver": "10", "phonetype": "MI 6",
            "devicelevel": "29", "newdevicelevel": "29",
            "rom": d.fingerprint,
        ]
        if isLoggedIn {
            c["qq"] = credentialMusicId()
            c["authst"] = credential["musickey"] ?? ""
            c["tmeLoginType"] = qqLoginType
            c["uin"] = credentialMusicId()
            c["g_tk"] = qqGtk()
            c["guid"] = d.openUdid
        }
        for (k, v) in overrides { c[k] = v }
        return c
    }

    private func musicu(comm: [String: Any], module: String, method: String, param: [String: Any],
                        headers: [String: String]? = nil, timeout: TimeInterval = 25,
                        logFailure: Bool = true) async throws -> [String: Any] {
        let body: [String: Any] = ["comm": comm, "req_0": ["module": module, "method": method, "param": param]]
        guard let bodyData = ColderHTTP.jsonData(body),
              let url = URL(string: Self.musicuURL) else {
            throw colderError("QQ musicu 请求构造失败")
        }
        var h: [String: String] = ["Content-Type": "application/json"]
        if let headers { for (k, v) in headers { h[k] = v } }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: h, method: "POST", body: bodyData, timeout: timeout)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("QQ musicu HTTP \(resp.statusCode)")
        }
        guard cdInt(obj, "code") == 0 else { throw colderError("QQ musicu 上游错误 \(cdInt(obj, "code"))") }
        guard let req0 = obj["req_0"] as? [String: Any], cdInt(req0, "code") == 0,
              let d = req0["data"] as? [String: Any] else {
            let req0 = obj["req_0"] as? [String: Any] ?? [:]
            if logFailure {
                AppLog.warn("QQ", "musicu \(module)/\(method) code=\(cdInt(req0, "code")) subcode=\(cdInt(req0, "subcode")) req键=\(req0.keys.sorted().joined(separator: ","))")
            }
            throw colderError("QQ musicu 返回缺数据（code=\(cdInt(req0, "code")) subcode=\(cdInt(req0, "subcode"))）")
        }
        if let sub = req0["subcode"] as? NSNumber, sub.intValue != 0 {
            throw colderError("QQ musicu subcode \(sub.intValue)")
        }
        return d
    }

    private func musicuAuth(module: String, method: String, param: [String: Any],
                            logFailure: Bool = true) async throws -> [String: Any] {
        var h: [String: String] = ["User-Agent": Self.qqUA]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { h["Cookie"] = cookie }
        return try await musicu(comm: androidComm(), module: module, method: method, param: param, headers: h, logFailure: logFailure)
    }

    /// 网页 comm（ct24）登录态 musicu：歌单写/最近播放这类网页版
    /// 接口用安卓 comm（ct11）真机回 code=1101/500003（2026-12-13
    /// 日志 QQ 喜欢四连 1101、听歌时长 500003），网页通道优先试。
    private func musicuWebAuth(module: String, method: String, param: [String: Any],
                               logFailure: Bool = true) async throws -> [String: Any] {
        let comm: [String: Any] = ["ct": 24, "cv": 0, "uin": credentialMusicId(),
                                   "qq": credentialMusicId(),
                                   "authst": credential["musickey"] ?? "",
                                   "tmeLoginType": qqLoginType, "g_tk": qqGtk(),
                                   "format": "json"]
        var h: [String: String] = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                                   "Referer": "https://y.qq.com/"]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { h["Cookie"] = cookie }
        return try await musicu(comm: comm, module: module, method: method, param: param, headers: h, logFailure: logFailure)
    }

    private func musicuAnon(module: String, method: String, param: [String: Any]) async throws -> [String: Any] {
        try await musicu(comm: ["ct": 24, "cv": 0], module: module, method: method, param: param, headers: [:])
    }

    /// UCommon：GET musicu.fcg?format=json&sign=<固定>&data=<JSON>（匿名取链/详情）。
    private func ucommon(data: [String: Any], timeout: TimeInterval = 25) async throws -> [String: Any] {
        guard let dataJson = ColderHTTP.jsonData(data),
              let dataStr = String(data: dataJson, encoding: .utf8) else {
            throw colderError("QQ UCommon 请求构造失败")
        }
        var comps = URLComponents(string: Self.musicuURL) ?? URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "sign", value: Self.ucommonSign),
            URLQueryItem(name: "data", value: dataStr),
        ]
        guard let url = comps.url else { throw colderError("QQ UCommon 请求构造失败") }
        let (respData, resp) = try await ColderHTTP.fetch(
            url: url,
            headers: ["Referer": "https://y.qq.com/portal/player.html",
                      "Content-Type": "application/x-www-form-urlencoded"],
            timeout: timeout)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(respData),
              cdInt(obj, "code") == 0,
              let req0 = obj["req_0"] as? [String: Any], cdInt(req0, "code") == 0,
              let d = req0["data"] as? [String: Any] else {
            throw colderError("QQ UCommon 上游错误")
        }
        return d
    }

    // MARK: 单曲详情

    private func songDetail(mid: String) async -> [String: Any]? {
        let param: [String: Any] = ["song_type": 0, "song_mid": mid]
        if isLoggedIn {
            do {
                let d = try await musicuAuth(module: "music.pf_song_detail_svr", method: "get_song_detail_yqq", param: param)
                if let info = d["track_info"] as? [String: Any] { return info }
            } catch {
                if isCancellationError(error) || Task.isCancelled { return nil }
            }
            // 登录态详情失败（cookie 过期/风控）不直接判死：
            // 歌词取 song id 用匿名详情同样能拿，旧代码 return
            // nil 后 QRC 整路跳过、只剩行级旧接口。
            AppLog.warn("歌词", "QQ 登录态详情失败，退匿名详情取 song id")
        }
        let data: [String: Any] = [
            "req_0": ["module": "music.pf_song_detail_svr", "method": "get_song_detail_yqq", "param": param],
            "loginUin": "0",
            "comm": ["uin": "0", "format": "json", "ct": 24, "cv": 0],
        ]
        if let d = try? await ucommon(data: data) {
            return d["track_info"] as? [String: Any]
        }
        return nil
    }

    // MARK: 归一化

    private func qqCover(_ albumMid: String) -> String {
        albumMid.isEmpty ? "" : "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(albumMid).jpg"
    }

    private func qqTrack(_ it: [String: Any], requireCover: Bool = true) -> Track? {
        let mid = cdStr(it, "mid")
        guard !mid.isEmpty else { return nil }
        let singers = cdArr(it, "singer")
        let artists = singers.map { cdStr($0, "name") }.filter { !$0.isEmpty }.joined(separator: " / ")
        let album = cdDict(it, "album")
        let albumMid = cdStr(album, "mid").isEmpty ? cdFirstStr(it, "albumMid", "albummid") : cdStr(album, "mid")
        let cover = qqCover(albumMid)
        // 封面规则（SPEC.md）：recommend/search 返回的每首歌必须有真实专辑封面；
        // 拿不到封面的歌不进列表。歌词/取链内部用时（requireCover: false）不拦。
        guard !requireCover || !cover.isEmpty else { return nil }
        return Track(
            sid: mid, platform: .qq,
            title: cdFirstStr(it, "name", "title"),
            artist: artists.isEmpty ? "未知歌手" : artists,
            album: cdFirstStr(album, "name", "title"),
            coverURL: URL(string: cover),
            duration: TimeInterval(cdInt(it, "interval"))
        )
    }

    // MARK: PlatformService

    func recommend() async throws -> [Track] {
        do {
            let param: [String: Any] = ["type": 5]
            let data = try await (isLoggedIn
                ? musicuAuth(module: "newsong.NewSongServer", method: "get_new_song_info", param: param)
                : musicuAnon(module: "newsong.NewSongServer", method: "get_new_song_info", param: param))
            let songs = cdArr(data, "songlist")
            let tracks = songs.compactMap { qqTrack($0) }
            if !tracks.isEmpty { return Array(tracks.prefix(100)) }
        } catch { /* 推荐不通时退回热门搜索 */ }
        return try await search("周杰伦")
    }

    func createPlaylist(name: String) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，先登录") }
        var last: Error?
        for web in [true, false] {
            do {
                let data = web
                    ? try await musicuWebAuth(module: "music.musicasset.PlaylistBaseWrite",
                                              method: "AddPlaylist", param: ["dirName": name])
                    : try await musicuAuth(module: "music.musicasset.PlaylistBaseWrite",
                                           method: "AddPlaylist", param: ["dirName": name])
                let ret = cdInt(data, "retCode")
                AppLog.info("歌单", "QQ新建歌单《\(name)》\(web ? "网页" : "安卓")comm retCode=\(ret)")
                if ret == 0 { return }
                last = colderError("QQ 新建歌单失败 retCode=\(ret)")
            } catch { last = error }
            // 第一路可能已建成功但回包判失败（真机重复建《开车》+
            // 《开车_时间戳》）：走第二路前先回读列表，有同名即停。
            if web, let mine = try? await myPlaylists(),
               mine.contains(where: { $0.name == name }) {
                AppLog.info("歌单", "QQ新建歌单《\(name)》回读已存在，不走第二路")
                return
            }
        }
        throw last ?? colderError("QQ 新建歌单失败")
    }

    func deletePlaylist(_ playlist: Playlist) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，先登录") }
        guard let dirId = Int(playlist.ownerId), dirId > 0 else {
            throw colderError("QQ 歌单缺 dirId，刷新我的歌单后再删")
        }
        var last: Error?
        for web in [true, false] {
            do {
                let data = web
                    ? try await musicuWebAuth(module: "music.musicasset.PlaylistBaseWrite",
                                              method: "DelPlaylist", param: ["dirId": dirId])
                    : try await musicuAuth(module: "music.musicasset.PlaylistBaseWrite",
                                           method: "DelPlaylist", param: ["dirId": dirId])
                let ret = cdInt(data, "retCode")
                AppLog.info("歌单", "QQ删除歌单《\(playlist.name)》\(web ? "网页" : "安卓")comm retCode=\(ret)")
                if ret == 0 { return }
                last = colderError("QQ 删除歌单失败 retCode=\(ret)")
            } catch { last = error }
            if web, let mine = try? await myPlaylists(),
               !mine.contains(where: { Int($0.ownerId) == dirId }) {
                AppLog.info("歌单", "QQ删除歌单《\(playlist.name)》回读已消失，不走第二路")
                return
            }
        }
        throw last ?? colderError("QQ 删除歌单失败")
    }

    func search(_ query: String) async throws -> [Track] { try await search(query, page: 0) }

    func search(_ query: String, page: Int) async throws -> [Track] {
        let s = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return [] }
        let searchId = String(Int.random(in: 1...9)) + qqRandomDigits(17)
        let comm: [String: Any] = ["ct": 11, "cv": "1003006", "v": "1003006",
                                   "tmeAppID": "qqmusiclight", "nettype": "NETWORK_WIFI",
                                   "udid": "0", "uid": "0"]
        var lastError: Error?
        // 大响应在传输中可能被截断：重试时减半每页条数（20→10→5）。
        for (attempt, wait, n) in [(0, 0, 20), (1, 1200, 20), (2, 2500, 10)] {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000)) }
            do {
                let param: [String: Any] = [
                    "search_id": searchId, "remoteplace": "search.android.keyboard", "query": s,
                    "search_type": 7, "num_per_page": n, "page_num": page + 1,
                    "highlight": 0, "nqc_flag": 0, "page_id": page + 1, "grp": 1,
                ]
                let data = try await musicu(comm: comm, module: "music.search.SearchCgiService",
                                            method: "DoSearchForQQMusicLite", param: param,
                                            headers: ["Cookie": "tmeLoginType=-1", "User-Agent": Self.qqLiteUA])
                let body = cdDict(data, "body")
                let items = (body["item_song"] as? [[String: Any]]) ?? []
                let tracks = items.compactMap { qqTrack($0) }
                AppLog.info("搜索", "QQ《\(s)》第\(page + 1)页 \(tracks.count) 首 总数=\(cdInt(body, "total"))")
                return tracks
            } catch {
                lastError = error
            }
        }
        throw lastError ?? colderError("QQ 搜索失败")
    }

    // MARK: 取链

    private func qqVkeyPrefixExt(quality: String) -> (String, String) {
        switch quality {
        case "m4a": return ("C400", "m4a")
        case "320": return ("M800", "mp3")
        case "ape": return ("A000", "ape")
        case "flac": return ("F000", "flac")
        case "master": return ("AI00", "flac")
        case "atmos51": return ("Q001", "flac")
        case "atmos20": return ("Q000", "flac")
        case "hires": return ("RS01", "flac")
        default: return ("M500", "mp3")
        }
    }

    /// 文件名四种形态一次全送（照 Coda 网页版流程）：prefix+songmid+media_mid、
    /// prefix+media_mid、prefix+songmid+songmid、prefix+songmid。只送第一种时
    /// 部分年代的歌 purl 恒空，看着像付费/登录问题，其实是文件名没对上。
    private func qqVkeyFilenames(quality: String, mid: String, mediaMid: String) -> [String] {
        let (prefix, ext) = qqVkeyPrefixExt(quality: quality)
        var seen = Set<String>()
        return ["\(prefix)\(mid)\(mediaMid).\(ext)",
                "\(prefix)\(mediaMid).\(ext)",
                "\(prefix)\(mid)\(mid).\(ext)",
                "\(prefix)\(mid).\(ext)"].filter { seen.insert($0).inserted }
    }

    /// 网页版 CgiGetVkey（照 Coda 流程）：GET musicu，comm ct19+authst+g_tk
    /// （匿名 ct24），整罐 Cookie，loginflag 按登录态。旧版登录走安卓
    /// UrlGetVkey，网页扫码换的 musickey 在那条通道上 purl 全档为空，
    /// 界面误报成登录/取链失败；网页通道与凭证来源一致，先走它。
    private func vkeyWebRequest(mid: String, filenames: [String], guid: String) async throws -> [String: Any] {
        var comm: [String: Any] = ["uin": Int(credentialMusicId()) ?? 0,
                                   "format": "json",
                                   "ct": isLoggedIn ? 19 : 24, "cv": 0,
                                   "g_tk": qqGtk()]
        if isLoggedIn { comm["authst"] = credential["musickey"] ?? "" }
        let payload: [String: Any] = [
            "comm": comm,
            "req": ["module": "CDN.SrfCdnDispatchServer", "method": "GetCdnDispatch",
                    "param": ["guid": guid, "calltype": 0, "userip": ""]],
            "req_0": ["module": "vkey.GetVkeyServer", "method": "CgiGetVkey",
                      "param": ["filename": filenames, "guid": guid,
                                "songmid": Array(repeating: mid, count: filenames.count),
                                "songtype": Array(repeating: 0, count: filenames.count),
                                "uin": isLoggedIn ? credentialMusicId() : "0",
                                "loginflag": isLoggedIn ? 1 : 0, "platform": "20"]],
        ]
        guard let dataJson = ColderHTTP.jsonData(payload),
              let dataStr = String(data: dataJson, encoding: .utf8) else {
            throw colderError("QQ vkey 请求构造失败")
        }
        var comps = URLComponents(string: Self.musicuURL)
        comps?.queryItems = [URLQueryItem(name: "format", value: "json"),
                             URLQueryItem(name: "data", value: dataStr)]
        guard let url = comps?.url else { throw colderError("QQ vkey 请求构造失败") }
        var headers = ["Referer": "https://y.qq.com/",
                       "Origin": "https://y.qq.com",
                       "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0"]
        if isLoggedIn, let cookie = ColderCredentials.cookieHeader(for: .qq) {
            headers["Cookie"] = cookie
        } else {
            headers["Cookie"] = "uin=0; qqmusic_fromtag=66"
        }
        let (respData, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(respData),
              let req0 = obj["req_0"] as? [String: Any],
              let d = req0["data"] as? [String: Any] else {
            throw colderError("QQ vkey 网页通道上游错误 HTTP \(resp.statusCode)")
        }
        if cdInt(req0, "code") != 0 {
            AppLog.warn("取链-QQ", "vkey 网页通道 code=\(cdInt(req0, "code")) subcode=\(cdInt(req0, "subcode"))")
        }
        return d
    }

    private func vkeyRequest(mid: String, mediaMid: String, quality: String, guid: String) async throws -> [String: Any] {
        let filenames = qqVkeyFilenames(quality: quality, mid: mid, mediaMid: mediaMid)
        // 网页通道先试；回了 purl 就用，空/失败再退安卓 UrlGetVkey（登录）
        // 或匿名 UCommon，两路都空才算这一档没链接。
        do {
            let data = try await vkeyWebRequest(mid: mid, filenames: filenames, guid: guid)
            if urlFromVkey(data, mid: mid).purl != nil { return data }
            AppLog.debug("取链-QQ", "档位 \(quality) 网页 vkey purl 空，退安卓通道")
        } catch {
            if isCancellationError(error) || Task.isCancelled { throw CancellationError() }
            AppLog.warn("取链-QQ", "档位 \(quality) 网页 vkey 失败：\(AppLog.scrub(error.localizedDescription))，退安卓通道")
        }
        if isLoggedIn {
            return try await musicuAuth(module: "music.vkey.GetVkey", method: "UrlGetVkey",
                                        param: ["filename": filenames, "guid": guid,
                                                "songmid": Array(repeating: mid, count: filenames.count),
                                                "songtype": Array(repeating: 0, count: filenames.count),
                                                "uin": credentialMusicId(), "ctx": 0])
        }
        let data: [String: Any] = [
            "req_0": ["module": "vkey.GetVkeyServer", "method": "CgiGetVkey",
                      "param": ["filename": filenames, "guid": "1429839143",
                                "songmid": Array(repeating: mid, count: filenames.count),
                                "songtype": Array(repeating: 0, count: filenames.count),
                                "uin": "0", "loginflag": 1, "platform": "20"]],
            "loginUin": "0",
            "comm": ["uin": "0", "format": "json", "ct": 24, "cv": 0],
        ]
        return try await ucommon(data: data)
    }

    private func urlFromVkey(_ data: [String: Any], mid: String) -> (url: String?, purl: String?) {
        guard let midurlinfo = data["midurlinfo"] as? [[String: Any]] else { return (nil, nil) }
        // RS02 前缀是试听片段文件名：无权益时上游可能只回
        // RS02 的 purl。旧版注释写了不顶试听、代码却没过滤，
        // 试听链被当整首接受且兜底不触发。见 RS02 直接跳过，
        // 全档无整首就抛错走云盘/LX。
        func isTrialPurl(_ p: String) -> Bool {
            let name = (p as NSString).lastPathComponent
            return name.hasPrefix("RS02")
        }
        var purl: String?
        for info in midurlinfo where cdStr(info, "songmid") == mid {
            let candidate = cdStr(info, "purl")
            if candidate.isEmpty { continue }
            if isTrialPurl(candidate) {
                AppLog.warn("取链-QQ", "上游只回 RS02 试听片段，不接受，转降档/兜底")
                continue
            }
            purl = candidate; break
        }
        if purl == nil || purl!.isEmpty {
            purl = midurlinfo.compactMap { cdStr($0, "purl") }
                .first(where: { !$0.isEmpty && !isTrialPurl($0) })
        }
        guard let p = purl, !p.isEmpty else { return (nil, nil) }
        if let sip = data["sip"] as? [String] {
            let domain = sip.first(where: { !$0.hasPrefix("http://ws") }) ?? sip.first
            if let domain, !domain.isEmpty { return (domain + p, p) }
        }
        return (nil, p)
    }

    private func probeURL(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        do {
            let (_, resp) = try await ColderHTTP.fetch(url: url, headers: ["Range": "bytes=0-0"], timeout: 5)
            return (200...299).contains(resp.statusCode) || resp.statusCode == 206
        } catch {
            return false
        }
    }

    private func cdnFallbackUrl(purl: String, guid: String) async -> String {
        var candidates: [String] = ["http://sjy6.stream.qqmusic.qq.com/"]
        if let d = try? await musicuAnon(module: "music.audioCdnDispatch.cdnDispatch", method: "GetCdnDispatch",
                                         param: ["guid": guid, "uid": "0", "use_new_domain": 1, "use_ipv6": 1]),
           let sip = d["sip"] as? [String] {
            candidates.append(contentsOf: sip.filter { $0 != "http://sjy6.stream.qqmusic.qq.com/" })
        }
        candidates.append("http://dl.stream.qqmusic.qq.com/")
        for domain in candidates {
            if await probeURL(domain + purl) { return domain + purl }
        }
        return "http://dl.stream.qqmusic.qq.com/" + purl
    }

    /// 档位 ladder 自上而下：master → atmos51 → atmos20 → hires → flac → 320 → 128。
    /// 一档超时/断网立刻停链（同网只会一样慢）；凭证被拒停链；上游正常回答
    /// 但没给链接则记空、继续降档。返回实际命中档位。
    /// 注意：只出整首地址；试听片段（RS02）不顶上——拿不到整首就抛错走 LX 兜底。
    func streamURL(for track: Track) async throws -> StreamInfo {
        AppLog.info("取链-QQ", "开始取链 《\(track.title)》-\(track.artist) sid长度=\(track.sid.count) 请求档位=\(track.quality ?? "未指定") 已登录=\(isLoggedIn)")
        let mid = track.sid
        // 云盘原文件（matched=2，未匹配曲库）：sid 是 file_id 不是 songmid，
        // 走 vkey/详情只会 404+purl 空、误报登录失败。直接写清原因，
        // 不进官方/云盘/LX 循环（播放层对 qqcloud: 前缀同样短路）。
        if mid.hasPrefix("qqcloud:") {
            AppLog.warn("取链-QQ", "云盘原文件未匹配曲库，无官方播放链 《\(track.title)》")
            throw colderError("QQ 云盘原文件未匹配曲库，暂无播放链（不是登录问题）")
        }
        let detail = await songDetail(mid: mid)
        AppLog.debug("取链-QQ", "单曲详情 \(detail == nil ? "未拿到" : "已拿到") media_mid与sid相同=\(cdStr(cdDict(detail ?? [:], "file"), "media_mid").isEmpty || cdStr(cdDict(detail ?? [:], "file"), "media_mid") == mid) size_flac=\(cdInt(cdDict(detail ?? [:], "file"), "size_flac")) size_320mp3=\(cdInt(cdDict(detail ?? [:], "file"), "size_320mp3"))")
        let file = cdDict(detail ?? [:], "file")
        let mediaMid = cdStr(file, "media_mid").isEmpty ? mid : cdStr(file, "media_mid")
        let ladder = ["master", "atmos51", "atmos20", "hires", "flac", "320", "128"]
        let start: Int
        if let q = track.quality?.lowercased() {
            switch q {
            case "atmos": start = 1
            case "master": start = 0
            case "hires": start = ladder.firstIndex(of: "hires") ?? 3
            case "flac": start = ladder.firstIndex(of: "flac") ?? 4
            case "320k": start = ladder.firstIndex(of: "320") ?? 5
            case "128k": start = ladder.firstIndex(of: "128") ?? 6
            default: start = isLoggedIn ? 4 : 6
            }
        } else {
            // 未指定档位：登录从 flac 起试（file.size 标了 flac 才真有），游客只试 128。
            if isLoggedIn, cdInt(file, "size_flac") > 0 { start = 4 }
            else if isLoggedIn, cdInt(file, "size_320mp3") > 0 { start = 5 }
            else { start = 6 }
        }
        let guid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var sawEmpty = false
        AppLog.debug("取链-QQ", "档位 ladder 起点=\(ladder[start])（\(start)/\(ladder.count - 1)）通道=网页CgiGetVkey+安卓兜底 已登录=\(isLoggedIn)")
        for attemptQuality in ladder[start...] {
            AppLog.debug("取链-QQ", "尝试档位 \(attemptQuality) 文件名前缀=\(qqVkeyPrefixExt(quality: attemptQuality).0)")
            do {
                let data = try await vkeyRequest(mid: mid, mediaMid: mediaMid, quality: attemptQuality, guid: guid)
                let (url, purl) = urlFromVkey(data, mid: mid)
                if let url {
                    AppLog.info("取链-QQ", "取链成功 档位=\(attemptQuality) 归一档位=\(qualityLabel(attemptQuality)) 地址=\(AppLog.safeURLString(url)) 长度=\(url.count)")
                    return StreamInfo(url: URL(string: url)!, quality: qualityLabel(attemptQuality), fromLX: false)
                }
                if let purl {
                    AppLog.warn("取链-QQ", "档位 \(attemptQuality) 只回 purl 无 sip 域名（purl长度=\(purl.count)），走 CDN 兜底探测")
                    let fallback = await cdnFallbackUrl(purl: purl, guid: guid)
                    AppLog.info("取链-QQ", "CDN 兜底取链成功 档位=\(attemptQuality) 归一档位=\(qualityLabel(attemptQuality)) 地址=\(AppLog.safeURLString(fallback)) 长度=\(fallback.count)")
                    return StreamInfo(url: URL(string: fallback)!, quality: qualityLabel(attemptQuality), fromLX: false)
                }
                AppLog.warn("取链-QQ", "档位 \(attemptQuality) 上游未给链接（purl 为空），降档继续")
                sawEmpty = true
            } catch let e as NSError where e.domain == NSURLErrorDomain && [-1001, -1003, -1004, -1005, -1006, -1009, -1200].contains(e.code) {
                // 传输失败：停链，播放层以后重试（不拿试听顶上）。
                AppLog.error("取链-QQ", "档位 \(attemptQuality) 传输失败 NSURLError code=\(e.code)，停链")
                throw colderError("QQ 取链网络失败")
            } catch {
                if isCancellationError(error) || Task.isCancelled {
                    AppLog.debug("取链-QQ", "档位 \(attemptQuality) 已取消（切歌），停降档")
                    throw CancellationError()
                }
                // 凭证被拒（1000/104400/104401）停链；其余业务错继续降档。
                if let msg = (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String,
                   msg.contains("code=1000") || msg.contains("code=104400") || msg.contains("code=104401") {
                    AppLog.error("取链-QQ", "档位 \(attemptQuality) 凭证被拒：\(AppLog.scrub(msg))，停链")
                    throw colderError("QQ 登录校验被拒，请重新登录")
                }
                AppLog.warn("取链-QQ", "档位 \(attemptQuality) 失败：\(AppLog.scrub(error.localizedDescription))，降档继续")
                continue
            }
        }
        AppLog.error("取链-QQ", "全部档位取链失败 《\(track.title)》-\(track.artist) 曾回空链接=\(sawEmpty) 已登录=\(isLoggedIn)")
        // 全档 purl 空且接口正常回答 = 权益问题（非会员付费/版权），
        // 不是登录失效，界面写清，不误报。
        if sawEmpty {
            throw colderError(isLoggedIn
                ? "QQ 官方未给链接（非会员/付费或版权限制）"
                : "QQ 官方未给链接（需会员/付费或版权限制）")
        }
        throw colderError("QQ 取链失败")
    }

    private func qualityLabel(_ tier: String) -> String {
        switch tier {
        case "master": return "臻品母带"
        case "atmos51", "atmos20": return "全景声"
        case "hires": return "Hi-Res"
        case "flac": return "flac"
        case "320": return "320k"
        default: return "128k"
        }
    }

    // MARK: 歌词（QRC 解密）

    func lyrics(for track: Track) async throws -> [LyricLine] {
        // 云盘原文件无曲库 mid，没有歌词接口可打，直接空，不误报。
        if track.sid.hasPrefix("qqcloud:") { return [] }
        // QRC 先试（逐字）；详情/id/解密任何一步空都退旧接口
        // fcg_query_lyric_new（base64 LRC，只需 songmid，2026-12-13
        // 本地实测《唉声叹气》回完整 LRC）。旧版 QRC 一空就 0 行。
        if let detail = await songDetail(mid: track.sid),
           let t = qqTrack(detail, requireCover: false),
           let songId = detail["id"] as? Int ?? (detail["id"] as? NSNumber)?.intValue,
           songId > 0 {
            do {
                let data = try await lyricMusicu(songId: songId, songName: t.title, albumName: t.album,
                                                 singerName: t.artist, interval: Int(t.duration))
                let hex = cdStr(data, "lyric")
                if let qrc = Self.qrcDecryptHex(hex), !qrc.isEmpty {
                    var lines = Self.qrcLines(qrc).map { ql in
                        LyricLine(time: Double(ql.startMs) / 1000, text: ql.text,
                                  words: ql.words.map {
                                      LyricWord(text: $0.text,
                                                start: Double($0.startMs) / 1000,
                                                duration: max(0.05, Double($0.durMs) / 1000))
                                  })
                    }.filter { !$0.text.isEmpty }
                    // 翻译 trans 同为 QRC 密文，解得开才并入。
                    if let transHex = data["trans"] as? String,
                       let transQrc = Self.qrcDecryptHex(transHex), !transQrc.isEmpty {
                        let transLines = parseLRC(Self.qrcToLrc(transQrc))
                        lines = mergeLyricTranslation(lines, translation: transLines)
                    }
                    let wordCount = lines.reduce(0) { $0 + $1.words.count }
                    AppLog.info("歌词", "QQ QRC 解密成功 密文长度=\(hex.count) 明文长度=\(qrc.count) 解析 \(lines.count) 行 逐字词数=\(wordCount) 逐字=\(wordCount > 0)")
                    if !lines.isEmpty { return lines }
                } else {
                    AppLog.warn("歌词", "QQ QRC 解密为空 密文长度=\(hex.count)，退旧歌词接口")
                }
            } catch {
                if isCancellationError(error) || Task.isCancelled {
                    AppLog.debug("歌词", "QQ QRC 已取消（切歌）")
                    return []
                }
                AppLog.warn("歌词", "QQ QRC 接口失败：\(AppLog.scrub(error.localizedDescription))，退旧歌词接口")
            }
        } else {
            if Task.isCancelled { return [] }
            AppLog.warn("歌词", "QQ 详情/id 未拿到，退旧歌词接口")
        }
        return await lyricLegacy(mid: track.sid)
    }

    /// 旧歌词接口：GET c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg，
    /// 回 base64 LRC。匿名可读，只需 songmid。
    private func lyricLegacy(mid: String) async -> [LyricLine] {
        var comps = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
        comps?.queryItems = [
            URLQueryItem(name: "songmid", value: mid),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
            URLQueryItem(name: "g_tk", value: String(qqGtk())),
        ]
        guard let url = comps?.url else { return [] }
        do {
            let (data, resp) = try await ColderHTTP.fetch(
                url: url,
                headers: ["Referer": "https://y.qq.com/",
                          "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"],
                timeout: 15)
            guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data),
                  cdInt(obj, "code") == 0 else {
                AppLog.warn("歌词", "QQ 旧歌词接口上游错误 HTTP \(resp.statusCode)")
                return []
            }
            let b64 = cdStr(obj, "lyric")
            guard let raw = Data(base64Encoded: b64),
                  let text = String(data: raw, encoding: .utf8) else {
                AppLog.warn("歌词", "QQ 旧歌词接口回空 base64长度=\(b64.count)")
                return []
            }
            let lines = parseLRC(text)
            AppLog.debug("歌词", "QQ 旧歌词接口解析 \(lines.count) 行")
            return lines
        } catch {
            if isCancellationError(error) || Task.isCancelled {
                AppLog.debug("歌词", "QQ 旧歌词接口已取消（切歌）")
            } else {
                AppLog.warn("歌词", "QQ 旧歌词接口失败：\(AppLog.scrub(error.localizedDescription))")
            }
            return []
        }
    }

    private func lyricMusicu(songId: Int, songName: String, albumName: String,
                             singerName: String, interval: Int) async throws -> [String: Any] {
        func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
        let body: [String: Any] = [
            "comm": ["ct": 11, "cv": "1003006", "v": "1003006", "os_ver": "15",
                     "tmeAppID": "qqmusiclight", "nettype": "NETWORK_WIFI",
                     "udid": "0", "uid": "0"],
            "request": ["method": "GetPlayLyricInfo",
                        "module": "music.musichallSong.PlayLyricInfo",
                        "param": ["songID": songId, "songName": b64(songName),
                                  "albumName": b64(albumName), "singerName": b64(singerName),
                                  "interval": interval, "crypt": 1, "qrc": 1, "qrc_t": 0,
                                  "trans": 1, "trans_t": 0, "roma": 1, "roma_t": 0,
                                  "lrc_t": 0, "type": 0, "ct": 19, "cv": 2111]]]
        guard let bodyData = ColderHTTP.jsonData(body),
              let url = URL(string: Self.musicuURL) else {
            throw colderError("QQ 歌词请求构造失败")
        }
        let headers = ["Content-Type": "application/json",
                       "Cookie": "tmeLoginType=-1;",
                       "User-Agent": "okhttp/3.14.9"]
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, method: "POST", body: bodyData, timeout: 20)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data),
              cdInt(obj, "code") == 0,
              let req = obj["request"] as? [String: Any], cdInt(req, "code") == 0,
              let d = req["data"] as? [String: Any] else {
            throw colderError("QQ 歌词上游错误")
        }
        return d
    }

    // MARK: QRC 解密（QQ 版 3DES：标准 DES 流程 + 两处 QQ 偏差）
    //
    // 偏差：① 数据块与密钥在进 DES 前、出 DES 后，各按「每 4 字节半区内
    // 字节倒序」重排；② 密钥编排 PC-2 取 D 半区时下标多 1（标准是值-28，
    // 这里是值-27，越界的那一位恒为 0）；③ S 盒两处非标准值
    // （S2[23]=15、S4[53]=10，标准为 14、1，已在 qqSBoxes 内）。
    // 其余（IP/FP/E/P/PC-1/轮次）均为标准 DES（FIPS 46-3 表）。
    static func qrcDecryptHex(_ hex: String) -> String? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        guard !bytes.isEmpty else { return nil }
        // QQ 变体 3DES 先试；解不开退标准 3DES（CommonCrypto，
        // ECB 无填充）再 inflate，真机 QRC 解密为空时多一条路。
        // 2026-12-14 本地实测（匿名拉《城府》密文 6672，与真机日志
        // 同长）：QQ 变体 DES 解出 78 9c 开头的 zlib 流，本地 zlib
        // 解出 QrcInfos XML（LyricContent 内逐字行）。DES 本身是对
        // 的，真机两路都空卡在解压：colderZlibInflate 走 Compression
        // 框架，酷狗 KRC 同函数真机 44/44 同样失败。改走系统 zlib
        // 流式 inflate（windowBits 47 自动认 zlib 头，流尾 0 填充
        // 在 stream-end 后自动忽略），不再依赖 Compression 框架。
        let variants: [(String, Data)] = [
            ("QQ变体3DES", Data(qqTripleDESDecrypt(bytes, key: Array(qrcKey24.utf8)))),
            ("标准3DES", standardTripleDESDecrypt(bytes) ?? Data()),
        ]
        for (name, decrypted) in variants where !decrypted.isEmpty {
            let head = decrypted.prefix(4).map { String(format: "%02x", $0) }.joined()
            if let inflated = qrcInflate(decrypted),
               let text = String(data: inflated, encoding: .utf8), !text.isEmpty {
                AppLog.debug("歌词", "QQ QRC \(name) 解密头=\(head) inflate=\(inflated.count)字节")
                return qrcExtractContent(text)
            }
            if let text = String(data: decrypted, encoding: .utf8),
               text.contains("[") { return qrcExtractContent(text) }
            AppLog.warn("歌词", "QQ QRC \(name) inflate 失败 解密头=\(head) 解密长度=\(decrypted.count)")
        }
        AppLog.warn("歌词", "QQ QRC 两路解密都空 密文长度=\(clean.count)")
        return nil
    }

    /// 解密后是 QrcInfos XML，逐字行在 LyricContent 属性里；旧
    /// 格式直接是逐字行文本。抽不出属性就原样返回（qrcLines 能
    /// 从 XML 的换行后逐行认出 [起点,持续] 行）。
    static func qrcExtractContent(_ text: String) -> String {
        guard let start = text.range(of: "LyricContent=\"") else { return text }
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: "\"") else { return text }
        let content = String(rest[..<end.lowerBound])
        return content.isEmpty ? text : content
    }

    /// 系统 zlib 流式解压：先 windowBits=47（自动 zlib/gzip 头），
    /// 失败再剥 78 xx 头 + adler 尾走 raw deflate（-15）。
    static func qrcInflate(_ data: Data) -> Data? {
        if let out = zlibInflate(data, windowBits: 47) { return out }
        var trimmed = data
        while trimmed.last == 0 { trimmed.removeLast() }
        if trimmed.count > 6, trimmed[0] == 0x78 {
            if let out = zlibInflate(Data(trimmed.dropFirst(2).dropLast(4)), windowBits: -15) { return out }
            if let out = zlibInflate(Data(trimmed.dropFirst(2)), windowBits: -15) { return out }
        }
        return nil
    }

    private static func zlibInflate(_ data: Data, windowBits: Int32) -> Data? {
        guard !data.isEmpty else { return nil }
        var stream = z_stream()
        stream.zalloc = nil
        stream.zfree = nil
        stream.opaque = nil
        guard inflateInit2_(&stream, windowBits, zlibVersion(),
                            Int32(MemoryLayout<z_stream>.stride)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        let chunkSize = 65536
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        let ok: Bool = data.withUnsafeBytes { src in
            guard let base = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)
            while true {
                let produced: Int = chunk.withUnsafeMutableBufferPointer { dst in
                    stream.next_out = dst.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    let status = inflate(&stream, Z_NO_FLUSH)
                    let count = chunkSize - Int(stream.avail_out)
                    if count > 0, let p = dst.baseAddress {
                        out.append(p, count: count)
                    }
                    return status == Z_STREAM_END ? -1 : (status == Z_OK ? count : -2)
                }
                if produced == -1 { return true }
                if produced == -2 { return false }
                if produced == 0 && stream.avail_in == 0 { return false }
            }
        }
        return ok && !out.isEmpty ? out : nil
    }

    static let qrcKey24 = "!@#)(*$%123ZXC!@!@#)(NHL"

    private static func standardTripleDESDecrypt(_ bytes: [UInt8]) -> Data? {
        let key = Array(qrcKey24.utf8)
        var out = Data(count: bytes.count + 8)
        var moved = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            bytes.withUnsafeBufferPointer { inPtr in
                key.withUnsafeBufferPointer { keyPtr in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithm3DES),
                            CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil,
                            inPtr.baseAddress, bytes.count,
                            outPtr.baseAddress, bytes.count + 8, &moved)
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { return nil }
        out.count = moved
        return out
    }

    /// QQ 版 3DES 解密：DES-EDE 顺序 D(K3) → E(K2) → D(K1)，每组独立
    ///（ECB 式分组，末组不足 8 字节补 0）。
    static func qqTripleDESDecrypt(_ data: [UInt8], key key24: [UInt8]) -> [UInt8] {
        guard key24.count == 24 else { return data }
        var out = [UInt8]()
        out.reserveCapacity(data.count)
        var i = 0
        while i < data.count {
            var block = Array(data[i..<min(i + 8, data.count)])
            let validCount = block.count
            while block.count < 8 { block.append(0) }
            var t = qqDESBlock(block, key: Array(key24[16..<24]), decrypt: true)
            t = qqDESBlock(t, key: Array(key24[8..<16]), decrypt: false)
            t = qqDESBlock(t, key: Array(key24[0..<8]), decrypt: true)
            out.append(contentsOf: t.prefix(validCount))
            i += 8
        }
        return out
    }

    static func qqDESBlock(_ block: [UInt8], key key8: [UInt8], decrypt: Bool) -> [UInt8] {
        guard block.count == 8, key8.count == 8 else { return block }
        let inBytes = qqReverseHalves(block)
        let keyBytes = qqReverseHalves(key8)
        var v = qqPermute(qqU64BE(inBytes), table: qqIPTable, inputBits: 64)
        var left = UInt32(v >> 32)
        var right = UInt32(v & 0xFFFFFFFF)
        var subkeys = qqDESSubkeys(keyBytes)
        if decrypt { subkeys.reverse() }
        for k in subkeys {
            let next = left ^ qqDESRound(right, subkey: k)
            left = right
            right = next
        }
        v = (UInt64(right) << 32) | UInt64(left)
        let out = qqBytesBE(qqPermute(v, table: qqFPTable, inputBits: 64))
        return qqReverseHalves(out)
    }

    static func qqReverseHalves(_ b: [UInt8]) -> [UInt8] {
        guard b.count == 8 else { return b }
        return [b[3], b[2], b[1], b[0], b[7], b[6], b[5], b[4]]
    }

    static func qqPermute(_ value: UInt64, table: [Int], inputBits: Int) -> UInt64 {
        var out: UInt64 = 0
        for pos in table {
            out = (out << 1) | ((value >> (inputBits - 1 - pos)) & 1)
        }
        return out
    }

    static func qqDESSubkeys(_ keyBytes: [UInt8]) -> [UInt64] {
        let kb = qqU64BE(keyBytes)
        var c = qqPermute(kb, table: qqPC1CTable, inputBits: 64)
        var d = qqPermute(kb, table: qqPC1DTable, inputBits: 64)
        var out: [UInt64] = []
        for shift in qqDESShifts {
            c = ((c << shift) | (c >> (28 - shift))) & 0xFFFFFFF
            d = ((d << shift) | (d >> (28 - shift))) & 0xFFFFFFF
            var k: UInt64 = 0
            for i in 0..<24 {
                k = (k << 1) | ((c >> (27 - qqPC2Table[i])) & 1)
            }
            for i in 24..<48 {
                let idx = qqPC2Table[i] - 27
                let bit: UInt64 = (idx >= 0 && idx < 28) ? ((d >> (27 - idx)) & 1) : 0
                k = (k << 1) | bit
            }
            out.append(k)
        }
        return out
    }

    static func qqDESRound(_ r: UInt32, subkey: UInt64) -> UInt32 {
        let expanded = qqPermute(UInt64(r), table: qqETable, inputBits: 32)
        let x = expanded ^ subkey
        var s: UInt32 = 0
        for i in 0..<8 {
            let grp = Int((x >> (42 - 6 * i)) & 0x3F)
            let row = ((grp & 0x20) >> 4) | (grp & 1)
            let col = (grp >> 1) & 0xF
            s = (s << 4) | UInt32(qqSBoxes[i][row * 16 + col])
        }
        return UInt32(qqPermute(UInt64(s), table: qqPTable, inputBits: 32))
    }

    static func qqU64BE(_ b: [UInt8]) -> UInt64 {
        var v: UInt64 = 0
        for byte in b.prefix(8) { v = (v << 8) | UInt64(byte) }
        return v
    }

    static func qqBytesBE(_ v: UInt64) -> [UInt8] {
        (0..<8).map { UInt8((v >> (56 - 8 * $0)) & 0xFF) }
    }

    // DES 常量表（FIPS 46-3 标准表，0 基下标）
    static let qqIPTable = [57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7,56,48,40,32,24,16,8,0,58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,62,54,46,38,30,22,14,6]
    static let qqFPTable = [39,7,47,15,55,23,63,31,38,6,46,14,54,22,62,30,37,5,45,13,53,21,61,29,36,4,44,12,52,20,60,28,35,3,43,11,51,19,59,27,34,2,42,10,50,18,58,26,33,1,41,9,49,17,57,25,32,0,40,8,48,16,56,24]
    static let qqETable = [31,0,1,2,3,4,3,4,5,6,7,8,7,8,9,10,11,12,11,12,13,14,15,16,15,16,17,18,19,20,19,20,21,22,23,24,23,24,25,26,27,28,27,28,29,30,31,0]
    static let qqPTable = [15,6,19,20,28,11,27,16,0,14,22,25,4,17,30,9,1,7,23,13,31,26,2,8,18,12,29,5,21,10,3,24]
    static let qqPC1CTable = [56,48,40,32,24,16,8,0,57,49,41,33,25,17,9,1,58,50,42,34,26,18,10,2,59,51,43,35]
    static let qqPC1DTable = [62,54,46,38,30,22,14,6,61,53,45,37,29,21,13,5,60,52,44,36,28,20,12,4,27,19,11,3]
    static let qqPC2Table = [13,16,10,23,0,4,2,27,14,5,20,9,22,18,11,3,25,7,15,6,26,19,12,1,40,51,30,36,46,54,29,39,50,44,32,47,43,48,38,55,33,52,45,41,49,35,28,31]
    static let qqDESShifts = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1]
    static let qqSBoxes: [[Int]] = [
        [14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7,0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8,4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0,15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13],
        [15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10,3,13,4,7,15,2,8,15,12,0,1,10,6,9,11,5,0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15,13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9],
        [10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8,13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1,13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7,1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12],
        [7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15,13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9,10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4,3,15,0,6,10,10,13,8,9,4,5,11,12,7,2,14],
        [2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9,14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6,4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14,11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3],
        [12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11,10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8,9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6,4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13],
        [4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1,13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6,1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2,6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12],
        [13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7,1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2,7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8,2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11],
    ]

    /// QRC → LRC：`[mm:ss.xx]行文本`。
    static func qrcToLrc(_ qrc: String) -> String {
        qrcLines(qrc).map { line in
            let mm = line.startMs / 60000
            let ss = Double(line.startMs % 60000) / 1000.0
            return "[\(String(format: "%02d:%05.2f", mm, ss))]\(line.text)"
        }.joined(separator: "\n")
    }

    struct QQRCLine {
        var startMs: Int
        var durMs: Int
        var words: [(startMs: Int, durMs: Int, text: String)]
        var text: String
    }

    /// QRC 一行：`[起点ms,持续ms](起点ms,持续ms[,0])字…`，词起点为绝对毫秒。
    static func qrcLines(_ qrc: String) -> [QQRCLine] {
        guard !qrc.isEmpty else { return [] }
        let headRe = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        let tagRe = try? NSRegularExpression(pattern: #"\((\d+),(\d+)(?:,\d+)?\)"#)
        var out: [QQRCLine] = []
        for raw in qrc.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let headRe else { continue }
            let ns = line as NSString
            guard let m = headRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges == 4,
                  let start = Int(ns.substring(with: m.range(at: 1))),
                  let dur = Int(ns.substring(with: m.range(at: 2))) else { continue }
            let rest = ns.substring(with: m.range(at: 3))
            let rns = rest as NSString
            let matches = tagRe?.matches(in: rest, range: NSRange(location: 0, length: rns.length)) ?? []
            var words: [(startMs: Int, durMs: Int, text: String)] = []
            // QRC 格式：字(起点,持续)字(起点,持续)，文字在
            // 自己的时间标签之前（旧解析取标签后文字，逐字
            // 整体错位一格）。
            var cursor = 0
            for tm in matches {
                guard tm.numberOfRanges == 3,
                      let s = Int(rns.substring(with: tm.range(at: 1))),
                      let d = Int(rns.substring(with: tm.range(at: 2))) else { continue }
                let text = rns.substring(with: NSRange(location: cursor,
                                                       length: tm.range.location - cursor))
                cursor = tm.range.location + tm.range.length
                guard !text.isEmpty else { continue }
                words.append((startMs: s, durMs: d, text: text))
            }
            let text: String
            if words.isEmpty {
                text = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = words.map { $0.text }.joined()
            }
            guard !text.isEmpty else { continue }
            out.append(QQRCLine(startMs: start, durMs: dur, words: words, text: text))
        }
        return out
    }

    // MARK: 歌单（端点见 Lizi QQ.swift 推荐歌单/歌单详情/我的歌单，只学流程）

    /// 封面 http 升 https、协议相对地址补 https。
    private func qqPlaylistCoverURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("//") { s = "https:" + s }
        if s.hasPrefix("http://") { s = "https://" + s.dropFirst("http://".count) }
        guard !s.isEmpty else { return nil }
        return URL(string: s)
    }

    /// 推荐歌单：musicu `music.playlist.PlaylistSquare` / `GetRecommendFeed`，
    /// param {From: 0, Size: 30}，匿名可读；条目在 List[].Playlist.basic
    /// （tid / title / cover{default,big,medium,small}_url / song_cnt /
    /// creator{nick}）。tid 即歌单 disstid，详情按 disstid 取曲。
    func recommendedPlaylists() async throws -> [Playlist] {
        do {
            let data = try await musicuAnon(module: "music.playlist.PlaylistSquare",
                                            method: "GetRecommendFeed",
                                            param: ["From": 0, "Size": 30])
            return cdArr(data, "List").compactMap { entry in
                let basic = cdDict(cdDict(entry, "Playlist"), "basic")
                let tid = cdInt(basic, "tid")
                guard tid > 0 else { return nil }
                let cover = cdDict(basic, "cover")
                let coverStr = cdFirstStr(cover, "default_url", "big_url", "medium_url", "small_url")
                let name = cdStr(basic, "title")
                return Playlist(
                    sid: String(tid), platform: .qq,
                    name: name.isEmpty ? "未命名歌单" : name,
                    coverURL: qqPlaylistCoverURL(coverStr),
                    trackCount: cdInt(basic, "song_cnt"),
                    creator: cdStr(cdDict(basic, "creator"), "nick")
                )
            }
        } catch {
            return []
        }
    }

    /// 我的歌单：musicu `music.musicasset.PlaylistBaseRead` /
    /// `GetPlaylistByUin`（param {uin}，登录态），回 v_playlist 自建歌单。
    /// sid 取 tid（即 disstid，详情取曲用），dirId 存进 ownerId 作详情兜底。
    /// 收藏歌单要 encryptUin 调 CgiGetPlaylistFavInfo，当前凭证字段
    /// （musickey/uin/loginType/cookie）不含 encryptUin，故只回自建。
    func myPlaylists() async throws -> [Playlist] {
        guard isLoggedIn else { return [] }
        let uin = credentialMusicId()
        guard !uin.isEmpty, uin != "0" else { return [] }
        do {
            let data = try await musicuAuth(module: "music.musicasset.PlaylistBaseRead",
                                            method: "GetPlaylistByUin",
                                            param: ["uin": uin])
            var seen = Set<String>()
            return cdArr(data, "v_playlist").compactMap { it in
                var sid = cdStrOrNum(it, "tid")
                if sid.isEmpty || sid == "0" { sid = cdStrOrNum(it, "dissid") }
                if sid.isEmpty || sid == "0" { sid = cdStrOrNum(it, "id") }
                guard !sid.isEmpty, sid != "0", !seen.contains(sid) else { return nil }
                seen.insert(sid)
                let name = cdFirstStr(it, "dirName", "dissname", "title", "name")
                var creator = cdFirstStr(it, "nickname", "nick")
                if creator.isEmpty {
                    creator = cdFirstStr(cdDict(it, "creator"), "nickname", "nick")
                }
                let trackCount = cdInt(it, "songNum") != 0 ? cdInt(it, "songNum")
                    : (cdInt(it, "songnum") != 0 ? cdInt(it, "songnum") : cdInt(it, "song_cnt"))
                return Playlist(
                    sid: sid, platform: .qq,
                    name: name.isEmpty ? "未命名歌单" : name,
                    coverURL: qqPlaylistCoverURL(cdFirstStr(it, "picUrl", "picurl", "cover", "logo", "pic")),
                    trackCount: trackCount,
                    creator: creator,
                    ownerId: cdStrOrNum(it, "dirId")
                )
            }
        } catch {
            return []
        }
    }

    /// 歌单歌曲：先网页 CGI fcg_ucc_getcdinfo_byids_cp（disstid 取曲，
    /// new_format=1，cdlist[0].songlist）；算法/私有歌单匿名 CGI 取不到时，
    /// 登录态再走 musicu `music.srfDissInfo.aiDissInfo` /
    /// `uniform_get_Dissinfo` 分页（song_begin/song_num/hasmore）；
    /// 仍空且 ownerId 带 dirId 时走 `music.srfDissInfo.DissInfo` /
    /// `CgiGetDiss`（disstid 0 + dirid）。三路都空回空，不编假数据。
    /// 本次取曲是否有接口明确回「歌单存在但 0 首」（新建空歌单）。
    private var qqConfirmedEmpty = false

    func playlistTracks(_ playlist: Playlist) async throws -> [Track] {
        let disstid = playlist.sid
        guard !disstid.isEmpty else { return [] }
        qqConfirmedEmpty = false
        if let tracks = await qqPlaylistTracksCGI(disstid: disstid), !tracks.isEmpty {
            return tracks
        }
        guard isLoggedIn else { return [] }
        if let tracks = await qqPlaylistTracksDissinfo(disstid: disstid), !tracks.isEmpty {
            return tracks
        }
        if let dirId = Int(playlist.ownerId), dirId > 0,
           let tracks = await qqPlaylistTracksDir(dirId: dirId), !tracks.isEmpty {
            return tracks
        }
        // sid 本身是 dirid（我喜欢 201 等自建歌单）时按 dirid 再取
        if let dirId = Int(disstid), dirId > 0, dirId < 100000,
           let tracks = await qqPlaylistTracksDir(dirId: dirId), !tracks.isEmpty {
            return tracks
        }
        // 第四路：CgiGetDiss disstid=sid（公开歌单，Coda 同款；
        // uniform_get_Dissinfo 对部分歌单回 code=10006，真机
        // 《抖音DJ热歌》三路都空就是这型）。enc_host_uin 带凭证
        // encryptUin（有才带），分页拉满。
        if let tid = Int(disstid), tid > 0,
           let tracks = await qqPlaylistTracksCgiDiss(tid: tid), !tracks.isEmpty {
            return tracks
        }
        // 区分新建空歌单与接口失败：接口明确回 0 首、或自建歌单
        // 列表里这张 songNum=0，都是真空歌单，显示暂无歌曲；
        // 应有歌曲却四路都空才是取曲失败报错。
        if qqConfirmedEmpty || playlist.trackCount == 0 {
            if playlist.trackCount == 0, !qqConfirmedEmpty, isLoggedIn {
                // trackCount=0 也可能是解析缺字段：回自建列表核对，
                // 列表里有这张且仍 0 首才判空，列表里应有歌则报错。
                let mine = (try? await myPlaylists()) ?? []
                if let row = mine.first(where: { $0.sid == disstid }) {
                    if row.trackCount > 0 {
                        AppLog.warn("QQ歌单", "四路取曲都空但自建列表显示应有 \(row.trackCount) 首 sid长度=\(disstid.count)，判取曲失败")
                        throw colderError("QQ 歌单歌曲取不到（接口回空/10006），点重试或换一张歌单")
                    }
                    AppLog.info("QQ歌单", "自建空歌单《\(playlist.name)》songNum=0，显示暂无歌曲")
                    return []
                }
                AppLog.warn("QQ歌单", "四路取曲都空且不在自建列表 sid长度=\(disstid.count) trackCount=0，判取曲失败")
                throw colderError("QQ 歌单歌曲取不到（接口回空/10006），点重试或换一张歌单")
            }
            AppLog.info("QQ歌单", "空歌单《\(playlist.name)》接口明确回0首，显示暂无歌曲")
            return []
        }
        AppLog.warn("QQ歌单", "四路取曲都空 sid长度=\(disstid.count) ownerId长度=\(playlist.ownerId.count) 应有=\(playlist.trackCount)首 已登录=\(isLoggedIn)")
        throw colderError("QQ 歌单歌曲取不到（接口回空/10006），点重试或换一张歌单")
    }

    /// 网页 CGI 取曲：GET c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg，
    /// 通用参数 format/outCharset/g_tk/loginUin/hostUin 等；登录时带整罐 Cookie。
    private func qqPlaylistTracksCGI(disstid: String) async -> [Track]? {
        let uin = isLoggedIn ? credentialMusicId() : "0"
        var comps = URLComponents(string: "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg")
        comps?.queryItems = [
            URLQueryItem(name: "disstid", value: disstid),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "json", value: "1"),
            URLQueryItem(name: "utf8", value: "1"),
            URLQueryItem(name: "onlysong", value: "0"),
            URLQueryItem(name: "new_format", value: "1"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "g_tk", value: "1124214810"),
            URLQueryItem(name: "loginUin", value: uin.isEmpty ? "0" : uin),
            URLQueryItem(name: "hostUin", value: uin.isEmpty ? "0" : uin),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "notice", value: "0"),
            URLQueryItem(name: "platform", value: "yqq.json"),
            URLQueryItem(name: "needNewCode", value: "0"),
        ]
        guard let url = comps?.url else { return nil }
        // 必须带浏览器 UA：只带 Referer（或 URLSession 默认 UA）时 CGI
        // 回 code -1、cdlist 为空，推荐歌单点进去一首歌都没有；带上
        // 浏览器 UA 后同参数回 code 0 + 完整 songlist（2026-12-11 实测）。
        var headers = ["Referer": "https://y.qq.com/",
                       "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"]
        if isLoggedIn, let cookie = ColderCredentials.cookieHeader(for: .qq) {
            headers["Cookie"] = cookie
        }
        do {
            let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 20)
            guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
                AppLog.warn("QQ歌单", "CGI取曲 http=\(resp.statusCode) 回包无法解析")
                return nil
            }
            let code = cdInt(obj, "code")
            let cd = cdArr(obj, "cdlist").first
            let songNum = cd.map { max(cdInt($0, "songnum"), cdInt($0, "total_song_num")) } ?? -1
            AppLog.info("QQ歌单", "CGI取曲 code=\(code) cdlist=\(cdArr(obj, "cdlist").count) songnum=\(songNum) songlist=\(cd.map { cdArr($0, "songlist").count } ?? -1)")
            guard code == 0, let cd else { return nil }
            let tracks = cdArr(cd, "songlist").compactMap { qqTrack($0) }
            if tracks.isEmpty && songNum == 0 { qqConfirmedEmpty = true }
            return tracks
        } catch {
            AppLog.warn("QQ歌单", "CGI取曲网络失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 登录态取曲：uniform_get_Dissinfo 分页拉 songlist（每页 1000，
    /// hasmore/total_song_num 判停，最多 10 页）。
    private func qqPlaylistTracksDissinfo(disstid: String) async -> [Track]? {
        var songs: [[String: Any]] = []
        var begin = 0
        for _ in 0..<10 {
            guard let data = try? await musicuAuth(
                module: "music.srfDissInfo.aiDissInfo", method: "uniform_get_Dissinfo",
                param: ["disstid": disstid, "userinfo": 1, "tag": 1, "orderlist": 1,
                        "song_begin": begin, "song_num": 1000,
                        "onlysonglist": 0, "enc_host_uin": ""]) else { break }
            let batch = cdArr(data, "songlist")
            if batch.isEmpty { break }
            songs.append(contentsOf: batch)
            begin += batch.count
            let total = cdInt(data, "total_song_num")
            if cdInt(data, "hasmore") != 1 { break }
            if total > 0 && songs.count >= total { break }
        }
        guard !songs.isEmpty else { return nil }
        return songs.compactMap { qqTrack($0) }
    }

    private func qqPlaylistTracksCgiDiss(tid: Int) async -> [Track]? {
        var songs: [[String: Any]] = []
        var begin = 0
        for _ in 0..<10 {
            var param: [String: Any] = ["disstid": tid, "dirid": 0, "tag": true,
                "song_begin": begin, "song_num": 1000,
                "userinfo": true, "orderlist": true,
                "enc_host_uin": credential["encryptUin"] ?? ""]
            if param["enc_host_uin"] as? String == "" { param["enc_host_uin"] = "" }
            guard let data = try? await musicuAuth(
                module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
                param: param) else { break }
            let batch = cdArr(data, "songlist")
            if batch.isEmpty {
                let total = max(cdInt(data, "total_song_num"), cdInt(data, "songnum"))
                AppLog.info("QQ歌单", "CgiGetDiss 回空 total_song_num=\(total) 数据键=\(data.keys.sorted().joined(separator: ","))")
                if total == 0 && data["songlist"] != nil { qqConfirmedEmpty = true }
                break
            }
            songs.append(contentsOf: batch)
            begin += batch.count
            if cdInt(data, "hasmore") != 1 { break }
        }
        AppLog.info("QQ歌单", "CgiGetDiss disstid取曲 \(songs.count) 首")
        guard !songs.isEmpty else { return nil }
        return songs.compactMap { qqTrack($0) }
    }

    /// 自建歌单按 dirId 取曲：CgiGetDiss（disstid 0 + dirid，
    /// enc_host_uin 传空串由服务端按登录会话认账号）。
    private func qqPlaylistTracksDir(dirId: Int) async -> [Track]? {
        guard let data = try? await musicuAuth(
            module: "music.srfDissInfo.DissInfo", method: "CgiGetDiss",
            param: ["disstid": 0, "dirid": dirId, "tag": true, "song_begin": 0,
                    "song_num": 1000, "userinfo": true, "orderlist": true,
                    "enc_host_uin": ""]) else { return nil }
        let tracks = cdArr(data, "songlist").compactMap { qqTrack($0) }
        return tracks.isEmpty ? nil : tracks
    }
    // MARK: 云盘（用户 2026-12-12 纠正：QQ 有网盘接口）
    /// QQ 云盘列表：musicu music.cloud.CloudSvr / GetCloudSongList
    /// （网页版云盘 XHR 同款，songList 行含 songName/singer/albumName/
    /// interval）。带登录 comm（authst=musickey）+ 整罐 Cookie。
    /// 本地实测未登录：模块存在，req_0 code=500003/510000（需登录），
    /// 不是接口不存在。行字段多形态兜底解析；sid 取 songMid/mid，
    /// 取链走通用 QQ streamURL（云盘歌对上曲库才可播，播不了上层
    /// 接着走落雪，不编假地址）。
    private func qqCloudWeb(param: [String: Any]) async throws -> [String: Any] {
        let payload: [String: Any] = [
            "comm": ["ct": 24, "cv": 0, "qq": credentialMusicId(),
                         "authst": credential["musickey"] ?? "",
                         "tmeLoginType": qqLoginType, "g_tk": qqGtk(), "uin": credentialMusicId()],
            "req_1": ["module": "music.cloud.CloudSvr",
                      "method": "GetCloudSongList", "param": param],
        ]
        guard let jsonData = ColderHTTP.jsonData(payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            throw colderError("QQ 云盘请求构造失败")
        }
        var comps = URLComponents(string: Self.musicuURL)
        comps?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "data", value: jsonStr),
        ]
        guard let url = comps?.url else { throw colderError("QQ 云盘请求构造失败") }
        var headers: [String: String] = [
            "Referer": "https://y.qq.com/",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
        ]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { headers["Cookie"] = cookie }
        let (respData, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 25)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(respData) else {
            throw colderError("QQ 云盘 HTTP \(resp.statusCode)")
        }
        let req = (obj["req_1"] as? [String: Any]) ?? (obj["req_0"] as? [String: Any]) ?? [:]
        let code = cdInt(req, "code")
        let subcode = cdInt(req, "subcode")
        AppLog.info("云盘", "QQ 云盘 GetCloudSongList code=\(code) subcode=\(subcode) req键=\(req.keys.sorted().joined(separator: ","))")
        guard code == 0, let d = req["data"] as? [String: Any] else {
            throw colderError("QQ 云盘上游拒绝 code=\(code) subcode=\(subcode)")
        }
        AppLog.info("云盘", "QQ 云盘 data键=\(d.keys.sorted().joined(separator: ","))")
        return d
    }

    /// 网页 comm（ct24）POST req_0 构造：comm 带 uin/authst/tmeLoginType，
    /// 整罐 Cookie，u6 主机（Coda QQ musicu 同款主机）。
    private func qqCloudComm24(param: [String: Any]) async throws -> [String: Any] {
        let comm: [String: Any] = ["ct": 24, "cv": 0, "uin": credentialMusicId(),
                                   "qq": credentialMusicId(),
                                   "authst": credential["musickey"] ?? "",
                                   "tmeLoginType": qqLoginType, "g_tk": qqGtk(),
                                   "format": "json"]
        var h: [String: String] = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                                   "Referer": "https://y.qq.com/"]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { h["Cookie"] = cookie }
        let body: [String: Any] = ["comm": comm,
            "req_0": ["module": "music.cloud.CloudSvr", "method": "GetCloudSongList", "param": param]]
        guard let bodyData = ColderHTTP.jsonData(body),
              let url = URL(string: "https://u6.y.qq.com/cgi-bin/musicu.fcg") else {
            throw colderError("QQ 云盘请求构造失败")
        }
        let (respData, resp) = try await ColderHTTP.fetch(url: url, headers: h, method: "POST", body: bodyData, timeout: 25)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(respData) else {
            throw colderError("QQ 云盘 HTTP \(resp.statusCode)")
        }
        let req = (obj["req_0"] as? [String: Any]) ?? [:]
        let code = cdInt(req, "code"), subcode = cdInt(req, "subcode")
        AppLog.info("云盘", "QQ 云盘 网页comm code=\(code) subcode=\(subcode) req键=\(req.keys.sorted().joined(separator: ","))")
        guard code == 0, let d = req["data"] as? [String: Any] else {
            throw colderError("QQ 云盘上游拒绝 code=\(code) subcode=\(subcode)")
        }
        return d
    }

    // MARK: QQ 云盘深挖（2026-12-13，对照 Coda 0.1.6）
    //
    // Coda 二进制无 GetCloudSongList；其 QQ 协议出处（包内
    // ThirdPartyNotices/QQMusicProtocolReferences.md）是
    // yakult-green-tea/qq-music-api（云盘走
    // music.WeiyunMusic.WeiyunMusicRead/GetMatchAudio，android comm，
    // 2026-10 实测两账号回 200）+ jixunmoe/qmweb-sign（网页 zzc 签名
    // + ag-1 加密，musics.fcg）。旧版只打网页版
    // music.cloud.CloudSvr/GetCloudSongList 且无签名，真机全构造
    // 500003/860100001。本地匿名实测：GetMatchAudio 回 code=1000
    // （模块在、缺登录），GetCloudSongList 回 500003/860100001。
    // 本版顺序：GetMatchAudio（yakult 精确 comm：无 uin/g_tk/guid，
    // 最小 Cookie；loginType 归一值与 6 各试）→ 网页签名 ag-1
    // CloudSvr → 旧构造兜底。逐路记 code/subcode，真机日志定卡点。

    /// yakult buildAndroidComm 精确版：comm 不带 uin/g_tk/guid，
    /// Cookie 只带 uin/qqmusic_uin/qm_keyst/qqmusic_key 四项。
    private func qqCloudMatchAudio(loginType: Int, page: Int) async throws -> [String: Any] {
        let d = device
        let comm: [String: Any] = [
            "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505",
            "tmeAppID": "qqmusic", "QIMEI": "", "QIMEI36": "",
            "OpenUDID": d.openUdid, "udid": d.openUdid, "OpenUDID2": d.openUdid,
            "aid": d.androidId, "os_ver": "10", "phonetype": "MI 6",
            "devicelevel": "29", "newdevicelevel": "29", "rom": d.fingerprint,
            "qq": credentialMusicId(), "authst": credential["musickey"] ?? "",
            "tmeLoginType": loginType,
        ]
        let cookie = [
            "uin=\(credentialMusicId())",
            "qqmusic_uin=\(credentialMusicId())",
            "qm_keyst=\(credential["musickey"] ?? "")",
            "qqmusic_key=\(credential["musickey"] ?? "")",
        ].joined(separator: "; ")
        return try await musicu(
            comm: comm,
            module: "music.WeiyunMusic.WeiyunMusicRead",
            method: "GetMatchAudio",
            // page_size=2000 是上游实测页长，别的页长没验过不改
            param: ["uin": credentialMusicId(), "file_id": "",
                    "page_no": page, "page_size": 2000],
            headers: ["User-Agent": Self.qqUA, "Cookie": cookie],
            timeout: 15)
    }

    /// 网页 zzc 签名（qmweb-sign 算法，只学流程重写）：
    /// SHA1 大写 hex 取位 + scramble XOR 后 base64 去符号。
    private static func zzcSign(_ payload: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        let bytes = Array(payload.utf8)
        bytes.withUnsafeBufferPointer { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(bytes.count), &digest)
        }
        let hash = digest.map { String(format: "%02X", $0) }.joined()
        let hashChars = Array(hash)
        let part1 = [23, 14, 6, 36, 16, 7, 19].map { String(hashChars[$0]) }.joined()
        let part2 = [16, 1, 32, 12, 19, 27, 8, 5].map { String(hashChars[$0]) }.joined()
        let scramble: [UInt8] = [89, 39, 179, 150, 218, 82, 58, 252, 177,
                                 52, 186, 123, 120, 64, 242, 133, 143, 161, 121, 179]
        var part3 = Data(count: 20)
        for (i, v) in scramble.enumerated() {
            part3[i] = v ^ digest[i]
        }
        let b64 = part3.base64EncodedString()
            .filter { !"\\/+= ".contains($0) }
        return "zzc\(part1)\(b64)\(part2)".lowercased()
    }

    /// 网页签名通道：POST u6 musics.fcg?encoding=ag-1&sign=zzc，
    /// body 是 ag-1（AES-128-GCM，nonce+ciphertext+tag 后 base64），
    /// 回包 ag-1 响应 XOR 解码。打网页版云盘 CloudSvr。
    private func qqCloudWebSigned(param: [String: Any]) async throws -> [String: Any] {
        let payloadObj: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "format": "json",
                     "inCharset": "utf-8", "outCharset": "utf-8", "notice": 0,
                     "platform": "yqq.json", "needNewCode": 1,
                     "uin": credentialMusicId(),
                     "g_tk_new_20200303": qqGtk(), "g_tk": qqGtk()],
            "req_1": ["module": "music.cloud.CloudSvr",
                      "method": "GetCloudSongList", "param": param],
        ]
        guard let payloadData = ColderHTTP.jsonData(payloadObj),
              let payload = String(data: payloadData, encoding: .utf8) else {
            throw colderError("QQ 云盘签名请求构造失败")
        }
        let requestKey: [UInt8] = [0xbd, 0x30, 0x5f, 0x10, 0xd0, 0xff, 0x74, 0xb6,
                                   0xef, 0x54, 0xda, 0xb8, 0x35, 0xb5, 0xe1, 0xcf]
        let sealed = try AES.GCM.seal(payloadData,
                                      using: SymmetricKey(data: Data(requestKey)))
        guard let combined = sealed.combined else {
            throw colderError("QQ 云盘 ag-1 加密失败")
        }
        let sign = Self.zzcSign(payload)
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: "https://u6.y.qq.com/cgi-bin/musics.fcg?_=\(ts)&encoding=ag-1&sign=\(sign)") else {
            throw colderError("QQ 云盘签名请求构造失败")
        }
        var headers: [String: String] = [
            "Referer": "https://y.qq.com/",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
            "Content-Type": "text/plain",
        ]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { headers["Cookie"] = cookie }
        let (respData, resp) = try await ColderHTTP.fetch(
            url: url, headers: headers, method: "POST",
            body: Data(combined.base64EncodedString().utf8), timeout: 15)
        guard resp.statusCode == 200 else {
            throw colderError("QQ 云盘签名通道 HTTP \(resp.statusCode)")
        }
        // 回包可能是 ag-1 XOR 密文，也可能明文 JSON，两样都试
        let responseKey: [UInt8] = [0x7a, 0x3f, 0x8c, 0x1d, 0x5e, 0x9b, 0x2f, 0x0a,
                                    0x6c, 0x4d, 0x7e, 0x8b, 0x1f, 0x3a, 0x5c, 0x9d,
                                    0x0e, 0x2b, 0x6f, 0x4a, 0x81]
        var decoded = Data(count: respData.count)
        for i in 0..<respData.count {
            decoded[i] = respData[i] ^ responseKey[i % responseKey.count]
        }
        let obj = ColderHTTP.jsonObject(decoded) ?? ColderHTTP.jsonObject(respData)
        guard let obj else { throw colderError("QQ 云盘签名通道回包无法解析") }
        let req = (obj["req_1"] as? [String: Any]) ?? (obj["req_0"] as? [String: Any]) ?? [:]
        let code = cdInt(req, "code"), subcode = cdInt(req, "subcode")
        AppLog.info("云盘", "QQ 云盘 网页签名ag-1 code=\(code) subcode=\(subcode) req键=\(req.keys.sorted().joined(separator: ","))")
        guard code == 0, let d = req["data"] as? [String: Any] else {
            throw colderError("QQ 云盘签名通道拒绝 code=\(code) subcode=\(subcode)")
        }
        return d
    }

    /// GetMatchAudio 行解析：info_list[].song_info 是曲库格式；
    /// matched=2 是自己上传的原文件（无曲库 mid），用 base64 文件名
    /// 显示、sid 用 file_id/文件名，播不了上层走落雪不编假地址。
    private func qqCloudMatchTracks(_ data: [String: Any]) -> [Track] {
        cdArr(data, "info_list").compactMap { entry in
            let song = cdDict(entry, "song_info")
            if !song.isEmpty, let track = qqTrack(song, requireCover: false),
               cdInt(entry, "matched") != 2 {
                return track
            }
            var fileName = cdStr(entry, "filename")
            if let raw = Data(base64Encoded: fileName),
               let text = String(data: raw, encoding: .utf8),
               !text.isEmpty, text.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                fileName = text
            }
            let title = (fileName as NSString).deletingPathExtension
            guard !title.isEmpty else { return nil }
            let fileId = cdFirstStr(entry, "file_id", "fileId", "id")
            return Track(
                sid: "qqcloud:\(fileId.isEmpty ? fileName : fileId)",
                platform: .qq, title: title, artist: "云盘文件",
                album: "", coverURL: nil, duration: 0)
        }
    }

    func cloudSongs(page: Int = 1, pageSize: Int = 100) async throws -> [Track] {
        guard isLoggedIn else { throw colderError("QQ 未登录，云盘不可用") }
        AppLog.info("云盘", "QQ 云盘请求 musickey长度=\((credential["musickey"] ?? "").count) musicid长度=\(credentialMusicId().count) encryptUin=\((credential["encryptUin"] ?? "").isEmpty ? "缺失" : "有") loginType=\(qqLoginType)(存量\(credential["loginType"] ?? "?")) QIMEI=空")
        var minimalParam: [String: Any] = ["page": page, "pageSize": pageSize]
        if let enc = credential["encryptUin"], !enc.isEmpty { minimalParam["encryptUin"] = enc }
        var attempts: [(String, () async throws -> [Track])] = []
        attempts.append(("GetMatchAudio loginType=\(qqLoginType)", {
            let data = try await self.qqCloudMatchAudio(loginType: self.qqLoginType, page: page)
            AppLog.info("云盘", "QQ 云盘 GetMatchAudio data键=\(data.keys.sorted().joined(separator: ",")) total=\(cdInt(data, "total")) has_more=\(cdInt(data, "has_more")) info_list=\(cdArr(data, "info_list").count)")
            return self.qqCloudMatchTracks(data)
        }))
        if qqLoginType != 6 {
            attempts.append(("GetMatchAudio loginType=6", {
                let data = try await self.qqCloudMatchAudio(loginType: 6, page: page)
                AppLog.info("云盘", "QQ 云盘 GetMatchAudio(6) data键=\(data.keys.sorted().joined(separator: ",")) total=\(cdInt(data, "total")) info_list=\(cdArr(data, "info_list").count)")
                return self.qqCloudMatchTracks(data)
            }))
        }
        attempts.append(("网页签名ag-1 CloudSvr", {
            let data = try await self.qqCloudWebSigned(param: minimalParam)
            return self.qqCloudLegacyTracks(data)
        }))
        attempts.append(("android最小 CloudSvr", {
            let data = try await self.musicuAuth(module: "music.cloud.CloudSvr", method: "GetCloudSongList", param: minimalParam)
            return self.qqCloudLegacyTracks(data)
        }))
        attempts.append(("网页GET最小 CloudSvr", {
            let data = try await self.qqCloudWeb(param: minimalParam)
            return self.qqCloudLegacyTracks(data)
        }))
        var lastError: Error?
        for (name, attempt) in attempts {
            do {
                let tracks = try await attempt()
                AppLog.info("云盘", "QQ 云盘 \(name) 成功 page=\(page) 归一化 \(tracks.count) 首")
                return tracks
            } catch {
                lastError = error
                AppLog.warn("云盘", "QQ 云盘 \(name) 失败 page=\(page)：\(error.localizedDescription)")
            }
        }
        AppLog.error("云盘", "QQ 云盘全构造失败 page=\(page)：\(lastError?.localizedDescription ?? "未知") loginType=\(qqLoginType)(存量\(credential["loginType"] ?? "?"))")
        throw colderError("QQ 云盘加载失败：\(lastError?.localizedDescription ?? "未知错误")")
    }

    /// 旧 CloudSvr 行解析（songList 行字段多形态兜底）。
    private func qqCloudLegacyTracks(_ data: [String: Any]) -> [Track] {
        var rows = cdArr(data, "songList")
        if rows.isEmpty { rows = cdArr(data, "songlist") }
        if rows.isEmpty { rows = cdArr(data, "list") }
        return rows.compactMap { row -> Track? in
            let mid = cdFirstStr(row, "songMid", "songmid", "mid", "strMediaMid", "mediaMid", "songId", "songid", "id")
            let title = cdFirstStr(row, "songName", "songname", "name", "title")
            guard !mid.isEmpty, !title.isEmpty else { return nil }
            let singerRaw = row["singer"]
            let artist: String
            if let s = singerRaw as? String, !s.isEmpty { artist = s }
            else {
                artist = cdArr(row, "singer").map { cdStr($0, "name") }
                    .filter { !$0.isEmpty }.joined(separator: " / ")
            }
            let albumMid = cdFirstStr(row, "albumMid", "albummid")
            return Track(
                sid: mid, platform: .qq, title: title,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: cdFirstStr(row, "albumName", "albumname", "album"),
                coverURL: albumMid.isEmpty ? nil : URL(string: qqCover(albumMid)),
                duration: TimeInterval(cdInt(row, "interval"))
            )
        }
    }
}

// MARK: - 小工具

private func qqRandomHex(_ n: Int) -> String {
    (0..<n).map { _ in String(Int.random(in: 0..<16), radix: 16) }.joined()
}

private func qqRandomDigits(_ n: Int) -> String {
    (0..<n).map { _ in String(Int.random(in: 0...9)) }.joined()
}

// MARK: - 排行榜（music.musicToplist.Toplist，2026-12-12 本地实测：
// GetAll 回 group[].toplist[] 巅峰榜/地区榜等；GetDetail topId/offset/num
// 回 songInfoList[] 带 mid。匿名可达。）
extension QQMusicAPIService {
    func chartBoards() async throws -> [ChartBoard] {
        let d = try await musicuAnon(module: "music.musicToplist.Toplist",
                                     method: "GetAll", param: [:])
        var boards: [ChartBoard] = []
        for group in cdArr(d, "group") {
            for it in cdArr(group, "toplist") {
                let sid = cdStrOrNum(it, "topId")
                let name = cdStr(it, "title")
                guard !sid.isEmpty, !name.isEmpty else { continue }
                let cover = cdArr(it, "song").first.flatMap { cdStr($0, "cover") } ?? ""
                boards.append(ChartBoard(sid: sid, platform: .qq, name: name,
                                         coverURL: URL(string: cover),
                                         subtitle: cdStr(group, "groupName")))
            }
        }
        AppLog.info("排行榜", "QQ 榜单目录 \(boards.count) 个")
        if boards.isEmpty { throw colderError("QQ 排行榜目录拉取失败") }
        return boards
    }

    /// 私人漫游：电台 id=99 猜你喜欢（music.radioProxy.MbTrackRadioSvr
    /// get_radio_track），连取几批去重。需登录，失败如实抛错不冒充。
    func roamTracks() async throws -> [Track] {
        guard isLoggedIn else { throw colderError("QQ 私人漫游需先登录 QQ 音乐") }
        var pool: [Track] = []; var seen = Set<String>()
        var lastError: Error?
        for batch in 0..<4 {
            do {
                let d = try await musicuAuth(
                    module: "music.radioProxy.MbTrackRadioSvr",
                    method: "get_radio_track",
                    param: ["id": 99, "firstplay": batch == 0 ? 1 : 0, "num": 15])
                for tr in cdArr(d, "tracks").compactMap({ qqTrack($0, requireCover: false) })
                where seen.insert(tr.id).inserted { pool.append(tr) }
            } catch { lastError = error; break }
            if pool.count >= 30 { break }
        }
        AppLog.info("漫游", "QQ 私人漫游取到 \(pool.count) 首")
        if pool.isEmpty {
            throw lastError ?? colderError("QQ 私人漫游接口返回空（登录可能已失效）")
        }
        return pool
    }

    func chartTracks(topId: String) async throws -> [Track] {
        let d = try await musicuAnon(module: "music.musicToplist.Toplist",
                                     method: "GetDetail",
                                     param: ["topId": Int(topId) ?? 0, "offset": 0, "num": 100])
        let tracks = cdArr(d, "songInfoList").compactMap { qqTrack($0, requireCover: false) }
        AppLog.info("排行榜", "QQ 榜单 \(topId) 歌曲 \(tracks.count) 首")
        if tracks.isEmpty {
            // MV榜（topId=201，2026-12-19 实测）：songInfoList 恒空，
            // 条目在 data.song[] 且只有 vid、songId=0、无歌曲 mid，
            // 是视频榜没有可播歌曲，不能拿 vid 当 sid 假装能播。
            let mvRows = cdArr(cdDict(d, "data"), "song")
            if mvRows.contains(where: { !cdStr($0, "vid").isEmpty }) {
                AppLog.warn("排行榜", "QQ 榜单 \(topId) 是 MV 视频榜 条目=\(mvRows.count) 只有 vid 无歌曲 mid，如实提示")
                throw colderError("QQ MV榜是视频榜，接口只给 MV、没有可播歌曲")
            }
            AppLog.warn("排行榜", "QQ 榜单 \(topId) 回包无歌曲 数据键=\(d.keys.sorted().joined(separator: ","))")
            throw colderError("QQ 榜单歌曲拉取失败（接口返回空）")
        }
        return tracks
    }
}

// MARK: - 歌手写真（详情 singer mid -> T001 大图）
extension QQMusicAPIService {
    func artistPhoto(for track: Track) async -> URL? {
        guard let detail = await songDetail(mid: track.sid) else { return nil }
        let singers = cdArr(detail, "singer")
        guard let mid = singers.first.map({ cdStr($0, "mid") }), !mid.isEmpty else { return nil }
        AppLog.info("QQ", "歌手写真取到 《\(track.artist)》")
        return URL(string: "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(mid).jpg")
    }
}

// MARK: - 评论（官方 fcg_global_comment_h5，匿名实测通；topid 须数字 songid）
extension QQMusicAPIService {
    func comments(for track: Track) async throws -> [SongComment] { try await comments(for: track, page: 0) }
    func comments(for track: Track, page: Int) async throws -> [SongComment] {
        var songId = Int(track.sid) != nil ? track.sid : ""
        if songId.isEmpty, let detail = await songDetail(mid: track.sid) {
            songId = cdStrOrNum(detail, "id")
        }
        guard !songId.isEmpty else { throw colderError("QQ 评论：没拿到歌曲数字 id") }
        var comps = URLComponents(string: "https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg")!
        comps.queryItems = [
            ("g_tk", String(qqGtk())), ("loginUin", credentialMusicId().isEmpty ? "0" : credentialMusicId()),
            ("hostUin", "0"), ("format", "json"), ("inCharset", "utf8"),
            ("outCharset", "GB2312"), ("notice", "0"), ("platform", "yqq.json"),
            ("needNewCode", "0"), ("cid", "205360772"), ("reqtype", "2"),
            ("biztype", "1"), ("topid", songId), ("cmd", "8"),
            ("pagenum", String(page)), ("pagesize", "50"),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps.url else { throw colderError("QQ 评论请求构造失败") }
        var headers = ["Referer": "https://y.qq.com/", "User-Agent": "Mozilla/5.0"]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { headers["Cookie"] = cookie }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("QQ 评论 HTTP \(resp.statusCode)")
        }
        guard cdInt(obj, "code") == 0 else {
            throw colderError("QQ 评论被拒（code \(cdInt(obj, "code"))）")
        }
        let list = (page == 0 ? cdArr(cdDict(obj, "hot_comment"), "commentlist") : []) + cdArr(cdDict(obj, "comment"), "commentlist")
        let out: [SongComment] = list.compactMap { c in
            let content = cdStr(c, "rootcommentcontent").isEmpty
                ? cdStr(c, "middlecommentcontent") : cdStr(c, "rootcommentcontent")
            guard !content.isEmpty else { return nil }
            return SongComment(
                id: cdStr(c, "commentid"), nickname: cdStr(c, "nick"),
                avatarURL: URL(string: cdStr(c, "avatarurl")), content: content,
                likedCount: cdInt(c, "praisenum"),
                time: TimeInterval(cdInt(c, "time")),
                hot: cdInt(c, "is_hot") == 1)
        }
        var seen = Set<String>(); let deduped = out.filter { seen.insert($0.id + $0.content).inserted }
        AppLog.info("QQ", "评论取到 \(out.count) 条 page=\(page) total=\(cdInt(cdDict(obj, "comment"), "commenttotal"))")
        return deduped
    }

    func postComment(for track: Track, content: String) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，登录后才能发评论") }
        var songId = Int(track.sid) != nil ? track.sid : ""
        if songId.isEmpty, let detail = await songDetail(mid: track.sid) {
            songId = cdStrOrNum(detail, "id")
        }
        guard !songId.isEmpty else { throw colderError("QQ 发评论：没拿到歌曲数字 id") }
        var comps = URLComponents(string: "https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg")!
        comps.queryItems = [
            ("g_tk", String(qqGtk())), ("loginUin", credentialMusicId()),
            ("hostUin", "0"), ("format", "json"), ("inCharset", "utf8"),
            ("outCharset", "GB2312"), ("notice", "0"), ("platform", "yqq.json"),
            ("needNewCode", "0"), ("cid", "205360772"), ("reqtype", "2"),
            ("biztype", "1"), ("topid", songId), ("cmd", "1"),
            ("content", content), ("rootcommentid", ""), ("commentid", ""),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = comps.url else { throw colderError("QQ 发评论请求构造失败") }
        var headers = ["Referer": "https://y.qq.com/", "User-Agent": "Mozilla/5.0"]
        if let cookie = ColderCredentials.cookieHeader(for: .qq) { headers["Cookie"] = cookie }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, timeout: 15)
        guard resp.statusCode == 200, let obj = ColderHTTP.jsonObject(data) else {
            throw colderError("QQ 发评论 HTTP \(resp.statusCode)")
        }
        let code = cdInt(obj, "code")
        AppLog.info("QQ", "发评论 code=\(code) msg=\(cdStr(obj, "msg"))")
        guard code == 0 || code == 16 else { throw colderError("QQ 发评论失败（code \(code)）\(cdStr(obj, "msg"))") } // code=16 msg=发表成功（真机日志）
    }

    func reportListening(track: Track, seconds: Int) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，听歌时长不上报") }
        // 最近播放上报。2026-12-13 真机 code=500003 subcode=
        // 860100001：这是登录通道被拒（云盘同码，见 qqLoginType
        // 注释），不是参数错误——旧版八路构造连试全灭只会刷请求。
        // 构造按腾讯云物联网音乐服务文档的 reportRecentPlay 入参
        // （ResourceId 资源 id + Type 资源类型，2=歌曲）优先，带
        // 时长的变体兜底；任一路回 500003 立即熔断停试，日志记
        // loginType 与 musickey 长度（不记值）供定位通道问题。
        // 2026-12-14 日志无 QQ 上报记录是当晚播的都是酷狗曲目，
        // 上报只按曲目平台触发，不是 QQ 上报没跑。
        var songId = Int(track.sid) ?? 0
        if songId == 0, let detail = await songDetail(mid: track.sid) {
            songId = cdInt(detail, "id")
        }
        AppLog.info("QQ", "听歌时长上报开始 \(seconds)s songId已拿到=\(songId > 0) loginType=\(qqLoginType) musickey长度=\((credential["musickey"] ?? "").count) encryptUin=\((credential["encryptUin"] ?? "").isEmpty ? "缺失" : "有")")
        let now = Int(Date().timeIntervalSince1970)
        var documented: [String: Any] = ["ResourceId": songId, "Type": 2]
        if let enc = credential["encryptUin"], !enc.isEmpty { documented["encryptUin"] = enc }
        // 只试文档构造 × 双 comm（2026-12-19 日志：6 路全回
        // 500003 通道被拒，参数变体救不了通道，只刷请求）。
        _ = now
        let params: [(String, [String: Any])] = [
            ("ResourceId+Type", documented),
        ]
        var lastError: Error?
        for (pname, param) in params {
            for web in [false, true] {
                let name = "\(pname)/\(web ? "网页" : "安卓")comm"
                do {
                    let data = web
                        ? try await musicuWebAuth(module: "music.recentPlay.RecentPlay",
                                                  method: "ReportRecentPlay", param: param,
                                                  logFailure: false)
                        : try await musicuAuth(module: "music.recentPlay.RecentPlay",
                                               method: "ReportRecentPlay", param: param,
                                               logFailure: false)
                    AppLog.info("QQ", "听歌时长上报 \(seconds)s \(name) 成功 键=\(data.keys.sorted().joined(separator: ","))")
                    return
                } catch {
                    lastError = error
                    AppLog.debug("QQ", "听歌时长上报 \(name) 失败：\(error.localizedDescription)")
                    // 500003 不再熔断停试（2026-12-16 日志 46 次：
                    // 网页 comm 先试回 500003 就抛错，安卓 comm
                    // 从未试过）。全构造×双 comm 试完，失败由
                    // 待同步队列保留退避重试，秒数不丢。
                }
            }
        }
        throw lastError ?? colderError("QQ 听歌时长上报失败")
    }


    func addTrack(_ track: Track, to playlist: Playlist) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，先登录") }
        guard let dirId = Int(playlist.ownerId), dirId > 0 else {
            throw colderError("QQ 歌单缺 dirId，刷新我的歌单后再加")
        }
        var songId = Int(track.sid) ?? 0
        if songId == 0, let detail = await songDetail(mid: track.sid) { songId = cdInt(detail, "id") }
        guard songId > 0 else { throw colderError("QQ 加入歌单：没拿到歌曲数字 id") }
        var last: Error?
        for web in [false, true] {
            do {
                let param: [String: Any] = ["dirId": dirId, "v_songInfo": [["songId": songId, "songType": 0]]]
                let data = web
                    ? try await musicuWebAuth(module: "music.musicasset.PlaylistDetailWrite", method: "AddSonglist", param: param)
                    : try await musicuAuth(module: "music.musicasset.PlaylistDetailWrite", method: "AddSonglist", param: param)
                let ret = cdInt(data, "retCode")
                AppLog.info("歌单", "QQ加入歌单《\(playlist.name)》retCode=\(ret)")
                if ret == 0 { return }
                last = colderError("QQ 加入歌单失败 retCode=\(ret)")
            } catch { last = error }
        }
        throw last ?? colderError("QQ 加入歌单失败")
    }

    func setLiked(track: Track, liked: Bool) async throws {
        guard isLoggedIn else { throw colderError("QQ 未登录，喜欢同步不了，先登录") }
        var songId = Int(track.sid) ?? 0
        var songType = 0
        if songId == 0, let detail = await songDetail(mid: track.sid) {
            songId = cdInt(detail, "id"); songType = cdInt(detail, "type")
        }
        guard songId > 0 else { throw colderError("QQ 喜欢同步：没拿到歌曲数字 id") }
        // 「我喜欢」dirId=201。真机四连 code=1101 根因：参数用了
        // v_songPair+tid，Coda/官方构造是 v_songInfo（无 tid）、
        // songType=0、安卓 comm（ct11 设备 comm + qq/authst/
        // tmeLoginType）。按此优先，网页 comm 与旧构造兜底逐路记码。
        let method = liked ? "AddSonglist" : "DelSonglist"
        let attempts: [(String, [String: Any], Bool)] = [
            ("安卓comm v_songInfo", ["dirId": 201,
                "v_songInfo": [["songId": songId, "songType": 0]]], false),
            ("网页comm v_songInfo", ["dirId": 201,
                "v_songInfo": [["songId": songId, "songType": 0]]], true),
            ("安卓comm v_songInfo原type", ["dirId": 201,
                "v_songInfo": [["songId": songId, "songType": songType]]], false),
            ("安卓comm v_songPair旧构造", ["dirId": 201, "tid": 0,
                "v_songPair": [["songId": songId, "songType": 0]]], false),
        ]
        var lastError: Error?
        for (name, param, web) in attempts {
            do {
                let data = web
                    ? try await musicuWebAuth(module: "music.musicasset.PlaylistDetailWrite", method: method, param: param)
                    : try await musicuAuth(module: "music.musicasset.PlaylistDetailWrite", method: method, param: param)
                let ret = cdInt(data, "retCode")
                let result = cdDict(data, "result")
                AppLog.info("QQ", "喜欢同步 liked=\(liked) \(name) retCode=\(ret) resultDirId=\(cdInt(result, "dirId")) resultTid长度=\(cdStrOrNum(result, "tid").count)")
                if ret == 0 {
                    // 成功后回读我喜欢首数核对真增加（记日志）。
                    if let mine = try? await myPlaylists(),
                       let fav = mine.first(where: { $0.name.contains("我喜欢") }) {
                        AppLog.info("QQ", "喜欢同步后我喜欢首数=\(fav.trackCount)")
                    }
                    return
                }
                lastError = colderError("QQ 喜欢同步失败（retCode \(ret)）")
            } catch {
                lastError = error
                AppLog.warn("QQ", "喜欢同步 \(name) 失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? colderError("QQ 喜欢同步失败")
    }
}
