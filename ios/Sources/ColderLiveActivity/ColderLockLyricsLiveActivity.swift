import ActivityKit
import SwiftUI
import WidgetKit

/// 锁屏三行歌词卡（照用户 2026-12-13 酷狗锁屏截图下卡）：
/// 上一行 / 当前行加粗白字 / 下一行，居中，深色半透底。
/// 位置、圆角、材质由系统 Live Activity 决定，App 改不了；
/// 同一张卡也会进灵动岛（紧凑：音符+当前行；展开：三行）。
struct ColderLockLyricsLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LockLyricsAttributes.self) { context in
            lockScreenCard(context: context)
                .activityBackgroundTint(Color.black.opacity(0.45))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    threeLines(context: context, currentSize: 17, sideSize: 14)
                }
            } compactLeading: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(.white)
            } compactTrailing: {
                Text(context.state.currentLine)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 90)
            } minimal: {
                Image(systemName: "music.note")
                    .foregroundStyle(.white)
            }
            .keylineTint(.white.opacity(0.4))
        }
    }

    private func lockScreenCard(context: ActivityViewContext<LockLyricsAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("colder")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.55))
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
