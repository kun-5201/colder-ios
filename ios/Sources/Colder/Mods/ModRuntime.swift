import Foundation
import SwiftUI
import WebKit

/// 模组 JS 宿主：WKWebView + 自定义 scheme colder-mod:// 供模组文件，
/// 宿主页实现 Folium 协议面（registries/sources register、权限声明、
/// 播放控制、存储、网络、日志）。只学协议不抄代码。
/// 后台常驻一个跑全部启用模组（音源/命令类）；舞台另开一个只挂选中的
/// 歌词动画模组，全屏渲染。
@MainActor
final class ModRuntime: NSObject, ObservableObject {
    static let shared = ModRuntime()
    @Published private(set) var registeredSources: [String] = []
    @Published private(set) var registeredVisualizers: [String] = []
    @Published private(set) var loadReport: [String: String] = [:]

    private weak var player: PlaybackStore?
    private var bgWebView: WKWebView?
    private var ready = false
    private var stateTimer: Timer?

    func bind(player: PlaybackStore) {
        self.player = player
        ensureBackground()
    }

    func reloadMods() {
        ready = false
        registeredSources = []
        registeredVisualizers = []
        loadReport = [:]
        bgWebView?.load(URLRequest(url: URL(string: "colder-mod://host/index.html?mode=bg")!))
        AppLog.info("模组", "重载启用模组 \(ModStore.shared.enabledMods.count) 个")
    }

