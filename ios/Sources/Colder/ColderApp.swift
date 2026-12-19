import SwiftUI

@main
struct ColderApp: App {
    @StateObject private var state = ColderState.shared

    init() {
        // 日志最先启动：崩溃捕获 + 上次疑似崩溃标记（v1.0.4）。
        AppLog.start()
        // 图片/封面磁盘缓存：下过的不重复下载（上限沿用系统回收）。
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024,
                                   diskCapacity: 512 * 1024 * 1024)
        // 灵动岛已删：启动清理旧版残留 Live Activity。
        LegacyLiveActivityCleanup.endAll()
        // CarPlay：包内已嵌 carplay-audio entitlement + scene 声明；
        // 全能签重签若剥掉受限权限，车机不会出图标、也不会连进来，
        // 日志里只有这行没有「车机已连接」即是被剥/未授权。
        AppLog.info("CarPlay", "启动检查 scene声明=有 entitlement=包内已嵌（重签后是否保留看车机连接日志）")
        // 打开软件自动领取（2026-12-19 用户定）：酷狗概念版听歌达标
        // 自动领会员 + 网易云自动签到。未登录/未达标/今日已领/已签
        // 都静默跳过，只记日志不打扰。
        Task { @MainActor in
            AutoClaimStore.shared.runAll(reason: "打开软件")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                // 状态栏全删：时间/WiFi/信号/电量都不显示（用户 2026-12-11 定）。
                .statusBar(hidden: true)
                .font(.custom("Kun2017-Regular", size: 17))
        }
    }
}
