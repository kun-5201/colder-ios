import SwiftUI
import WebKit

// MARK: - 汽水网页登录（官方页面兜底）
//
// 原生 Passport 流本地复现不了（a_bogus 是 bdms 闭源签名；2026-12-12
// 实测 api.qishui.com/passport/web/get_qrcode/ aid 386088 不带签名回
// error_code=3「缺少参数」，douyin.com 同路径回 4031「当前版本过低」），
// 所以应用内 WKWebView 直达抖音官方扫码登录页 sso.douyin.com
// （2026-12-12 真机：www.qishui.com 打开是宣传页，无登录按钮无二维码，
// 绝不能再开它；sso.douyin.com 本地实测标题「登录抖音短视频」、
// 页面含二维码，桌面 UA）。页面内 JS 自己完成 Passport 取码/轮询/
// a_bogus 签名/2046 二次验证。App 只做三件事：
// 1. 每 3 秒从 WKHTTPCookieStore（含 HttpOnly）收集 qishui/douyin 域 cookie；
// 2. 出现 sessionid 且 cookie 串变化时，调 QishuiAuth.finishWebLogin
//    先 /luna/pc/me 验资料、通过才存钥匙串（未登录的匿名 sessionid 会被
//    资料校验以业务码 1000016 挡下，继续等待，不报错、不落盘）；
// 3. 成功后回调关闭。日志只记 cookie 数量/长度/域名，不记值。

@MainActor
enum QishuiWebSession {
    /// 登出时清掉网页登录留下的 qishui/douyin cookie，避免下次打开
    /// 网页登录页直接以旧账号登录态通过校验。
    static func clearCookies() {
        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { cookies in
            var removed = 0
            for cookie in cookies where isQishuiDomain(cookie.domain) {
                store.delete(cookie)
                removed += 1
            }
            if removed > 0 {
                AppLog.info("登录-汽水", "已清除网页登录 cookie \(removed) 条")
            }
        }
    }

    static func isQishuiDomain(_ domain: String) -> Bool {
        let d = domain.lowercased().hasPrefix(".") ? String(domain.lowercased().dropFirst()) : domain.lowercased()
        return d == "qishui.com" || d.hasSuffix(".qishui.com")
            || d == "douyin.com" || d.hasSuffix(".douyin.com")
    }
}

