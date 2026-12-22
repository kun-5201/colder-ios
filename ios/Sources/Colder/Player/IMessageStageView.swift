import SwiftUI

/// iMessage 舞台（用户 2026-12-22 定）：底部输入框逐字显示当前句，
/// 整句显示完后像 iMessage 一样发送成气泡；输入框占位「歌词」。
/// 原生实现，不依赖模组渲染，歌词跟着 PlaybackStore 走。
struct IMessageStageView: View {
    @ObservedObject var engine: PlaybackStore

    private var currentIndex: Int { engine.currentLyricIndex }
    private var sentLines: [LyricLine] {
        guard currentIndex > 0 else { return [] }
        return Array(engine.lyrics.prefix(min(currentIndex, engine.lyrics.count)))
            .filter { !$0.text.isEmpty }
    }
    private var currentLine: LyricLine? {
        guard currentIndex >= 0, currentIndex < engine.lyrics.count else { return nil }
        return engine.lyrics[currentIndex]
    }
    /// 输入框里已打出的字数：有逐字时间按逐字进度，没有按行时长线性。
    private var typedText: String {
        guard let line = currentLine, !line.text.isEmpty else { return "" }
        let t = engine.currentTime
        let chars = Array(line.text)
        if !line.words.isEmpty {
            var count = 0
            for w in line.words {
                let wChars = Array(w.text).count
                if t >= w.start + w.duration {
                    count += wChars
                } else if t > w.start, w.duration > 0 {
                    count += Int(Double(wChars) * (t - w.start) / w.duration)
                    break
                } else { break }
            }
            return String(chars.prefix(min(count, chars.count)))
        }
        let end = currentIndex + 1 < engine.lyrics.count
            ? engine.lyrics[currentIndex + 1].time : line.time + 4
        let span = max(end - line.time, 0.5)
        let ratio = min(max((t - line.time) / span, 0), 1)
        return String(chars.prefix(Int(Double(chars.count) * ratio)))
    }

    var body: some View {
        GeometryReader { geo in
        let landscape = geo.size.width > geo.size.height
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .trailing, spacing: 8) {
                        ForEach(Array(sentLines.enumerated()), id: \.offset) { _, line in
                            bubble(line.text, maxWidth: landscape ? 520 : 300)
                        }
                        Color.clear.frame(height: 1).id("imessage-bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 16)
                    .padding(.top, landscape ? 76 : 90)
                    .padding(.bottom, 12)
                }
                .onChange(of: currentIndex) { _ in
                    withAnimation(.easeOut(duration: 0.3)) {
                        proxy.scrollTo("imessage-bottom", anchor: .bottom)
                    }
                }
                .onAppear { proxy.scrollTo("imessage-bottom", anchor: .bottom) }
            }
            inputBar
        }
        .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.white)
    }

    private func bubble(_ text: String, maxWidth: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 17))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(red: 0.04, green: 0.52, blue: 1.0),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: maxWidth, alignment: .trailing)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color(white: 0.75))
            HStack(spacing: 6) {
                if typedText.isEmpty {
                    Text("歌词")
                        .font(.system(size: 17))
                        .foregroundStyle(Color(white: 0.65))
                } else {
                    Text(typedText)
                        .font(.system(size: 17))
                        .foregroundStyle(.black)
                        .lineLimit(3)
                }
                Spacer(minLength: 0)
                if !typedText.isEmpty {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color(red: 0.04, green: 0.52, blue: 1.0))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color(white: 0.82), lineWidth: 1)
            )
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 26)
        .background(Color.white)
    }
}
