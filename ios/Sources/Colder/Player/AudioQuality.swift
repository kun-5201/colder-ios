import Foundation
import SwiftUI

/// 音质档位（用户 2026-12-12 定，照 lizikun AudioQuality 体系）：
/// 标准 / 高品质 / 无损 / 高解析，默认高品质。
///
/// 这里只管档位定义和 UserDefaults 读写；取链按档选流在 PlaybackStore
/// 那一路做。实际播出来的档以 `PlaybackStore.streamQuality` 为准
/// （平台没有所选档时实际档可能更低，界面显示实际档，不拿所选档冒充）。
enum AudioQuality: String, CaseIterable, Identifiable {
    case standard
    case high
    case exhigh
    case lossless
    case hires
    case master
    case atmos

    var id: String { rawValue }

    /// 中文名（选择列表、菜单、当前档显示都用这个）。
    var displayName: String {
        switch self {
        case .standard: return "标准 128K"
        case .high: return "高品质 192K"
        case .exhigh: return "极高 320K"
        case .lossless: return "无损 FLAC"
        case .hires: return "高解析 Hi-Res"
        case .master: return "臻品母带"
        case .atmos: return "全景声"
        }
    }

    /// 选择列表里的副标题。只写档位定位，不写具体码率——各平台每档的
    /// 实际码率不一样，写死数字会和实际播放对不上。
    var detail: String {
        switch self {
        case .standard: return "省流量"
        case .high: return "均衡，默认档"
        case .exhigh: return "极高品质"
        case .lossless: return "无损音质"
        case .hires: return "高解析无损"
        case .master: return "母带级（网易 jymaster/QQ 臻品/酷狗蝰蛇，平台没有自动降档）"
        case .atmos: return "全景声（QQ 杜比/空间音频，平台没有自动降档）"
        }
    }

    // MARK: - UserDefaults

    static let defaultsKey = "colder.audioQuality"

    /// 当前所选档：没存过或存的值认不出时回默认高品质。
    static var current: AudioQuality {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let quality = AudioQuality(rawValue: raw) else {
            return .high
        }
        return quality
    }

    /// 选档并记住（重启保留）；日志分类“音质”记一笔，来源分清是
    /// “我的”设置还是播放器菜单选的。
    static func select(_ quality: AudioQuality, source: String) {
        UserDefaults.standard.set(quality.rawValue, forKey: defaultsKey)
        AppLog.info("音质", "选档 来源=\(source) 档位=\(quality.displayName)（\(quality.rawValue)）")
    }
}

/// 音质选择列表（“我的”页点“默认音质”进来）：四档一列，当前档打勾，
/// 点一档即选。选中动作（存 UserDefaults、记日志）由调用方在 onSelect 里做。
struct AudioQualityPickerView: View {
    @Binding var selection: AudioQuality
    var onSelect: (AudioQuality) -> Void

    var body: some View {
        List(AudioQuality.allCases) { quality in
            Button {
                selection = quality
                onSelect(quality)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(quality.displayName)
                            .foregroundStyle(.primary)
                        Text(quality.detail)
                            .font(.custom("Kun2017-Regular", size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if quality == selection {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.blue)
                    }
                }
                .contentShape(Rectangle())
            }
        }
        .navigationTitle("默认音质")
        .navigationBarTitleDisplayMode(.inline)
    }
}
