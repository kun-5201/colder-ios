import SwiftUI
import UIKit

/// 运行日志页（用户 2026-12-26 定照截图样式）：顶部「分类 / 全部」
/// 筛选、「仅显示警告与错误」开关（红）、「最近 N 条（共 M 条）」
/// + 刷新；条目白卡片，时间 + 分类标签 + 级别（警告橙/错误红），
/// 正文黑字。复制/导出/清空收进右上菜单，功能不减。
/// 只改样式，不动日志内容与性能路径。
struct LogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var entries: [LogEntry] = []
    @State private var exportURL: URL?
    @State private var showClearConfirm = false
    @State private var copied = false
    @State private var warningsOnly = false
    @State private var categoryFilter: String? = nil

    private struct LogEntry: Identifiable {
        let id: Int
        let stamp: String
        let level: String
        let category: String
        var message: String

        var levelText: String {
            switch level {
            case "WARN": return "警告"
            case "ERROR": return "错误"
            case "CRASH": return "崩溃"
            case "DEBUG": return "调试"
            default: return "信息"
            }
        }
        var isWarningOrError: Bool {
            level == "WARN" || level == "ERROR" || level == "CRASH"
        }
    }

    private var categories: [String] {
        var seen: [String] = []
        for e in entries where !seen.contains(e.category) { seen.append(e.category) }
        return seen
    }

    /// 筛选后只显示最近 1500 条（照截图口径），总数另报。
    private var shown: [LogEntry] {
        let filtered = entries.filter { e in
            (!warningsOnly || e.isWarningOrError)
                && (categoryFilter == nil || e.category == categoryFilter)
        }
        return Array(filtered.suffix(1500))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                filterCard
                countRow
                if shown.isEmpty {
                    Text(entries.isEmpty ? "暂无日志" : "没有符合筛选的日志")
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(.secondary)
                        .padding(.top, 60)
                } else {
                    entriesCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(Color(red: 0.96, green: 0.96, blue: 0.97).ignoresSafeArea())
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 42, height: 42)
                        .background(Circle().fill(Color.white)
                            .shadow(color: .black.opacity(0.08), radius: 4, y: 1))
                }
                .accessibilityLabel("返回")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        UIPasteboard.general.string = text
                        copied = true
                    } label: {
                        Label(copied ? "已复制" : "复制全部", systemImage: "doc.on.doc")
                    }
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("导出日志", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("日志操作")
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

    /// 顶卡：分类筛选 + 仅显示警告与错误开关。
    private var filterCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("分类")
                    .font(.custom("Kun2017-Regular", size: 16))
                Spacer()
                Menu {
                    Button {
                        categoryFilter = nil
                    } label: {
                        Label("全部", systemImage: categoryFilter == nil ? "checkmark" : "")
                    }
                    ForEach(categories, id: \.self) { cat in
                        Button {
                            categoryFilter = cat
                        } label: {
                            Label(cat, systemImage: categoryFilter == cat ? "checkmark" : "")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(categoryFilter ?? "全部")
                            .font(.custom("Kun2017-Regular", size: 16))
                            .foregroundStyle(.red)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider().padding(.leading, 18)

            HStack {
                Text("仅显示警告与错误")
                    .font(.custom("Kun2017-Regular", size: 16))
                Spacer()
                Toggle("", isOn: $warningsOnly)
                    .labelsHidden()
                    .tint(.red)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(RoundedRectangle(cornerRadius: 22).fill(Color.white))
    }

    private var countRow: some View {
        HStack {
            Text("最近 \(shown.count.formatted()) 条（共 \(entries.count.formatted()) 条）")
                .font(.custom("Kun2017-Regular", size: 16))
                .foregroundStyle(.secondary)
            Spacer()
            Button { reload() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 18))
                    .foregroundStyle(.red)
            }
            .accessibilityLabel("刷新日志")
        }
        .padding(.horizontal, 4)
    }

    private var entriesCard: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { idx, entry in
                entryRow(entry)
                if idx < shown.count - 1 {
                    Divider().padding(.leading, 18)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 22).fill(Color.white))
    }

    private func entryRow(_ entry: LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.stamp)
                    .font(.custom("Kun2017-Regular", size: 14))
                    .foregroundStyle(.secondary)
                Text(entry.category)
                    .font(.custom("Kun2017-Regular", size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(Color(red: 0.93, green: 0.93, blue: 0.94)))
                Text(entry.levelText)
                    .font(.custom("Kun2017-Regular", size: 14))
                    .foregroundStyle(levelColor(entry.level))
                Spacer()
            }
            Text(entry.message)
                .font(.custom("Kun2017-Regular", size: 16))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "WARN": return .orange
        case "ERROR", "CRASH": return .red
        case "DEBUG": return .secondary
        default: return .blue
        }
    }

    private func reload() {
        text = AppLog.readAll()
        entries = Self.parse(text)
        exportURL = AppLog.exportFileURL()
        copied = false
        if let f = categoryFilter, !categories.contains(f) { categoryFilter = nil }
    }

    /// 解析落盘格式 `[yyyy-MM-dd HH:mm:ss.SSS] [LEVEL] [分类] 正文`；
    /// 无头行（多行正文续行/截断标记）并入上一条，首行无头自成一条。
    private static func parse(_ text: String) -> [LogEntry] {
        var out: [LogEntry] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.isEmpty { continue }
            if let e = parseHeader(line, id: out.count) {
                out.append(e)
            } else if !out.isEmpty {
                out[out.count - 1].message += "\n" + line
            } else {
                out.append(LogEntry(id: 0, stamp: "", level: "INFO",
                                    category: "日志", message: line))
            }
        }
        return out
    }

    private static func parseHeader(_ line: String, id: Int) -> LogEntry? {
        // [2026-12-23 15:53:23.168] [WARN] [性能] 正文
        guard line.hasPrefix("[") else { return nil }
        var rest = Substring(line)
        func bracket() -> String? {
            guard rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") else { return nil }
            let value = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = rest[rest.index(after: close)...]
            if rest.hasPrefix(" ") { rest = rest.dropFirst() }
            return value
        }
        guard let stampFull = bracket(),
              stampFull.count >= 19,
              let level = bracket(),
              ["DEBUG", "INFO", "WARN", "ERROR", "CRASH"].contains(level),
              let category = bracket() else { return nil }
        // 显示照截图：MM-dd HH:mm:ss.SSS（去掉年份）。
        let stamp = stampFull.count > 5 ? String(stampFull.dropFirst(5)) : stampFull
        return LogEntry(id: id, stamp: stamp, level: level,
                        category: category, message: String(rest))
    }
}
