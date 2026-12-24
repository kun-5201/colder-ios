import AVFoundation
import Foundation

/// 音频代理加载器（照搬 lizikun `AudioProxyLoader`，适配 colder）。
///
/// 用途：直链播不通（防盗链 403 / CDN 抽风）时，AVPlayer 改走这条路拿音频。
/// AVPlayer 本身发不出自定义 Referer，所以用自定义 scheme `colder-audio://`
/// 触发 ResourceLoader，由这里用 URLSession 重新拉流：带平台 Referer、带
/// Range 分段。`PlaybackStore` 在直链 item 失败时自动走代理重试一次
/// （每首只一次），不是常驻代理——直链能走就走直链。
///
/// 白名单照 lizikun Proxies 的表，域名按 colder 五平台直链核对过：
/// - 网易 `.music.126.net`；QQ 只认 `*.qq.com`（colder QQ 直链落在
///   `*.stream.qqmusic.qq.com`）；酷狗 `.kugou.com` / `.kgmusic.cn` /
///   `.kglink.com` / `.kugou.com.cn`；汽水按 `QishuiAPI.mediaHosts` 的
///   字节系域名；波点 `.kuwo.cn` / `.kuwo.com` / `.kugou.com` / `.bodian.com`。
/// - LX 直链（source == "lx"）：不限域名（脚本会返回任意 CDN；lizikun
///   同款结论），只放行 http/https。
/// - 不在白名单的 host 直接拒绝加载（不发请求，不当 SSRF 口子）。
/// - Referer：QQ `https://y.qq.com/`、酷狗 `https://www.kugou.com/`、
///   波点 `https://www.bodian.com/`（lizikun 表）；网易
///   `https://music.163.com/`（colder 网易 API 请求同款 Referer）；
///   汽水与 LX 不带。
final class AudioProxyLoader: NSObject, AVAssetResourceLoaderDelegate {

    /// 自定义 scheme（触发 ResourceLoader 用；真实地址存在映射表里，不进 URL）。
    static let scheme = "colder-audio"

    private struct Job {
        var originalURL: URL
        /// 平台 rawValue（netease/qq/kugou/qishui/bodian）或 "lx"。
        var source: String
    }

    private var jobs: [String: Job] = [:]
    private let lock = NSLock()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()
    /// 已确认过的内容信息（每条 job 一份：总长度 + MIME，避免每次分段都重探）。
    private var contentInfo: [String: (length: Int64, mime: String)] = [:]

    /// 给一条原始直链生成走代理的 AVPlayer URL（id 只作映射键，不进网络）。
    func proxyURL(for originalURL: URL, source: String) -> URL {
        let id = UUID().uuidString
        lock.lock()
        jobs[id] = Job(originalURL: originalURL, source: source)
        lock.unlock()
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "audio"
        components.path = "/\(id)"
        // 正常情况下 components 一定能拼出来；拼不出来就回原地址（调用方再按直链失败处理）。
        return components.url ?? originalURL
    }

    /// 释放一条 job 的映射（切歌 / 停止、旧 item 已被替换后调，避免映射表一直涨）。
    func release(url: URL) {
        guard url.scheme == Self.scheme else { return }
        let id = url.lastPathComponent
        lock.lock()
        jobs.removeValue(forKey: id)
        contentInfo.removeValue(forKey: id)
        lock.unlock()
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              url.scheme == Self.scheme else { return false }
        let id = url.lastPathComponent
        lock.lock()
        let job = jobs[id]
        lock.unlock()
        guard let job else {
            loadingRequest.finishLoading(with: NSError(domain: "ColderAudioProxy", code: 404,
                                                      userInfo: [NSLocalizedDescriptionKey: "unknown audio job"]))
            return true
        }
        guard Self.hostAllowed(job.originalURL, source: job.source) else {
            AppLog.warn("播放", "音频代理拒绝 host（不在白名单）：\(job.originalURL.host ?? "") source=\(job.source)")
            loadingRequest.finishLoading(with: NSError(domain: "ColderAudioProxy", code: 403,
                                                      userInfo: [NSLocalizedDescriptionKey: "host not allowed"]))
            return true
        }
        Task { await serve(loadingRequest: loadingRequest, job: job, id: id) }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        // URLSession 任务是按 request 发的、短命的，不用逐个取消；
        // AVFoundation 取消后多回来的数据会被丢弃，不写进播放器。
    }

