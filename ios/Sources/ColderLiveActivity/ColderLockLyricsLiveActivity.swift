import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

/// 锁屏三行歌词卡 + 灵动岛（照用户 2026-12-13 视频，酷狗式）：
/// - 紧凑态（缩小版）：左边当前歌词跑马灯滚动，右边圆形专辑封面。
/// - 展开：左上圆形封面 + 歌名-歌手，下面三行歌词
///   （上一行灰 / 当前行加粗白 / 下一行灰）。
/// - 最小态：歌词跑马灯。
/// - 锁屏卡：三行歌词居中，深色半透底。
/// 封面由扩展按 ContentState 里的 coverURL 自己下载缓存
/// （重签包没有 App Group 容器，共享不了主 App 的图）。
struct ColderLockLyricsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LockLyricsAttributes.self) { context in
            lockScreenCard(context: context)
                .activityBackgroundTint(Color.black.opacity(0.45))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        IslandCover(size: 40, coverURL: context.state.coverURL)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.state.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(context.state.artist)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    threeLines(context: context, currentSize: 17, sideSize: 14)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                }
            } compactLeading: {
                // 左边：当前歌词跑马灯（整行右→左滚动循环）。
                MarqueeLine(text: pillText(context.state),
                            font: .footnote, pointSize: 13, windowChars: 6.5)
            } compactTrailing: {
                // 右边：圆形专辑封面（同步读缓存，没缓存先音符，
                // 后台下载好下一帧歌词推送时换上）。
                IslandCoverSync(size: 28, coverURL: context.state.coverURL)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } minimal: {
                MarqueeLine(text: pillText(context.state),
                            font: .caption2, pointSize: 11, windowChars: 3.5)
            }
            .keylineTint(.white.opacity(0.4))
        }
    }

    private func pillText(_ state: LockLyricsAttributes.ContentState) -> String {
        let line = state.currentLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? state.title : line
    }

    private func lockScreenCard(context: ActivityViewContext<LockLyricsAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                IslandCoverSync(size: 22, coverURL: context.state.coverURL)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("\(context.state.title) - \(context.state.artist)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            threeLines(context: context, currentSize: 20, sideSize: 16)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func threeLines(context: ActivityViewContext<LockLyricsAttributes>,
                            currentSize: CGFloat, sideSize: CGFloat) -> some View {
        VStack(spacing: 7) {
            Text(context.state.prevLine.isEmpty ? " " : context.state.prevLine)
                .font(.system(size: sideSize))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .multilineTextAlignment(.center)
            Text(context.state.currentLine)
                .font(.system(size: currentSize, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(context.state.nextLine.isEmpty ? " " : context.state.nextLine)
                .font(.system(size: sideSize))
                .foregroundStyle(.white.opacity(0.55))
                .lineLimit(1)
                .multilineTextAlignment(.center)
        }
    }
}

/// 歌词跑马灯：整行在固定宽窗口里右→左滚动循环，行首前留约
/// 一字空白。TimelineView 1 秒一 tick、每 tick 走一字宽——这是
/// Live Activity 能跟上的节奏（高帧率 offset 会被系统节流冻住）。
/// offset 是墙钟的纯函数，歌词推送重渲染不会把滚动相位打回头。
struct MarqueeLine: View {
    var text: String
    var font: Font = .footnote
    var pointSize: CGFloat = 13
    var windowChars: CGFloat = 6.5

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
            let m = Self.metrics(for: text, pointSize: pointSize)
            Text(m.scrollText)
                .font(font.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: m.offset(at: timeline.date))
                .frame(width: windowChars * m.charWidth, alignment: .leading)
                .clipped()
        }
    }

    private struct Metrics {
        var scrollText: String
        var charWidth: CGFloat
        var periodSteps: Int

        func offset(at date: Date) -> CGFloat {
            guard periodSteps > 0 else { return 0 }
            let step = Int(date.timeIntervalSinceReferenceDate) % periodSteps
            return -CGFloat(step) * charWidth
        }
    }

    private static func metrics(for text: String, pointSize: CGFloat) -> Metrics {
        let clean = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let line = clean.isEmpty ? "colder" : clean
        let uiFont = UIFont.systemFont(ofSize: pointSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: uiFont]
        let gap = "\u{3000}"
        let charWidth = max((gap as NSString).size(withAttributes: attrs).width, 1)
        let lineWidth = (line as NSString).size(withAttributes: attrs).width
        let periodSteps = max(1, Int(round((lineWidth + charWidth) / charWidth)))
        return Metrics(scrollText: String(repeating: gap + line, count: 4),
                       charWidth: charWidth, periodSteps: periodSteps)
    }
}

/// 扩展自己的封面缓存（内存 + 扩展沙盒磁盘），按 URL 键。
enum IslandCoverCache {
    private static let memory = NSCache<NSString, UIImage>()
    private static var inFlight: [String: Task<UIImage?, Never>] = [:]
    private static let lock = NSLock()

    static func cachedImage(for urlString: String) -> UIImage? {
        if let image = memory.object(forKey: urlString as NSString) { return image }
        guard let fileURL = diskURL(for: urlString),
              let data = try? Data(contentsOf: fileURL),
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: urlString as NSString)
        return image
    }

    static func downloadTask(for urlString: String, url: URL) -> Task<UIImage?, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlight[urlString] { return existing }
        let task = Task<UIImage?, Never> {
            defer {
                lock.lock()
                inFlight.removeValue(forKey: urlString)
                lock.unlock()
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let image = UIImage(data: data) else { return nil }
                memory.setObject(image, forKey: urlString as NSString)
                if let fileURL = diskURL(for: urlString) {
                    try? data.write(to: fileURL, options: [.atomic])
                }
                return image
            } catch {
                return nil
            }
        }
        inFlight[urlString] = task
        return task
    }

    private static func diskURL(for urlString: String) -> URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in urlString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return dir.appendingPathComponent(String(format: "island-cover-%016llx.jpg", hash))
    }
}

/// 同步封面（紧凑态/锁屏用）：只读缓存，没缓存显音符；
/// .task 只启动下载不观察状态，下一帧渲染换上真封面。
struct IslandCoverSync: View {
    var size: CGFloat
    var coverURL: String?

    var body: some View {
        Group {
            if let coverURL, let image = IslandCoverCache.cachedImage(for: coverURL) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(0.12))
            }
        }
        .frame(width: size, height: size)
        .task(id: coverURL) {
            guard let coverURL, let url = URL(string: coverURL),
                  IslandCoverCache.cachedImage(for: coverURL) == nil else { return }
            _ = IslandCoverCache.downloadTask(for: coverURL, url: url)
        }
    }
}

/// 展开态封面：异步加载，到货自动换上。
struct IslandCover: View {
    var size: CGFloat
    var coverURL: String?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(0.12))
            }
        }
        .frame(width: size, height: size)
        .task(id: coverURL) {
            guard let coverURL, let url = URL(string: coverURL) else { return }
            if let cached = IslandCoverCache.cachedImage(for: coverURL) {
                image = cached
                return
            }
            image = await IslandCoverCache.downloadTask(for: coverURL, url: url).value
        }
    }
}
