import SwiftUI

/// 平台图标：五平台用 Assets.xcassets 里的品牌图，Apple Music 用苹果符号粉底，
/// （PlatformNetease/PlatformQQ/PlatformKugou/PlatformQishui/PlatformBodian，
/// 自 lizi-ios 同名 imageset 复制，映射与 lizi 一致，别串平台）；
/// 落雪无品牌图，用雪花符号垫品牌色底。
/// 用在“我”页账号行、登录弹窗、账号信息页。
struct PlatformIconView: View {
    let platform: Platform
    var size: CGFloat = 28

    /// Assets.xcassets 里的 imageset 名；落雪没有，回 nil 走符号绘制。
    private var assetName: String? {
        switch platform {
        case .netease: return "PlatformNetease"
        case .qq: return "PlatformQQ"
        case .kugou, .kugouLite: return "PlatformKugou"
        case .qishui: return "PlatformQishui"
        case .bodian: return "PlatformBodian"
        case .apple: return nil
        case .lx: return nil
        case .dj: return nil
        }
    }

    var body: some View {
        Group {
            if let assetName {
                Image(assetName)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(platformColor(platform))
                    .overlay(
                        Image(systemName: platform == .apple ? "applelogo" : platform == .dj ? "music.note.list" : "snowflake")
                            .font(.system(size: size * 0.55))
                            .foregroundStyle(.white)
                    )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        .accessibilityLabel(platform.displayName)
    }
}
