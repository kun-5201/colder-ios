import SwiftUI

/// 舞台控制器浮层（用户 2026-12-12 定：像 lizikun 一样，齿轮加在
/// 舞台名按钮旁边；选舞台特效和舞台控制器是两个单独入口，不合并）。
///
/// 点齿轮在播放页就地弹出，盖在画面上，不跳页面、歌不停。
/// 调节项来自当前舞台声明的 `window.__stagePanel`（bridge.panelSpec）：
/// range 滑杆 / switch 开关 / select 下拉 / segment 分段，有几个画几个；
/// 没声明调节项的舞台如实显示无可调项，不编假控件。
/// 改一个立即生效（bridge.setSetting 写盘 + postMessage），
/// 设置按舞台编号持久化，切歌不变；恢复默认可用。
struct StageSettingsPanel: View {
    @ObservedObject var bridge: StageBridge
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(bridge.panelSpec?.title ?? bridge.currentForm.name)
                    .font(.custom("Kun2017-Regular", size: 16))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Button("恢复默认") {
                    AppLog.info("舞台", "恢复默认设置：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）")
                    bridge.resetSettings()
                }
                .font(.custom("Kun2017-Regular", size: 13))
                .foregroundStyle(.white.opacity(0.65))
                .accessibilityLabel("恢复默认设置")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                }
                .accessibilityLabel("关闭舞台控制器")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .overlay(alignment: .bottom) {
                Rectangle().fill(.white.opacity(0.09)).frame(height: 1)
            }

            if let spec = bridge.panelSpec, !spec.items.isEmpty {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 14) {
                        ForEach(spec.items) { item in
                            settingRow(item)
                        }
                        Text(footerText(spec))
                            .font(.custom("Kun2017-Regular", size: 13))
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                }
            } else {
                VStack(spacing: 8) {
                    Text("该舞台无可调项")
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("这个舞台没有声明调节参数。")
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 14)
            }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.08).opacity(0.55))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 26, x: 0, y: 12)
        .environment(\.colorScheme, .dark)
        .onAppear {
            // 打开时再读一次声明：舞台刚切/刚 ready 时 panelSpec 可能还没到。
            bridge.fetchPanelSpec()
            AppLog.info("舞台", "打开舞台控制器：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）调节项=\(bridge.panelSpec?.items.count ?? 0)")
        }
    }

    private func footerText(_ spec: StagePanelSpec) -> String {
        if let hint = spec.hint, !hint.isEmpty { return hint }
        return "调完自动记住，切歌不变。"
    }

    @ViewBuilder
    private func settingRow(_ item: StagePanelItem) -> some View {
        switch item.type {
        case "range":
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(item.label ?? item.key)
                        .font(.custom("Kun2017-Regular", size: 15))
                        .foregroundStyle(.white)
                    Spacer()
                    Text(formatNumber(bridge.settingValue(for: item).doubleValue, step: item.step ?? 0.01))
                        .font(.custom("Kun2017-Regular", size: 13))
                        .foregroundStyle(.white.opacity(0.6))
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { bridge.settingValue(for: item).doubleValue },
                        set: { bridge.setSetting(key: item.key, value: .number($0)) }
                    ),
                    in: (item.min ?? 0)...(item.max ?? 1),
                    step: item.step ?? 0.01
                )
                .tint(.white)
            }
        case "switch":
            Toggle(
                item.label ?? item.key,
                isOn: Binding(
                    get: { bridge.settingValue(for: item).boolValue },
                    set: { bridge.setSetting(key: item.key, value: .bool($0)) }
                )
            )
            .font(.custom("Kun2017-Regular", size: 15))
            .foregroundStyle(.white)
            .tint(Color(red: 0.45, green: 0.58, blue: 1.0))
        case "select":
            HStack {
                Text(item.label ?? item.key)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.white)
                Spacer()
                Picker(
                    "",
                    selection: Binding(
                        get: { bridge.settingValue(for: item).stringValue },
                        set: { bridge.setSetting(key: item.key, value: .string($0)) }
                    )
                ) {
                    ForEach(item.options ?? [], id: \.v) { opt in
                        Text(opt.t).tag(opt.v)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .foregroundStyle(.white)
            }
        case "segment":
            VStack(alignment: .leading, spacing: 6) {
                Text(item.label ?? item.key)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.white)
                Picker(
                    item.label ?? item.key,
                    selection: Binding(
                        get: { bridge.settingValue(for: item).stringValue },
                        set: { bridge.setSetting(key: item.key, value: .string($0)) }
                    )
                ) {
                    ForEach(item.options ?? [], id: \.v) { opt in
                        Text(opt.t).tag(opt.v)
                    }
                }
                .pickerStyle(.segmented)
            }
        default:
            HStack {
                Text(item.label ?? item.key)
                    .font(.custom("Kun2017-Regular", size: 15))
                    .foregroundStyle(.white)
                Spacer()
                Text(bridge.settingValue(for: item).stringValue)
                    .font(.custom("Kun2017-Regular", size: 13))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
        }
    }

    private func formatNumber(_ value: Double, step: Double) -> String {
        let decimals = step < 0.01 ? 3 : step < 0.1 ? 2 : step < 1 ? 1 : 0
        return String(format: "%.\(decimals)f", value)
    }
}
