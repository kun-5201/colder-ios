import Foundation
import SwiftUI

/// 哲风 cookies：用户在 App 内自己填，只存本机 Keychain，
/// 不内置、不上传、不记日志。填了就带 Cookie+token 拉哲风列表，
/// 没填走匿名 ack token；失效清掉即可。
enum HaoCookieStore {
    private static let account = "haowallpaper-cookie"
    static var cookie: String? {
        let v = ColderKeychain.loadString(account: account)?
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

    /// 从 cookies 里抠 token：userData（可能双重编码 JSON）里的 token，
    /// 或裸 token=...。抠不到回 nil（列表请求退匿名 token 头+Cookie）。
    static func token(from cookie: String) -> String? {
        for part in cookie.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces)
            let value = String(kv[1]).trimmingCharacters(in: .whitespaces)
            if name == "token", !value.isEmpty { return value }
            if name == "userData" {
                var text = value.removingPercentEncoding ?? value
                for _ in 0..<3 {
                    if let data = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        if let t = obj["token"] as? String, !t.isEmpty { return t }
                        break
                    }
                    guard let decoded = text.removingPercentEncoding, decoded != text else { break }
                    text = decoded
                }
            }
        }
        return nil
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
                        AppLog.info("壁纸", "哲风 cookies 已保存到本机钥匙串（长度=\(v.count)）")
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