    private func ensureBackground() {
        guard bgWebView == nil else { return }
        let wv = ModWebFactory.make(delegate: self)
        wv.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        bgWebView = wv
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first {
            window.addSubview(wv)
            wv.isHidden = true
        }
        reloadMods()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushState(to: self?.bgWebView) }
        }
    }

    // MARK: 状态下发（歌词/播放）
    func stateJSON() -> String {
        // 数值一律清洗：NaN/Inf 进 JSONSerialization 会让整个状态
        // 序列化失败、退回 {}，模组拿到空歌词永久不显示。
        func num(_ v: Double, _ fallback: Double = 0) -> Double {
            v.isFinite ? v : fallback
        }
        guard let p = player else {
            return #"{"song":{},"coverUrl":"","lines":[],"lineIndex":-1,"time":0,"duration":0,"playing":false}"#
        }
        let lines: [[String: Any]] = p.lyrics.enumerated().map { i, l in
            let start = num(l.time)
            var end = i + 1 < p.lyrics.count ? num(p.lyrics[i + 1].time, start + 5) : start + 5
            if end <= start { end = start + 3 }
            var words: [[String: Any]] = l.words.compactMap { w in
                let ws = num(w.start, start)
                var we = num(w.start + w.duration, ws + 0.3)
                if we <= ws { we = ws + 0.3 }
                return w.text.isEmpty ? nil
                    : ["text": w.text, "startTime": ws, "endTime": we]
            }
            // 照 Folia：行级歌词没有逐字时补整行一个 word，
            // 只认 words 的模组才有字可画。
            if words.isEmpty, !l.text.isEmpty {
                words = [["text": l.text, "startTime": start, "endTime": end]]
            }
            var line: [String: Any] = [
                "id": "line-\(i)", "fullText": l.text, "text": l.text,
                "startTime": start, "endTime": end, "words": words,
                "renderHints": [String: Any](),
            ]
            if !l.translation.isEmpty { line["translation"] = l.translation }
            return line
        }
        let t = p.currentTrack
        let obj: [String: Any] = [
            "song": t.map { ["id": $0.sid, "title": $0.title, "artist": $0.artist,
                             "album": $0.album, "source": $0.platform.rawValue,
                             "ref": $0.sid] } ?? [:],
            "coverUrl": t?.coverURL?.absoluteString ?? "",
            "lines": lines,
            "lineIndex": p.currentLyricIndex,
            "time": num(p.currentTime), "duration": num(p.duration),
            "playing": p.isPlaying,
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: obj)
            return String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            AppLog.error("模组", "状态序列化失败 \(error.localizedDescription) 歌词条数=\(p.lyrics.count)")
            return #"{"song":{},"coverUrl":"","lines":[],"lineIndex":-1,"time":0,"duration":0,"playing":false}"#
        }
    }
    private var lastStateSig = ""
    private var statePushErrorLogged = false
    func pushState(to wv: WKWebView?) {
        guard let wv else { return }
        if let p = player {
            let sig = "\(p.currentTrack?.id ?? "-")|\(p.lyrics.count)|\(p.lyrics.first?.text ?? "")"
            if sig != lastStateSig {
                lastStateSig = sig
                AppLog.info("模组", "歌词下发 条数=\(p.lyrics.count) 当前行=\(p.currentLyricIndex) 歌=\(p.currentTrack?.title ?? "无")")
            }
        }
        wv.evaluateJavaScript("window.__colderState && window.__colderState(\(stateJSON()))") { [weak self] _, error in
            guard let error, let self, !self.statePushErrorLogged else { return }
            self.statePushErrorLogged = true
            AppLog.error("模组", "状态下发 JS 失败 \(error.localizedDescription)")
        }
    }

    // MARK: 音源模组调用（搜索/取链/歌词/登录）
    private func callSource(_ sourceId: String, method: String, params: [String: Any]) async throws -> Any? {
        ensureBackground()
        guard let wv = bgWebView else { throw ModError.message("模组宿主未就绪") }
        for _ in 0..<40 where !ready { try await Task.sleep(nanoseconds: 250_000_000) }
        let json = String(data: (try? JSONSerialization.data(withJSONObject: params)) ?? Data("{}".utf8),
                          encoding: .utf8) ?? "{}"
        let js = "return await window.__colderCallSource(\(jsString(sourceId)), \(jsString(method)), \(json))"
        do {
            let result = try await wv.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page)
            AppLog.info("模组", "音源调用 \(sourceId).\(method) 成功")
            return result
        } catch {
            AppLog.error("模组", "音源调用 \(sourceId).\(method) 失败 \(error.localizedDescription)")
            throw error
        }
    }
    private func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data()
        let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    func searchSource(_ sourceId: String, query: String) async -> [Track] {
        for method in ["searchSongs", "search"] {
            if let raw = try? await callSource(sourceId, method: method,
                                               params: ["query": query, "keyword": query, "page": 1]),
               let tracks = Self.parseTracks(raw, sourceId: sourceId), !tracks.isEmpty {
                return tracks
            }
        }
        return []
    }
    static func parseTracks(_ raw: Any?, sourceId: String) -> [Track]? {
        var list: [Any] = []
        if let arr = raw as? [Any] { list = arr }
        else if let dict = raw as? [String: Any] {
            for key in ["songs", "tracks", "items", "results", "data"] {
                if let arr = dict[key] as? [Any] { list = arr; break }
            }
        }
        let tracks: [Track] = list.compactMap { item in
            guard let d = item as? [String: Any] else { return nil }
            let sid = "\(d["id"] ?? d["sid"] ?? "")"
            guard !sid.isEmpty, sid != "<null>" else { return nil }
            let title = (d["title"] ?? d["name"] ?? "") as? String ?? ""
            var artist = (d["artist"] ?? d["singer"] ?? "") as? String ?? ""
            if artist.isEmpty, let arr = d["artists"] as? [[String: Any]] {
                artist = arr.compactMap { $0["name"] as? String }.joined(separator: "/")
            }
            let album = (d["album"] as? String) ?? ((d["album"] as? [String: Any])?["name"] as? String) ?? ""
            let cover = (d["coverUrl"] ?? d["coverURL"] ?? d["cover"] ?? d["picUrl"]) as? String
            let dur = (d["duration"] as? NSNumber)?.doubleValue ?? 0
            var track = Track(sid: "mod:\(sourceId):\(sid)", platform: .lx, title: title,
                              artist: artist, album: album,
                              coverURL: cover.flatMap(URL.init(string:)),
                              duration: dur > 10000 ? dur / 1000 : dur)
            track.extraId = sourceId
            return track
        }
        return tracks.isEmpty ? nil : tracks
    }

    /// 模组歌曲取链：sid 形如 mod:<sourceId>:<id>
    func streamURL(for track: Track) async throws -> StreamInfo {
        let parts = track.sid.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { throw ModError.message("模组歌曲 id 不合法") }
        let song: [String: Any] = ["id": parts[2], "title": track.title, "artist": track.artist,
                                   "album": track.album, "source": parts[1]]
        for method in ["getAudioSource", "getStreamUrl", "getPlayUrl", "resolveStream"] {
            if let raw = try? await callSource(parts[1], method: method, params: ["song": song, "id": parts[2]]) {
                var urlStr: String?
                var quality = "模组音源"
                if let s = raw as? String { urlStr = s }
                else if let d = raw as? [String: Any] {
                    urlStr = (d["url"] ?? d["src"] ?? d["streamUrl"]) as? String
                    quality = (d["quality"] as? String) ?? quality
                }
                if let urlStr, let url = URL(string: urlStr), url.scheme?.hasPrefix("http") == true {
                    return StreamInfo(url: url, quality: quality, fromLX: false)
                }
            }
        }
        throw ModError.message("模组音源 \(parts[1]) 取链失败")
    }

    func lyrics(for track: Track) async -> [LyricLine] {
        let parts = track.sid.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return [] }
        let song: [String: Any] = ["id": parts[2], "title": track.title, "artist": track.artist]
        for method in ["getLyrics", "lyrics"] {
            if let raw = try? await callSource(parts[1], method: method, params: ["song": song, "id": parts[2]]) {
                var text: String?
                if let s = raw as? String { text = s }
                else if let d = raw as? [String: Any] { text = (d["lrc"] ?? d["lyric"] ?? d["text"]) as? String }
                if let text, !text.isEmpty { return Self.parseLRC(text) }
            }
        }
        return []
    }
    static func parseLRC(_ text: String) -> [LyricLine] {
        var out: [LyricLine] = []
        for rawLine in text.split(separator: "\n") {
            var rest = String(rawLine)
            var times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                let parts = tag.split(separator: ":")
                if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
                    times.append(m * 60 + s)
                }
                rest = String(rest[rest.index(after: close)...])
            }
            let body = rest.trimmingCharacters(in: .whitespaces)
            if !body.isEmpty { for t in times { out.append(LyricLine(time: t, text: body)) } }
        }
        return out.sorted { $0.time < $1.time }
    }

    // MARK: JS 桥消息
    func handleBridge(_ body: [String: Any], from wv: WKWebView?) {
        let type = body["type"] as? String ?? ""
        switch type {
        case "ready":
            ready = true
            registeredSources = (body["sources"] as? [String]) ?? []
            registeredVisualizers = (body["visualizers"] as? [String]) ?? []
            if let report = body["report"] as? [String: String] { loadReport = report }
            AppLog.info("模组", "宿主就绪 音源=\(registeredSources.joined(separator: ",")) 动画=\(registeredVisualizers.joined(separator: ",")) 加载=\(loadReport)")
            pushState(to: wv)
        case "log":
            AppLog.info("模组", "[\(body["mod"] as? String ?? "?")] \(body["message"] as? String ?? "")")
        case "playback":
            let action = body["action"] as? String ?? ""
            AppLog.info("模组", "播放控制 \(action)（模组 \(body["mod"] as? String ?? "?")）")
            switch action {
            case "play": player?.resume()
            case "pause": player?.pause()
            case "toggle": player?.toggle()
            case "next": player?.next()
            case "previous", "prev": player?.previous()
            default: break
            }
        case "net":
            handleNet(body, from: wv)
        default:
            break
        }
    }

    private func handleNet(_ body: [String: Any], from wv: WKWebView?) {
        guard let id = body["id"] as? String, let urlStr = body["url"] as? String,
              let url = URL(string: urlStr) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = (body["method"] as? String) ?? "GET"
        if let headers = body["headers"] as? [String: String] {
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        }
        if let b = body["body"] as? String { req.httpBody = Data(b.utf8) }
        Task { @MainActor in
            var payload: [String: Any] = ["id": id]
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                payload["status"] = (resp as? HTTPURLResponse)?.statusCode ?? 0
                payload["text"] = String(data: data.prefix(2_000_000), encoding: .utf8) ?? ""
            } catch {
                payload["status"] = 0
                payload["error"] = error.localizedDescription
            }
            let json = String(data: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8),
                              encoding: .utf8) ?? "{}"
            _ = try? await wv?.evaluateJavaScript("window.__colderNetResult && window.__colderNetResult(\(json))")
        }
    }
}

