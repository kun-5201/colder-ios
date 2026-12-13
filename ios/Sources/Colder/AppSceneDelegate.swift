import UIKit

/// 默认窗口场景代理：场景清单里声明 UIWindowSceneSessionRoleApplication
/// 时系统按这个类建场景。窗口仍由 SwiftUI WindowGroup 建，这里只记
/// 场景连接/激活日志，核点灵动岛时系统有没有把 App 场景激活起来。
final class AppSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        AppLog.info("场景", "窗口场景连接 role=\(session.role.rawValue) 来源活动=\(connectionOptions.userActivities.count) URL=\(connectionOptions.urlContexts.count)")
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        AppLog.info("场景", "窗口场景已激活")
    }
}