@MainActor
struct QishuiWebLoginView: View {
    let auth: AuthStore
    var onSuccess: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var statusText = "正在打开抖音扫码登录页…"
    @State private var errorText: String?
    @State private var checking = false
    @State private var finished = false
    /// 上次已验过的 cookie 串哈希：串没变不重复验（匿名 sessionid 阶段
    /// 每 3 秒打一次 /luna/pc/me 没有意义）；登录确认后 cookie 必变。
    @State private var lastCheckedHash: Int?
    @State private var reloadToken = 0
    @State private var targetURL = "https://sso.douyin.com/"
    @State private var navigatedToQishui = false
    @State private var lastFailureAt: Date?
    @State private var failureCount = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text("页面里就是登录二维码：截图后到抖音或汽水音乐的扫一扫里选相册识别，确认后这里会自动完成登录。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                QishuiWebView(reloadToken: reloadToken, targetURL: targetURL) { host in
                    AppLog.info("登录-汽水", "网页登录页面加载完成 host=\(host)")
                    if !finished && !checking {
                        statusText = "请扫页面里的二维码确认（确认后自动完成）"
                    }
                }
                .cornerRadius(12)
                .padding(.horizontal, 8)
                HStack(spacing: 8) {
                    if checking { ProgressView() }
                    Text(statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Button("我已确认，重新校验") {
                    lastCheckedHash = nil
                    errorText = nil
                }
                .buttonStyle(.bordered)
                .disabled(checking)
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .padding(.vertical, 12)
            .navigationTitle("汽水登录（抖音扫码）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(checking)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("重新加载") { reloadToken += 1 }
                        .disabled(checking)
                }
            }
            .interactiveDismissDisabled(checking)
            .task { await pollCookies() }
        }
    }

    // MARK: cookie 轮询与校验

    private func pollCookies() async {
        AppLog.info("登录-汽水", "打开网页登录（直达 sso.douyin.com 扫码登录页）")
        while !Task.isCancelled && !finished {
            await checkCookiesOnce()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
    }

    private func checkCookiesOnce() async {
        guard !checking && !finished else { return }
        let cookies = await Self.allCookies()
        let relevant = cookies.filter { QishuiWebSession.isQishuiDomain($0.domain) && !$0.value.isEmpty }
        let qishuiCookies = relevant.filter { $0.domain.lowercased().contains("qishui.com") }
        let qishuiSession = qishuiCookies.first { $0.name == "sessionid" }
            ?? qishuiCookies.first { $0.name == "sessionid_ss" }
        guard let session = qishuiSession else {
            // 只有抖音域 session 时 /luna/pc/me 回 1000006 ERR_REQUEST_FORBIDDEN
            // （真机实证）：必须先让页面跳到 qishui.com 建立汽水域会话，
            // 只收集 qishui.com cookie 验资料（Coda 同口径）。
            let douyinSession = relevant.first { ($0.name == "sessionid" || $0.name == "sessionid_ss") && $0.domain.lowercased().contains("douyin.com") }
            if douyinSession != nil && !navigatedToQishui {
                navigatedToQishui = true
                targetURL = "https://www.qishui.com/"
                reloadToken += 1
                statusText = "已登录抖音，正在建立汽水会话…"
                AppLog.info("登录-汽水", "只有抖音域 session，跳 qishui.com 建立汽水域会话（不拿抖音 cookie 验 /luna/pc/me）")
            }
            return
        }
        let header = qishuiCookies
            .sorted { $0.name < $1.name }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
        let hash = header.hashValue
        guard hash != lastCheckedHash else { return }
        if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < 30, failureCount >= 2 {
            return
        }
        lastCheckedHash = hash
        AppLog.info("登录-汽水", "网页 cookie 已变化 qishui条数=\(qishuiCookies.count) sessionid域名=\(session.domain) 总长度=\(header.count)，开始验资料")
        checking = true
        statusText = "已检测到汽水登录会话，正在校验资料…"
        defer { checking = false }
        do {
            _ = try await QishuiAuth().finishWebLogin(cookieHeader: header, sessionId: session.value, auth: auth)
            finished = true
            statusText = "登录成功"
            errorText = nil
            onSuccess()
            dismiss()
        } catch let e as AuthError {
            if case .upstream(let code, _) = e, code == "1000016" {
                AppLog.info("登录-汽水", "网页会话尚未登录（业务码 1000016），继续等待扫码确认")
                statusText = "等待扫码确认…（确认后自动完成）"
                errorText = nil
            } else {
                failureCount += 1
                lastFailureAt = Date()
                AppLog.error("登录-汽水", "网页登录校验失败（第\(failureCount)次，30秒内不重复刷）：\(AppLog.scrub(e.localizedDescription))")
                statusText = "校验未通过"
                errorText = e.localizedDescription + "。请确认已在页面扫码并点确认，或返回用原生二维码登录。"
            }
        } catch {
            failureCount += 1
            lastFailureAt = Date()
            AppLog.error("登录-汽水", "网页登录校验失败（第\(failureCount)次）：\(AppLog.scrub(error.localizedDescription))")
            statusText = "校验未通过"
            errorText = error.localizedDescription
        }
    }

    private static func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }
}

// MARK: - WKWebView 承载

private struct QishuiWebView: UIViewRepresentable {
    var reloadToken: Int
    var targetURL: String
    var onPageLoaded: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPageLoaded: onPageLoaded)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        // 桌面 UA：官方 PC 网页版才出扫码登录；移动 UA 可能被导去下 App
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.lastReloadToken = reloadToken
        if let url = URL(string: targetURL) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onPageLoaded = onPageLoaded
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            if let url = URL(string: targetURL) {
                webView.load(URLRequest(url: url))
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onPageLoaded: (String) -> Void
        var lastReloadToken = 0

        init(onPageLoaded: @escaping (String) -> Void) {
            self.onPageLoaded = onPageLoaded
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onPageLoaded(webView.url?.host ?? "未知")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            AppLog.warn("登录-汽水", "网页登录页面加载失败 host=\(webView.url?.host ?? "未知")：\(AppLog.scrub(error.localizedDescription))")
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // 只放行 http/https；唤起 App 的自定义 scheme 一律拦下，
            // 登录全程留在官方页面里完成。
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                decisionHandler(.allow)
            } else {
                AppLog.info("登录-汽水", "网页登录拦截非网页跳转 scheme=\(scheme)")
                decisionHandler(.cancel)
            }
        }

        // 登录/验证可能弹新窗口：同窗口打开，不丢 cookie 上下文
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
