import SwiftUI

/// 舞台背景层：放在播放器页封面/歌词背后（不是独立舞台页）。
/// classic（关闭舞台）时只显示深色底，不加载 WKWebView。
/// 舞台形态自己画中央大歌词，原生不另加中央歌词，避免双画。
struct StageView: View {
    @ObservedObject var bridge: StageBridge
    @ObservedObject private var modStore = ModStore.shared

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.10)
            if !modStore.stageModId.isEmpty {
                ModStageView(modId: modStore.stageModId)
                Color.black.opacity(0.25)
            } else if !bridge.currentForm.isClassic {
                StageWebView(bridge: bridge)
                // 压暗一层，保证上面的歌名/歌词/控制行可读。
                Color.black.opacity(0.25)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            AppLog.info("舞台", "舞台层显示：\(bridge.currentForm.name)（\(bridge.currentForm.formId)）")
        }
        .onChange(of: bridge.currentForm) { form in
            AppLog.info("舞台", "舞台切换为：\(form.name)（\(form.formId)）")
        }
    }
}