extension ModRuntime: WKScriptMessageHandler {
    nonisolated func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body as? [String: Any] ?? [:]
        let wv = message.webView
        Task { @MainActor in ModRuntime.shared.handleBridge(body, from: wv) }
    }
}

// MARK: - scheme 供文件 + WebView 工厂
final class ModSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ wv: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let path = url.path
        let data: Data
        let mime: String
        if url.host == "host", path == "/__installed.json" {
            // 启用模组清单现场生成（主线程外读 UserDefaults 安全，清单走文件）
            let mods = ModInstalledList.enabledManifests()
            data = (try? JSONSerialization.data(withJSONObject: mods)) ?? Data("[]".utf8)
            mime = "application/json"
        } else if url.host == "host" {
            data = Data(ModHostPage.html.utf8); mime = "text/html"
        } else if url.host == "mods" {
            // colder-mod://mods/<modId>/<relpath>
            let file = ModStore.rootDir.appendingPathComponent(String(path.dropFirst()))
            guard file.path.hasPrefix(ModStore.rootDir.path),
                  let d = try? Data(contentsOf: file) else {
                task.didFailWithError(URLError(.fileDoesNotExist)); return
            }
            data = d
            mime = file.pathExtension == "json" ? "application/json"
                : file.pathExtension == "css" ? "text/css"
                : ["jpg", "jpeg"].contains(file.pathExtension) ? "image/jpeg"
                : file.pathExtension == "png" ? "image/png" : "text/javascript"
        } else {
            task.didFailWithError(URLError(.unsupportedURL)); return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "\(mime); charset=utf-8",
                                                  "Access-Control-Allow-Origin": "*"])!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ wv: WKWebView, stop task: WKURLSchemeTask) {}
}

