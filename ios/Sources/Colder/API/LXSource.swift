import Foundation
import JavaScriptCore
import CryptoKit
import Security

// MARK: - 落雪自定义源（LX）
//
// 官方协议（核查于 2026-12-12：lx-music-desktop 最新 2.12.7、
// lx-music-mobile 最新 1.9.4；两端自定义源协议 lx.version 仍为 2.0.0，
// 自桌面 2.6.0 起未再变——lx.version 是协议版号，不是 App 版号，
// 旧实现误写 "2.12.0" 已纠正）：
// 只有 3 个 action——musicUrl、lyric、pic；lyric/pic 仅对伪源 local 开放；
// 没有 search、songList、leaderboard、hotSearch、tipSearch、auth action。
// 源只能声明 kw/kg/tx/wy/mg/local（colder 另把 qs/bd 作为扩展映射打开，
// 声明了对应源的自定义源才能走通）；档位只能声明 128k/320k/flac/flac24bit
//（colder 引擎档位表另有 master/atmos/hires 扩展）。
// 请求载荷：{source, action, info:{type, musicInfo}}；musicUrl 的 type 为
// 档位（local 时为 null）；lyric/pic 的 type 实际为 'music'。Handler 必须
// 返回 Promise。musicUrl 返回值校验：字符串、长度 ≤2048、匹配 /^https?:/，
// 否则失败。lyric 返回值：对象，必有字符串 lyric（>51200 失败），
// tlyric/rlyric（<5120 才保留）、lxlyric（<8192 才保留）。
// inited：脚本 lx.send('inited', {sources: {<key>: {name, type:'music',
// actions:['musicUrl'], qualitys:[...]}}})；host 在 inited 之前不存在
// request 通道；inited 只能发一次。
// lx 对象：EVENT_NAMES {request, inited, updateAlert}（就这三个，没有别的）、
// version '2.0.0'、env 'desktop'|'mobile'、currentScriptInfo {name,
// description, version, author, homepage, rawScript}、
// request(url, options, cb) 返回取消函数（cb 为 (err, resp, body)，
// body 与 resp.body 同为解析后对象/原始字符串；resp 含
// statusCode/statusMessage/headers/body，桌面另有 raw/bytes；
// options: method/headers/body/form/formData/timeout/binary，
// binary:true 为 mobile 专有；超时默认 60 秒、上限 60 秒）、
// send/on 均返回 Promise（on 只接 'request'，send 只接 inited/updateAlert，
// inited 与 updateAlert 各只能发一次，重复/不支持的事件 reject）、
// utils.crypto {aesEncrypt(buffer,mode,key,iv), rsaEncrypt(buffer,key)
// （RSA 无填充、左补零到密钥长度）, randomBytes(size), md5}——官方没有
// aesDecrypt/sha1/sha256，colder 作为超集保留/补上，不影响老源；
// utils.buffer {from, bufToString}、utils.zlib {inflate, deflate}
// （官方桌面端有、mobile 无；colder env=mobile 但作为超集补上，
// 桌面端写的源也能跑）。action 官方只有 musicUrl/lyric/pic 三种，
// lyric/pic 官方仅对 local 开放，colder 对声明了的源都放行（超集）。
// 脚本格式：UTF-8 纯 .js，顶层非模块；必须以 /**... */ 元信息注释开头
//（byte 0，BOM/空行在前即非法），行格式 ` * @key value`，识别 @name（24）/
// @description（36）/@author（56）/@homepage（1024）/@version（36）
//（超长截断加 ...，不拒绝）；在线导入上限 9,000,000 字符；最多 20 个源。
//
// colder 的实现（Lizi 自家引擎，LXScriptEngine.swift / LXSources.swift，
// 已验证可跑真实源脚本；只学流程，按 colder 的模型重写）：
// - 每个脚本一个独立 JSContext，所有 JSContext 只在一条串行队列 jsQueue 上碰。
// - lx.request 回调 (err, resp, body)，resp.body 已按 JSON 解析过，headers
//   原大小写 + 小写各一份，resp.url 为最终地址；options 透传 body/data
//   （POST 体）与 timeout（毫秒，默认 15 秒，夹在 2~30 秒）。
// - 补了真实宿主会给但 KMusic 桥没有的：lx.currentScriptInfo、atob/btoa、
//   window/self（= globalThis）、lx.utils.crypto（md5/sha1/sha256 + 纯 JS
//   aesEncrypt）、lx.utils.buffer（utf-8/base64/hex/latin1 互转）、全局
//   Buffer、setTimeout/setInterval/clearTimeout/clearInterval；
//   lx.version 用官方协议版 "2.0.0"、env "mobile"。
// - 宿主形态按用户发来的 Coda 0.1.6-beta3（build 18）CustomSource 对照
//   （2026-12-12 读本地拆包记录 + iOS 二进制 strings 接口面，只学流程/
//   接口面，未抄其代码）：Coda 亦为 lx.version '2.0.0'、env 'mobile'、
//   EVENT_NAMES 三事件、send/on 返回 Promise 且 inited/updateAlert 各
//   一次、平台 kw/kg/tx/wy/mg/qs、inited 只认 type:'music'、
//   utils.crypto {md5, randomBytes, aesEncrypt, rsaEncrypt}、
//   utils.buffer {from, bufToString}（无 zlib/sha，colder 超集保留）、
//   request(url, options, cb) 支持 form/formData/binary 且返回取消函数、
//   回调 (null, resp, resp.body)、lx 深冻结。Coda 只接 musicUrl action，
//   结果可为字符串（≤4096）或带 ekey/spade_a 的对象（QQ 加密文件 /
//   汽水加密 MP4，key 挂 URL fragment）；colder 同款接对象结果，
//   另保留 lyric/pic/musicSearch 超集。Coda 源管理有 Store/Pin/
//   Priority/Stats/Results/SongSearch/capabilities/loadEnabled；
//   colder 已有注册表（导入 URL/文件、启用/删除、覆盖平台），
//   Pin/Priority/Stats 属 UI 层，未在本文件加。
// - 2026-12-12 升到最新版协议面（desktop 2.12.7 / mobile 1.9.4 对照）：
//   补 currentScriptInfo.rawScript、crypto.rsaEncrypt/randomBytes
//   （+超集 aesDecrypt）、utils.zlib.inflate/deflate、request 的
//   form/formData/binary/statusMessage/bytes/raw/取消函数、
//   send/on 返回 Promise 且重复 inited/updateAlert 拒绝、console 全套
//   方法、TextEncoder/TextDecoder/URLSearchParams/queueMicrotask、
//   pic action；aesEncrypt 的 data/key/iv 接受 buffer 输入。
// - lx.send('inited') 记 sources/actions/qualitys；musicUrl 调用的
//   musicInfo 别名：kw/mg 补 name（另传真歌名）、tx 补 mid、wy 补 id/songid，
//   其余 songmid/songId/source；档位过滤只试源 inited 声明过的档位
//   （未声明则全试）；单档 20 秒、总 25 秒超时（TaskGroup + 可取消
//   continuation LXContinuationBox）；注册表层 30 秒总超时；探活
//   audioURLReachable（Range 取 1 字节）。
// - 存储：Application Support/lx-sources/，manifest.json 清单 + <id>.js
//   脚本文件；导入校验：跑起来、注册 request 处理（最多等 5 秒）、inited
//   至少上报一个带 musicUrl 动作的平台；不内置任何源脚本。
//
// 与任务书的出入（任务书称「实现 search/getMusicUrl/getLyric 调用」）：
// 官方协议没有 search action（社区插件提到个别脚本支持非官方 musicSearch
// action）。musicUrl 完整实现；lyric 按官方 lyric action 实现（仅声明了
// lyric 的源才回歌词，实际多为空）；search 只对声明了 musicSearch 的脚本
// 做试探性调用（防御性解析），否则返回空；recommend 返回空。以上均不编假数据。
//
// 封面规则（SPEC.md）：LX 兜底找来的歌同样要有封面才能进推荐——
// LXFallback.resolve 沿用原 track 的封面（原 track 来自平台 recommend/
// search，已有封面）；LXService.search 试探结果无封面字段的直接丢弃。

// MARK: - 平台映射与档位工具

enum LXResolver {
    /// colder 平台 -> LX 的 source 名。Apple Music 在 LX 生态里没有源 id，
    /// 不编假映射；Spotify 同样没有。
    static let sourceMap: [Platform: String] = [
        .netease: "wy", .qq: "tx", .kugou: "kg", .qishui: "qs", .bodian: "bd",
    ]

    static let lxSourceForPlatform: [String: Platform] = [
        "wy": .netease, "tx": .qq, "kg": .kugou, "qs": .qishui, "bd": .bodian,
        "kw": .bodian, // 酷我源（kw）在 colder 里没有独立平台，归到波点（同为酷我系）
        "mg": .bodian,
    ]

    static func normalizeQuality(_ q: String?) -> String {
        guard let q, !q.isEmpty else { return "master" }
        let s = q.lowercased().replacingOccurrences(of: "[\\s_-]", with: "", options: .regularExpression)
        let map: [String: String] = [
            "jymaster": "master", "master": "master",
            "atmos": "atmos", "dolbyatmos": "atmos", "spatial": "atmos", "surround": "atmos",
            "jyeffect": "atmos", "hires": "hires", "flac24bit": "flac24bit", "24bit": "flac24bit",
            "flac": "flac", "lossless": "flac", "320k": "320k", "320": "320k", "exhigh": "320k",
            "128k": "128k", "128": "128k", "standard": "128k", "higher": "320k",
        ]
        return map[s] ?? "master"
    }
}

// MARK: - 元数据与存储

struct LXSourceMeta: Codable, Identifiable {
    var id: String
    var name: String
    var description: String
    var version: String
    var author: String
    var homepage: String
    /// inited 上报的、带 musicUrl 的平台（去掉 'local' 伪源），如 ["tx", "wy"]。
    var platforms: [String]
    /// "url" = URL 导入（有 sourceUrl，可刷新）/ "local" = 本地文件导入。
    var origin: String
    /// URL 导入的源地址（已转 raw）；本地源为 nil。
    var sourceUrl: String?
    var enabled: Bool
    var importedAt: TimeInterval
    var sha256: String
    /// 内置默认源的目录键（如 "xinghai"）；用户自加源为 nil。删掉后
    /// 靠这个键记墓碑，重启不复活。旧清单没有此字段，解码为 nil。
    var builtinKey: String?
    /// 脚本最后更新时间（内置源种子=仓库 latest.js 最后提交时间；
    /// 自动更新拉到新版时刷新为当时）。内置源按它降序，最新优先。
    var updatedAt: TimeInterval?
    /// 内置默认源（pdone 17 源）：可禁用、可删除，删后不复活。
    var isBuiltin: Bool { origin == "builtin" }
}

