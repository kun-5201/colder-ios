import SwiftUI
import UIKit

// MARK: - 共用小组件（首页 / 搜索页 / 历史页 / “我”页共用）
// 规则：文字先显示、封面后渲染——歌名/歌手是普通 Text 立即出，
// 封面用 AsyncImage 懒加载，加载前显示按歌曲 id 固定取色的渐变底 + 音符。

// MARK: - 封面渐变（按歌曲 id 的字符和固定取色，同一首歌每次同一颜色）
private let coverGradients: [[Color]] = [
    [Color(red: 0.97, green: 0.34, blue: 0.65), Color(red: 1.0, green: 0.35, blue: 0.35)],
    [Color(red: 0.40, green: 0.49, blue: 0.93), Color(red: 0.46, green: 0.29, blue: 0.64)],
    [Color(red: 0.07, green: 0.60, blue: 0.56), Color(red: 0.22, green: 0.94, blue: 0.49)],
    [Color(red: 0.97, green: 0.59, blue: 0.12), Color(red: 1.0, green: 0.82, blue: 0.0)],
    [Color(red: 0.22, green: 0.42, blue: 0.99), Color(red: 0.16, green: 0.28, blue: 1.0)],
    [Color(red: 0.99, green: 0.27, blue: 0.42), Color(red: 0.25, green: 0.37, blue: 0.98)],
    [Color(red: 0.66, green: 0.93, blue: 0.92), Color(red: 0.99, green: 0.84, blue: 0.89)],
    [Color(red: 1.0, green: 0.60, blue: 0.62), Color(red: 0.99, green: 0.81, blue: 0.94)],
]

func gradientForTrack(_ track: Track) -> [Color] {
    let sum = track.id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
    return coverGradients[sum % coverGradients.count]
}

/// 平台配色（“我”页圆点、平台切换 chips 用）。
func platformColor(_ platform: Platform) -> Color {
    switch platform {
    case .netease: return .red
    case .qq: return .green
    case .kugou: return .blue
    case .qishui: return .orange
    case .bodian: return .purple
    case .apple: return .pink
    case .lx: return .teal
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds > 0, seconds < 86400 else { return "" }
    let total = Int(seconds)
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - 封面图
struct CoverImageView: View {
    let track: Track
    var cornerRadius: CGFloat = 12

    var body: some View {
        // 渐变底定尺寸、封面图 overlay 填充并裁剪：AsyncImage scaledToFill
        // 的理想尺寸是原图大小，直接放 ZStack 会溢出网格格子、卡片贴在一起
        // 没间距（首页截图实证），必须 overlay + clipped 锁在格子内。
        LinearGradient(
            colors: gradientForTrack(track),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            if let url = track.coverURL {
                CachedCoverImage(url: url)
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

// MARK: - 推荐卡片（首页网格用：方形封面 + 歌名 + 歌手，封面不压播放按钮）
struct TrackCardView: View {
    let track: Track

    var body: some View {
        // 照确认效果图：方形封面，歌名/歌手在卡片下方居中。
        VStack(alignment: .center, spacing: 0) {
            // 封面方形完整显示，不压播放按钮（用户定：按钮太大盖封面，去掉；
            // 点卡片本身就播）。
            CoverImageView(track: track, cornerRadius: 14)
                .aspectRatio(1, contentMode: .fit)
            // 文字先显示：歌名/歌手是 Text，封面还在加载时也已可见。
            Text(track.title)
                .font(.custom("Kun2017-Regular", size: 14))
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .padding(.top, 7)
            Text(track.artist)
                .font(.custom("Kun2017-Regular", size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
        }
    }
}

// MARK: - 列表行（搜索结果 / 历史 / 最近播放用：封面 + 歌名 + 歌手 · 平台）
struct TrackRowView: View {
    let track: Track

    var body: some View {
        HStack(spacing: 12) {
            CoverImageView(track: track, cornerRadius: 8)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .lineLimit(1)
                Text("\(track.artist) · \(track.platform.displayName)")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            let durationText = formatDuration(track.duration)
            if !durationText.isEmpty {
                Text(durationText)
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// 封面缓存图：内存 NSCache + 磁盘缓存（ColderDiskCache cover 池），
/// 命中直接显示不联网；miss 联网取图成功后落盘。日志记命中。
struct CachedCoverImage: View {
    let url: URL
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .task(id: url) { image = await CoverCacheLoader.shared.image(for: url) }
    }
}

actor CoverCacheLoader {
    static let shared = CoverCacheLoader()
    private let memory = NSCache<NSURL, UIImage>()
    func image(for url: URL) async -> UIImage? {
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        let key = ColderDiskCache.coverKey(for: url)
        if ColderDiskCache.isEnabled,
           let data = ColderDiskCache.data(kind: .cover, key: key),
           let img = UIImage(data: data) {
            memory.setObject(img, forKey: url as NSURL)
            AppLog.debug("缓存", "封面缓存命中 \(AppLog.safeURL(url))")
            return img
        }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000) }
            do {
                var req = URLRequest(url: url); req.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: req)
                if (response as? HTTPURLResponse)?.statusCode == 200,
                   let img = UIImage(data: data) {
                    memory.setObject(img, forKey: url as NSURL)
                    ColderDiskCache.store(data, kind: .cover, key: key)
                    return img
                }
            } catch { continue }
        }
        return nil
    }
}
