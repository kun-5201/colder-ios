import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit

/// 舞台 Web 承载桥（Lizi StageBridge 流程移植，colder 精简版）：
/// 形态页继续用 WKWebView 承载，播放控制全部原生，不搬 Lizi 的设置页/画廊。
///
/// 与形态的协议（与 Lizi / 壳版一字不改）：
/// - 宿主 → 形态：`postMessage({ __c100: 1, type, payload })`，类型 `init` /
///   `tick` / `beat` / `live` / `setting`。形态只读 `e.data`，原生侧用
///   `evaluateJavaScript` 派发一个合成 `MessageEvent('message')` 就能送达。
/// - 形态 → 宿主：形态调 `parent.postMessage({ __c100: 1, type, payload })`；
///   形态文档本身就是顶层 frame，注入的 user script（文档开始时运行）只把
///   形态真正外发的四种类型（`ready` / `activity` / `key` / `error`）
///   经 `webkit.messageHandlers.colderStage` 转给原生，宿主合成事件不回环。
/// - 加载：`loadFileURL` + 读权限给到 bundle 根目录。
///
/// 播放状态一律读 `PlaybackStore`（不另建状态机）：切歌 / 行变 / 播放切换
/// 订阅 engine 的发布值；锁屏走 NowPlayingCoordinator 的 MPNowPlayingInfoCenter，
/// 本桥不碰锁屏。
@MainActor
final class StageBridge: NSObject, ObservableObject {

    // MARK: - 发布状态（PlayerView / StageView 读这些）

    /// 当前形态。
    @Published private(set) var currentForm: StageForm
    /// 形态发过一次 ready（init 已下发）。
    @Published private(set) var isReady = false
    /// 当前形态声明的设置面板（`window.__stagePanel`；读到后把已存设置重推一遍）。
    @Published private(set) var panelSpec: StagePanelSpec?

    /// 宿主收到形态的空格键（焦点在形态文档里时父页面收不到，只能由形态转发）。
    var onSpaceKey: (() -> Void)?

    // MARK: - 内部

    private weak var engine: PlaybackStore?
    private weak var webView: WKWebView?
    private var cancellables: Set<AnyCancellable> = []
    private var tickTimer: Timer?
    private var tickCount = 0
    private var readyFallback: DispatchWorkItem?
    private var lastInitSig = ""
    private var accent: [Int] = [150, 165, 255]
    private var accentTrackId: String?
    private var coverDataURI = ""
    private var lastLyricIndex = -1
    private var lastTrackKey = ""
    private var settings: [String: StagePanelValue] = [:]

    static let messageHandlerName = "colderStage"

    /// 舞台只做播放页背景视觉：隐藏舞台自身的界面元素，避免和原生控件重叠。
    /// 10 个舞台通用：底部 hint（粒子系）、歌曲 meta（504/519/664）、
    /// boot 字（519）、调参 panel（001）；504 已发送另藏 iMessage 界面件
    /// （状态栏占位 / 导航名 / 会话头头像歌名 / 语音气泡 / 输入条 / home 条），
    /// 只留对话气泡歌词。舞台文件本身不改，宿主注入 CSS 隐藏。
    static let chromeHideScript = """
        (function () {
          var css = '@font-face{font-family:Kun2017;src:url(../Kun2017.ttf)}'
            + '.bub,.bub.r,.bub.l{font-family:Kun2017,sans-serif!important}'
            + '#hint,#meta,.meta,#boot,#panel{display:none!important}'
            + '.screen>.sbar,.screen>.nav,.screen>.hd,.screen>.rec,.screen>.bar,.screen>.home{display:none!important}'
            // 504 已发送适配（v1.0.12 真机截图：白块只占右下象限）：
            // 原版铺满靠 .anchor 居中 translate(-50%,-50%) + .box
            // scale(k*0.5) + .phone 390×844 zoom:2，fit() 算 k 贴满屏。
            // 上一版注入把 .phone 改 100vw/100dvh 又取消 anchor/box 的
            // transform，zoom:2 还在，舞台从屏幕中心起往右下放大一倍，
            // 正好只剩右下白块。宿主不碰原版几何（anchor/box/phone/
            // screen inset/气泡尺寸全原样），只在 screen 顶部留 HUD
            // 高度：界面件隐藏后 chat 上移，气泡不钻返回/胶囊/齿轮下。
            // padding 是设计 px，实际 pt = 值×k（k≈1.03），竖屏 118
            // ≈122pt、横屏 72≈74pt。chat 本就是 flex:1，隐藏输入条后
            // 自动填满下方，不用再改。
            + '.screen{padding-top:118px!important}'
            + '@media (orientation:landscape){.screen{padding-top:72px!important}}';
          var st = document.createElement('style');
          st.id = 'colder-chrome-hide';
          st.textContent = css;
          (document.head || document.documentElement).appendChild(st);
        })();
        """