enum LXSourceStore {
    static let maxSources = 80
    static let maxScriptBytes = 1_048_576

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("lx-sources", isDirectory: true)
    }

    private static var manifestURL: URL {
        directory.appendingPathComponent("manifest.json")
    }

    static func scriptURL(id: String) -> URL {
        directory.appendingPathComponent("\(id).js")
    }

    static func sha256Hex(_ script: String) -> String {
        SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// GitHub 链接转 raw：github.com/user/repo/blob/branch/path
    ///   → raw.githubusercontent.com/user/repo/branch/path；
    /// Gitee 同理：gitee.com/user/repo/blob/branch/path
    ///   → gitee.com/user/repo/raw/branch/path（直接拉 blob 页会拿到
    ///   HTML，校验必失败；raw 302 到 raw.giteeusercontent.com，
    ///   URLSession 会跟随）。jsdelivr（cdn.jsdelivr.net/gh/…、/npm/…）
    /// 和直链 .js 本来就是文件地址，原样返回。
    static func githubRawURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), let host = url.host?.lowercased() else { return s }
        if host == "raw.githubusercontent.com" || host == "raw.giteeusercontent.com" { return s }
        if host == "github.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 5 && (parts[2] == "blob" || parts[2] == "raw") {
                let rest = parts.dropFirst(3).joined(separator: "/")
                return "https://raw.githubusercontent.com/\(parts[0])/\(parts[1])/\(rest)"
            }
        }
        if host == "gitee.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 5 && parts[2] == "blob" {
                let rest = parts.dropFirst(3).joined(separator: "/")
                return "https://gitee.com/\(parts[0])/\(parts[1])/raw/\(rest)"
            }
        }
        return s
    }

    /// 脚本下载的 UA：有的源站不认 URLSession 默认 UA，直接 403；浏览器 UA 能过。
    static let scriptDownloadHeaders = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"]

    /// 拉到的脚本字节 → 字符串：UTF-8 优先，失败再试 GB18030（有的作者
    /// 用 GBK 存 .js；旧版 UTF-8 解不开直接报「脚本为空」，误导用户）。
    /// 两种都解不开才返回 nil。
    static func decodeScriptData(_ data: Data) -> String? {
        // 本地文件常见 UTF-16（Windows/微信转发另存）：先认 BOM，
        // 否则 UTF-16 字节被 GB18030 硬解成乱码，脚本跑起来不注册
        // request，报「5 秒内没有注册」误导用户（v1.0.53 修）。
        let bytes = [UInt8](data.prefix(4))
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: data, encoding: .utf16BigEndian)
        }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        // 无 BOM 的 UTF-16：ASCII 字符隔一个 0 字节，抽样判奇偶位零占比。
        if data.count >= 64 {
            let sample = [UInt8](data.prefix(512))
            let evenZeros = sample.enumerated().filter { $0.offset % 2 == 0 && $0.element == 0 }.count
            let oddZeros = sample.enumerated().filter { $0.offset % 2 == 1 && $0.element == 0 }.count
            let pairs = sample.count / 2
            if oddZeros > pairs * 3 / 4, evenZeros < pairs / 4 {
                if let s = String(data: data, encoding: .utf16LittleEndian) { return s }
            }
            if evenZeros > pairs * 3 / 4, oddZeros < pairs / 4 {
                if let s = String(data: data, encoding: .utf16BigEndian) { return s }
            }
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: String.Encoding(rawValue: 0x80000632))
    }

    /// 脚本头注释里的 @name / @version / @author / @description / @homepage（只看前 4KB）。
    /// 只认注释行（`* @name 值` 或 `// @name 值`）：旧版在全文找第一个
    /// `@name`，代码字符串/压缩行里的 @name 会把整行 JS 当源名存进
    /// 清单，列表页整屏露代码（v1.0.95 修，用户截图）。
    static func headerValue(_ script: String, _ key: String) -> String? {
        let head = String(script.prefix(4096))
        for rawLine in head.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("*") { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
            else if line.hasPrefix("//") { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            else { continue }
            guard line.hasPrefix("@\(key)") else { continue }
            let rest = line.dropFirst(key.count + 1)
            guard rest.first?.isWhitespace == true else { continue }
            let v = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { return v }
        }
        return nil
    }

    /// 展示字段清洗：过长或带代码特征的值一律不用（回落空/通用名），
    /// 列表只显示源名/版本/作者，绝不露脚本原文。
    static func cleanDisplayField(_ raw: String, maxLength: Int) -> String {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard v.count <= maxLength else { return "" }
        let codeMarkers = ["{", "}", ";", "=>", "function", "const ", "var ", "return ", "JSON.", "startsWith"]
        if codeMarkers.contains(where: { v.contains($0) }) { return "" }
        return v
    }

    /// 已落盘清单里被代码污染的字段就地清洗（旧版导入的坏条目
    /// 不用删源重导，打开列表即恢复正常显示）。
    static func sanitized(_ meta: LXSourceMeta) -> LXSourceMeta {
        var m = meta
        let name = cleanDisplayField(displayName(m.name), maxLength: 40)
        m.name = name.isEmpty ? "自定义源" : name
        m.version = cleanDisplayField(m.version, maxLength: 40)
        m.author = cleanDisplayField(m.author, maxLength: 40)
        m.description = cleanDisplayField(m.description, maxLength: 120)
        m.homepage = cleanDisplayField(m.homepage, maxLength: 200)
        return m
    }

    static func displayName(_ raw: String) -> String {
        var s = raw
        if let r = s.range(of: #"\[过期:[^\]]*\]"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func loadManifest() -> [LXSourceMeta] {
        guard let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([LXSourceMeta].self, from: data) else {
            return []
        }
        return entries.map(sanitized)
    }

    static func saveManifest(_ entries: [LXSourceMeta]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}

// MARK: - 注册表（供「我」页调用）

/// 自定义源注册表：单例；清单读写在 ioQueue 上，运行实例在 instancesLock 后。
/// 取歌链（LXFallback.resolve）：启用的自定义源（列表顺序，只试它声明覆盖的平台）。
final class LXSourceRegistry {
    static let shared = LXSourceRegistry()

    private let ioQueue = DispatchQueue(label: "com.kun5201.colder.lxsources")
    private let instancesLock = NSLock()
    private var instances: [String: LXScriptInstance] = [:]

    private init() {}

    /// 导入顺序（manifest 顺序），「我」页按这个顺序画，兜底按这个顺序试。
    func list() -> [LXSourceMeta] {
        let all = ioQueue.sync { LXSourceStore.loadManifest() }
        // 用户自加源在前（付费源优先）；内置 17 源按最后更新时间降序，
        // 最新更新的排最前，取链优先试最新活着的，失败逐个往下试。
        let builtin = all.filter { $0.isBuiltin }.sorted {
            ($0.updatedAt ?? $0.importedAt) > ($1.updatedAt ?? $1.importedAt)
        }
        return all.filter { !$0.isBuiltin } + builtin
    }

    /// 内置默认源目录：pdone/lx-music-source 全部 17 个源（用户
    /// 2026-12-16 定全部内置）。URL 导入方式：首次启动逐个现拉
    /// latest.js 校验落盘，之后启动自动检查更新（refreshImportedSources
    /// 含内置源）；不把脚本打进包。seedUpdatedAt = 2026-12-16 核查的
    /// 各源 latest.js 在仓库的最后提交时间，决定初始顺序（最新优先）；
    /// 之后谁自动更新到新版谁 updatedAt 刷新、自动排到前面。
    struct BuiltinSource {
        let key: String
        let name: String
        let seedUpdatedAt: TimeInterval
        var url: String { "https://raw.githubusercontent.com/pdone/lx-music-source/main/\(key)/latest.js" }
    }

    static let builtinCatalog: [BuiltinSource] = [
        .init(key: "xinghai", name: "XingHai", seedUpdatedAt: 1796881014),      // 2026-12-10
        .init(key: "xinglan", name: "XingLan", seedUpdatedAt: 1794120458),      // 2026-11-08
        .init(key: "feichangdao", name: "FeiChangDao", seedUpdatedAt: 1794120457),
        .init(key: "qingliang", name: "QingLiang", seedUpdatedAt: 1794120457),
        .init(key: "suyin", name: "SuYin", seedUpdatedAt: 1794120457),
        .init(key: "yuningxi", name: "YuNingXi", seedUpdatedAt: 1794120457),
        .init(key: "fish", name: "Fish", seedUpdatedAt: 1793249839),            // 2026-10-29
        .init(key: "helloworld", name: "HelloWorld", seedUpdatedAt: 1793249839),
        .init(key: "hyw", name: "HYW", seedUpdatedAt: 1793249839),
        .init(key: "jiexiang", name: "JieXiang", seedUpdatedAt: 1793249839),
        .init(key: "changqing", name: "ChangQing", seedUpdatedAt: 1789353934),  // 2026-09-14
        .init(key: "huanyin", name: "HuanYin", seedUpdatedAt: 1789353934),
        .init(key: "qdy", name: "QDY", seedUpdatedAt: 1789353934),
        .init(key: "huibq", name: "Huibq", seedUpdatedAt: 1769068554),          // 2026-01-22
        .init(key: "juhe", name: "JuheApi", seedUpdatedAt: 1762939666),         // 2025-11-12
        .init(key: "grass", name: "Grass", seedUpdatedAt: 1745223655),          // 2025-04-21
        .init(key: "flower", name: "Flower", seedUpdatedAt: 1731656886),        // 2024-11-15
    ]

    /// 已处理过的内置源键（导入成功或用户删掉都记）：重启不重复添加、
    /// 用户删掉不复活。导入失败不记，但记失败时间，24 小时内不重试，
    /// 避免死源每次启动/取链都现拉校验拖慢。
    private static let seededKey = "colder.lx.builtinSeeded.v1"
    private static let seedFailKey = "colder.lx.builtinSeedFail.v1"

    private func seededKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.seededKey) ?? [])
    }

    private func markSeeded(_ key: String) {
        var set = seededKeys()
        set.insert(key)
        UserDefaults.standard.set(Array(set), forKey: Self.seededKey)
    }

    private var ensuringBuiltin = false
    private let ensureLock = NSLock()

    /// 确保内置 17 源已导入（启动、取链前、源管理页都会调；同会话
    /// 只跑一轮）。已在清单里、用户删过（墓碑）、或用户已手动导入同
    /// URL 的跳过；其余并发导入（每批 4 个），校验不过的记失败时间
    /// 24 小时后再试，不阻塞其他源。
    func ensureBuiltin() async {
        ensureLock.lock()
        if ensuringBuiltin { ensureLock.unlock(); return }
        ensuringBuiltin = true
        ensureLock.unlock()
        defer { ensureLock.lock(); ensuringBuiltin = false; ensureLock.unlock() }
        let existing = list()
        let seeded = seededKeys()
        let fails = UserDefaults.standard.dictionary(forKey: Self.seedFailKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        var pending: [BuiltinSource] = []
        for item in Self.builtinCatalog {
            if seeded.contains(item.key) { continue }
            if existing.contains(where: { $0.builtinKey == item.key || $0.sourceUrl == item.url }) {
                markSeeded(item.key)
                continue
            }
            if let t = fails[item.key], now - t < 24 * 3600 { continue }
            pending.append(item)
        }
        guard !pending.isEmpty else { return }
        AppLog.info("LX源", "内置源待导入 \(pending.count) 个：\(pending.map(\.name).joined(separator: "、"))")
        var ok = 0
        var failed: [String] = []
        for chunkStart in stride(from: 0, to: pending.count, by: 4) {
            let chunk = Array(pending[chunkStart..<min(chunkStart + 4, pending.count)])
            await withTaskGroup(of: (String, Bool).self) { group in
                for item in chunk {
                    group.addTask {
                        do {
                            _ = try await self.importFromURL(item.url, origin: "builtin",
                                                             builtinKey: item.key,
                                                             updatedAt: item.seedUpdatedAt)
                            return (item.key, true)
                        } catch {
                            AppLog.warn("LX源", "内置源《\(item.name)》导入失败：\(error.localizedDescription)")
                            return (item.key, false)
                        }
                    }
                }
                for await (key, success) in group {
                    if success {
                        ok += 1
                        markSeeded(key)
                    } else {
                        failed.append(key)
                        var f = UserDefaults.standard.dictionary(forKey: Self.seedFailKey) as? [String: Double] ?? [:]
                        f[key] = Date().timeIntervalSince1970
                        UserDefaults.standard.set(f, forKey: Self.seedFailKey)
                    }
                }
            }
        }
        AppLog.info("LX源", "内置源导入完成 成功=\(ok) 失败=\(failed.count)（失败的 24 小时后重试）")
    }

    /// 源更新失败退避记录（id → 失败时间）：失败后 6 小时内
    /// 不再重试（2026-12-19 日志：raw.githubusercontent 当时
    /// 不可达，16 个内置源每次启动连环 bad URL 共 48 条）。
    private static let refreshFailKey = "colder.lx.refreshFail.v1"

    /// URL 导入的源启动检查更新（按导入链接现拉，变了才替换）。
    /// 失败聚合一条 WARN（不再逐源刷屏），失败源 6 小时退避。
    func refreshImportedSources() async {
        let fails = UserDefaults.standard.dictionary(forKey: Self.refreshFailKey) as? [String: Double] ?? [:]
        let now = Date().timeIntervalSince1970
        var failedNames: [String] = []
        var skipped = 0
        for meta in list() where meta.origin == "url" || meta.origin == "builtin" {
            guard let u = meta.sourceUrl else { continue }
            if let t = fails[meta.id], now - t < 6 * 3600 { skipped += 1; continue }
            if !(await refreshSource(existing: meta, urlString: u)) {
                failedNames.append(meta.name)
            }
        }
        if skipped > 0 {
            AppLog.info("LX源", "源更新检查跳过退避中 \(skipped) 个（失败后 6 小时再试）")
        }
        if !failedNames.isEmpty {
            AppLog.warn("LX源", "源更新失败 \(failedNames.count) 个，保留旧版，6 小时后重试：\(failedNames.joined(separator: "、"))")
        }
    }

    /// 更新地址归一化：内置源用目录规范地址（存量清单里若是
    /// 相对路径/坏地址也救得回）；协议相对 //host/path 补
    /// https；相对路径按 homepage 拼接；无 scheme 的 host/path
    /// 补 https；含空格/中文先百分号编码。仍拼不出合法
    /// http(s) 地址回 nil，调用方跳过不刷屏。日志只记主机名，
    /// 绝不记用户粘贴的 URL 原文。
    static func normalizedRefreshURL(existing: LXSourceMeta, urlString: String) -> URL? {
        if let key = existing.builtinKey,
           let item = builtinCatalog.first(where: { $0.key == key }) {
            return URL(string: item.url)
        }
        var s = LXSourceStore.githubRawURL(urlString)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("//") { s = "https:" + s }
        func valid(_ str: String) -> URL? {
            guard let url = URL(string: str),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        if let url = valid(s) { return url }
        if let encoded = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = valid(encoded) { return url }
        // 相对路径：按 homepage 拼接（homepage 本身须合法绝对地址）。
        if let home = valid(existing.homepage.trimmingCharacters(in: .whitespacesAndNewlines)),
           let joined = URL(string: s, relativeTo: home)?.absoluteURL,
           let url = valid(joined.absoluteString) { return url }
        // 无 scheme 的 host/path（如 example.com/x.js）：补 https。
        let first = s.split(separator: "/").first.map(String.init) ?? ""
        if first.contains("."), !s.contains(" "), let url = valid("https://" + s) {
            return url
        }
        return nil
    }

    /// raw.githubusercontent 不可达时的镜像地址（jsdelivr gh）：
    /// raw…/user/repo/branch/path → cdn.jsdelivr.net/gh/user/repo@branch/path。
    static func mirrorURL(for url: URL) -> URL? {
        guard url.host?.lowercased() == "raw.githubusercontent.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4 else { return nil }
        let rest = parts.dropFirst(3).joined(separator: "/")
        return URL(string: "https://cdn.jsdelivr.net/gh/\(parts[0])/\(parts[1])@\(parts[2])/\(rest)")
    }

    /// 源启动检查更新：按导入链接现拉脚本，内容变了才替换
    ///（保 id/启用状态，更新到新版刷新 updatedAt 排到前面）；
    /// 拉不到保留旧脚本。回 true=检查成功（最新/已更新），
    /// false=失败（记退避，聚合日志在 refreshImportedSources）。
    @discardableResult
    func refreshSource(existing: LXSourceMeta, urlString: String) async -> Bool {
        func noteFail() {
            var fails = UserDefaults.standard.dictionary(forKey: Self.refreshFailKey) as? [String: Double] ?? [:]
            fails[existing.id] = Date().timeIntervalSince1970
            UserDefaults.standard.set(fails, forKey: Self.refreshFailKey)
        }
        func noteOK() {
            var fails = UserDefaults.standard.dictionary(forKey: Self.refreshFailKey) as? [String: Double] ?? [:]
            if fails.removeValue(forKey: existing.id) != nil {
                UserDefaults.standard.set(fails, forKey: Self.refreshFailKey)
            }
        }
        guard let url = Self.normalizedRefreshURL(existing: existing, urlString: urlString) else {
            AppLog.debug("LX源", "源《\(existing.name)》更新地址无效，跳过（保留 v\(existing.version)）")
            noteFail()
            return false
        }
        do {
            let (data, resp): (Data, HTTPURLResponse)
            do {
                (data, resp) = try await ColderHTTP.fetch(url: url, headers: LXSourceStore.scriptDownloadHeaders, timeout: 30)
            } catch {
                // 主地址拉不到（如 bad URL/网络不可达）且有镜像：
                // 镜像再试一次，仍失败才算失败退避。
                guard let mirror = Self.mirrorURL(for: url) else { throw error }
                AppLog.debug("LX源", "源《\(existing.name)》主地址失败（\(error.localizedDescription)），试镜像 host=\(mirror.host ?? "-")")
                (data, resp) = try await ColderHTTP.fetch(url: mirror, headers: LXSourceStore.scriptDownloadHeaders, timeout: 30)
                AppLog.info("LX源", "源《\(existing.name)》镜像拉取成功 host=\(mirror.host ?? "-")")
            }
            guard resp.statusCode == 200, let script = LXSourceStore.decodeScriptData(data) else {
                AppLog.debug("LX源", "源《\(existing.name)》更新检查 HTTP \(resp.statusCode)，保留 v\(existing.version)")
                noteFail()
                return false
            }
            let sha = LXSourceStore.sha256Hex(script)
            guard sha != existing.sha256 else {
                AppLog.info("LX源", "源《\(existing.name)》已是最新 v\(existing.version)")
                noteOK()
                return true
            }
            let validated = try validate(script: script)
            try ioQueue.sync {
                try Data(script.utf8).write(to: LXSourceStore.scriptURL(id: existing.id), options: .atomic)
                var manifest = LXSourceStore.loadManifest()
                for i in manifest.indices where manifest[i].id == existing.id {
                    manifest[i].name = validated.name
                    manifest[i].description = validated.description
                    manifest[i].version = validated.version
                    manifest[i].author = validated.author
                    manifest[i].homepage = validated.homepage
                    manifest[i].platforms = validated.platforms
                    manifest[i].sha256 = sha
                    manifest[i].enabled = existing.enabled
                    manifest[i].updatedAt = Date().timeIntervalSince1970
                }
                LXSourceStore.saveManifest(manifest)
            }
            replaceInstance(id: existing.id, instance: validated.instance)
            AppLog.info("LX源", "源《\(validated.name)》已更新 v\(existing.version) -> v\(validated.version)")
            noteOK()
            return true
        } catch {
            AppLog.debug("LX源", "源《\(existing.name)》更新失败，保留 v\(existing.version)：\(error.localizedDescription)")
            noteFail()
            return false
        }
    }

    /// 从 URL 导入：GitHub 链接先转 raw 再拉取，校验后落盘。
    /// 注意：用户粘贴的 URL 原文绝不写进任何日志/报告——诊断里只用主机名。
    func importFromURL(_ urlString: String, origin: String = "url",
                       builtinKey: String? = nil, updatedAt: TimeInterval? = nil) async throws -> LXSourceMeta {
        let raw = LXSourceStore.githubRawURL(urlString)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw colderError("脚本 URL 无效")
        }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: LXSourceStore.scriptDownloadHeaders, timeout: 30)
        guard resp.statusCode == 200, let script = LXSourceStore.decodeScriptData(data) else {
            throw colderError("脚本下载失败（HTTP \(resp.statusCode)）")
        }
        return try importScript(script: script, nameHint: nil, origin: origin, sourceUrl: raw, builtinKey: builtinKey, updatedAt: updatedAt).meta
    }

    /// 从本地 .js 文件导入（源管理页文件选择器读到的内容，v1.0.52）。
    /// 更新本地源两条路：① replacingId 指定某一行本地源，选新文件原地
    /// 替换（保 id / 启用状态 / 列表顺序，更新版本/sha/平台）；
    /// ② 不指定时同名本地源再次导入自动原地替换。校验失败抛错且不
    /// 动旧脚本/旧清单，旧版保留。落盘 Application Support/lx-sources
    /// （manifest.json + <id>.js），重启保留。返回 replaced 区分
    /// 「新导入」与「已更新」，供界面如实提示。
    func importScriptFile(_ script: String, replacingId: String? = nil) throws -> (meta: LXSourceMeta, replaced: Bool) {
        try importScript(script: script, nameHint: nil, origin: "local", sourceUrl: nil, replacingId: replacingId)
    }

    func delete(id: String) {
        // 内置源可删除：记墓碑，重启不复活。
        if let key = list().first(where: { $0.id == id })?.builtinKey {
            markSeeded(key)
        }
        ioQueue.sync {
            try? FileManager.default.removeItem(at: LXSourceStore.scriptURL(id: id))
            var manifest = LXSourceStore.loadManifest()
            manifest.removeAll { $0.id == id }
            LXSourceStore.saveManifest(manifest)
        }
        removeInstance(id: id)
    }

    func setEnabled(id: String, enabled: Bool) {
        ioQueue.sync {
            var manifest = LXSourceStore.loadManifest()
            for i in manifest.indices where manifest[i].id == id {
                manifest[i].enabled = enabled
            }
            LXSourceStore.saveManifest(manifest)
        }
    }

    /// 校验一个脚本：跑起来、注册 request 处理、inited 至少上报一个 musicUrl 平台。
    /// 返回解析出的元数据字段 + 已加载的实例（调用方落盘成功后再挂进注册表，
    /// 避免坏脚本占住实例槽位）。
    /// 不做「必须包含 musicUrl 字面量」的文本预检——混淆过的真源把
    /// 'musicUrl' 拆成 \x 转义或远程下发，字面量根本不存在；跑起来 +
    /// inited 上报才是真正的校验。
    private func validate(script: String, displayName: String? = nil) throws -> (name: String, description: String, version: String, author: String, homepage: String, platforms: [String], instance: LXScriptInstance) {
        let rawLabel = displayName ?? LXSourceStore.headerValue(script, "name") ?? "自定义源"
        let cleanedLabel = LXSourceStore.cleanDisplayField(rawLabel, maxLength: 40)
        let label = cleanedLabel.isEmpty ? "自定义源" : cleanedLabel
        func fail(_ reason: String) -> Error {
            colderError("\(label)：\(reason)")
        }
        guard script.utf8.count <= LXSourceStore.maxScriptBytes else {
            throw fail("脚本过大（超过 1MB）")
        }
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fail("脚本内容为空")
        }
        AppLog.info("LX源", "校验源脚本《\(label)》长度=\(script.count) 首字=\(script.first { !$0.isWhitespace }.map(String.init) ?? "空")")
        var instance = LXScriptInstance(script: script)
        do {
            try instance.load()
        } catch {
            // 异步注册超时可能是远程配置慢/队列忙：换新实例再试一次，
            // 与 URL 导入同一校验路径，不因一次超时误判本地文件无效。
            AppLog.warn("LX源", "源脚本首次加载失败，重试一次：\(error.localizedDescription)")
            instance = LXScriptInstance(script: script)
            do {
                try instance.load()
            } catch {
                AppLog.error("LX源", "源脚本重试仍失败《\(label)》长度=\(script.count) 已上报平台=\(instance.reportedPlatforms.joined(separator: ","))：\(error.localizedDescription)")
                throw fail("脚本加载失败：\(error.localizedDescription)（文件长度 \(script.count)，确认选的是完整 .js 源脚本）")
            }
        }
        // 有的脚本先拉远程配置再发 inited，load() 返回时 platforms 还是空的；
        // 等一等（最多 10 秒，同步发 inited 的当场就到，不等）。
        instance.waitForInited(timeout: 10)
        let rawPlatforms = instance.platforms
        guard !rawPlatforms.isEmpty else {
            let reported = instance.reportedPlatforms
            let reason: String
            if reported.isEmpty {
                reason = "脚本没有上报任何平台（没有发 inited，或远程配置拉取失败；文件长度 \(script.count)，确认选的是完整 .js 源脚本）"
            } else {
                reason = "脚本没有可用的 musicUrl 音源（只上报了 \(reported.joined(separator: "、"))，都没有 musicUrl 动作）"
            }
            throw fail(reason)
        }
        let alias: [String: String] = ["kuwo": "kw", "netease": "wy", "qq": "tx", "migu": "mg", "kugou": "kg", "bodian": "bd", "qishui": "qs"]
        let platforms = Array(Set(rawPlatforms.map { alias[$0] ?? $0 })).sorted()
        let name = LXSourceStore.headerValue(script, "name").map { LXSourceStore.cleanDisplayField(LXSourceStore.displayName($0), maxLength: 40) }.flatMap { $0.isEmpty ? nil : $0 }
        let description = LXSourceStore.cleanDisplayField(LXSourceStore.headerValue(script, "description") ?? "", maxLength: 120)
        let version = LXSourceStore.cleanDisplayField(LXSourceStore.headerValue(script, "version") ?? "", maxLength: 40)
        let author = LXSourceStore.cleanDisplayField(LXSourceStore.headerValue(script, "author") ?? "", maxLength: 40)
        let homepage = LXSourceStore.cleanDisplayField(LXSourceStore.headerValue(script, "homepage") ?? "", maxLength: 200)
        return (name ?? "自定义源", description, version, author, homepage, platforms, instance)
    }

    private func importScript(script: String, nameHint: String?, origin: String, sourceUrl: String?, replacingId: String? = nil, builtinKey: String? = nil, updatedAt: TimeInterval? = nil) throws -> (meta: LXSourceMeta, replaced: Bool) {
        // 先校验再动盘：坏脚本不占位、更新失败旧版原样保留。
        let validated = try validate(script: script, displayName: nameHint)
        let displayName = validated.name == "自定义源" ? (nameHint ?? "自定义源") : validated.name
        let existing = list()
        // 本地源更新目标：显式指定行优先；否则同名本地源自动替换
        //（无 @name 的通用名「自定义源」不按同名匹配，避免误替别的源）。
        var target: LXSourceMeta?
        if let replacingId {
            guard let row = existing.first(where: { $0.id == replacingId }) else {
                throw colderError("要更新的本地源不存在，可能已被删除")
            }
            guard row.origin == "local" else {
                throw colderError("只有本地文件导入的源才能选文件更新，URL 源启动自动检查更新")
            }
            target = row
        } else if origin == "local", displayName != "自定义源" {
            target = existing.first {
                $0.origin == "local"
                    && $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(displayName.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            }
        }
        // 满上限只拦新导入；原地更新不占新名额，照样能更。
        if target == nil {
            guard existing.count < LXSourceStore.maxSources else {
                throw colderError("自定义源已满 \(LXSourceStore.maxSources) 个，先删一个再导入")
            }
        }
        let id = target?.id ?? UUID().uuidString.lowercased()
        let meta = LXSourceMeta(
            id: id,
            name: displayName,
            description: validated.description,
            version: validated.version,
            author: validated.author,
            homepage: validated.homepage,
            platforms: validated.platforms,
            origin: target?.origin ?? origin,
            sourceUrl: target == nil ? sourceUrl : nil,
            enabled: target?.enabled ?? true,
            importedAt: target?.importedAt ?? Date().timeIntervalSince1970,
            sha256: LXSourceStore.sha256Hex(script),
            builtinKey: target?.builtinKey ?? builtinKey,
            updatedAt: updatedAt ?? target?.updatedAt
        )
        try ioQueue.sync {
            try FileManager.default.createDirectory(at: LXSourceStore.directory, withIntermediateDirectories: true)
            try Data(script.utf8).write(to: LXSourceStore.scriptURL(id: id), options: .atomic)
            var manifest = LXSourceStore.loadManifest()
            if let idx = manifest.firstIndex(where: { $0.id == id }) {
                manifest[idx] = meta
            } else {
                manifest.append(meta)
            }
            LXSourceStore.saveManifest(manifest)
        }
        replaceInstance(id: id, instance: validated.instance)
        if let target {
            AppLog.info("LX源", "本地源已更新《\(meta.name)》v\(target.version) -> v\(meta.version) 平台=\(meta.platforms.joined(separator: ","))（保 id/启用，重启保留）")
        } else if origin == "local" {
            AppLog.info("LX源", "本地源已从文件导入《\(meta.name)》v\(meta.version) 平台=\(meta.platforms.joined(separator: ","))（重启保留）")
        }
        return (meta, target != nil)
    }

    /// 取实例：有就用，没有就从磁盘读脚本、加载（重启后第一次取歌走这里）。
    /// 加载失败抛错，取歌链会跳到下一个候选。
    func instance(for meta: LXSourceMeta) throws -> LXScriptInstance {
        instancesLock.lock()
        if let inst = instances[meta.id] {
            instancesLock.unlock()
            return inst
        }
        instancesLock.unlock()
        guard let script = try? String(contentsOf: LXSourceStore.scriptURL(id: meta.id), encoding: .utf8) else {
            throw colderError("源脚本文件不存在")
        }
        let inst = LXScriptInstance(script: script)
        try inst.load()
        replaceInstance(id: meta.id, instance: inst)
        return inst
    }

    private func replaceInstance(id: String, instance: LXScriptInstance) {
        instancesLock.lock()
        instances[id] = instance
        instancesLock.unlock()
    }

    private func removeInstance(id: String) {
        instancesLock.lock()
        instances.removeValue(forKey: id)
        instancesLock.unlock()
    }
}

