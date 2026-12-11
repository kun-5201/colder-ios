import SwiftUI

/// “我”页占位：完整实现见 Views/MeView.swift（分工：登录组 + UI 组）。
/// 登录入口就在这里：5 个平台 + 落雪自定义源，各自扫码登录，凭证进 Keychain。
struct MeView: View {
    @EnvironmentObject private var state: ColderState

    var body: some View {
        NavigationStack {
            List {
                Section("账号") {
                    ForEach(Platform.allCases) { platform in
                        HStack {
                            Text(platform.displayName)
                            Spacer()
                            if let account = state.auth.accounts[platform] {
                                Text(account.nickname).foregroundStyle(.secondary)
                            } else {
                                Text("未登录").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("我的")
        }
    }
}