    /// 转发脚本：只转发形态外发的四种类型；宿主合成事件直接忽略，不回环。
    static let forwardScript = """
        window.addEventListener('message', function (e) {
          var d = e.data;
          if (!d || d.__c100 !== 1) return;
          var t = d.type;
          if (t !== 'ready' && t !== 'activity' && t !== 'key' && t !== 'error') return;
          try {
            var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.colderStage;
            if (h) h.postMessage({ type: t, payload: d.payload || null });
          } catch (_) {}
        }, false);
        """

    init(initialFormId: String? = nil) {
        let saved = initialFormId ?? StageCatalog.savedFormId()
        if let form = StageCatalog.form(id: saved), !form.isClassic, StageCatalog.isAvailable(form) {
            currentForm = form
        } else if let first = StageCatalog.form(id: StageCatalog.defaultFormId) {
            currentForm = first
        } else {
            currentForm = StageCatalog.all.first ?? StageForm(
                formId: "001", name: "粒子歌词", desc: "", fileName: nil)
        }
        super.init()
        loadSettings()
        AppLog.info("舞台", "舞台桥初始化，当前舞台：\(currentForm.name)（\(currentForm.formId)）")
    }

    // MARK: - 接线

    /// PlayerView.onAppear 时把 PlaybackStore 接进来；重复调是幂等的。
    func attach(engine: PlaybackStore) {
        guard self.engine == nil else { return }
        self.engine = engine
        engine.$currentTrack
            .sink { [weak self] track in
                Task { @MainActor in self?.onTrackChanged(track) }
            }
            .store(in: &cancellables)
        engine.$currentLyricIndex
            .sink { [weak self] idx in
                Task { @MainActor in self?.onLyricIndexChanged(idx) }
            }
            .store(in: &cancellables)
        engine.$isPlaying
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.pushInit(force: false) }
            }
            .store(in: &cancellables)
        engine.$lyrics
            .sink { [weak self] _ in
                Task { @MainActor in self?.pushInit(force: false) }
            }
            .store(in: &cancellables)
    }

    /// PlayerView.onDisappear 时停掉 tick。
    func detach() {
        stopTick()
        readyFallback?.cancel()
        readyFallback = nil
    }

    // MARK: - 形态切换

    /// 切形态（选择器走这里；classic = 关闭舞台，由 PlayerView 直接处理，不进桥）。
    func load(form: StageForm) {
        guard !form.isClassic, StageCatalog.isAvailable(form) else {
            AppLog.warn("舞台", "舞台切换被拒：\(form.name)（\(form.formId)）\(form.isClassic ? "是关闭舞台" : "文件不可用")")
            return
        }
        AppLog.info("舞台", "切换舞台：\(currentForm.name)（\(currentForm.formId)）→ \(form.name)（\(form.formId)），文件 \(form.fileName ?? "无")")
        currentForm = form
        StageCatalog.saveFormId(form.formId)
        isReady = false
        panelSpec = nil
        lastInitSig = ""
        lastLyricIndex = -1
        loadSettings()
        if form.formId != "imessage" { loadCurrentFile() }
    }

    /// 当前形态文件的 bundle URL（file://）。
    /// 先按 `stages/` 子目录找，找不到再按 bundle 根目录找（XcodeGen 打包时
    /// 资源目录结构可能被打平；两路都试，免得换个打包方式就找不到文件）。
    static func fileURL(for form: StageForm) -> URL? {
        guard let fileName = form.fileName else { return nil }
        if let url = Bundle.main.url(forResource: fileName, withExtension: nil, subdirectory: "stages") {
            return url
        }
        return Bundle.main.url(forResource: fileName, withExtension: nil)
    }

    /// `loadFileURL` 的读权限根目录（bundle 根目录，含 `stages/` 与 `stages/assets/`）。
    static func readAccessURL() -> URL? {
        guard let stagesURL = fileURL(for: StageForm(formId: "001", name: "", desc: "", fileName: "001-particle-lyrics.html")) else { return nil }
        return stagesURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    private func loadCurrentFile() {
        guard let webView else {
            AppLog.debug("舞台", "舞台文件待加载：\(currentForm.name)（\(currentForm.formId)），webView 尚未就绪")
            return
        }
        guard let url = Self.fileURL(for: currentForm) else {
            AppLog.error("舞台", "舞台文件加载失败：\(currentForm.name)（\(currentForm.formId)）文件 \(currentForm.fileName ?? "无") 在 bundle 里找不到")
            return
        }
        AppLog.info("舞台", "加载舞台文件：\(currentForm.name)（\(currentForm.formId)）\(url.lastPathComponent)")
        let readAccess = Self.readAccessURL() ?? url.deletingLastPathComponent()
        webView.loadFileURL(url, allowingReadAccessTo: readAccess)
        armReadyFallback()
    }

    /// 2 秒兜底：个别形态可能不发 ready，2 秒后直接发一次 init，不一直空白。
    func armReadyFallback() {
        guard webView != nil, !isReady else { return }
        readyFallback?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.isReady {
                    AppLog.warn("舞台", "舞台 2 秒内未发 ready，走兜底 init：\(self.currentForm.name)（\(self.currentForm.formId)）")
                    self.isReady = true
                    self.fetchPanelSpec()
                    self.pushInit(force: true)
                }
            }
        }
        readyFallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    // MARK: - 形态 → 宿主

    func handleStageMessage(type: String, payload: [String: Any]?) {
        switch type {
        case "ready":
            onReady(payload: payload)
        case "key":
            if let key = payload?["key"] as? String, key == "Space" {
                onSpaceKey?()
            }
        case "error":
            // 舞台 JS 外发的错误：只记日志，不展示、不回环。
            let detail = payload.map { AppLog.scrub("\($0)") } ?? "无详情"
            AppLog.error("舞台", "舞台 JS 错误（\(currentForm.name) \(currentForm.formId)）：\(detail)")
        default:
            // 'activity'：本页没有 HUD 闲置逻辑，直接忽略，不回环。
            break
        }
    }

    private func onReady(payload: [String: Any]?) {
        // 只认第一次 ready（有的形态每次收到 init 都回一次 ready，再 pushInit 会 ping-pong）。
        if isReady { return }
        AppLog.info("舞台", "舞台 ready：\(currentForm.name)（\(currentForm.formId)），舞台文件加载成功")
        isReady = true
        readyFallback?.cancel()
        fetchPanelSpec()
        pushInit(force: true)
        startTick()
    }

    // MARK: - 宿主 → 形态

    /// 发一条 `__c100` 消息给形态（合成 MessageEvent；payload 经 base64 走，
    /// 歌词里的引号 / 换行都不会把 JS 字符串截断）。
    func post(type: String, payload: [String: Any]) {
        guard let webView else { return }
        let envelope: [String: Any] = ["__c100": 1, "type": type, "payload": payload]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: []),
              !data.isEmpty else {
            AppLog.error("舞台", "JS 桥接错误：\(type) 消息序列化失败，未下发")
            return
        }
        let b64 = data.base64EncodedString()
        let js = "window.dispatchEvent(new MessageEvent('message',{data:JSON.parse(new TextDecoder().decode(Uint8Array.from(atob('\(b64)'),function(c){return c.charCodeAt(0)})))}));"
        // tick/live 是高频消息，失败不逐条记日志免得刷爆；其余类型记 JS 执行错误。
        let logFailure = type != "tick" && type != "live"
        webView.evaluateJavaScript(js) { _, error in
            if let error, logFailure {
                AppLog.error("舞台", "JS 桥接错误：\(type) 下发执行失败：\(AppLog.scrub("\(error)"))")
            }
        }
    }

    /// 歌词时间轴：colder 的 LyricLine 只有起点（秒），这里补每句时长
    /// （下一句起点 = 本句结束；末句 6 秒）。无逐字数据，不带 chars。
    private func lyricSchedule() -> [[String: Any]] {
        guard let engine else { return [] }
        // 歌词开关与播放器共用：关后舞台不下发歌词行。
        guard LyricsSettings.enabled else { return [] }
        let lines = engine.lyrics
        return lines.enumerated().map { (i, line) in
            let start = line.time
            let next = (i + 1 < lines.count) ? lines[i + 1].time : nil
            let dur: Double
            if let next {
                dur = max(0.4, next - start)
            } else {
                dur = 6
            }
            var row: [String: Any] = ["t": start, "dur": dur, "text": line.text]
            if !line.words.isEmpty {
                row["chars"] = line.words.map {
                    ["t": $0.start, "dur": $0.duration, "text": $0.text]
                }
            }
            if !line.translation.isEmpty { row["translation"] = line.translation }
            return row
        }
    }

    /// init 下发（去重：同一首歌 + 同一份歌词 + 同一个重音色不重复发，
    /// 免得形态每收到一次就清粒子重组）。
    func pushInit(force: Bool) {
        guard let engine else { return }
        let track = engine.currentTrack
        let lines = engine.lyrics
        let duration = engine.duration
        let sigParts: [String] = [
            track?.id ?? "",
            String(lines.count),
            lines.first.map { String($0.time) } ?? "0",
            lines.last.map { String($0.time) } ?? "0",
            accent.map(String.init).joined(separator: ","),
            coverDataURI.isEmpty ? "nocover" : "cover\(coverDataURI.count)",
        ]
        let sig = sigParts.joined(separator: "|")
        if !force, sig == lastInitSig { return }
        lastInitSig = sig
        let song: [String: Any] = [
            "id": track?.id ?? "",
            "name": track?.title ?? "",
            "album": track?.album ?? "",
            "artists": track?.artist ?? "",
            // 504 的 setArt 只认 data: URI；无封面发 ""，形态显示歌名首字。
            "cover": coverDataURI,
        ]
        post(type: "init", payload: [
            "song": song,
            "accent": accent,
            "lines": lyricSchedule(),
            "duration": duration,
        ])
    }

    /// 66ms tick：当前进度 + 是否在播。
    private func startTick() {
        stopTick()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.066, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let engine = self.engine else { return }
                self.post(type: "tick", payload: [
                    "time": engine.currentTime,
                    "playing": engine.isPlaying,
                ])
                self.tickCount += 1
                // live 约 8Hz：原生版没有音频分析器，bpm / 频段全 0，只同步 playing；
                // 形态靠 tick + 歌词行推进。
                if self.tickCount % 8 == 0 {
                    self.post(type: "live", payload: [
                        "bpm": 0, "level": 0, "bass": 0, "mid": 0, "treble": 0,
                        "playing": engine.isPlaying,
                    ])
                }
            }
        }
    }

    private func stopTick() {
        tickTimer?.invalidate()
        tickTimer = nil
        tickCount = 0
    }

    // MARK: - 播放状态变化

    private func onTrackChanged(_ track: Track?) {
        let key = (track?.platform.rawValue ?? "") + "|" + (track?.id ?? "")
        if key != lastTrackKey {
            lastTrackKey = key
            lastInitSig = ""
            updateAccent(for: track)
        }
        pushInit(force: false)
    }

    private func onLyricIndexChanged(_ idx: Int) {
        guard idx != lastLyricIndex else { return }
        lastLyricIndex = idx
        // 原生版没有音频分析器，行变时给一拍 level 1（播放中才有）。
        let level: Int = (engine?.isPlaying == true) ? 1 : 0
        post(type: "beat", payload: ["index": idx, "level": level])
    }

    /// 封面主色：取封面图下采样后的平均色；取不到就用默认 `[150, 165, 255]`，绝不用金色。
    private func updateAccent(for track: Track?) {
        guard let url = track?.coverURL, let trackId = track?.id else {
            accent = [150, 165, 255]
            accentTrackId = nil
            coverDataURI = ""
            return
        }
        if accentTrackId == trackId { return }
        accentTrackId = trackId
        coverDataURI = ""
        Task { [weak self] in
            guard let self else { return }
            guard let data = try? await URLSession.shared.data(from: url).0, !data.isEmpty else { return }
            await MainActor.run {
                guard self.accentTrackId == trackId else { return }
                self.coverDataURI = "data:image/jpeg;base64," + data.base64EncodedString()
                self.pushInit(force: false)
            }
            guard let image = UIImage(data: data),
                  let rgb = Self.averageColor(of: image) else { return }
            await MainActor.run {
                guard self.accentTrackId == trackId else { return }
                self.accent = rgb
                self.pushInit(force: false)
            }
        }
    }

    private static func averageColor(of image: UIImage) -> [Int]? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return [Int(pixel[0]), Int(pixel[1]), Int(pixel[2])]
    }

    // MARK: - 形态设置（只做存值重推，不做设置页 UI）

    private static func settingsKey(for formId: String) -> String {
        "colder.stageSettings." + formId
    }

    private func loadSettings() {
        settings = [:]
        let key = Self.settingsKey(for: currentForm.formId)
        guard let raw = UserDefaults.standard.string(forKey: key),
              let data = raw.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: StagePanelValue].self, from: data) else { return }
        settings = dict
    }

    private func saveSettings() {
        var dict: [String: Any] = [:]
        for (k, v) in settings {
            switch v {
            case .bool(let b): dict[k] = b
            case .number(let n): dict[k] = n
            case .string(let s): dict[k] = s
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
              let raw = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(raw, forKey: Self.settingsKey(for: currentForm.formId))
    }

    func settingValue(for item: StagePanelItem) -> StagePanelValue {
        if let v = settings[item.key] { return v }
        return item.def ?? .string("")
    }

    func setSetting(key: String, value: StagePanelValue) {
        AppLog.debug("舞台", "调节项变更 舞台=\(currentForm.formId) key=\(key)")
        settings[key] = value
        saveSettings()
        post(type: "setting", payload: ["key": key, "value": value.jsonValue])
    }

    func resetSettings() {
        settings = [:]
        UserDefaults.standard.removeObject(forKey: Self.settingsKey(for: currentForm.formId))
        pushAllSettings()
    }

    /// ready 后把当前全部设置推一遍（只能在 spec 到手后调）。
    func pushAllSettings() {
        guard let spec = panelSpec else { return }
        for item in spec.items {
            let v = settingValue(for: item)
            post(type: "setting", payload: ["key": item.key, "value": v.jsonValue])
        }
    }

    /// 读形态声明的 `window.__stagePanel`（读不到 = 该形态没声明面板）。
    func fetchPanelSpec() {
        guard let webView else { return }
        let formLabel = "\(currentForm.name) \(currentForm.formId)"
        webView.evaluateJavaScript("JSON.stringify(window.__stagePanel || null)") { [weak self] result, error in
            guard let self else { return }
            if let error {
                AppLog.warn("舞台", "JS 桥接错误：读舞台面板声明失败：\(AppLog.scrub("\(error)"))")
            }
            guard let raw = result as? String,
                  let data = raw.data(using: .utf8),
                  let spec = try? JSONDecoder().decode(StagePanelSpec.self, from: data) else {
                AppLog.debug("舞台", "舞台未声明设置面板（\(formLabel)）")
                Task { @MainActor in self.panelSpec = nil }
                return
            }
            Task { @MainActor in
                self.panelSpec = spec
                self.pushAllSettings()
            }
        }
    }
}

// MARK: - message handler（单转发，不持有 webView，避免循环引用）

final class StageMessageHandler: NSObject, WKScriptMessageHandler {
    weak var bridge: StageBridge?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == StageBridge.messageHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        let payload = body["payload"] as? [String: Any]
        Task { @MainActor in
            self.bridge?.handleStageMessage(type: type, payload: payload)
        }
    }
}

