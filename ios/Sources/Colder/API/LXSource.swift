import Foundation
import JavaScriptCore
import CryptoKit

// MARK: - 落雪自定义源（LX）
//
// 官方协议（lx-music-desktop 2.12.5 / lx-music-mobile，lx.version 2.0.0）：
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
// lx 对象：EVENT_NAMES {request, inited, updateAlert}、version '2.0.0'、
// env 'desktop'|'mobile'、currentScriptInfo {name, description, version,
// author, homepage, rawScript}、request(url, options, cb)（cb 为
// (err, resp, body)；resp 含 statusCode/headers/body；mobile 无 raw/bytes；
// binary:true 为 mobile 专有；超时默认 60 秒）、send、on（只接 'request'）、
// utils.crypto {aesEncrypt(buffer,mode,key,iv), rsaEncrypt, randomBytes, md5}、
// utils.buffer {from, bufToString}、utils.zlib {inflate, deflate}（桌面端；
// mobile 无）。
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
//   lx.version 用 "2.12.0"、env "mobile"。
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
}

enum LXSourceStore {
    static let maxSources = 20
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
        if let s = String(data: data, encoding: .utf8) { return s }
        return String(data: data, encoding: String.Encoding(rawValue: 0x80000632))
    }

    /// 脚本头注释里的 @name / @version / @author / @description / @homepage（只看前 4KB）。
    static func headerValue(_ script: String, _ key: String) -> String? {
        let head = String(script.prefix(4096))
        guard let at = head.range(of: "@\(key)") else { return nil }
        let rest = head[at.upperBound...]
        let line = rest.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let v = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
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
        return entries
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
        ioQueue.sync { LXSourceStore.loadManifest() }
    }

    /// 从 URL 导入：GitHub 链接先转 raw 再拉取，校验后落盘。
    /// 注意：用户粘贴的 URL 原文绝不写进任何日志/报告——诊断里只用主机名。
    func importFromURL(_ urlString: String) async throws -> LXSourceMeta {
        let raw = LXSourceStore.githubRawURL(urlString)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw colderError("脚本 URL 无效")
        }
        let (data, resp) = try await ColderHTTP.fetch(url: url, headers: LXSourceStore.scriptDownloadHeaders, timeout: 30)
        guard resp.statusCode == 200, let script = LXSourceStore.decodeScriptData(data) else {
            throw colderError("脚本下载失败（HTTP \(resp.statusCode)）")
        }
        return try importScript(script: script, nameHint: nil, origin: "url", sourceUrl: raw)
    }

    /// 从本地 .js 文本导入（「我」页文件选择器读到的内容）。
    func importScriptFile(_ script: String) throws -> LXSourceMeta {
        try importScript(script: script, nameHint: nil, origin: "local", sourceUrl: nil)
    }

    func delete(id: String) {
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
            for i in manifest.indices where manifest[i].id == id { manifest[i].enabled = enabled }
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
        let label = displayName ?? LXSourceStore.headerValue(script, "name") ?? "自定义源"
        func fail(_ reason: String) -> Error {
            colderError("\(label)：\(reason)")
        }
        guard script.utf8.count <= LXSourceStore.maxScriptBytes else {
            throw fail("脚本过大（超过 1MB）")
        }
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fail("脚本内容为空")
        }
        let instance = LXScriptInstance(script: script)
        do {
            try instance.load()
        } catch {
            throw fail("脚本加载失败：\(error.localizedDescription)")
        }
        // 有的脚本先拉远程配置再发 inited，load() 返回时 platforms 还是空的；
        // 等一等（最多 5 秒，同步发 inited 的当场就到，不等）。
        instance.waitForInited()
        let rawPlatforms = instance.platforms
        guard !rawPlatforms.isEmpty else {
            let reported = instance.reportedPlatforms
            let reason: String
            if reported.isEmpty {
                reason = "脚本 5 秒内没有上报任何平台（没有发 inited，或远程配置拉取失败）"
            } else {
                reason = "脚本没有可用的 musicUrl 音源（只上报了 \(reported.joined(separator: "、"))，都没有 musicUrl 动作）"
            }
            throw fail(reason)
        }
        let alias: [String: String] = ["kuwo": "kw", "netease": "wy", "qq": "tx", "migu": "mg", "kugou": "kg", "bodian": "bd", "qishui": "qs"]
        let platforms = Array(Set(rawPlatforms.map { alias[$0] ?? $0 })).sorted()
        let name = LXSourceStore.headerValue(script, "name").map(LXSourceStore.displayName)
        let description = LXSourceStore.headerValue(script, "description") ?? ""
        let version = LXSourceStore.headerValue(script, "version") ?? ""
        let author = LXSourceStore.headerValue(script, "author") ?? ""
        let homepage = LXSourceStore.headerValue(script, "homepage") ?? ""
        return (name ?? "自定义源", description, version, author, homepage, platforms, instance)
    }

    private func importScript(script: String, nameHint: String?, origin: String, sourceUrl: String?) throws -> LXSourceMeta {
        let validated = try validate(script: script, displayName: nameHint)
        let count = list().count
        guard count < LXSourceStore.maxSources else {
            throw colderError("自定义源已满 20 个，先删一个再导入")
        }
        let id = UUID().uuidString.lowercased()
        let meta = LXSourceMeta(
            id: id,
            name: validated.name == "自定义源" ? (nameHint ?? "自定义源") : validated.name,
            description: validated.description,
            version: validated.version,
            author: validated.author,
            homepage: validated.homepage,
            platforms: validated.platforms,
            origin: origin,
            sourceUrl: sourceUrl,
            enabled: true,
            importedAt: Date().timeIntervalSince1970,
            sha256: LXSourceStore.sha256Hex(script)
        )
        try ioQueue.sync {
            try FileManager.default.createDirectory(at: LXSourceStore.directory, withIntermediateDirectories: true)
            try Data(script.utf8).write(to: LXSourceStore.scriptURL(id: id), options: .atomic)
            var manifest = LXSourceStore.loadManifest()
            manifest.append(meta)
            LXSourceStore.saveManifest(manifest)
        }
        replaceInstance(id: id, instance: validated.instance)
        return meta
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
    /// 往一个全新的 JSContext 里装 console + globalThis.lx（request/on/send/
    /// utils/EVENT_NAMES/env/version）。装完调用方再 evaluateScript(脚本)。
    /// sink 由调用方持有：request 处理函数和 inited sources 都写进它。
    /// scriptInfo：脚本头注释解析出的 name/version/author/description，
    /// 装成 lx.currentScriptInfo（真实落雪宿主会给；野花/野草拿它拼请求头，
    /// 没有就读 undefined.version 直接崩）。缺字段就传 ""，不缺整个对象。
    static func install(into ctx: JSContext, sink: LXScriptSink, scriptInfo: [String: String] = [:]) {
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
        var console = {
          log: function () { __lxNativeLog('log', Array.prototype.slice.call(arguments).map(function (a) { try { return typeof a === 'object' ? JSON.stringify(a) : String(a); } catch (e) { return String(a); } }).join(' ')); },
          error: function () { __lxNativeLog('error', Array.prototype.slice.call(arguments).map(function (a) { try { return typeof a === 'object' ? JSON.stringify(a) : String(a); } catch (e) { return String(a); } }).join(' ')); },
          group: function () {}, groupEnd: function () {}
        };
        """)

        // lx 运行时对象。
        guard let lx = JSValue(newObjectIn: ctx),
              let eventNames = JSValue(newObjectIn: ctx) else { return }
        eventNames.setValue("request", forProperty: "request")
        eventNames.setValue("inited", forProperty: "inited")
        eventNames.setValue("updateAlert", forProperty: "updateAlert")
        lx.setValue(eventNames, forProperty: "EVENT_NAMES")
        lx.setValue("mobile", forProperty: "env")
        lx.setValue("2.12.0", forProperty: "version")

        // lx.request(url, options, cb)：cb(err, resp, body)，resp.body 已按 JSON
        // 解析过（解析失败时是原始字符串），body（第 3 参）恒为原始字符串；
        // resp.headers 是响应头（原大小写 + 小写各一份），resp.url 是跟随
        // 重定向后的最终地址。
        // options 透传：body/data（POST 体：字符串直接用，对象转 JSON）、
        // timeout（毫秒，默认 15 秒，夹在 2~30 秒之间）。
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
            var timeout: TimeInterval = 15
            if let options = optionsValue, !options.isUndefined {
                if let m = options.forProperty("method")?.toString(), !m.isEmpty { method = m }
                if let h = options.forProperty("headers")?.toDictionary() as? [String: String] {
                    headers = h
                } else if let h = options.forProperty("headers")?.toDictionary() {
                    for (k, v) in h { if let ks = k as? String { headers[ks] = "\(v)" } }
                }
                // POST 体：body 优先，data 是 axios 风格的别名。
                let bodyValue = options.forProperty("body")
                let dataValue = (bodyValue == nil || bodyValue!.isUndefined) ? options.forProperty("data") : bodyValue
                if let v = dataValue, !v.isUndefined {
                    if let s = v.toString(), !v.isObject || v.isString {
                        httpBody = Data(s.utf8)
                    } else if let dict = v.toDictionary(),
                              let json = try? JSONSerialization.data(withJSONObject: dict) {
                        httpBody = json
                    }
                }
                if let ms = options.forProperty("timeout")?.toNumber()?.doubleValue, ms > 0 {
                    timeout = min(30, max(2, ms / 1000))
                }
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
                        if let obj = try? JSONSerialization.jsonObject(with: data),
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
                        if let undef = JSValue(undefinedIn: ctx) {
                            AppLog.debug("LX桥接", "调用脚本请求回调（成功）")
                            _ = callback.call(withArguments: [undef, respObj, rawText])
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
                        if let undef = JSValue(undefinedIn: ctx) {
                            _ = callback.call(withArguments: [message, undef])
                        } else {
                            _ = callback.call(withArguments: [message])
                        }
                    }
                }
            }
        }
        guard let requestValue = JSValue(object: requestBlock, in: ctx) else { return }
        lx.setValue(requestValue, forProperty: "request")

        // lx.on(event, handler)：只接 request 事件。
        let onBlock: @convention(block) (JSValue?, JSValue?) -> Void = { eventValue, handlerValue in
            guard eventValue?.toString() == "request",
                  let handler = handlerValue, !handler.isUndefined else { return }
            sink.requestHandler = handler
        }
        guard let onValue = JSValue(object: onBlock, in: ctx) else { return }
        lx.setValue(onValue, forProperty: "on")

        // lx.send(event, data)：inited 带 sources（记下来当覆盖平台）；
        // updateAlert 只记日志。
        let sendBlock: @convention(block) (JSValue?, JSValue?) -> Void = { eventValue, dataValue in
            switch eventValue?.toString() {
            case "inited":
                if let sources = dataValue?.forProperty("sources")?.toDictionary() {
                    var parsed: [String: [String]] = [:]
                    var parsedQualitys: [String: [String]] = [:]
                    for (key, value) in sources {
                        guard let name = key as? String,
                              let entry = value as? [String: Any] else { continue }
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
                    AppLog.info("LX脚本", "脚本 inited，声明平台=\(parsed.keys.sorted().joined(separator: ","))")
                }
            case "updateAlert":
                AppLog.info("LX脚本", "脚本 updateAlert（有更新，不自动处理）")
            default:
                break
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
        ctx.evaluateScript("lx.utils = { buffer: __lxBuffer };")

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
        if let utils = lx.forProperty("utils") { utils.setValue(cryptoObj, forProperty: "crypto") }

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
      var clean = String(str).replace(/[^A-Za-z0-9+/=]/g, '');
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
      from: function (data, enc) { return __lxMakeBuffer(__lxToBytes(data, enc || 'utf-8')); },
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
    var __lxAesEncrypt = (function () {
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
      return function (data, mode, key, iv) {
        var m = String(mode || 'aes-128-cbc').toLowerCase();
        var bits = m.indexOf('256') >= 0 ? 256 : m.indexOf('192') >= 0 ? 192 : 128;
        var ecb = m.indexOf('ecb') >= 0;
        var kb = expandKey(fit(__lxUtf8Bytes(key || ''), bits / 8));
        var ivb = fit(__lxUtf8Bytes(iv || ''), 16);
        var plain = __lxUtf8Bytes(data);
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
      };
    })();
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
    /// handler 还是空的，load() 在外面等一等（最多 5 秒）；同步注册的当场就到，不等。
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
                throw colderError("不是有效的落雪音源脚本：5 秒内没有注册 request 处理")
            }
        }
        Self.jsQueue.sync { loaded = true }
    }

    private func hasRequestHandler() -> Bool {
        Self.jsQueue.sync { self.hasRequestHandlerOnQueue }
    }

    func waitForRequestHandler(timeout: TimeInterval = 5) {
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
                            let url = value?.toString() ?? ""
                            AppLog.info("LX取链", "Promise fulfilled，返回值长度=\(url.count) 地址=\(AppLog.safeURLString(url))")
                            if (url.hasPrefix("http://") || url.hasPrefix("https://")) && url.count <= 2048 {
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
        ]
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
                    req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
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
                    guard try await it.next() != nil else { return false }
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
}

// MARK: - LX 兜底（供播放器组调用）

/// 平台取链失败时，播放器调这里按歌名+歌手去各已加源里找地址。
/// 按 manifest 顺序试启用且覆盖该平台的源，探活后返回（fromLX: true）。
/// 封面沿用原 track 的封面（原 track 来自平台 recommend/search，已有封面）。
enum LXFallback {
    static func resolve(track: Track, quality: String? = nil) async throws -> StreamInfo {
        guard let lxSource = LXResolver.sourceMap[track.platform] else {
            AppLog.warn("LX取链", "平台 \(track.platform.displayName) 没有 LX 映射")
            throw colderError("该平台没有 LX 兜底映射")
        }
        let metas = LXSourceRegistry.shared.list().filter { $0.enabled && $0.platforms.contains(lxSource) }
        AppLog.info("LX取链", "LX 兜底开始《\(track.title)》source=\(lxSource) 可用源=\(metas.map(\.name).joined(separator: "、"))")
        guard !metas.isEmpty else {
            AppLog.error("LX取链", "没有覆盖 \(lxSource) 的已启用自定义源")
            throw colderError("没有覆盖该平台的已启用自定义源")
        }
        let reqQuality = quality ?? track.quality ?? "flac"
        var lastError: Error?
        for meta in metas {
            do {
                AppLog.info("LX取链", "试源《\(meta.name)》")
                let instance = try LXSourceRegistry.shared.instance(for: meta)
                let (url, tier) = try await instance.resolveMusicUrl(
                    source: lxSource, songId: track.sid, quality: reqQuality, songName: track.title)
                guard let urlObj = URL(string: url),
                      await LXProbe.audioURLReachable(url, source: lxSource) else {
                    AppLog.warn("LX取链", "源《\(meta.name)》地址探活不过，换下一个源")
                    continue
                }
                AppLog.info("LX取链", "源《\(meta.name)》取链成功 档位=\(tier)")
                return StreamInfo(url: urlObj, quality: LXFallback.qualityLabel(tier), fromLX: true)
            } catch {
                AppLog.warn("LX取链", "源《\(meta.name)》失败：\(error.localizedDescription)，换下一个源")
                lastError = error
                continue
            }
        }
        AppLog.error("LX取链", "全部源试完无可播地址")
        throw lastError ?? colderError("LX 兜底未找到可播地址")
    }

    private static func qualityLabel(_ tier: String) -> String {
        switch tier {
        case "master", "atmos", "hires", "flac24bit": return "flac"
        case "320k": return "320k"
        default: return "128k"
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
        case "master", "atmos", "hires", "flac24bit": return "flac"
        case "320k": return "320k"
        default: return "128k"
        }
    }
}