enum ModWebFactory {
    static func make(delegate: ModRuntime) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(ModSchemeHandler(), forURLScheme: "colder-mod")
        config.userContentController.add(delegate, name: "colderMod")
        config.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        return wv
    }
}

/// 舞台模组全屏渲染：只挂选中的歌词动画模组。
struct ModStageView: UIViewRepresentable {
    var modId: String
    func makeUIView(context: Context) -> WKWebView {
        let wv = ModWebFactory.make(delegate: ModRuntime.shared)
        wv.load(URLRequest(url: URL(string: "colder-mod://host/index.html?mode=stage&mod=\(modId)")!))
        context.coordinator.webView = wv
        context.coordinator.start()
        AppLog.info("模组", "舞台模组挂载 \(modId)")
        return wv
    }
    func updateUIView(_ wv: WKWebView, context: Context) {
        if context.coordinator.modId != modId {
            context.coordinator.modId = modId
            wv.load(URLRequest(url: URL(string: "colder-mod://host/index.html?mode=stage&mod=\(modId)")!))
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(modId: modId) }
    @MainActor final class Coordinator {
        var modId: String
        weak var webView: WKWebView?
        var timer: Timer?
        init(modId: String) { self.modId = modId }
        func start() {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    ModRuntime.shared.pushState(to: self.webView)
                }
            }
        }
        deinit { timer?.invalidate() }
    }
}