// MARK: - 面板声明模型（`window.__stagePanel` 的 JSON 形状）

struct StagePanelSpec: Decodable {
    var title: String?
    var hint: String?
    var items: [StagePanelItem]
}

struct StagePanelItem: Decodable, Identifiable {
    var id: String { key }
    var key: String
    var label: String?
    var type: String
    var min: Double?
    var max: Double?
    var step: Double?
    var def: StagePanelValue?
    var options: [StagePanelOption]?
}

struct StagePanelOption: Decodable {
    var v: String
    var t: String
}

enum StagePanelValue: Decodable, Equatable {
    case number(Double)
    case bool(Bool)
    case string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { self = .string("") }
    }

    var jsonValue: Any {
        switch self {
        case .number(let n): return n
        case .bool(let b): return b
        case .string(let s): return s
        }
    }

    var doubleValue: Double {
        switch self {
        case .number(let n): return n
        case .bool(let b): return b ? 1 : 0
        case .string(let s): return Double(s) ?? 0
        }
    }

    var boolValue: Bool {
        switch self {
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .string(let s): return s == "true" || s == "1"
        }
    }

    var stringValue: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        }
    }
}

// MARK: - WKWebView 承载（UIViewRepresentable）

struct StageWebView: UIViewRepresentable {
    @ObservedObject var bridge: StageBridge