// MARK: - lx 运行时装配（自定义源共用，只有一份）

/// lx.send('inited') 带回来的 sources、lx.on('request') 注册的处理函数。
/// 引用类型：装配时挂进 JS 的 block 直接写它，实例从它读。
final class LXScriptSink {
    private let lock = NSLock()
    private var _requestHandler: JSValue?
    /// source -> actions（inited 事件上报的 musicSources）。
    private var _initedSources: [String: [String]] = [:]
    /// source -> 声明的档位（inited 事件上报的 musicSources 里的 qualitys）。
    private var _initedQualitys: [String: [String]] = [:]
    /// inited / updateAlert 是否已发过（官方各只能发一次，重复 reject）。
    var initedSent = false
    var updateAlertSent = false

    var requestHandler: JSValue? {
        get { lock.lock(); defer { lock.unlock() }; return _requestHandler }
        set { lock.lock(); _requestHandler = newValue; lock.unlock() }
    }
    var initedSources: [String: [String]] {
        get { lock.lock(); defer { lock.unlock() }; return _initedSources }
        set { lock.lock(); _initedSources = newValue; lock.unlock() }
    }
    var initedQualitys: [String: [String]] {
        get { lock.lock(); defer { lock.unlock() }; return _initedQualitys }
        set { lock.lock(); _initedQualitys = newValue; lock.unlock() }
    }

    /// 已在 jsQueue 上时用的不加锁读法。串行队列保证同一时刻只有一个这样
    /// 的读在跑，且写（sendBlock / onBlock）也在 jsQueue 上、与读互斥；
    /// NSLock 不可重入，jsQueue 内再取锁一旦遇上持锁路径就是自死锁，故一律走这里。
    var requestHandlerOnQueue: JSValue? { _requestHandler }
    var initedSourcesOnQueue: [String: [String]] { _initedSources }
    var initedQualitysOnQueue: [String: [String]] { _initedQualitys }
}

enum LXScriptRuntime {
    /// 官方自定义源协议版号（lx.version）。核查于 2026-12-12：
    /// lx-music-desktop 2.12.7 / lx-music-mobile 1.9.4 均为 "2.0.0"。
    static let hostVersion = "2.0.0"
    /// 对照过的官方 App 版本（只进日志，不给脚本）。
    static let hostCompat = "lx-music-desktop 2.12.7 / lx-music-mobile 1.9.4"

