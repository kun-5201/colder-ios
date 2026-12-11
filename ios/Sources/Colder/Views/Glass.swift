import SwiftUI

/// 液体玻璃（用户 2026-12-11 10:23 定：界面做成液体玻璃效果）。
///
/// iOS 26+ 用 `glassEffect`，低版本用 `ultraThinMaterial` / 深色实底兜底。
/// App 目标 iOS 16+，所有调用都包在 `#available(iOS 26.0, *)` 里，
/// 用 Xcode 26 的 SDK 编得过，低版本跑起来走兜底分支。
struct ColderGlass: ViewModifier {
    var cornerRadius: CGFloat
    var dark: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if dark {
                content.glassEffect(.regular.tint(.black.opacity(0.55)), in: .rect(cornerRadius: cornerRadius))
            } else {
                content.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else if dark {
            content.background(Color(red: 0.078, green: 0.094, blue: 0.157), in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

struct ColderGlassCircle: ViewModifier {
    var dark: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if dark {
                content.glassEffect(.regular.tint(.black.opacity(0.55)), in: .circle)
            } else {
                content.glassEffect(.regular, in: .circle)
            }
        } else if dark {
            content.background(Color.black.opacity(0.45), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

extension View {
    /// 液体玻璃背景（圆角矩形）。dark=true 时是深色玻璃（搜索栏、深色角标用）。
    func colderGlass(cornerRadius: CGFloat = 20, dark: Bool = false) -> some View {
        modifier(ColderGlass(cornerRadius: cornerRadius, dark: dark))
    }

    /// 液体玻璃背景（圆形）。dark=true 时是深色玻璃。
    func colderGlassCircle(dark: Bool = false) -> some View {
        modifier(ColderGlassCircle(dark: dark))
    }
}
