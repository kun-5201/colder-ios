import Foundation

/// 一个舞台形态（或传统播放器）。
struct StageForm: Identifiable, Hashable {
    var id: String { formId }
    let formId: String
    let name: String
    let desc: String
    /// 形态 HTML 文件名（`stages/` 下）；classic 为 nil（无文件 = 关闭舞台）。
    let fileName: String?
    var isClassic: Bool { formId == "classic" }
}

/// 舞台形态目录：从 Lizi 移植的子集（只含已复制进 colder `stages/` 的 10 个文件，
/// 504「已发送」手机破版已删入口（模组版 lizi-imessage-504 代替））。classic 在首位 = 关闭舞台（播放器页只显示深色底 + 封面/歌词）。
enum StageCatalog {
    /// 上次用的形态（`colder.stage.formId`，与 Lizi 的键分开）。
    static let lastStageKey = "colder.stage.formId"
    /// 默认形态：第一个舞台（用户定：默认开第一个舞台）。
    static let defaultFormId = "001"

    static let all: [StageForm] = [
        StageForm(formId: "classic", name: "关闭舞台", desc: "大封面 + 歌词面板", fileName: nil),
        StageForm(formId: "001", name: "粒子歌词", desc: "粒子在不同地方聚成词，镜头移过去", fileName: "001-particle-lyrics.html"),
        StageForm(formId: "002", name: "星际歌词", desc: "一路飞过去，一句一句穿过", fileName: "002-starfield-lyrics.html"),
        StageForm(formId: "008", name: "静雪", desc: "雪碰到笔画就粘住，唱完被横风吹散", fileName: "008-snow-lyrics.html"),
        StageForm(formId: "010", name: "余烬", desc: "字是上升气流里的驻波，一直在被重建", fileName: "010-embers-lyrics.html"),
        StageForm(formId: "012", name: "光行洞穴", desc: "每句词是一条在洞里向你飞来的弧面字带", fileName: "012-cave-lyrics.html"),
        StageForm(formId: "020", name: "网格地平线", desc: "字是一叠立在网格上的灯柱，被一道扫描前沿逐个点亮", fileName: "020-grid-horizon-lyrics.html"),
        StageForm(formId: "027", name: "代码雨", desc: "雨不是背景，雨是光栅写入器", fileName: "027-code-rain-lyrics.html"),
        StageForm(formId: "519", name: "琉璃幻境", desc: "极光流体着色器与水晶折射消散的梦境", fileName: "519-prism-euphoria.html"),
        StageForm(formId: "imessage", name: "iMessage", desc: "输入框逐字打当前句，整句显示完发送成气泡", fileName: nil),
        StageForm(formId: "664", name: "歌词散字", desc: "当前行逐字淡入、按行种子散开满屏：大号行楷白字与淡紫蓝字，背景是当前歌封面压暗铺底", fileName: "664-lyric-scatter.html"),
    ]

    static func form(id: String) -> StageForm? {
        all.first { $0.formId == id }
    }

    /// 该形态能不能播（文件在 bundle 里）。
    static func isAvailable(_ form: StageForm) -> Bool {
        if form.formId == "imessage" { return true }
        guard let fileName = form.fileName else { return false }
        return Bundle.main.url(forResource: fileName, withExtension: nil, subdirectory: "stages") != nil
    }

    /// 读上次用的形态 id（没有 / 不可用时回默认 001）。
    static func savedFormId() -> String {
        let v = UserDefaults.standard.string(forKey: lastStageKey) ?? ""
        if let form = form(id: v), isAvailable(form) { return v }
        return defaultFormId
    }

    static func saveFormId(_ id: String) {
        UserDefaults.standard.set(id, forKey: lastStageKey)
    }
}