    // MARK: - 分段拉流

    private func serve(loadingRequest: AVAssetResourceLoadingRequest, job: Job, id: String) async {
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading(with: NSError(domain: "ColderAudioProxy", code: 400,
                                                      userInfo: [NSLocalizedDescriptionKey: "no data request"]))
            return
        }
        let offset = dataRequest.requestedOffset
        let length = Int64(dataRequest.requestedLength)
        // Range：AVFoundation 要哪段就拉哪段（seek 时只拉目标段，不从头下整首）。
        let end = length > 0 ? offset + length - 1 : nil
        var headers: [String: String] = ["User-Agent": "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.17.204416"]
        if let referer = Self.referer(for: job.source), !referer.isEmpty {
            headers["Referer"] = referer
        }
        if let end {
            headers["Range"] = "bytes=\(offset)-\(end)"
        } else {
            headers["Range"] = "bytes=\(offset)-"
        }
        // 上游取流先升 https（lizikun Upstream.upgradedAudioURL 同款表）：
        // http 原址进 URLSession 在真机上会被 ATS 拦。白名单校验仍用原
        // 地址的 host（升级只换 scheme，不换 host）。
        let fetchURL = Self.upgradedAudioURL(job.originalURL)
        var urlRequest = URLRequest(url: fetchURL, timeoutInterval: 30)
        urlRequest.httpMethod = "GET"
        for (k, v) in headers { urlRequest.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                AppLog.warn("播放", "音频代理上游 HTTP \(code) source=\(job.source) host=\(job.originalURL.host ?? "")")
                loadingRequest.finishLoading(with: NSError(domain: "ColderAudioProxy", code: code,
                                                          userInfo: [NSLocalizedDescriptionKey: "upstream HTTP \(code)"]))
                return
            }
            // 内容信息：第一次回包时从 Content-Range / Content-Length 定总长度与 MIME。
            if let contentRequest = loadingRequest.contentInformationRequest {
                lock.lock()
                let known = contentInfo[id]
                lock.unlock()
                let total = totalLength(http: http, dataCount: data.count, offset: offset) ?? known?.length
                let mime = http.value(forHTTPHeaderField: "Content-Type") ?? known?.mime ?? "audio/mpeg"
                if let total {
                    contentRequest.contentType = mime
                    contentRequest.contentLength = total
                    contentRequest.isByteRangeAccessSupported = true
                    lock.lock()
                    contentInfo[id] = (length: total, mime: mime)
                    lock.unlock()
                }
            }
            // 上游忽略 Range 回 200 整包时必须按 offset 切片，
            // 整包塞给分段请求会让 AVFoundation seek 错位/失败。
            var payload = data
            if http.statusCode == 200, offset > 0 {
                payload = offset < Int64(data.count)
                    ? data.subdata(in: Int(offset)..<data.count) : Data()
            }
            if length > 0, Int64(payload.count) > length {
                payload = payload.subdata(in: 0..<Int(length))
            }
            dataRequest.respond(with: payload)
            loadingRequest.finishLoading()
        } catch {
            AppLog.warn("播放", "音频代理取流失败 source=\(job.source) host=\(job.originalURL.host ?? "") scheme=\(fetchURL.scheme ?? "-") 错误=\(error.localizedDescription)")
            loadingRequest.finishLoading(with: error)
        }
    }

    /// 从 Content-Range（bytes a-b/total）或 Content-Length 推总长度。
    private func totalLength(http: HTTPURLResponse, dataCount: Int, offset: Int64) -> Int64? {
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let n = Int64(total) {
            return n
        }
        if let len = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(len) {
            // 206 分段回包时 Content-Length 只是本段长度；200 整包时才是总长度。
            return http.statusCode == 200 ? n : offset + n
        }
        return nil
    }

    // MARK: - 白名单与 Referer（照 lizikun Proxies，域名按 colder 五平台核对）

    /// 各平台音频 CDN 域名后缀（".kugou.com" 匹配 xxx.kugou.com 与 kugou.com）。
    private static let audioHosts: [String: [String]] = [
        "netease": [".music.126.net"],
        // QQ 走 qqHostAllowed（仅 *.qq.com），不在这张表里。
        "qq": [],
        "kugou": [".kugou.com", ".kgmusic.cn", ".kglink.com", ".kugou.com.cn"],
        "kugouLite": [".kugou.com", ".kgmusic.cn", ".kglink.com", ".kugou.com.cn"],
        // 汽水：与 QishuiAPI.mediaHosts 同一份字节系域名清单。
        "qishui": [".365yg.com", ".douyinvod.com", ".douyinscdn.com", ".bytefcdn.com",
                   ".bytecdn.cn", ".byteicdn.com", ".ibytedtos.com", ".pstatp.com",
                   ".snssdk.com", ".bytedance.com", ".bytetos.com", ".volcvideo.com",
                   ".volccdn.com", ".volces.com", ".volcengineapi.com", ".douyin.com",
                   ".qishui.com", ".zijieapi.com", ".zjcdn.com"],
        "bodian": [".kuwo.cn", ".kuwo.com", ".kugou.com", ".bodian.com"],
        // DJ串烧播放 CDN（2026-12-24 真机日志代理拒绝 fd-djcsj-i-p 后补）。
        "dj": [".y2002.com", ".yy-5.com"],
        // LX 不限域名，只放行 http/https（见 hostAllowed）。
        "lx": [],
    ]

    private static let audioReferer: [String: String] = [
        "netease": "https://music.163.com/",
        "kugou": "https://www.kugou.com/",
        "kugouLite": "https://www.kugou.com/",
        "bodian": "https://www.bodian.com/",
    ]

    private static func hostAllowed(_ url: URL, source: String) -> Bool {
        guard let host = url.host?.lowercased(),
              url.scheme == "http" || url.scheme == "https" else { return false }
        if source == "qq" { return host == "qq.com" || host.hasSuffix(".qq.com") }
        if source == "lx" { return true }
        let suffixes = audioHosts[source] ?? []
        guard !suffixes.isEmpty else { return false }
        return suffixes.contains { host == $0.dropFirst() || host.hasSuffix($0) }
    }

    private static func referer(for source: String) -> String? {
        if source == "qq" { return "https://y.qq.com/" }
        return audioReferer[source]
    }

    // MARK: - http → https 升级（lizikun Upstream 同款表）

    /// 凡实测支持 https 的音频域，代理取上游之前一律先升成 https；
    /// 没验过的域不动（汽水签名地址不在表里，原样拉）。
    /// 网易 .music.126.net 已移出：VIP 链升 https 全档 403、http 原址
    /// 同系链 206（2026-12-13 日志），疑 authSecret 按原 scheme 签发；
    /// ATS 已放行任意加载，原址可直接拉。
    private static let audioHTTPSSuffixes = [".qq.com", ".kuwo.cn",
                                             ".kugou.com", ".kglink.com"]

    private static func upgradedAudioURL(_ url: URL) -> URL {
        guard url.scheme == "http", let host = url.host else { return url }
        let h = host.lowercased()
        guard audioHTTPSSuffixes.contains(where: { h == $0.dropFirst() || h.hasSuffix($0) }) else { return url }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.scheme = "https"
        return comps?.url ?? url
    }
}
