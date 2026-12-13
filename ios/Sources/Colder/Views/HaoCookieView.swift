import Foundation

/// 哲风 cookies 入口已删（用户 2026-12-14 定）：不再填写/
/// 保存/携带 cookies，哲风只匿名最后兜底/读本地缓存，
/// 不调原图接口。此桩保持旧调用点编译，恒无 cookie。
enum HaoCookieStore {
    static var hasCookie: Bool { false }
    static var cookie: String? { nil }
    static func token(from cookie: String) -> String? { nil }
    static func cookieNames(_ cookie: String) -> [String] { [] }
}
