import Foundation
import SwiftUI

/// 哲风 cookies：用户在 App 内自己填，只存本机 Keychain，
/// 不内置、不上传、不记日志。填了就带 Cookie+token 拉哲风列表，
/// 没填走匿名 ack token；失效清掉即可。
enum HaoCookieStore {
    private static let account = "haowallpaper-cookie"
    static var cookie: String? {
        let v = ColderKeychain.loadString(account: account)?
            .components(separatedBy: .newlines).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (v?.isEmpty == false) ? v : nil
    }
    static var hasCookie: Bool { cookie != nil }
    @discardableResult
    static func save(_ value: String) -> Bool {
        ColderKeychain.saveString(value.trimmingCharacters(in: .whitespacesAndNewlines),
                                  account: account)
    }
    static func clear() { ColderKeychain.deleteString(account: account) }

    /// 从 cookies 里抠 token：userData（站方双重编码：百分号编码的
    /// JSON 字符串，解一层是 String、再解一层才是字典，哲风 App/
    /// limi 实测同款）里的 token，或裸 token 键。抠不到回 nil。
    /// 旧写法只认一层字典，双重编码时 token 抠不到、原图接口
    /// 静默失败（v1.0.37 真机 cookies=true 却原视频 0/36、原图
    /// 拿不到且无 HTTP 日志，就是这条）。
    static func token(from cookie: String) -> String? {
        for part in cookie.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(kv[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "token", !value.isEmpty { return value }
            if name == "userData", let t = tokenFromUserData(value) { return t }
        }
        // 整串就是 userData 值 / JSON 本身时也认（用户可能只粘了值）。
        if let t = tokenFromUserData(cookie.trimmingCharacters(in: .whitespacesAndNewlines)) { return t }
        // 兜底：整串解码后正则找 "token":"..."（键名带换行/转义时也能抠）。
        var text = cookie
        for _ in 0..<4 {
            guard let d = text.removingPercentEncoding, d != text else { break }
            text = d
        }
        let unescaped = text.replacingOccurrences(of: "\\\"", with: "\"")
        if let r = unescaped.range(of: #""token"\s*:\s*"([^"]+)""#, options: .regularExpression) {
            let m = String(unescaped[r])
            if let q1 = m.lastIndex(of: "\""), q1 > m.startIndex {
                let start = m.index(after: m[..<q1].lastIndex(of: "\"") ?? m.startIndex)
                let t = String(m[start..<q1])
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    private static func tokenFromUserData(_ raw: String) -> String? {
        var text = raw
        for _ in 0..<4 {
            guard let decoded = text.removingPercentEncoding, decoded != text else { break }
            text = decoded
        }
        // 逐层剥：JSON 字典直接取 token；JSON 字符串再解一层。
        for _ in 0..<4 {
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
            if let dict = obj as? [String: Any] {
                if let t = dict["token"] as? String, !t.isEmpty { return t }
                return nil
            }
            if let inner = obj as? String {
                text = inner.removingPercentEncoding ?? inner
                continue
            }
            return nil
        }
        return nil
    }

    /// cookies 里有哪些键名（只记键名不记值，诊断 token 抠不到用）。
    static func cookieNames(_ cookie: String) -> [String] {
        cookie.split(separator: ";").compactMap { part in
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { return nil }
            let name = kv[0].trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
    }
}

struct HaoCookieView: View {
    @State private var text = ""
    @State private var saved = HaoCookieStore.hasCookie
    @State private var message = ""

    var body: some View {
        Form {
            Section {
                Text(saved ? "已保存哲风 cookies（只存本机钥匙串）" : "未填写，走匿名拉取")
                    .foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .frame(minHeight: 120)
                    .font(.system(size: 13, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            } header: {
                Text("哲风 cookies")
            } footer: {
                Text("粘贴 haowallpaper.com 登录后的整串 cookies。只保存在这台手机的钥匙串里，不内置、不上传、不写日志。")
            }
            Section {
                Button("保存") {
                    let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !v.isEmpty else { message = "先粘贴 cookies"; return }
                    if HaoCookieStore.save(v) {
                        saved = true
                        text = ""
                        message = "已保存，下次拉壁纸生效"
                        AppLog.info("壁纸", "哲风 cookies 已保存到本机钥匙串（长度=\(v.count) 键名=\(HaoCookieStore.cookieNames(v).joined(separator: ",")) token抠到=\(HaoCookieStore.token(from: v) != nil)）")
                    } else {
                        message = "保存失败"
                    }
                }
                if saved {
                    Button("清除", role: .destructive) {
                        HaoCookieStore.clear()
                        saved = false
                        message = "已清除，恢复匿名拉取"
                    }
                }
                if !message.isEmpty {
                    Text(message).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("哲风壁纸")
    }
}