    /// 往一个全新的 JSContext 里装 console + globalThis.lx（request/on/send/
    /// utils/EVENT_NAMES/env/version）。装完调用方再 evaluateScript(脚本)。
    /// sink 由调用方持有：request 处理函数和 inited sources 都写进它。
    /// scriptInfo：脚本头注释解析出的 name/version/author/description，
    /// 装成 lx.currentScriptInfo（真实落雪宿主会给；野花/野草拿它拼请求头，
    /// 没有就读 undefined.version 直接崩）。缺字段就传 ""，不缺整个对象。
    static func install(into ctx: JSContext, sink: LXScriptSink, scriptInfo: [String: String] = [:]) {
        AppLog.info("LX宿主", "宿主启动 协议版本=\(hostVersion) env=mobile 对照=\(hostCompat) 源=《\(scriptInfo["name"] ?? "")》源版本=\(scriptInfo["version"] ?? "")")
        ctx.exceptionHandler = { _, exc in
            if let exc { AppLog.error("LX脚本", "JS 异常：\(String(describing: exc).prefix(500))") }
        }

        // console：JSC 自带没有；日志截断，免得脚本每次请求都把整个响应打出来。
        let logBlock: @convention(block) (String, String) -> Void = { level, message in
            AppLog.debug("LX脚本", "console.\(level)：\(message.prefix(500))")
        }
        guard let nativeLog = JSValue(object: logBlock, in: ctx) else { return }
        ctx.setObject(nativeLog, forKeyedSubscript: "__lxNativeLog" as NSString)
        ctx.evaluateScript("""
        var console = (function () {
          var fmt = function (args) { return Array.prototype.slice.call(args).map(function (a) { try { return (a !== null && typeof a === 'object') ? JSON.stringify(a) : String(a); } catch (e) { return String(a); } }).join(' '); };
          var mk = function (level) { return function () { __lxNativeLog(level, fmt(arguments)); }; };
          return {
            log: mk('log'), info: mk('info'), warn: mk('warn'), error: mk('error'),
            debug: mk('debug'), trace: mk('trace'), dir: mk('dir'), table: mk('table'),
            assert: function (cond) { if (!cond) __lxNativeLog('error', 'Assertion failed: ' + fmt(Array.prototype.slice.call(arguments, 1))); },
            count: function () {}, countReset: function () {},
            time: function () {}, timeEnd: function () {}, timeLog: function () {},
            group: function () {}, groupCollapsed: function () {}, groupEnd: function () {},
            clear: function () {}
          };
        })();
        """)

        // lx 运行时对象。
        guard let lx = JSValue(newObjectIn: ctx),
              let eventNames = JSValue(newObjectIn: ctx) else { return }
        eventNames.setValue("request", forProperty: "request")
        eventNames.setValue("inited", forProperty: "inited")
        eventNames.setValue("updateAlert", forProperty: "updateAlert")
        lx.setValue(eventNames, forProperty: "EVENT_NAMES")
        lx.setValue("mobile", forProperty: "env")
        lx.setValue(hostVersion, forProperty: "version")

        // lx.request(url, options, cb)：cb(err, resp, body)，resp.body 已按 JSON
        // 解析过（解析失败时是原始字符串），body（第 3 参）与 resp.body 同值
        // （官方同款）；resp.headers 是响应头（原大小写 + 小写各一份），
        // resp.url 是跟随重定向后的最终地址，另给 statusMessage/bytes/raw
        // （桌面端字段，超集）。失败时 cb(err, null, null)（官方同款）。
        // options 透传：method/headers/body/data/form/formData/binary、
        // timeout（毫秒，官方默认 60 秒、上限 60 秒）。
        // ctx 只弱引用：实例被删（源被删除/刷新）后，未完成的网络回调不再往已死的
        // JSContext 里调，不留悬空引用。
        let requestBlock: @convention(block) (JSValue?, JSValue?, JSValue?) -> Void = { [weak ctx] urlValue, optionsValue, callbackValue in
            guard let ctx,
                  let urlString = urlValue?.toString(),
                  let url = URL(string: urlString),
                  let callback = callbackValue, !callback.isUndefined else { return }
            var method = "GET"
            var headers: [String: String] = [:]
            var httpBody: Data?
            var timeout: TimeInterval = 60
            var binary = false
            if let options = optionsValue, !options.isUndefined {
                if let m = options.forProperty("method")?.toString(), !m.isEmpty { method = m }
                if let h = options.forProperty("headers")?.toDictionary() as? [String: String] {
                    headers = h
                } else if let h = options.forProperty("headers")?.toDictionary() {
                    for (k, v) in h { if let ks = k as? String { headers[ks] = "\(v)" } }
                }
                if let b = options.forProperty("binary"), !b.isUndefined { binary = b.toBool() }
                // POST 体：body 优先，data 是 axios 风格的别名；官方另有
                // form/formData（对象按 application/x-www-form-urlencoded 编码，
                // 不做 multipart，与官方 needle 行为一致）。
                let bodyValue = options.forProperty("body")
                var dataValue = (bodyValue == nil || bodyValue!.isUndefined) ? options.forProperty("data") : bodyValue
                var isForm = false
                if dataValue == nil || dataValue!.isUndefined {
                    let formValue = options.forProperty("form")
                    if let fv = formValue, !fv.isUndefined {
                        dataValue = fv; isForm = true
                    } else if let fdv = options.forProperty("formData"), !fdv.isUndefined {
                        dataValue = fdv; isForm = true
                    }
                }
                if let v = dataValue, !v.isUndefined, !v.isNull {
                    if let bytes = v.forProperty("__lxBytes")?.toArray() {
                        httpBody = Data(bytes.compactMap { ($0 as? NSNumber)?.uint8Value })
                    } else if let str = v.toString(), !v.isObject || v.isString {
                        httpBody = Data(str.utf8)
                    } else if let dict = v.toDictionary() {
                        let ct = headers.first { $0.key.lowercased() == "content-type" }?.value.lowercased() ?? ""
                        if isForm || ct.contains("application/x-www-form-urlencoded") {
                            httpBody = Data(LXScriptRuntime.formEncode(Dictionary(uniqueKeysWithValues: dict.compactMap { k, v in (k as? String).map { ($0, v) } })).utf8)
                            if ct.isEmpty { headers["Content-Type"] = "application/x-www-form-urlencoded" }
                        } else if let json = try? JSONSerialization.data(withJSONObject: dict) {
                            httpBody = json
                        }
                    }
                }
                if let ms = options.forProperty("timeout")?.toNumber()?.doubleValue, ms > 0 {
                    timeout = min(60, ms / 1000)
                }
            }
            if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
                headers["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            }
            AppLog.info("LX桥接", "脚本发请求 \(method) \(AppLog.safeURL(url)) 头=\(headers.count)个 body长度=\(httpBody?.count ?? 0)")
            Task {
                do {
                    let (data, resp) = try await ColderHTTP.fetch(url: url, headers: headers, method: method, body: httpBody, timeout: timeout)
                    AppLog.info("LX桥接", "请求回包 \(method) \(url.host ?? "?") http=\(resp.statusCode) 字节=\(data.count)，准备回调脚本")
                    let rawText = String(data: data, encoding: .utf8) ?? ""
                    LXScriptInstance.jsQueue.async { [weak ctx] in
                        guard let ctx else { return }
                        guard let respObj = JSValue(newObjectIn: ctx) else {
                            _ = callback.call(withArguments: ["LX 响应对象创建失败"])
                            return
                        }
                        respObj.setValue(resp.statusCode, forProperty: "statusCode")
                        respObj.setValue(HTTPURLResponse.localizedString(forStatusCode: resp.statusCode), forProperty: "statusMessage")
                        respObj.setValue(data.count, forProperty: "bytes")
                        let byteArray = data.map { Int($0) }
                        respObj.setValue(byteArray, forProperty: "raw")
                        if binary {
                            // mobile 专有 binary:true：body 给字节数组，
                            // 脚本可经 utils.buffer.from(body) 转 buffer。
                            respObj.setValue(byteArray, forProperty: "body")
                        } else if let obj = try? JSONSerialization.jsonObject(with: data),
                           JSONSerialization.isValidJSONObject(obj) {
                            respObj.setValue(JSValue(object: obj, in: ctx) as Any, forProperty: "body")
                        } else {
                            respObj.setValue(rawText, forProperty: "body")
                        }
                        var headerDict: [String: String] = [:]
                        for (k, v) in resp.allHeaderFields {
                            if let ks = k as? String, let vs = v as? String {
                                headerDict[ks] = vs
                                headerDict[ks.lowercased()] = vs
                            }
                        }
                        respObj.setValue(headerDict, forProperty: "headers")
                        if let finalURL = resp.url?.absoluteString {
                            respObj.setValue(finalURL, forProperty: "url")
                        }
                        if let nullValue = JSValue(nullIn: ctx),
                           let bodyArg = respObj.forProperty("body") {
                            AppLog.debug("LX桥接", "调用脚本请求回调（成功）")
                            _ = callback.call(withArguments: [nullValue, respObj, bodyArg])
                            AppLog.debug("LX桥接", "脚本请求回调已返回")
                        } else {
                            _ = callback.call(withArguments: ["LX 回调参数创建失败"])
                        }
                    }
                } catch {
                    let message = error.localizedDescription
                    AppLog.warn("LX桥接", "脚本请求失败 \(method) \(url.host ?? "?")：\(message)")
                    LXScriptInstance.jsQueue.async { [weak ctx] in
                        guard let ctx else { return }
                        if let nullValue = JSValue(nullIn: ctx) {
                            _ = callback.call(withArguments: [message, nullValue, nullValue])
                        } else {
                            _ = callback.call(withArguments: [message])
                        }
                    }
                }
            }
        }
        guard let requestValue = JSValue(object: requestBlock, in: ctx) else { return }
        lx.setValue(requestValue, forProperty: "request")

        // lx.on(event, handler)：只接 request 事件；返回错误串/nil，
        // 下面的 JS 包装层转成官方的 Promise<void>（不支持的事件 reject）。
        let onBlock: @convention(block) (JSValue?, JSValue?) -> String? = { eventValue, handlerValue in
            let event = eventValue?.toString() ?? ""
            guard event == "request" else { return "The event is not supported: \(event)" }
            guard let handler = handlerValue, !handler.isUndefined else {
                return "The event is not supported: \(event)"
            }
            sink.requestHandler = handler
            return nil
        }
        guard let onValue = JSValue(object: onBlock, in: ctx) else { return }
        lx.setValue(onValue, forProperty: "on")

        // lx.send(event, data)：inited 带 sources（记下来当覆盖平台）；
        // updateAlert 只记日志。返回错误串/nil，JS 包装层转 Promise；
        // inited/updateAlert 各只能发一次（官方同款，重复 reject）。
        let sendBlock: @convention(block) (JSValue?, JSValue?) -> String? = { eventValue, dataValue in
            switch eventValue?.toString() {
            case "inited":
                if sink.initedSent { return "Script is inited" }
                sink.initedSent = true
                if let sources = dataValue?.forProperty("sources")?.toDictionary() {
                    var parsed: [String: [String]] = [:]
                    var parsedQualitys: [String: [String]] = [:]
                    for (key, value) in sources {
                        guard let name = key as? String,
                              let entry = value as? [String: Any] else { continue }
                        // Coda/官方：type 不是 'music' 的源直接丢；没写 type
                        // 的老源保留（向后兼容）。
                        if let type = entry["type"] as? String, type != "music" { continue }
                        if let actions = entry["actions"] as? [String] {
                            parsed[name] = actions
                        } else if let actions = entry["actions"] as? [Any] {
                            parsed[name] = actions.map { "\($0)" }
                        }
                        if let qs = entry["qualitys"] as? [String] {
                            parsedQualitys[name] = qs
                        } else if let qs = entry["qualitys"] as? [Any] {
                            parsedQualitys[name] = qs.map { "\($0)" }
                        }
                    }
                    sink.initedSources = parsed
                    sink.initedQualitys = parsedQualitys
                    let qualityDesc = parsedQualitys.keys.sorted()
                        .map { "\($0)=[\(parsedQualitys[$0]?.joined(separator: "/") ?? "")]" }
                        .joined(separator: " ")
                    AppLog.info("LX宿主", "源 inited 协议版本=\(LXScriptRuntime.hostVersion) 源=《\(scriptInfo["name"] ?? "")》平台=\(parsed.keys.sorted().joined(separator: ",")) 音质 \(qualityDesc)")
                    AppLog.info("LX脚本", "脚本 inited，声明平台=\(parsed.keys.sorted().joined(separator: ","))")
                }
                return nil
            case "updateAlert":
                if sink.updateAlertSent { return "The update alert can only be called once." }
                guard let log = dataValue?.forProperty("log")?.toString(), !log.isEmpty else {
                    return "log is required."
                }
                sink.updateAlertSent = true
                AppLog.info("LX宿主", "源 updateAlert 源=《\(scriptInfo["name"] ?? "")》日志长度=\(log.count)（不自动处理）")
                return nil
            default:
                return "The event is not supported: \(eventValue?.toString() ?? "")"
            }
        }
        guard let sendValue = JSValue(object: sendBlock, in: ctx) else { return }
        lx.setValue(sendValue, forProperty: "send")

        // lx.currentScriptInfo：脚本自己的头注释。
        guard let info = JSValue(newObjectIn: ctx) else { return }
        for (k, v) in scriptInfo { info.setValue(v, forProperty: k) }
        lx.setValue(info, forProperty: "currentScriptInfo")

        ctx.setObject(lx, forKeyedSubscript: "lx" as NSString)

        // utils.buffer（纯 JS）。
        ctx.evaluateScript(LXScriptRuntime.utilsJS)
        ctx.evaluateScript("lx.utils = { buffer: __lxBuffer, zlib: __lxZlib };")

        // lx.utils.crypto：md5/sha1/sha256（Native 实现）+ aesEncrypt
        //（utilsJS 里的纯 JS 实现，AES-CBC/ECB，PKCS7，返回字节 buffer）。
        // 参数用 String?：脚本传 undefined/null 时 JSC 桥接到非可选
        // String 会 trap 崩进程；nil 按空串算，脚本拿到结果自己判错。
        let md5Block: @convention(block) (String?) -> String = { s in
            AppLog.debug("LX桥接", "crypto.md5 输入长度=\(s?.count ?? -1)\(s == nil ? "（nil，按空串）" : "")")
            return ColderCrypto.md5Hex(s ?? "")
        }
        let sha1Block: @convention(block) (String?) -> String = { s in
            AppLog.debug("LX桥接", "crypto.sha1 输入长度=\(s?.count ?? -1)\(s == nil ? "（nil，按空串）" : "")")
            return Insecure.SHA1.hash(data: Data((s ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let sha256Block: @convention(block) (String?) -> String = { s in
            AppLog.debug("LX桥接", "crypto.sha256 输入长度=\(s?.count ?? -1)\(s == nil ? "（nil，按空串）" : "")")
            return SHA256.hash(data: Data((s ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        }
        guard let cryptoObj = JSValue(newObjectIn: ctx),
              let md5Value = JSValue(object: md5Block, in: ctx),
              let sha1Value = JSValue(object: sha1Block, in: ctx),
              let sha256Value = JSValue(object: sha256Block, in: ctx) else { return }
        cryptoObj.setValue(md5Value, forProperty: "md5")
        cryptoObj.setValue(sha1Value, forProperty: "sha1")
        cryptoObj.setValue(sha256Value, forProperty: "sha256")
        if let aesFn = ctx.globalObject?.forProperty("__lxAesEncrypt"), !aesFn.isUndefined {
            ctx.evaluateScript("""
            var __lxAesEncryptLogged = function () {
              try {
                var lens = [];
                for (var i = 0; i < arguments.length; i++) {
                  var a = arguments[i];
                  lens.push(a == null ? 'null' : (typeof a === 'string' ? a.length : (a.length !== undefined ? a.length : typeof a)));
                }
                __lxNativeLog('crypto', 'crypto.aesEncrypt 参数长度=' + lens.join(','));
              } catch (e) {}
              return __lxAesEncrypt.apply(null, arguments);
            };
            """)
            if let wrapped = ctx.globalObject?.forProperty("__lxAesEncryptLogged"), !wrapped.isUndefined {
                cryptoObj.setValue(wrapped, forProperty: "aesEncrypt")
            } else {
                cryptoObj.setValue(aesFn, forProperty: "aesEncrypt")
            }
        }
        // crypto.rsaEncrypt（官方有、旧实现缺）：RSA 无填充、明文左补零到
        // 密钥长度；key 为 PEM 或 base64 DER 公钥。桥接走 base64 进出，
        // JS 包装层（utilsJS 的 __lxRsaEncrypt）转 buffer。失败返回空串，
        // 包装层抛错（与官方 key 非法时抛错一致）。不记 key/明文。
        let rsaBlock: @convention(block) (String?, String?) -> String = { b64, keyString in
            guard let b64, let keyString,
                  let plain = Data(base64Encoded: b64),
                  let cipher = LXScriptRuntime.rsaEncryptNoPadding(plain: plain, keyString: keyString) else {
                AppLog.warn("LX宿主", "crypto.rsaEncrypt 失败（key 或明文不合法）")
                return ""
            }
            return cipher.base64EncodedString()
        }
        if let rsaValue = JSValue(object: rsaBlock, in: ctx) {
            ctx.setObject(rsaValue, forKeyedSubscript: "__lxRsaEncryptNative" as NSString)
        }
        if let utils = lx.forProperty("utils") { utils.setValue(cryptoObj, forProperty: "crypto") }
        ctx.evaluateScript("""
        (function () {
          var nativeMd5 = lx.utils.crypto.md5;
          lx.utils.crypto.md5 = function (text) {
            if (typeof text !== 'string') throw new Error('param required a string');
            return nativeMd5(text);
          };
        })();
        lx.utils.crypto.randomBytes = __lxRandomBytes;
        lx.utils.crypto.aesDecrypt = __lxAesDecrypt;
        lx.utils.crypto.rsaEncrypt = __lxRsaEncrypt;
        """)

        // atob/btoa（JSC 自带没有）与 window/self（都指向 globalThis）。
        ctx.evaluateScript("var atob = __lxAtob; var btoa = __lxBtoa; var window = globalThis; var self = globalThis;")

        // setTimeout/setInterval/clearTimeout/clearInterval（JSC 自带没有）。
        // 回调一律跳回 jsQueue 再调 JS；取消后不再触发；fn 弱引用，
        // 上下文释放后自动停。
        let timers = LXTimerState()
        let setTimeoutBlock: @convention(block) (JSValue?, Double) -> Double = { [weak ctx] fn, ms in
            guard let ctx, let fn, !fn.isUndefined else { return 0 }
            return timers.schedule(ctx: ctx, fn: fn, ms: ms, repeats: false)
        }
        let setIntervalBlock: @convention(block) (JSValue?, Double) -> Double = { [weak ctx] fn, ms in
            guard let ctx, let fn, !fn.isUndefined else { return 0 }
            return timers.schedule(ctx: ctx, fn: fn, ms: ms, repeats: true)
        }
        let clearTimeoutBlock: @convention(block) (Double) -> Void = { id in timers.cancel(id: id) }
        guard let setTimeoutValue = JSValue(object: setTimeoutBlock, in: ctx),
              let setIntervalValue = JSValue(object: setIntervalBlock, in: ctx),
              let clearTimeoutValue = JSValue(object: clearTimeoutBlock, in: ctx) else { return }
        ctx.setObject(setTimeoutValue, forKeyedSubscript: "setTimeout" as NSString)
        ctx.setObject(setIntervalValue, forKeyedSubscript: "setInterval" as NSString)
        ctx.setObject(clearTimeoutValue, forKeyedSubscript: "clearTimeout" as NSString)
        ctx.setObject(clearTimeoutValue, forKeyedSubscript: "clearInterval" as NSString)

        // 官方语义包装：send/on 返回 Promise（不支持/重复事件 reject）；
        // request 返回取消函数（取消后回调不再触发）。原生块只回错误串。
        ctx.evaluateScript("""
        (function () {
          var nativeRequest = lx.request, nativeOn = lx.on, nativeSend = lx.send;
          lx.request = function (url, options, callback) {
            if (typeof options === 'function') { callback = options; options = {}; }
            var cancelled = false;
            var cb = typeof callback === 'function' ? callback : function () {};
            nativeRequest(url, options || {}, function (err, resp, body) {
              if (cancelled) return;
              if (resp && Array.isArray(resp.raw)) resp.raw = new Uint8Array(resp.raw);
              if (resp && options && options.binary === true && Array.isArray(resp.body)) {
                resp.body = new Uint8Array(resp.body);
                body = resp.body;
              }
              cb(err, resp, body);
            });
            return function () { cancelled = true; };
          };
          lx.on = function (event, handler) {
            var err = nativeOn(event, handler);
            return err ? Promise.reject(new Error(err)) : Promise.resolve();
          };
          lx.send = function (event, data) {
            var err = nativeSend(event, data);
            return err ? Promise.reject(new Error(err)) : Promise.resolve();
          };
          var nativeSetTimeout = globalThis.setTimeout, nativeSetInterval = globalThis.setInterval;
          globalThis.setTimeout = function (fn, ms) {
            var args = Array.prototype.slice.call(arguments, 2);
            return nativeSetTimeout(function () { fn.apply(null, args); }, ms || 0);
          };
          globalThis.setInterval = function (fn, ms) {
            var args = Array.prototype.slice.call(arguments, 2);
            return nativeSetInterval(function () { fn.apply(null, args); }, Math.max(10, ms || 0));
          };
          // Coda 同款：lx 深冻结，脚本改不了宿主面。
          (function deepFreeze(value) {
            if (value == null || (typeof value !== 'object' && typeof value !== 'function') || Object.isFrozen(value)) return;
            Object.freeze(value);
            Object.values(value).forEach(deepFreeze);
          })(lx);
          if (typeof queueMicrotask !== 'function') {
            globalThis.queueMicrotask = function (fn) { Promise.resolve().then(fn); };
          }
          if (typeof TextEncoder === 'undefined') globalThis.TextEncoder = __lxTextEncoder;
          if (typeof TextDecoder === 'undefined') globalThis.TextDecoder = __lxTextDecoder;
          if (typeof URLSearchParams === 'undefined') globalThis.URLSearchParams = __lxURLSearchParams;
        })();
        """)
    }

    /// form/formData 对象 -> application/x-www-form-urlencoded。
    static func formEncode(_ dict: [String: Any]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return dict.keys.sorted().map { key in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = "\(dict[key] ?? "")".addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    /// RSA 无填充加密（官方 rsaEncrypt）：明文左补零到密钥长度。
    /// keyString 为 PEM（-----BEGIN PUBLIC KEY----- / RSA PUBLIC KEY）
    /// 或裸 base64 DER（SPKI 或 PKCS#1）。失败返回 nil。
    static func rsaEncryptNoPadding(plain: Data, keyString: String) -> Data? {
        let b64 = keyString
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----BEGIN RSA PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END RSA PUBLIC KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()
        guard let der = Data(base64Encoded: b64), !der.isEmpty else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
        if key == nil {
            // 个别系统只认 PKCS#1：SPKI 头（SEQUENCE+算法标识+BIT STRING 头）
            // 对 1024/2048 位密钥分别为 22/24 字节，逐个试剥。
            for header in [22, 24, 26] where der.count > header {
                key = SecKeyCreateWithData(Data(der.dropFirst(header)) as CFData, attrs as CFDictionary, nil)
                if key != nil { break }
            }
        }
        guard let key else { return nil }
        let blockSize = SecKeyGetBlockSize(key)
        guard blockSize > 0, plain.count <= blockSize,
              SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionRaw) else { return nil }
        var padded = Data(count: blockSize)
        padded.replaceSubrange(blockSize - plain.count..<blockSize, with: plain)
        var error: Unmanaged<CFError>?
        return SecKeyCreateEncryptedData(key, .rsaEncryptionRaw, padded as CFData, &error) as Data?
    }

    static let utilsJS = """
    var __lxB64Chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var __lxUtf8Bytes = function (str) {
      str = String(str);
      var bytes = [];
      for (var i = 0; i < str.length; i++) {
        var c = str.charCodeAt(i);
        if (c < 0x80) bytes.push(c);
        else if (c < 0x800) { bytes.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f)); }
        else if (c >= 0xd800 && c < 0xdc00 && i + 1 < str.length) {
          var c2 = str.charCodeAt(i + 1);
          if (c2 >= 0xdc00 && c2 < 0xe000) {
            var cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
            bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
            i++;
          } else { bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f)); }
        } else { bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f)); }
      }
      return bytes;
    };
    var __lxUtf8Decode = function (bytes) {
      var out = '';
      for (var i = 0; i < bytes.length;) {
        var c = bytes[i];
        if (c < 0x80) { out += String.fromCharCode(c); i++; }
        else if ((c & 0xe0) === 0xc0 && i + 1 < bytes.length && (bytes[i + 1] & 0xc0) === 0x80) {
          out += String.fromCharCode(((c & 0x1f) << 6) | (bytes[i + 1] & 0x3f)); i += 2;
        } else if ((c & 0xf0) === 0xe0 && i + 2 < bytes.length && (bytes[i + 1] & 0xc0) === 0x80 && (bytes[i + 2] & 0xc0) === 0x80) {
          out += String.fromCharCode(((c & 0x0f) << 12) | ((bytes[i + 1] & 0x3f) << 6) | (bytes[i + 2] & 0x3f)); i += 3;
        } else if ((c & 0xf8) === 0xf0 && i + 3 < bytes.length && (bytes[i + 1] & 0xc0) === 0x80 && (bytes[i + 2] & 0xc0) === 0x80 && (bytes[i + 3] & 0xc0) === 0x80) {
          var cp = ((c & 0x07) << 18) | ((bytes[i + 1] & 0x3f) << 12) | ((bytes[i + 2] & 0x3f) << 6) | (bytes[i + 3] & 0x3f);
          cp -= 0x10000;
          out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff)); i += 4;
        } else { out += '\\ufffd'; i++; }
      }
      return out;
    };
    var __lxBytesToBase64 = function (bytes) {
      var out = '';
      for (var i = 0; i < bytes.length; i += 3) {
        var b0 = bytes[i], b1 = bytes[i + 1], b2 = bytes[i + 2];
        var n = (b0 << 16) | ((b1 || 0) << 8) | (b2 || 0);
        out += __lxB64Chars[(n >> 18) & 63] + __lxB64Chars[(n >> 12) & 63];
        out += (b1 === undefined) ? '=' : __lxB64Chars[(n >> 6) & 63];
        out += (b2 === undefined) ? '=' : __lxB64Chars[n & 63];
      }
      return out;
    };
    var __lxBase64ToBytes = function (str) {
      var clean = String(str).replace(/-/g, '+').replace(/_/g, '/').replace(/[^A-Za-z0-9+/=]/g, '');
      var bytes = [];
      for (var i = 0; i < clean.length; i += 4) {
        var n = (__lxB64Chars.indexOf(clean[i]) << 18) | (__lxB64Chars.indexOf(clean[i + 1]) << 12) |
                ((clean[i + 2] === '=' ? 0 : __lxB64Chars.indexOf(clean[i + 2])) << 6) |
                (clean[i + 3] === '=' ? 0 : __lxB64Chars.indexOf(clean[i + 3]));
        bytes.push((n >> 16) & 255);
        if (clean[i + 2] !== '=') bytes.push((n >> 8) & 255);
        if (clean[i + 3] !== '=') bytes.push(n & 255);
      }
      return bytes;
    };
    var __lxBytesToHex = function (bytes) {
      var out = '';
      for (var i = 0; i < bytes.length; i++) { var h = bytes[i].toString(16); out += h.length === 1 ? '0' + h : h; }
      return out;
    };
    var __lxHexToBytes = function (str) {
      str = String(str).replace(/[^0-9a-fA-F]/g, '');
      var bytes = [];
      for (var i = 0; i + 1 < str.length; i += 2) bytes.push(parseInt(str.substr(i, 2), 16));
      return bytes;
    };
    var __lxToBytes = function (data, enc) {
      if (data && data.__lxBytes !== undefined) return data.__lxBytes.slice();
      if (data && typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView(data)) {
        var view = new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
        var va = [];
        for (var vi = 0; vi < view.length; vi++) va.push(view[vi]);
        return va;
      }
      if (data && typeof ArrayBuffer !== 'undefined' && data instanceof ArrayBuffer) {
        var ab = new Uint8Array(data), aa = [];
        for (var ai = 0; ai < ab.length; ai++) aa.push(ab[ai]);
        return aa;
      }
      if (data && typeof data.length === 'number' && typeof data !== 'string') {
        var arr = [];
        for (var i = 0; i < data.length; i++) arr.push(data[i] & 255);
        return arr;
      }
      var s = String(data == null ? '' : data);
      enc = (enc || 'utf-8').toLowerCase();
      if (enc === 'base64') return __lxBase64ToBytes(s);
      if (enc === 'hex') return __lxHexToBytes(s);
      if (enc === 'latin1' || enc === 'binary') {
        var l = [];
        for (var j = 0; j < s.length; j++) l.push(s.charCodeAt(j) & 255);
        return l;
      }
      return __lxUtf8Bytes(s);
    };
    var __lxMakeBuffer = function (bytes) {
      var buf = { __lxBytes: bytes, length: bytes.length };
      for (var i = 0; i < bytes.length; i++) buf[i] = bytes[i];
      buf.toString = function (enc) {
        enc = (enc || 'utf-8').toLowerCase();
        if (enc === 'base64') return __lxBytesToBase64(bytes);
        if (enc === 'hex') return __lxBytesToHex(bytes);
        if (enc === 'latin1' || enc === 'binary') {
          var s = '';
          for (var k = 0; k < bytes.length; k++) s += String.fromCharCode(bytes[k]);
          return s;
        }
        return __lxUtf8Decode(bytes);
      };
      return buf;
    };
    var __lxBuffer = {
      from: function (data, enc, length) {
        var bytes = __lxToBytes(data, typeof enc === 'string' ? enc : 'utf-8');
        if (typeof enc === 'number') bytes = bytes.slice(enc, length === undefined ? undefined : enc + length);
        return __lxMakeBuffer(bytes);
      },
      bufToString: function (buf, enc) {
        enc = (enc || 'utf-8').toLowerCase();
        var bytes = __lxToBytes(buf, 'utf-8');
        if (enc === 'base64') return __lxBytesToBase64(bytes);
        if (enc === 'hex') return __lxBytesToHex(bytes);
        if (enc === 'latin1' || enc === 'binary') {
          var s = '';
          for (var k = 0; k < bytes.length; k++) s += String.fromCharCode(bytes[k]);
          return s;
        }
        return __lxUtf8Decode(bytes);
      }
    };
    // atob/btoa：JSC 自带没有，这里用纯 JS 补（Latin-1 语义，和浏览器一致）。
    var __lxAtob = function (s) {
      var bytes = __lxBase64ToBytes(s);
      var out = '';
      for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
      return out;
    };
    var __lxBtoa = function (s) {
      var str = String(s);
      var bytes = [];
      for (var i = 0; i < str.length; i++) {
        var c = str.charCodeAt(i);
        if (c > 0xff) throw new Error('btoa: The string to be encoded contains characters outside of the Latin1 range.');
        bytes.push(c);
      }
      return __lxBytesToBase64(bytes);
    };
    // Buffer：JSC 自带没有；星海/星澜等脚本用 Buffer.from/isBuffer（有 typeof
    // 守卫，缺了只会降级，但补上后行为与桌面端一致）。
    var Buffer = {
      from: function (data, enc) { return __lxMakeBuffer(__lxToBytes(data, enc || 'utf-8')); },
      isBuffer: function (v) { return !!(v && v.__lxBytes !== undefined); },
      alloc: function (size, fill) {
        var b = [];
        for (var i = 0; i < size; i++) b.push(fill || 0);
        return __lxMakeBuffer(b);
      },
      allocUnsafe: function (size) { return Buffer.alloc(size, 0); },
      byteLength: function (s) { return __lxToBytes(s, 'utf-8').length; },
      concat: function (list) {
        var out = [];
        for (var i = 0; i < list.length; i++) { var b = __lxToBytes(list[i], 'utf-8'); for (var j = 0; j < b.length; j++) out.push(b[j]); }
        return __lxMakeBuffer(out);
      }
    };
    // AES 加密（与落雪桌面端 utils.crypto.aesEncrypt 同款签名：
    // aesEncrypt(data, mode, key, iv)，mode 如 'aes-128-ecb' / 'aes-256-cbc'；
    // 只加密，返回字节 buffer（杰翔/星澜拿它拼网易 eapi 参数，再经
    // utils.buffer.bufToString(buf, 'hex') 转十六进制）。
    var __lxAes = (function () {
      function gfMul(a, b) {
        var p = 0;
        for (var i = 0; i < 8; i++) {
          if (b & 1) p ^= a;
          var hi = a & 0x80;
          a = (a << 1) & 0xff;
          if (hi) a ^= 0x1b;
          b >>= 1;
        }
        return p;
      }
      function gfInv(a) {
        if (a === 0) return 0;
        var r = 1;
        for (var i = 0; i < 254; i++) r = gfMul(r, a);
        return r;
      }
      var SBOX = [];
      for (var i = 0; i < 256; i++) {
        var inv = gfInv(i), s = inv;
        for (var k = 1; k <= 4; k++) s ^= ((inv << k) | (inv >> (8 - k))) & 0xff;
        SBOX.push((s ^ 0x63) & 0xff);
      }
      var RCON = [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36];
      function expandKey(keyBytes) {
        var Nk = keyBytes.length / 4, Nr = Nk + 6, w = [];
        for (var n = 0; n < Nk; n++) w.push(keyBytes.slice(n * 4, n * 4 + 4));
        for (var m = Nk; m < 4 * (Nr + 1); m++) {
          var t = w[m - 1].slice();
          if (m % Nk === 0) t = [SBOX[t[1]] ^ RCON[m / Nk - 1], SBOX[t[2]], SBOX[t[3]], SBOX[t[0]]];
          else if (Nk > 6 && m % Nk === 4) t = t.map(function (b) { return SBOX[b]; });
          w.push(w[m - Nk].map(function (b, j) { return b ^ t[j]; }));
        }
        return { w: w, Nr: Nr };
      }
      function encryptBlock(block, w, Nr) {
        function addKey(s, round) {
          for (var c = 0; c < 4; c++) for (var r = 0; r < 4; r++) s[r + 4 * c] ^= w[round * 4 + c][r];
        }
        function sub(s) { for (var q = 0; q < 16; q++) s[q] = SBOX[s[q]]; }
        function shift(s) {
          var t = s.slice();
          for (var r = 0; r < 4; r++) for (var c = 0; c < 4; c++) s[r + 4 * c] = t[r + 4 * ((c + r) % 4)];
        }
        function mix(s) {
          for (var c = 0; c < 4; c++) {
            var a = [s[4 * c], s[4 * c + 1], s[4 * c + 2], s[4 * c + 3]];
            s[4 * c] = gfMul(a[0], 2) ^ gfMul(a[1], 3) ^ a[2] ^ a[3];
            s[4 * c + 1] = a[0] ^ gfMul(a[1], 2) ^ gfMul(a[2], 3) ^ a[3];
            s[4 * c + 2] = a[0] ^ a[1] ^ gfMul(a[2], 2) ^ gfMul(a[3], 3);
            s[4 * c + 3] = gfMul(a[0], 3) ^ a[1] ^ a[2] ^ gfMul(a[3], 2);
          }
        }
        var s = block.slice();
        addKey(s, 0);
        for (var round = 1; round < Nr; round++) { sub(s); shift(s); mix(s); addKey(s, round); }
        sub(s); shift(s); addKey(s, Nr);
        return s;
      }
      function fit(bytes, len) {
        var out = [];
        for (var i = 0; i < len; i++) out.push(i < bytes.length ? bytes[i] & 0xff : 0);
        return out;
      }
      var INV_SBOX = [];
      for (var ii = 0; ii < 256; ii++) INV_SBOX[SBOX[ii]] = ii;
      function decryptBlock(block, w, Nr) {
        function addKey(s, round) {
          for (var c = 0; c < 4; c++) for (var r = 0; r < 4; r++) s[r + 4 * c] ^= w[round * 4 + c][r];
        }
        function invSub(s) { for (var q = 0; q < 16; q++) s[q] = INV_SBOX[s[q]]; }
        function invShift(s) {
          var t = s.slice();
          for (var r = 0; r < 4; r++) for (var c = 0; c < 4; c++) s[r + 4 * c] = t[r + 4 * ((c - r + 4) % 4)];
        }
        function invMix(s) {
          for (var c = 0; c < 4; c++) {
            var a = [s[4 * c], s[4 * c + 1], s[4 * c + 2], s[4 * c + 3]];
            s[4 * c] = gfMul(a[0], 14) ^ gfMul(a[1], 11) ^ gfMul(a[2], 13) ^ gfMul(a[3], 9);
            s[4 * c + 1] = gfMul(a[0], 9) ^ gfMul(a[1], 14) ^ gfMul(a[2], 11) ^ gfMul(a[3], 13);
            s[4 * c + 2] = gfMul(a[0], 13) ^ gfMul(a[1], 9) ^ gfMul(a[2], 14) ^ gfMul(a[3], 11);
            s[4 * c + 3] = gfMul(a[0], 11) ^ gfMul(a[1], 13) ^ gfMul(a[2], 9) ^ gfMul(a[3], 14);
          }
        }
        var s = block.slice();
        addKey(s, Nr);
        for (var round = Nr - 1; round >= 1; round--) { invShift(s); invSub(s); addKey(s, round); invMix(s); }
        invShift(s); invSub(s); addKey(s, 0);
        return s;
      }
      function parseArgs(data, mode, key, iv) {
        var m = String(mode || 'aes-128-cbc').toLowerCase();
        var bits = m.indexOf('256') >= 0 ? 256 : m.indexOf('192') >= 0 ? 192 : 128;
        return {
          ecb: m.indexOf('ecb') >= 0,
          kb: expandKey(fit(__lxToBytes(key == null ? '' : key, 'utf-8'), bits / 8)),
          ivb: fit(__lxToBytes(iv == null ? '' : iv, 'utf-8'), 16),
          bytes: __lxToBytes(data == null ? '' : data, 'utf-8')
        };
      }
      function encrypt(data, mode, key, iv) {
        var a = parseArgs(data, mode, key, iv);
        var ecb = a.ecb, kb = a.kb, ivb = a.ivb;
        var plain = a.bytes;
        var pad = 16 - (plain.length % 16);
        for (var i = 0; i < pad; i++) plain.push(pad);
        var out = [], prev = ivb.slice();
        for (var off = 0; off < plain.length; off += 16) {
          var block = plain.slice(off, off + 16);
          if (!ecb) block = block.map(function (b, j) { return b ^ prev[j]; });
          var enc = encryptBlock(block, kb.w, kb.Nr);
          for (var q = 0; q < 16; q++) out.push(enc[q]);
          prev = enc;
        }
        return __lxMakeBuffer(out);
      }
      // aesDecrypt 是超集（官方只有 aesEncrypt）：PKCS7 去填充，
      // 填充不合法时原样返回全部明文（不抛错，老源容错）。
      function decrypt(data, mode, key, iv) {
        var a = parseArgs(data, mode, key, iv);
        var cipher = a.bytes, out = [], prev = a.ivb.slice();
        for (var off = 0; off + 16 <= cipher.length; off += 16) {
          var block = cipher.slice(off, off + 16);
          var dec = decryptBlock(block, a.kb.w, a.kb.Nr);
          if (!a.ecb) dec = dec.map(function (b, j) { return b ^ prev[j]; });
          for (var q = 0; q < 16; q++) out.push(dec[q]);
          prev = block;
        }
        var pad = out.length ? out[out.length - 1] : 0;
        if (pad >= 1 && pad <= 16 && pad <= out.length) {
          var ok = true;
          for (var i = out.length - pad; i < out.length; i++) if (out[i] !== pad) ok = false;
          if (ok) out = out.slice(0, out.length - pad);
        }
        return __lxMakeBuffer(out);
      }
      return { encrypt: encrypt, decrypt: decrypt };
    })();
    var __lxAesEncrypt = __lxAes.encrypt;
    var __lxAesDecrypt = __lxAes.decrypt;
    // randomBytes（官方 crypto 有、旧实现缺）：返回字节 buffer。
    // mobile 官方用 Math.random 填充，这里同款（不作安全用途）。
    var __lxRandomBytes = function (size) {
      var n = Math.max(0, Math.floor(Number(size) || 0));
      var b = [];
      for (var i = 0; i < n; i++) b.push(Math.floor(Math.random() * 256));
      return __lxMakeBuffer(b);
    };
    // rsaEncrypt（官方 crypto 有、旧实现缺）：buffer/string + PEM/base64
    // 公钥，RSA 无填充（原生桥 __lxRsaEncryptNative 做左补零与加密）。
    var __lxRsaEncrypt = function (buffer, key) {
      if (typeof key !== 'string') throw new Error('Invalid RSA key');
      var bytes = __lxToBytes(buffer, 'utf-8');
      var out = __lxRsaEncryptNative(__lxBytesToBase64(bytes), key);
      if (!out) throw new Error('rsaEncrypt failed');
      return __lxMakeBuffer(__lxBase64ToBytes(out));
    };
    // zlib（官方桌面端有、mobile 无；colder 作为超集补上）：
    // inflate/deflate 均返回 Promise<buffer>。deflate 用 stored 块
    // （合法 zlib 流，体积不压缩）；inflate 是完整 DEFLATE 解码，
    // 认 zlib / gzip / raw 三种包装。
    var __lxZlib = (function () {
      function adler32(bytes) {
        var a = 1, b = 0;
        for (var i = 0; i < bytes.length; i++) { a = (a + bytes[i]) % 65521; b = (b + a) % 65521; }
        return ((b << 16) | a) >>> 0;
      }
      function deflateBytes(bytes) {
        var out = [0x78, 0x01];
        if (bytes.length === 0) out.push(1, 0, 0, 255, 255);
        for (var off = 0; off < bytes.length; off += 65535) {
          var chunk = bytes.slice(off, off + 65535);
          var last = off + chunk.length >= bytes.length ? 1 : 0;
          out.push(last, chunk.length & 255, (chunk.length >> 8) & 255,
                   (~chunk.length) & 255, ((~chunk.length) >> 8) & 255);
          for (var i = 0; i < chunk.length; i++) out.push(chunk[i]);
        }
        var ad = adler32(bytes);
        out.push((ad >> 24) & 255, (ad >> 16) & 255, (ad >> 8) & 255, ad & 255);
        return out;
      }
      function inflateRaw(bytes, start) {
        var pos = start || 0, bitBuf = 0, bitCnt = 0, out = [];
        function bits(n) {
          while (bitCnt < n) {
            if (pos >= bytes.length) throw new Error('inflate: unexpected end');
            bitBuf |= bytes[pos++] << bitCnt; bitCnt += 8;
          }
          var v = bitBuf & ((1 << n) - 1);
          bitBuf >>= n; bitCnt -= n;
          return v;
        }
        function buildHuffman(lengths) {
          var maxBits = 0, blCount = [], i;
          for (i = 0; i < lengths.length; i++) {
            if (lengths[i] > maxBits) maxBits = lengths[i];
            blCount[lengths[i]] = (blCount[lengths[i]] || 0) + 1;
          }
          blCount[0] = 0;
          var nextCode = [], code = 0;
          for (var b = 1; b <= maxBits; b++) {
            code = (code + (blCount[b - 1] || 0)) << 1;
            nextCode[b] = code;
          }
          var map = {};
          for (i = 0; i < lengths.length; i++) {
            if (lengths[i]) map[lengths[i] + ':' + (nextCode[lengths[i]]++)] = i;
          }
          return { map: map, maxBits: maxBits };
        }
        function decode(huff) {
          var code = 0;
          for (var len = 1; len <= huff.maxBits; len++) {
            code = (code << 1) | bits(1);
            var sym = huff.map[len + ':' + code];
            if (sym !== undefined) return sym;
          }
          throw new Error('inflate: bad code');
        }
        var LEN_BASE = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
        var LEN_EXTRA = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
        var DIST_BASE = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
        var DIST_EXTRA = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
        var CLEN_ORDER = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
        var last = 0;
        while (!last) {
          last = bits(1);
          var type = bits(2);
          if (type === 0) {
            bitBuf = 0; bitCnt = 0;
            var len = bytes[pos] | (bytes[pos + 1] << 8);
            pos += 4;
            for (var i = 0; i < len; i++) out.push(bytes[pos++]);
          } else {
            var litLengths = [], distLengths = [], j;
            if (type === 1) {
              for (j = 0; j < 288; j++) litLengths.push(j < 144 ? 8 : j < 256 ? 9 : j < 280 ? 7 : 8);
              for (j = 0; j < 32; j++) distLengths.push(5);
            } else if (type === 2) {
              var hlit = bits(5) + 257, hdist = bits(5) + 1, hclen = bits(4) + 4;
              var clen = [];
              for (j = 0; j < 19; j++) clen.push(0);
              for (j = 0; j < hclen; j++) clen[CLEN_ORDER[j]] = bits(3);
              var clenHuff = buildHuffman(clen);
              var lengths = [];
              while (lengths.length < hlit + hdist) {
                var sym = decode(clenHuff);
                if (sym < 16) lengths.push(sym);
                else if (sym === 16) {
                  var prev = lengths[lengths.length - 1], rep = 3 + bits(2);
                  for (j = 0; j < rep; j++) lengths.push(prev);
                } else if (sym === 17) {
                  var rep17 = 3 + bits(3);
                  for (j = 0; j < rep17; j++) lengths.push(0);
                } else {
                  var rep18 = 11 + bits(7);
                  for (j = 0; j < rep18; j++) lengths.push(0);
                }
              }
              litLengths = lengths.slice(0, hlit);
              distLengths = lengths.slice(hlit, hlit + hdist);
            } else throw new Error('inflate: bad block type');
            var litHuff = buildHuffman(litLengths);
            var distHuff = buildHuffman(distLengths);
            for (;;) {
              var s = decode(litHuff);
              if (s < 256) out.push(s);
              else if (s === 256) break;
              else {
                var li = s - 257;
                var length = LEN_BASE[li] + bits(LEN_EXTRA[li]);
                var ds = decode(distHuff);
                var dist = DIST_BASE[ds] + bits(DIST_EXTRA[ds]);
                var from = out.length - dist;
                if (from < 0) throw new Error('inflate: bad distance');
                for (var k = 0; k < length; k++) out.push(out[from + k]);
              }
            }
          }
        }
        return out;
      }
      function inflateBytes(bytes) {
        if (bytes.length >= 2 && bytes[0] === 0x1f && bytes[1] === 0x8b) {
          var flg = bytes[3], p = 10;
          if (flg & 4) p += 2 + (bytes[p] | (bytes[p + 1] << 8));
          if (flg & 8) { while (bytes[p++]) {} }
          if (flg & 16) { while (bytes[p++]) {} }
          if (flg & 2) p += 2;
          return inflateRaw(bytes, p);
        }
        if (bytes.length >= 2 && (bytes[0] & 15) === 8 && (((bytes[0] << 8) | bytes[1]) % 31) === 0) {
          return inflateRaw(bytes, 2);
        }
        return inflateRaw(bytes, 0);
      }
      return {
        inflate: function (buf) {
          return Promise.resolve().then(function () {
            return __lxMakeBuffer(inflateBytes(__lxToBytes(buf, 'utf-8')));
          });
        },
        deflate: function (data) {
          return Promise.resolve().then(function () {
            return __lxMakeBuffer(deflateBytes(__lxToBytes(data, 'utf-8')));
          });
        }
      };
    })();
    // TextEncoder/TextDecoder/URLSearchParams：JSC 自带没有，
    // 部分新源脚本会用，纯 JS 补（UTF-8 语义）。
    var __lxTextEncoder = function () {};
    __lxTextEncoder.prototype.encode = function (str) {
      var bytes = __lxUtf8Bytes(str == null ? '' : String(str));
      return new Uint8Array(bytes);
    };
    var __lxTextDecoder = function () {};
    __lxTextDecoder.prototype.decode = function (buf) {
      if (buf == null) return '';
      return __lxUtf8Decode(__lxToBytes(buf, 'utf-8'));
    };
    var __lxURLSearchParams = function (init) {
      this._pairs = [];
      if (typeof init === 'string') {
        var q = init.charAt(0) === '?' ? init.slice(1) : init;
        if (q) {
          var parts = q.split('&');
          for (var i = 0; i < parts.length; i++) {
            var eq = parts[i].indexOf('=');
            var k = eq >= 0 ? parts[i].slice(0, eq) : parts[i];
            var v = eq >= 0 ? parts[i].slice(eq + 1) : '';
            this._pairs.push([decodeURIComponent(k.replace(/\\+/g, ' ')), decodeURIComponent(v.replace(/\\+/g, ' '))]);
          }
        }
      } else if (init && typeof init === 'object') {
        for (var key in init) this._pairs.push([key, String(init[key])]);
      }
    };
    __lxURLSearchParams.prototype.get = function (k) {
      for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
      return null;
    };
    __lxURLSearchParams.prototype.has = function (k) { return this.get(k) !== null; };
    __lxURLSearchParams.prototype.set = function (k, v) {
      this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
      this._pairs.push([k, String(v)]);
    };
    __lxURLSearchParams.prototype.append = function (k, v) { this._pairs.push([k, String(v)]); };
    __lxURLSearchParams.prototype.delete = function (k) {
      this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
    };
    __lxURLSearchParams.prototype.toString = function () {
      return this._pairs.map(function (p) {
        return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
      }).join('&');
    };
    """
}

// MARK: - 定时器（setTimeout/setInterval，JSC 自带没有）

/// 每个 JSContext 一份（install() 里创建，block 捕获它）：回调跳回 jsQueue 再调 JS。
final class LXTimerState {
    private let lock = NSLock()
    private var nextId: Double = 1
    private var cancelled: Set<Double> = []

    func schedule(ctx: JSContext, fn: JSValue, ms: Double, repeats: Bool) -> Double {
        lock.lock()
        let id = nextId
        nextId += 1
        lock.unlock()
        fire(ctx: ctx, fn: fn, ms: ms, repeats: repeats, id: id)
        return id
    }

    private func fire(ctx: JSContext, fn: JSValue, ms: Double, repeats: Bool, id: Double) {
        let delay = max(0, ms) / 1000.0
        LXScriptInstance.jsQueue.asyncAfter(deadline: .now() + delay) { [weak self, weak ctx, weak fn] in
            guard let self, let ctx, let fn else { return }
            self.lock.lock()
            let dead = self.cancelled.contains(id)
            self.lock.unlock()
            guard !dead else { return }
            _ = fn.call(withArguments: [])
            if repeats { self.fire(ctx: ctx, fn: fn, ms: ms, repeats: repeats, id: id) }
        }
    }

    func cancel(id: Double) {
        lock.lock()
        cancelled.insert(id)
        lock.unlock()
    }
}

// MARK: - 可取消 continuation 桥

/// withCheckedThrowingContinuation 的“只恢复一次”包装：fulfilled / rejected /
/// 同步抛错 / 任务取消四条路都经过它。脚本 Promise 永远不 settle 时，
/// 裸 continuation 只有三条恢复路、没有任何 Task.isCancelled 检查，
/// TaskGroup 超时取消也停不掉它。现在取消时恢复一个 CancellationError，
/// 挂起的任务能结束。
private final class LXContinuationBox {
    private let lock = NSLock()
    private var cont: CheckedContinuation<String, Error>?
    private var done = false
    private(set) var cancelled = false

    func set(_ c: CheckedContinuation<String, Error>) {
        lock.lock(); cont = c; lock.unlock()
    }

    func markCancelled() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    @discardableResult
    func resume(returning value: String) -> Bool { resumeOnce { $0.resume(returning: value) } }

    @discardableResult
    func resume(throwing error: Error) -> Bool { resumeOnce { $0.resume(throwing: error) } }

    @discardableResult
    func cancel() -> Bool {
        markCancelled()
        return resume(throwing: CancellationError())
    }

    private func resumeOnce(_ f: (CheckedContinuation<String, Error>) -> Void) -> Bool {
        lock.lock()
        guard !done, let c = cont else { lock.unlock(); return false }
        done = true
        cont = nil
        lock.unlock()
        f(c)
        LXScriptInstance.noteCallSettled()
        return true
    }
}

// MARK: - 单脚本实例（一个源脚本 = 一个独立 JSContext）

/// 一个落雪源脚本的运行实例：独立 JSContext + 独立 request 处理。
/// load() 必须在 jsQueue 之外的线程调（内部 jsQueue.sync）。
/// load() 成功后才能调 resolveMusicUrl；load() 失败抛错，调用方按「无效脚本」处理。
final class LXScriptInstance {
    /// 所有实例共用一条串行队列：JSContext 不是线程安全的，跨实例也串行。
    static let jsQueue = DispatchQueue(label: "com.kun5201.colder.lxscript")

    /// 脚本支持的档位（按从高到低回退；脚本没有 flac，flac 按 flac24bit 算）。
    static let scriptTiers = ["master", "atmos", "hires", "flac24bit", "320k", "128k"]

    private static let pendingLock = NSLock()
    private static var _pendingCalls = 0
    static var pendingMusicUrlCalls: Int {
        pendingLock.lock(); defer { pendingLock.unlock() }; return _pendingCalls
    }
    static func noteCallStarted() {
        pendingLock.lock(); _pendingCalls += 1; pendingLock.unlock()
    }
    static func noteCallSettled() {
        pendingLock.lock(); _pendingCalls = max(0, _pendingCalls - 1); pendingLock.unlock()
    }

    let scriptText: String

    private var context: JSContext?
    private var sink = LXScriptSink()
    /// 只在 jsQueue 上读/写，不需要额外的锁。
    private var loaded = false

    init(script: String) {
        self.scriptText = script
    }

    /// 脚本 inited 上报的、带 musicUrl 动作的平台（去掉 'local' 伪源）。
    /// 只能在 load() 成功后读。
    var platforms: [String] {
        sink.initedSources
            .filter { $0.key != "local" && $0.value.contains("musicUrl") }
            .map(\.key).sorted()
    }

    /// 脚本 inited 上报的全部平台（不论有没有 musicUrl 动作）：校验失败时
    /// 拿来告诉用户脚本到底上报了什么。
    var reportedPlatforms: [String] {
        sink.initedSources.map(\.key).sorted()
    }

    /// 脚本 inited 声明的各源档位（source -> qualitys）。
    var declaredQualitys: [String: [String]] {
        sink.initedQualitys
    }

    /// 脚本 inited 上报的各源动作（source -> actions）：search 试探 / lyric
    /// 调用前先查源有没有声明对应动作，没声明不调。
    var declaredActions: [String: [String]] {
        sink.initedSources
    }

    private var hasRequestHandlerOnQueue: Bool { sink.requestHandlerOnQueue != nil }

    /// 加载脚本：装运行时 + evaluateScript + 校验注册了 request 处理。
    /// 成功后 loaded = true；失败不记 loaded，下次 resolve 会重试加载。
    /// 只能在 jsQueue 之外的线程调（内部 jsQueue.sync）。
    /// 有的脚本先拉远程配置再注册 request 处理：evaluateScript 刚回来时
    /// handler 还是空的，load() 在外面等一等（最多 15 秒，远程配置慢时
    /// 5 秒不够，本地导入曾误报没注册）；同步注册的当场就到，不等。
    func load() throws {
        var loadError: Error?
        Self.jsQueue.sync {
            if loaded { return }
            do {
                try loadOnQueue(requireHandler: false)
            } catch { loadError = error }
        }
        if let loadError { throw loadError }
        if !hasRequestHandler() {
            waitForRequestHandler()
            if !hasRequestHandler() {
                throw colderError("不是有效的落雪音源脚本：15 秒内没有注册 request 处理")
            }
        }
        Self.jsQueue.sync { loaded = true }
    }

    private func hasRequestHandler() -> Bool {
        Self.jsQueue.sync { self.hasRequestHandlerOnQueue }
    }

    func waitForRequestHandler(timeout: TimeInterval = 15) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if hasRequestHandler() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// 已在 jsQueue 上时用：直接加载，不再 sync（load() 从 jsQueue 里调会死锁）。
    func loadAssumingOnQueue() throws {
        if loaded { return }
        try loadOnQueue()
        loaded = true
    }

    /// 等 inited：有的脚本先拉远程配置再发 inited，load() 返回时 platforms
    /// 还是空的。导入校验在读 platforms 前调这个等一等（最多 5 秒；
    /// 同步发 inited 的脚本当场就到，不等）。
    func waitForInited(timeout: TimeInterval = 5) {
        waitForInited(deadline: Date().addingTimeInterval(timeout))
    }

    func waitForInited(deadline: Date) {
        while Date() < deadline {
            if !self.platforms.isEmpty { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    // MARK: musicUrl（按档位从高到低回退，返回 (url, 实际档位)）

    func resolveMusicUrl(source: String, songId: String, quality: String, songName: String = "") async throws -> (String, String) {
        guard !songId.isEmpty else {
            throw colderError("缺少歌曲 ID")
        }
        return try await withThrowingTaskGroup(of: (String, String).self) { group in
            group.addTask {
                var lastError: Error?
                // 只试源声明过的档位：没声明档位信息的源（老脚本 / qualitys
                // 为空）保持旧行为全档试；过滤后为空时同样回落全档试。
                for tier in Self.effectiveTiers(from: quality, declared: self.declaredQualitys[source]) {
                    do {
                        AppLog.info("LX取链", "调脚本 musicUrl source=\(source) 档位=\(tier) songId长度=\(songId.count)")
                        let url = try await self.callScriptMusicUrl(source: source, songId: songId, quality: tier, songName: songName)
                        AppLog.info("LX取链", "脚本返回地址 source=\(source) 档位=\(tier) 地址=\(AppLog.safeURLString(url)) 长度=\(url.count)")
                        return (url, tier)
                    } catch {
                        if error is CancellationError { throw error }
                        AppLog.warn("LX取链", "档位 \(tier) 失败：\(error.localizedDescription)，降档")
                        lastError = error
                    }
                }
                throw lastError ?? colderError("落雪脚本未返回音频链接")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 25_000_000_000)
                throw colderError("落雪解析总超时（25 秒，挂起任务=\(Self.pendingMusicUrlCalls)）")
            }
            guard let r = try await group.next() else {
                throw colderError("落雪解析无返回")
            }
            group.cancelAll()
            return r
        }
    }

    static func tiersFrom(_ quality: String) -> [String] {
        var q = LXResolver.normalizeQuality(quality)
        if q == "flac" { q = "flac24bit" }
        let idx = scriptTiers.firstIndex(of: q) ?? 0
        return Array(scriptTiers[idx...])
    }

    static func effectiveTiers(from quality: String, declared: [String]?) -> [String] {
        let all = tiersFrom(quality)
        guard let declared, !declared.isEmpty else { return all }
        let out = all.filter { declared.contains($0) }
        return out.isEmpty ? all : out
    }

    // MARK: 调脚本（带单档位 20 秒上限）

    private func callScriptMusicUrl(source: String, songId: String, quality: String, songName: String = "") async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await self.callScriptMusicUrlOnce(source: source, songId: songId, quality: quality, songName: songName) }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw colderError("落雪脚本超时（\(source)/\(quality)）")
            }
            guard let url = try await group.next() else {
                throw colderError("落雪脚本无返回")
            }
            group.cancelAll()
            return url
        }
    }

    private func callScriptMusicUrlOnce(source: String, songId: String, quality: String, songName: String = "") async throws -> String {
        Self.noteCallStarted()
        let box = LXContinuationBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                box.set(cont)
                if box.isCancelled { box.cancel(); return }
                Self.jsQueue.async { [weak self] in
                    guard let self else {
                        AppLog.error("LX取链", "脚本实例已释放")
                        box.resume(throwing: colderError("引擎已释放"))
                        return
                    }
                    guard !box.isCancelled else { return }
                    do {
                        AppLog.debug("LX取链", "jsQueue 上加载脚本 source=\(source) 档位=\(quality)")
                        try self.loadAssumingOnQueue()
                        AppLog.debug("LX取链", "脚本已加载，构造 musicInfo 调 handler")
                        guard let ctx = self.context, let handler = self.sink.requestHandlerOnQueue else {
                            throw colderError("落雪脚本未就绪")
                        }
                        // musicInfo 只给 songmid 是不够的：脚本按平台读不同字段，
                        // 缺哪个就直接抛错。按平台把这个 songId 别名到脚本要读的字段上；
                        // singer/albumName 上游没传进来，留空（脚本里都是 `|| ''`）。
                        var musicInfo: [String: Any] = ["songmid": songId, "songId": songId, "source": source,
                                                        "name": songName, "singer": "", "albumName": ""]
                        switch source {
                        case "kw", "mg":
                            musicInfo["name"] = songName.isEmpty ? songId : songName
                        case "tx":
                            musicInfo["mid"] = songId
                        case "wy":
                            musicInfo["id"] = songId
                            musicInfo["songid"] = songId
                        case "kg":
                            // kg 脚本读 hash（小写）；不给它读到 undefined，
                            // 再喂给原生 crypto 桥接是已知崩溃雷区——酷狗
                            // 官方取链匿名全灭、必落 LX，这条是必经之路。
                            musicInfo["hash"] = songId.lowercased()
                        default:
                            break
                        }
                        let payload: [String: Any] = [
                            "action": "musicUrl",
                            "source": source,
                            "info": ["musicInfo": musicInfo, "type": quality],
                        ]
                        guard let payloadValue = JSValue(object: payload, in: ctx) else {
                            throw colderError("请求构造失败")
                        }
                        AppLog.info("LX取链", "调用脚本 handler（musicUrl/\(source)/\(quality)），musicInfo 字段=\(musicInfo.keys.sorted().joined(separator: ","))")
                        guard let promise = handler.call(withArguments: [payloadValue]), !promise.isUndefined else {
                            AppLog.error("LX取链", "handler 返回 undefined，JS 异常：\(ctx.exception?.toString() ?? "未知")")
                            throw colderError("落雪脚本异常：\(ctx.exception?.toString() ?? "未知")")
                        }
                        AppLog.debug("LX取链", "handler 已返回 Promise，等 settle")
                        guard promise.hasProperty("then") else {
                            throw colderError("落雪脚本未返回 Promise")
                        }
                        let fulfilled: @convention(block) (JSValue?) -> Void = { value in
                            // Coda 同款：结果可为字符串，或带 ekey（QQ 加密
                            // 文件）/ spade_a（汽水加密 MP4）的对象，key 挂
                            // URL fragment（不发给服务器，播放器侧解密用）。
                            var url = ""
                            if let value, value.isString {
                                url = value.toString() ?? ""
                            } else if let value, value.isObject {
                                let address = ["url", "playUrl", "music_url"]
                                    .compactMap { value.forProperty($0)?.toString() }
                                    .first { $0.hasPrefix("http://") || $0.hasPrefix("https://") } ?? ""
                                let ekey = ["ekey", "qmc2_ekey"]
                                    .compactMap { value.forProperty($0)?.toString() }
                                    .first { !$0.isEmpty && $0 != "undefined" }
                                let spade = ["spade_a", "spadeA", "play_auth"]
                                    .compactMap { value.forProperty($0)?.toString() }
                                    .first { !$0.isEmpty && $0 != "undefined" }
                                if !address.isEmpty {
                                    let base = address.split(separator: "#", maxSplits: 1).first.map(String.init) ?? address
                                    if let ekey {
                                        let encoded = ekey.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ekey
                                        url = "\(base)#coda-ekey=\(encoded)"
                                    } else if let spade {
                                        let encoded = spade.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? spade
                                        url = "\(base)#coda-spade=\(encoded)"
                                    } else {
                                        url = address
                                    }
                                }
                            }
                            AppLog.info("LX取链", "Promise fulfilled，返回值长度=\(url.count) 地址=\(AppLog.safeURLString(url))")
                            if (url.hasPrefix("http://") || url.hasPrefix("https://")) && url.count <= 4096 {
                                box.resume(returning: url)
                            } else {
                                box.resume(throwing: colderError("落雪脚本未返回音频链接"))
                            }
                        }
                        let rejected: @convention(block) (JSValue?) -> Void = { value in
                            AppLog.warn("LX取链", "Promise rejected：\(String((value?.toString() ?? "无原因").prefix(300)))")
                            box.resume(throwing: colderError(value?.toString() ?? "落雪脚本取歌失败"))
                        }
                        guard let f = JSValue(object: fulfilled, in: ctx),
                              let r = JSValue(object: rejected, in: ctx) else {
                            throw colderError("回调构造失败")
                        }
                        _ = promise.invokeMethod("then", withArguments: [f, r])
                        AppLog.debug("LX取链", "then 回调已挂上")
                    } catch {
                        AppLog.error("LX取链", "调脚本抛错：\(error.localizedDescription)")
                        box.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: 通用 action 调用（lyric / musicSearch 试探用，返回 Promise 的解析结果）

    /// 调脚本的任意 action，返回 Promise settle 后的 JSValue（字典/字符串/数组）。
    /// 单次 20 秒上限；Promise 拒绝或超时都抛错，调用方按「该源不支持」处理。
    func callAction(source: String, action: String, info: [String: Any]) async throws -> Any? {
        try await withThrowingTaskGroup(of: Any?.self) { group in
            group.addTask { try await self.callActionOnce(source: source, action: action, info: info) }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw colderError("落雪脚本超时（\(source)/\(action)）")
            }
            guard let r = try await group.next() else {
                throw colderError("落雪脚本无返回")
            }
            group.cancelAll()
            return r
        }
    }

    private func callActionOnce(source: String, action: String, info: [String: Any]) async throws -> Any? {
        let box = LXContinuationBox()
        let s: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                // 复用 LXContinuationBox 的 String 通道：把结果先转 JSON 字符串。
                box.set(cont)
                if box.isCancelled { box.cancel(); return }
                Self.jsQueue.async { [weak self] in
                    guard let self else {
                        box.resume(throwing: colderError("引擎已释放"))
                        return
                    }
                    guard !box.isCancelled else { return }
                    do {
                        try self.loadAssumingOnQueue()
                        guard let ctx = self.context, let handler = self.sink.requestHandlerOnQueue else {
                            throw colderError("落雪脚本未就绪")
                        }
                        let payload: [String: Any] = [
                            "action": action,
                            "source": source,
                            "info": info,
                        ]
                        guard let payloadValue = JSValue(object: payload, in: ctx) else {
                            throw colderError("请求构造失败")
                        }
                        guard let promise = handler.call(withArguments: [payloadValue]), !promise.isUndefined else {
                            throw colderError("落雪脚本异常：\(ctx.exception?.toString() ?? "未知")")
                        }
                        guard promise.hasProperty("then") else {
                            throw colderError("落雪脚本未返回 Promise")
                        }
                        let fulfilled: @convention(block) (JSValue?) -> Void = { value in
                            if let v = value, !v.isUndefined, !v.isNull {
                                if v.isString {
                                    box.resume(returning: v.toString() ?? "")
                                } else if v.isArray, let arr = v.toArray(),
                                          JSONSerialization.isValidJSONObject(arr),
                                          let json = try? JSONSerialization.data(withJSONObject: arr),
                                          let s = String(data: json, encoding: .utf8) {
                                    box.resume(returning: s)
                                } else if let dict = v.toDictionary(),
                                          let json = try? JSONSerialization.data(withJSONObject: dict),
                                          let s = String(data: json, encoding: .utf8) {
                                    box.resume(returning: s)
                                } else {
                                    box.resume(returning: "")
                                }
                            } else {
                                box.resume(returning: "")
                            }
                        }
                        let rejected: @convention(block) (JSValue?) -> Void = { value in
                            box.resume(throwing: colderError(value?.toString() ?? "落雪脚本 \(action) 失败"))
                        }
                        guard let f = JSValue(object: fulfilled, in: ctx),
                              let r = JSValue(object: rejected, in: ctx) else {
                            throw colderError("回调构造失败")
                        }
                        _ = promise.invokeMethod("then", withArguments: [f, r])
                    } catch {
                        box.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
        // continuation 走 String 通道：JSON 字符串还原成对象，纯字符串原样回。
        if s.isEmpty { return nil }
        if let data = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            return obj
        }
        return s
    }

    /// 官方 lyric action：{source, action:"lyric", info:{type:"music", musicInfo}}。
    /// 返回值对象：必有字符串 lyric（>51200 失败），tlyric/rlyric（<5120 才保留）、
    /// lxlyric（<8192 才保留）。仅声明了 lyric 的源才调。
    func lyric(source: String, musicInfo: [String: Any]) async throws -> [String: Any]? {
        guard declaredActions[source]?.contains("lyric") == true else { return nil }
        let result = try await callAction(source: source, action: "lyric",
                                          info: ["type": "music", "musicInfo": musicInfo])
        guard let dict = result as? [String: Any],
              let lyric = dict["lyric"] as? String, !lyric.isEmpty, lyric.count <= 51200 else { return nil }
        var out: [String: Any] = ["lyric": lyric]
        if let t = dict["tlyric"] as? String, t.count < 5120 { out["tlyric"] = t }
        if let r = dict["rlyric"] as? String, r.count < 5120 { out["rlyric"] = r }
        if let l = dict["lxlyric"] as? String, l.count < 8192 { out["lxlyric"] = l }
        return out
    }

    /// 官方 pic action：{source, action:"pic", info:{type:"music", musicInfo}}。
    /// 返回值校验与 musicUrl 同款：字符串、长度 ≤2048、匹配 /^https?:/。
    /// 仅声明了 pic 的源才调；官方仅对 local 开放，colder 对声明源都放行。
    func pic(source: String, musicInfo: [String: Any]) async throws -> String? {
        guard declaredActions[source]?.contains("pic") == true else { return nil }
        let result = try await callAction(source: source, action: "pic",
                                          info: ["type": "music", "musicInfo": musicInfo])
        guard let url = result as? String, url.count <= 2048,
              url.hasPrefix("http://") || url.hasPrefix("https://") else { return nil }
        return url
    }

    // MARK: 加载脚本（只在 jsQueue 上跑）

    private func loadOnQueue(requireHandler: Bool = true) throws {
        guard let ctx = JSContext() else {
            throw colderError("JSContext 创建失败")
        }
        let freshSink = LXScriptSink()
        self.context = ctx
        self.sink = freshSink
        let scriptInfo: [String: String] = [
            "name": LXSourceStore.headerValue(scriptText, "name") ?? "",
            "version": LXSourceStore.headerValue(scriptText, "version") ?? "",
            "author": LXSourceStore.headerValue(scriptText, "author") ?? "",
            "description": LXSourceStore.headerValue(scriptText, "description") ?? "",
            "homepage": LXSourceStore.headerValue(scriptText, "homepage") ?? "",
            // 官方 currentScriptInfo.rawScript：脚本原文（只给脚本自己，
            // 绝不进日志）。
            "rawScript": scriptText,
        ]
        AppLog.info("LX宿主", "加载源《\(scriptInfo["name"] ?? "")》源版本=\(scriptInfo["version"] ?? "") 宿主协议版本=\(LXScriptRuntime.hostVersion) 脚本长度=\(scriptText.count)")
        AppLog.info("LX脚本", "加载脚本《\(scriptInfo["name"] ?? "")》版本=\(scriptInfo["version"] ?? "") 脚本长度=\(scriptText.count)")
        LXScriptRuntime.install(into: ctx, sink: freshSink, scriptInfo: scriptInfo)
        if let exc = ctx.exception {
            AppLog.error("LX脚本", "运行时安装失败：\(exc)")
            throw colderError("运行时安装失败：\(exc)")
        }
        let text = scriptText.hasPrefix("\u{FEFF}") ? String(scriptText.dropFirst()) : scriptText
        AppLog.debug("LX脚本", "evaluateScript 开始")
        ctx.evaluateScript(text)
        AppLog.debug("LX脚本", "evaluateScript 返回")
        if let exc = ctx.exception {
            AppLog.error("LX脚本", "脚本加载异常：\(String(describing: exc).prefix(500))")
            throw colderError("落雪脚本加载失败：\(exc)")
        }
        if requireHandler {
            guard freshSink.requestHandlerOnQueue != nil else {
                throw colderError("不是有效的落雪音源脚本：没有注册 request 处理")
            }
        }
    }
}

// MARK: - 探活

/// 校验音频直链是否真的能播：Range 取 1 字节，读到 1 个字节才算通。
/// 只验 2xx 不够：有的上游对坏地址也回 200 + HTML 错误页，探活放过后 LX
/// 就“赢”了、平台备用走不到，播放器拿到错误页只能静默失败。所以同时验
/// 状态码 + Content-Type + 至少 1 字节正文：
///  - 206 + ≥1 字节：Range 生效的真音频，直接算通（Content-Type 不卡）；
///  - 200 + ≥1 字节：要求 Content-Type 是音频（audio/*、video/*、
///    application/octet-stream；QQ 误标的 application/x-www-form-urlencoded 也认），
///    text/html、application/json 之类的错误页直接判死；
///  - 401/403 = 结论不明：交给播放器试，别直接判死。
///  - 404/其他 4xx/5xx、200 + 非音频 Content-Type、空正文判死。
/// 超时 / 无响应 = 结论不明，放行给播放器试。
enum LXProbe {
    static func audioURLReachable(_ urlString: String, source: String, timeout: TimeInterval = 10) async -> Bool {
        guard let url = URL(string: urlString),
              url.scheme == "http" || url.scheme == "https" else {
            AppLog.warn("LX探活", "地址非法：\(AppLog.safeURLString(urlString))")
            return false
        }
        AppLog.debug("LX探活", "探活 \(AppLog.safeURL(url))")
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    var req = URLRequest(url: url, timeoutInterval: timeout)
                    req.setValue("bytes=0-15", forHTTPHeaderField: "Range")
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    if source == "tx" {
                        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
                    }
                    let (bytes, resp) = try await ColderHTTP.session.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else { return true }
                    AppLog.debug("LX探活", "探活回包 http=\(http.statusCode) ct=\(http.value(forHTTPHeaderField: "Content-Type") ?? "?")")
                    guard http.statusCode == 200 || http.statusCode == 206 else {
                        if http.statusCode == 401 || http.statusCode == 403 { return true }
                        AppLog.warn("LX探活", "探活判死 http=\(http.statusCode)")
                        return false
                    }
                    let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    let audioCT = ct.hasPrefix("audio/") || ct.hasPrefix("video/")
                        || ct == "application/octet-stream" || ct == "binary/octet-stream"
                        || ct == "application/x-www-form-urlencoded"
                    if http.statusCode == 200 {
                        guard audioCT else { return false }
                    }
                    var it = bytes.makeAsyncIterator()
                    var head: [UInt8] = []
                    while head.count < 16, let b = try await it.next() {
                        head.append(b)
                    }
                    guard !head.isEmpty else { return false }
                    // Content-Type 不是 audio/video 时验文件头魔数：
                    // 2026-12-19 日志 LX 链 206 + octet-stream 探活
                    // 放行、AVPlayer 却 Cannot Open（加密/假 mp3），
                    // 同链代理也救不回。魔数对不上判死换下一个源；
                    // ct 明确 audio/video 的不验（容器形态多）。
                    if !ct.hasPrefix("audio/"), !ct.hasPrefix("video/"),
                       !Self.looksLikeAudio(head) {
                        AppLog.warn("LX探活", "探活判死 文件头非音频魔数 ct=\(ct) 头=\(head.prefix(4).map { String(format: "%02x", $0) }.joined())")
                        return false
                    }
                    return true
                } catch {
                    return true // 超时 / DNS 失败 / 连接被重置：结论不明，交给播放器试。
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return false }
                return true
            }
            let first = await group.next() ?? true
            group.cancelAll()
            return first
        }
    }

    /// 常见音频文件头：ID3/MP3 帧同步、fLaC、OggS、RIFF(WAV)、
    /// ftyp(M4A/MP4)、ADTS、APE。加密格式（mgg 等）对不上判死。
    static func looksLikeAudio(_ head: [UInt8]) -> Bool {
        func starts(_ bytes: [UInt8]) -> Bool {
            head.count >= bytes.count && Array(head.prefix(bytes.count)) == bytes
        }
        if starts([0x49, 0x44, 0x33]) { return true }              // ID3
        if starts([0x66, 0x4C, 0x61, 0x43]) { return true }        // fLaC
        if starts([0x4F, 0x67, 0x67, 0x53]) { return true }        // OggS
        if starts([0x52, 0x49, 0x46, 0x46]) { return true }        // RIFF
        if starts([0x4D, 0x41, 0x43, 0x20]) { return true }        // APE
        if head.count >= 8,
           Array(head[4..<8]) == [0x66, 0x74, 0x79, 0x70] { return true } // ftyp
        if head.count >= 2, head[0] == 0xFF,
           [0xFB, 0xF3, 0xF2, 0xF1, 0xF9].contains(head[1]) { return true } // MP3/ADTS
        return false
    }
}

// MARK: - LX 兜底（供播放器组调用）

/// 平台取链失败时，播放器调这里按歌名+歌手去各已加源里找地址。
/// 按 manifest 顺序试启用且覆盖该平台的源，探活后返回（fromLX: true）。
/// 封面沿用原 track 的封面（原 track 来自平台 recommend/search，已有封面）。
enum LXFallback {
    /// excludingURLs：播放实测失败的死链集合，源返回同一条
    /// 直接跳过换下一个源（换源重取用，防原地返回死链）。
    static func resolve(track: Track, quality: String? = nil,
                        excludingURLs: Set<String> = []) async throws -> StreamInfo {
        guard let lxSource = LXResolver.sourceMap[track.platform] else {
            AppLog.warn("LX取链", "平台 \(track.platform.displayName) 没有 LX 映射")
            throw colderError("该平台没有 LX 兜底映射")
        }
        await LXSourceRegistry.shared.ensureBuiltin()
        let metas = LXSourceRegistry.shared.list().filter { $0.enabled && $0.platforms.contains(lxSource) }
        AppLog.info("LX取链", "LX 兜底开始《\(track.title)》source=\(lxSource) 可用源=\(metas.map(\.name).joined(separator: "、"))")
        guard !metas.isEmpty else {
            AppLog.error("LX取链", "没有覆盖 \(lxSource) 的已启用自定义源")
            throw colderError("没有覆盖该平台的已启用自定义源")
        }
        let reqQuality = quality ?? track.quality ?? "flac"
        var lastError: Error?
        for meta in metas {
            // 切歌取消：立刻停，不再逐个加载其余源脚本刷失败
            // （2026-12-19 日志：旧歌被取消后 16 个源连环
            // CancellationError + 全部源试完 ERROR，当前歌还
            // 要跟旧任务抢 JS 队列）。取消不是源失败，不计
            // 熔断、不记 WARN。
            if Task.isCancelled {
                AppLog.debug("LX取链", "已取消（切歌），停试其余源")
                throw CancellationError()
            }
            do {
                AppLog.info("LX取链", "试源《\(meta.name)》")
                let instance = try LXSourceRegistry.shared.instance(for: meta)
                let (url, tier) = try await instance.resolveMusicUrl(
                    source: lxSource, songId: track.sid, quality: reqQuality, songName: track.title)
                if excludingURLs.contains(url) {
                    AppLog.warn("LX取链", "源《\(meta.name)》返回已失败的死链，跳过换下一个源")
                    continue
                }
                let reachable = await LXProbe.audioURLReachable(url, source: lxSource)
                if Task.isCancelled {
                    AppLog.debug("LX取链", "探活期间已取消（切歌），停试其余源")
                    throw CancellationError()
                }
                guard let urlObj = URL(string: url), reachable else {
                    AppLog.warn("LX取链", "源《\(meta.name)》地址探活不过，换下一个源")
                    continue
                }
                AppLog.info("LX取链", "源《\(meta.name)》取链成功 档位=\(tier)")
                return StreamInfo(url: urlObj, quality: LXFallback.qualityLabel(tier), fromLX: true)
            } catch {
                if isCancellationError(error) || Task.isCancelled {
                    AppLog.debug("LX取链", "源《\(meta.name)》已取消（切歌），停试其余源")
                    throw CancellationError()
                }
                AppLog.warn("LX取链", "源《\(meta.name)》失败：\(error.localizedDescription)，换下一个源")
                lastError = error
                continue
            }
        }
        AppLog.error("LX取链", "全部源试完无可播地址")
        throw lastError ?? colderError("LX 兜底未找到可播地址")
    }

    private static func qualityLabel(_ tier: String) -> String {
        // 实际档如实分开标（全音质下载要靠它判档，不许把母带/全景声
        // 和无损混成一个 flac，也不许低档冒充高档）。
        switch tier {
        case "master": return "臻品母带"
        case "atmos": return "全景声"
        case "hires", "flac24bit": return "高解析 Hi-Res"
        case "flac": return "无损 FLAC"
        case "320k": return "极高 320K"
        case "192k": return "高品质 192K"
        default: return "标准 128K"
        }
    }
}

// MARK: - LX 服务（PlatformService，platform .lx）

/// LX 作为一个平台服务：recommend 返回空（官方协议没有推荐接口）；
/// search 只对声明了非官方 musicSearch 的脚本做试探性调用，否则返回空；
/// streamURL 走 LXFallback 兜底（sid 支持复合形 `wy:123`）；
/// lyrics 走官方 lyric action（仅声明了 lyric 的源才回歌词，实际多为空）。
final class LXService: PlatformService {
    var platform: Platform { .lx }

    func recommend() async throws -> [Track] {
        // 官方协议没有推荐接口，不编假推荐。
        []
    }

    /// 非官方 musicSearch 试探：只调 inited 里声明了 musicSearch 的源；
    /// 结果防御性解析，无封面字段的直接丢弃（封面规则）。
    func search(_ query: String) async throws -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        var out: [Track] = []
        let metas = LXSourceRegistry.shared.list().filter { $0.enabled }
        for meta in metas {
            if Task.isCancelled { return out }
            do {
                let instance = try LXSourceRegistry.shared.instance(for: meta)
                let declared = instance.declaredActions
                let sources = declared.filter { $0.value.contains("musicSearch") }.map(\.key)
                for source in sources {
                    let result = try await instance.callAction(
                        source: source, action: "musicSearch",
                        info: ["type": "music", "musicInfo": ["name": q, "singer": ""]])
                    out.append(contentsOf: parseMusicSearchResult(result, source: source))
                    if out.count >= 30 { return Array(out.prefix(30)) }
                }
            } catch {
                continue
            }
        }
        return Array(out.prefix(30))
    }

    private func parseMusicSearchResult(_ result: Any?, source: String) -> [Track] {
        guard let arr = result as? [[String: Any]] else {
            if let dict = result as? [String: Any],
               let list = dict["list"] as? [[String: Any]] ?? dict["songs"] as? [[String: Any]] {
                return list.compactMap { parseMusicSearchItem($0, source: source) }
            }
            return []
        }
        return arr.compactMap { parseMusicSearchItem($0, source: source) }
    }

    private func parseMusicSearchItem(_ item: [String: Any], source: String) -> Track? {
        let id = cdFirstStr(item, "songmid", "songId", "id", "mid")
        guard !id.isEmpty else { return nil }
        let cover = cdFirstStr(item, "pic", "cover", "coverUrl", "picUrl", "albumPic")
        // 封面规则：无真实封面的歌不进搜索列表。
        guard !cover.isEmpty, URL(string: cover) != nil else { return nil }
        let platform = LXResolver.lxSourceForPlatform[source] ?? .lx
        let artists: [String]
        if let a = item["singer"] as? String, !a.isEmpty { artists = [a] }
        else if let a = item["artist"] as? String, !a.isEmpty { artists = [a] }
        else {
            let names = cdArr(item, "singers").compactMap { cdStr($0, "name") }
            artists = names.isEmpty ? ["未知歌手"] : names
        }
        let durationMs = cdFirstInt(item, "duration", "interval", "timeLength")
        let duration = durationMs > 0 && durationMs < 10000 ? TimeInterval(durationMs) : TimeInterval(durationMs) / 1000
        return Track(
            sid: "\(source):\(id)", platform: platform,
            title: cdFirstStr(item, "name", "title", "songname"),
            artist: artists.joined(separator: " / "),
            album: cdFirstStr(item, "album", "albumName"),
            coverURL: URL(string: cover),
            duration: duration
        )
    }

    func streamURL(for track: Track) async throws -> StreamInfo {
        // sid 复合形 `wy:123`：拆出源与真 id；否则按 track.platform 映射。
        let parts = track.sid.split(separator: ":", maxSplits: 1).map(String.init)
        let lxSource: String
        let songId: String
        if parts.count == 2, LXResolver.lxSourceForPlatform[parts[0]] != nil {
            lxSource = parts[0]
            songId = parts[1]
        } else if let mapped = LXResolver.sourceMap[track.platform] {
            lxSource = mapped
            songId = track.sid
        } else {
            throw colderError("该平台没有 LX 兜底映射")
        }
        let metas = LXSourceRegistry.shared.list().filter { $0.enabled && $0.platforms.contains(lxSource) }
        guard !metas.isEmpty else {
            throw colderError("没有覆盖该平台的已启用自定义源")
        }
        let reqQuality = track.quality ?? "flac"
        var lastError: Error?
        for meta in metas {
            do {
                let instance = try LXSourceRegistry.shared.instance(for: meta)
                let (url, tier) = try await instance.resolveMusicUrl(
                    source: lxSource, songId: songId, quality: reqQuality, songName: track.title)
                guard let urlObj = URL(string: url),
                      await LXProbe.audioURLReachable(url, source: lxSource) else { continue }
                return StreamInfo(url: urlObj, quality: LXFallbackQuality.label(tier), fromLX: true)
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError ?? colderError("LX 未找到可播地址")
    }

    func lyrics(for track: Track) async throws -> [LyricLine] {
        let parts = track.sid.split(separator: ":", maxSplits: 1).map(String.init)
        let lxSource: String
        let songId: String
        if parts.count == 2, LXResolver.lxSourceForPlatform[parts[0]] != nil {
            lxSource = parts[0]
            songId = parts[1]
        } else if let mapped = LXResolver.sourceMap[track.platform] {
            lxSource = mapped
            songId = track.sid
        } else {
            return []
        }
        var musicInfo: [String: Any] = ["songmid": songId, "songId": songId, "source": lxSource,
                                        "name": track.title, "singer": track.artist, "albumName": track.album]
        switch lxSource {
        case "tx": musicInfo["mid"] = songId
        case "wy": musicInfo["id"] = songId; musicInfo["songid"] = songId
        case "kg": musicInfo["hash"] = songId.lowercased()
        default: break
        }
        let metas = LXSourceRegistry.shared.list().filter { $0.enabled && $0.platforms.contains(lxSource) }
        for meta in metas {
            do {
                let instance = try LXSourceRegistry.shared.instance(for: meta)
                if let result = try await instance.lyric(source: lxSource, musicInfo: musicInfo),
                   let lyric = result["lyric"] as? String, !lyric.isEmpty {
                    let lines = parseLRC(lyric)
                    if !lines.isEmpty { return lines }
                }
            } catch {
                continue
            }
        }
        return []
    }
}

private enum LXFallbackQuality {
    static func label(_ tier: String) -> String {
        switch tier {
        case "master": return "臻品母带"
        case "atmos": return "全景声"
        case "hires", "flac24bit": return "高解析 Hi-Res"
        case "flac": return "无损 FLAC"
        case "320k": return "极高 320K"
        case "192k": return "高品质 192K"
        default: return "标准 128K"
        }
    }
}
