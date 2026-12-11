import SwiftUI

@main
struct ColderApp: App {
    @StateObject private var state = ColderState.shared

    init() {
        // 日志最先启动：崩溃捕获 + 上次疑似崩溃标记（v1.0.4）。
        AppLog.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                // 状态栏全删：时间/WiFi/信号/电量都不显示（用户 2026-12-11 定）。
                .statusBar(hidden: true)
        }
    }
}