    func makeCoordinator() -> StageWebViewCoordinator {
        StageWebViewCoordinator(bridge: bridge)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // 双播修复：舞台只是视觉，禁止 WebView 自动播放任何音频。
        config.mediaTypesRequiringUserActionForPlayback = .all
        let script = WKUserScript(
            source: StageBridge.forwardScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true)
        config.userContentController.addUserScript(script)
        let hideScript = WKUserScript(
            source: StageBridge.chromeHideScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true)
        config.userContentController.addUserScript(hideScript)
        config.userContentController.add(context.coordinator.handler, name: StageBridge.messageHandlerName)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.isScrollEnabled = false
        webView.isOpaque = true
        webView.backgroundColor = .black
        context.coordinator.attach(webView: webView)
        if let url = StageBridge.fileURL(for: bridge.currentForm) {
            AppLog.info("舞台", "加载舞台文件：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）\(url.lastPathComponent)")
            let readAccess = StageBridge.readAccessURL() ?? url.deletingLastPathComponent()
            webView.loadFileURL(url, allowingReadAccessTo: readAccess)
        } else {
            AppLog.error("舞台", "舞台文件加载失败：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）文件 \(bridge.currentForm.fileName ?? "无") 在 bundle 里找不到")
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 形态切换由桥的 load(form:) 触发；这里只做兜底：webView 空着就按当前形态装一次。
        if uiView.url == nil, let url = StageBridge.fileURL(for: bridge.currentForm) {
            AppLog.debug("舞台", "兜底加载舞台文件：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）\(url.lastPathComponent)")
            let readAccess = StageBridge.readAccessURL() ?? url.deletingLastPathComponent()
            uiView.loadFileURL(url, allowingReadAccessTo: readAccess)
        }
        context.coordinator.noteViewportSize(uiView.bounds.size)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: StageWebViewCoordinator) {
        coordinator.detach(webView: uiView)
    }
}

final class StageWebViewCoordinator: NSObject, WKNavigationDelegate, UIGestureRecognizerDelegate {
    let handler = StageMessageHandler()
    private weak var bridge: StageBridge?
    private weak var webView: WKWebView?
    private var tapRecognizer: UITapGestureRecognizer?
    private var lastLandscape: Bool?

