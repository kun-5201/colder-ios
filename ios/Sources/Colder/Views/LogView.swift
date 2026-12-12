import SwiftUI
import UIKit

/// 日志页（“我的”页入口）：看全文、一键复制、导出分享 .log、清空。
/// 崩溃后重开 App 进这里，导出日志发回即可定位崩溃前最后一步。
struct LogView: View {
    @State private var text: String = ""
    @State private var exportURL: URL?
    @State private var showClearConfirm = false
    @State private var copied = false

    private var lines: [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("\(lines.count) 行 · \(AppLog.fileSize / 1024) KB")
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: "doc.on.doc")
                        .font(.custom("Kun2017-Regular", size: 13))
                }
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("导出", systemImage: "square.and.arrow.up")
                            .font(.custom("Kun2017-Regular", size: 13))
                    }
                }
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清空", systemImage: "trash")
                        .font(.custom("Kun2017-Regular", size: 13))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if text.isEmpty {
                Spacer()
                Text("暂无日志")
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(.custom("Kun2017-Regular", size: 11))
                                    .foregroundStyle(color(for: line))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(idx)
                            }
                        }
                        .padding(12)
                    }
                    .onAppear {
                        if let last = lines.indices.last {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .navigationTitle("日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新日志")
            }
        }
        .confirmationDialog("清空全部日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                AppLog.clear()
                AppLog.info("日志", "日志已手动清空")
                reload()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear { reload() }
    }

    private func reload() {
        text = AppLog.readAll()
        exportURL = AppLog.exportFileURL()
        copied = false
    }

    private func color(for line: String) -> Color {
        if line.contains("[ERROR]") || line.contains("[CRASH]") { return .red }
        if line.contains("[WARN]") { return .orange }
        return .primary
    }
}
