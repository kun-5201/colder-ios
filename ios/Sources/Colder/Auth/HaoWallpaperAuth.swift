import Foundation
import SwiftUI
import WebKit

/// 哲风壁纸账号（用户 2026-12-12：cookies 直接内置——不能写进公开
/// 源码/IPA，旧 cookies 已过期；改扫码登录 + 粘贴导入，只存本机
/// Keychain）。登录后 getCompleteUrl 拿 4K/2K 原画质视频；未登录
/// 用匿名 preview（横屏 960x540/竖屏 600x1000），不冒充 4K。
enum HaoWallpaperAuth {
    static var token: String? {
        let t = ColderKeychain.loadDevice(key: "hao.token") ?? ""
        return t.isEmpty ? nil : t
    }
    static var userName: String? {
        let n = ColderKeychain.loadDevice(key: "hao.userName") ?? ""
        return n.isEmpty ? nil : n
    }
    static var isLoggedIn: Bool { token != nil }

    static func logout() {
        _ = ColderKeychain.saveDevice("", key: "hao.token")
        _ = ColderKeychain.saveDevice("", key: "hao.userName")
        AppLog.info("哲风", "哲风账号已退出")
    }

    /// 解析 userData cookie（双重编码兼容）或完整 Cookie 串。
    /// 只返回 token/用户名，cookie 值绝不进日志。
    static func parseUserData(_ raw: String) -> (token: String, userName: String)? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: "userData=") {
            value = String(value[range.upperBound...])
            if let semi = value.firstIndex(of: ";") { value = String(value[..<semi]) }
        }
        let decoded = value.removingPercentEncoding ?? value
        guard let data = decoded.data(using: .utf8),
              let first = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let json: [String: Any]?
        if let dict = first as? [String: Any] {
            json = dict
        } else if let inner = first as? String,
                  let innerData = inner.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any] {
            json = dict
        } else { json = nil }
        guard let json, let token = json["token"] as? String, !token.isEmpty else { return nil }
        return (token, (json["userName"] as? String) ?? "哲风用户")
    }

    @discardableResult
    static func save(token: String, userName: String) -> Bool {
        let ok = ColderKeychain.saveDevice(token, key: "hao.token")
        _ = ColderKeychain.saveDevice(userName, key: "hao.userName")
        AppLog.info("哲风", "哲风账号已保存 用户名=\(userName) token长度=\(token.count) 落盘=\(ok)")
        return ok
    }

    /// 登录后原画质直链：GET getCompleteUrl/<wtId>，token 头鉴权。
    /// 匿名/过期回 401/305，返回 nil 走 preview 并如实记日志。
    static func completeURL(wtId: String) async -> URL? {
        guard let token, !wtId.isEmpty,
              let url = URL(string: "https://haowallpaper.com/link/common/file/getCompleteUrl/\(wtId)")
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(token, forHTTPHeaderField: "token")
        req.setValue("https://haowallpaper.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               text.hasPrefix("http"), let u = URL(string: text) {
                AppLog.info("哲风", "getCompleteUrl 成功 http=\(http) 原画质直链")
                return u
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let s = obj["data"] as? String, s.hasPrefix("http"), let u = URL(string: s) {
                AppLog.info("哲风", "getCompleteUrl 成功 http=\(http) 原画质直链（信封明文）")
                return u
            }
            AppLog.warn("哲风", "getCompleteUrl 未给直链 http=\(http) 字节=\(data.count)（token 可能过期，退 preview）")
            return nil
        } catch {
            AppLog.warn("哲风", "getCompleteUrl 失败：\(error.localizedDescription)，退 preview")
            return nil
        }
    }
}

/// 扫码登录：桌面 UA 打开 haowallpaper.com，自动点登录出微信二维码，
/// 轮询 userData cookie（JS 解析，双重编码兼容）。
struct HaoLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var status = "正在打开哲风壁纸登录页…"
    @State private var webView: WKWebView?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(status).font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                HaoWebView { wv in webView = wv }
            }
            .navigationTitle("哲风壁纸登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task { await poll() }
        }
    }

    private func poll() async {
        for _ in 0..<90 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let webView else { continue }
            _ = try? await webView.evaluateJavaScript(Self.openLoginJS)
            if let result = try? await webView.evaluateJavaScript(Self.readLoginJS) as? String,
               !result.isEmpty,
               let data = result.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let token = obj["token"] as? String, !token.isEmpty {
                HaoWallpaperAuth.save(token: token,
                                      userName: (obj["userName"] as? String) ?? "哲风用户")
                status = "登录成功"
                dismiss()
                return
            }
            status = "请用微信扫页面里的二维码确认"
        }
        status = "等待超时，请重试或用粘贴导入"
    }

    private static let openLoginJS = """
        (function(){
          if (document.querySelector('.wx-login-site, .weixin-login-wrap, #wx-login-container')) return 'open';
          var vis = function(el){ return el && el.getClientRects().length > 0; };
          var lab = document.querySelectorAll('[aria-label="微信登录"]');
          for (var l = 0; l < lab.length; l++) if (vis(lab[l])) { lab[l].click(); return 'clicked'; }
          var caps = document.querySelectorAll('[class*="tr-capsule__ava"]');
          for (var i = 0; i < caps.length; i++) {
            var c = caps[i];
            if (vis(c) && (c.getAttribute('class') || '').indexOf('is-login') >= 0) { c.click(); return 'clicked'; }
          }
          var els = document.querySelectorAll('button, a, div, span');
          for (var j = 0; j < els.length; j++) {
            var el = els[j];
            if (vis(el) && (el.textContent || '').trim() === '登录') { el.click(); return 'clicked'; }
          }
          return 'notfound';
        })()
        """

    private static let readLoginJS = """
        (function(){
          try {
            var m = document.cookie.match(/(?:^|; )userData=([^;]*)/);
            if (!m) return '';
            var o = JSON.parse(decodeURIComponent(m[1]));
            if (typeof o === 'string') o = JSON.parse(o);
            if (!o || typeof o !== 'object' || typeof o.token !== 'string' || !o.token) return '';
            return JSON.stringify({token: o.token, userName: String(o.userName || '')});
          } catch (e) { return ''; }
        })()
        """
}

private struct HaoWebView: UIViewRepresentable {
    var onCreate: (WKWebView) -> Void
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
        if let url = URL(string: "https://haowallpaper.com/") {
            wv.load(URLRequest(url: url))
        }
        DispatchQueue.main.async { onCreate(wv) }
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