    init(bridge: StageBridge) {
        self.bridge = bridge
        super.init()
        handler.bridge = bridge
    }

    func attach(webView: WKWebView) {
        self.webView = webView
        // coordinator 本身不在 @MainActor 上：桥的方法走 Task @MainActor 调。
        Task { @MainActor [weak self, weak webView] in
            guard let webView else { return }
            self?.bridge?.setWebView(webView)
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleStageTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        webView.addGestureRecognizer(tap)
        tapRecognizer = tap
    }

    func detach(webView: WKWebView) {
        if let tap = tapRecognizer {
            webView.removeGestureRecognizer(tap)
            tapRecognizer = nil
        }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: StageBridge.messageHandlerName)
        webView.navigationDelegate = nil
        Task { @MainActor [weak self] in
            self?.bridge?.clearWebView(webView)
        }
    }

    @objc private func handleStageTap() {
        // 播放器页里舞台在封面/歌词背后：轻点只透传唤醒，不做任何操作；
        // 播放/暂停走原生控制行，不走形态。
    }

    /// 横竖屏翻转时给形态补一个 `resize` 事件（只在翻转那一次发）。
    func noteViewportSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let landscape = size.width > size.height
        if let last = lastLandscape, last != landscape {
            webView?.evaluateJavaScript(
                "window.dispatchEvent(new Event('resize'))",
                completionHandler: nil)
        }
        lastLandscape = landscape
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        AppLog.info("舞台", "舞台文件加载成功：\(webView.url?.lastPathComponent ?? "未知文件")")
        // 文档换了：ready 由形态自己发，桥的 2 秒兜底只在没 ready 时补发 init。
        // 兜底再注入一次隐藏舞台界面元素的 CSS（user script 漏跑时也藏得住）。
        webView.evaluateJavaScript(StageBridge.chromeHideScript) { _, error in
            if let error {
                AppLog.warn("舞台", "JS 桥接错误：隐藏舞台界面元素注入失败：\(AppLog.scrub("\(error)"))")
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        AppLog.error("舞台", "舞台文件加载失败：\(webView.url?.lastPathComponent ?? "未知文件")：\(AppLog.scrub("\(error)"))")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        AppLog.error("舞台", "舞台文件加载失败（provisional）：\(webView.url?.lastPathComponent ?? "未知文件")：\(AppLog.scrub("\(error)"))")
    }
}

extension StageBridge {
    /// 供 coordinator 绑定 / 解绑 webView（load(form:) 通过它换文档）。
    /// 播放页背景与单独舞台页共用一个 bridge、各自一个 WKWebView：
    /// 新 webView 接管时重置 ready/panel 状态（makeUIView 已按当前形态
    /// 加载文件，ready 后重新 pushInit + 读面板声明），旧 webView 解绑
    /// 时只有它还是当前那个才清，避免舞台页返回时把播放页的桥清掉。
    fileprivate func setWebView(_ webView: WKWebView?) {
        if let webView, self.webView !== webView {
            isReady = false
            panelSpec = nil
            lastInitSig = ""
            lastLyricIndex = -1
            loadSettings()
            self.webView = webView
            armReadyFallback()
            return
        }
        self.webView = webView
        if webView != nil, tickTimer == nil, isReady {
            startTick()
        }
    }

    fileprivate func clearWebView(_ webView: WKWebView) {
        if self.webView === webView {
            self.webView = nil
        }
    }
}
