import Foundation

/// 一个舞台形态（或传统播放器）。
struct StageForm: Identifiable, Hashable {
    var id: String { formId }
    let formId: String
    let name: String
    let desc: String
    /// 形态 HTML 文件名（`Resources/stages/` 下）；classic 为 nil（无文件 = 关闭舞台）。
    let fileName: String?
    var isClassic: Bool { formId == "classic" }
}

/// 舞台形态目录：Lizi 舞台全量移植（classic + 全部 89 个形态，含 Folia F01–F19；
/// 名称/描述照 Lizi 的 StageCatalog，文件在 colder `Resources/stages/` 下，含 assets/）。
/// classic 在首位 = 关闭舞台（播放器页只显示深色底 + 封面/歌词）。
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
        StageForm(formId: "031", name: "CSS 立方体", desc: "字被\"贴\"在自转立方体的面上", fileName: "031-css-cube-lyrics.html"),
        StageForm(formId: "048", name: "谢尔宾斯基", desc: "镜头一直在往空洞里掉", fileName: "048-sierpinski-lyrics.html"),
        StageForm(formId: "066", name: "泼墨黏墙", desc: "词团从画外沿弧线砸上墙，黏住、墨点累积、逐字烧亮、换句被风扫走", fileName: "066-thrown-splat.html"),
        StageForm(formId: "067", name: "电蚀刻痕", desc: "电极头沿笔画行进，电弧烧出熔坑，熔渣火花甩出；字是烧出来的槽，不是画上去的", fileName: "067-arc-etch.html"),
        StageForm(formId: "083", name: "霜花结晶", desc: "窗玻璃上的霜从字心向外结晶，字先出现再被霜盖住", fileName: "083-frost.html"),
        StageForm(formId: "099", name: "生物荧光", desc: "荧光素在液体里扩散，字是一圈**正在扩散的荧光前沿**", fileName: "099-bioluma.html"),
        StageForm(formId: "304", name: "童核", desc: "练习本内页：蜡笔小屋、笑脸太阳、背书包走远的人", fileName: "304-kidcore.html"),
        StageForm(formId: "305", name: "钴蓝网格", desc: "瑞士网格与钴蓝单色纪实：封面做成印版，歌词排成账本", fileName: "305-cobalt-grid.html"),
        StageForm(formId: "306", name: "靶心构成", desc: "包豪斯靶心出血：同心环带被声波撕开一道缺口", fileName: "306-bauhaus-target.html"),
        StageForm(formId: "339", name: "超扁平糖果", desc: "糖果粉柠檬黄的平面色块，糖果兽拖着条纹尾迹", fileName: "339-superflat-candy.html"),
        StageForm(formId: "353", name: "酸柠反设计", desc: "满屏酸柠绿与系统默认字体：丑得诚实，字绝对清楚", fileName: "353-acid-lime.html"),
        StageForm(formId: "359", name: "午夜访客", desc: "1999 年凌晨还亮着灯的个人主页，旋转铬骷髅与星空平铺", fileName: "359-midnight-visitor.html"),
        StageForm(formId: "361", name: "载波残影", desc: "停播后的载波：SMPTE 测试卡隔着弧面玻璃，字幕仍在等一句回应", fileName: "361-dead-air-carrier.html"),
        StageForm(formId: "366", name: "霓虹卡匣", desc: "低分辨率等距像素城，套在 16-bit 卡匣包装里", fileName: "366-neon-cartridge.html"),
        StageForm(formId: "368", name: "图库事故", desc: "带水印的握手图库照压着银河脑，一起失控", fileName: "368-stock-meltdown.html"),
        StageForm(formId: "370", name: "剪刀暴动", desc: "复印纸上的绑架信：愤怒被一个字一个字剪下来", fileName: "370-scissor-riot.html"),
        StageForm(formId: "383", name: "裂肉矩阵", desc: "被拉扯变形的人体网格在 300 拍下撕开，带建模手柄", fileName: "383-flesh-matrix.html"),
        StageForm(formId: "396", name: "七寸留声", desc: "旧唱片店灯下的 45 转纸袖套与慢转黑胶", fileName: "396-crate-label.html"),
        StageForm(formId: "398", name: "银球夜", desc: "镜球撒下满室十字星芒，歌词银白带霓虹辉光", fileName: "398-mirrorball-glitz.html"),
        StageForm(formId: "406", name: "冰隙微光", desc: "万年蓝冰的裂缝里，暖光随低频缓缓流过", fileName: "406-glacial-fissure.html"),
        StageForm(formId: "408", name: "音生晶簇", desc: "低音撑开晶格，鼓点催开光丝：三层自相似的分形晶体", fileName: "408-audio-crystal-bloom.html"),
        StageForm(formId: "413", name: "熔心棘冠", desc: "玻璃心脏在暗处融化，30 根钛棘围成冠", fileName: "413-thorn-glass-heart.html"),
        StageForm(formId: "428", name: "热像监控", desc: "红外人形在监控噪点里逐字升温", fileName: "428-thermal-cctv.html"),
        StageForm(formId: "429", name: "晴日手记", desc: "斜阳晒着衣柜门上的拍立得与手写字", fileName: "429-sunlit-diary.html"),
        StageForm(formId: "443", name: "沉纱", desc: "水中真丝裹住闭目浮游的身体", fileName: "443-silk-cavern.html"),
        StageForm(formId: "504", name: "已发送", desc: "歌词是一条条正在打出来的消息", fileName: "504-imessage-lyric.html"),
        StageForm(formId: "505", name: "棱镜阈限", desc: "刚体棱镜切面，正反蒙版镂空歌词", fileName: "505-metalheart-prism.html"),
        StageForm(formId: "506", name: "偏色过境", desc: "歌词从左边滑过，红蓝错位拖出景深", fileName: "506-chroma-pass.html"),
        StageForm(formId: "508", name: "未来已来", desc: "克莱因蓝与铬字硬切，镜头跟着拍子走", fileName: "508-future-is-here.html"),
        StageForm(formId: "509", name: "活字蒙太奇", desc: "每个字都是一次镜头切换", fileName: "509-kinetic-montage.html"),
        StageForm(formId: "510", name: "积木字墙", desc: "歌词化作积木在三维空间砌成墙", fileName: "510-block-wall.html"),
        StageForm(formId: "517", name: "失焦记忆", desc: "3D纵深穿梭与RGB色差景深的情绪独白", fileName: "517-chromatic-pulse.html"),
        StageForm(formId: "518", name: "瞬态撕裂", desc: "高速甩镜畸变与强拍色相爆闪的卡点舞台", fileName: "518-kinetic-whip.html"),
        StageForm(formId: "519", name: "琉璃幻境", desc: "极光流体着色器与水晶折射消散的梦境", fileName: "519-prism-euphoria.html"),
        StageForm(formId: "520", name: "胶片慢门", desc: "王家卫式抽帧慢门残影与琥珀漏光胶片", fileName: "520-amber-shutter.html"),
        StageForm(formId: "521", name: "赛博挽歌", desc: "信号撕裂错位与3D网格俯冲的故障美学", fileName: "521-glitch-requiem.html"),
        StageForm(formId: "522", name: "深海回响", desc: "深海失重漂浮与水波折射光斑的沉浸舞台", fileName: "522-abyssal-echo.html"),
        StageForm(formId: "524", name: "引力坍缩", desc: "黑洞引力透镜畸变与巨物空间运镜的史诗舞台", fileName: "524-monolith-void.html"),
        StageForm(formId: "525", name: "雨夜霓虹", desc: "车窗雨滴物理折射与都市霓虹散景的夜行舞台", fileName: "525-neon-raindrop.html"),
        StageForm(formId: "540", name: "极地冰洞", desc: "3D万年蓝冰晶洞穴内壁折射与极光穿透", fileName: "540-aurora-ice-cavern.html"),
        StageForm(formId: "542", name: "雷暴云砧", desc: "穿梭万米高空积雨云峡谷与云内紫电闪击", fileName: "542-thunderhead-cumulonimbus.html"),
        StageForm(formId: "552", name: "烟雨江南", desc: "乌篷船摇进无尽烟雨，词句落在前方水上", fileName: "552-ink-wash-rain-pavilion.html"),
        StageForm(formId: "557", name: "千禧液态气球", desc: "Y2K充气镀铬金属泡泡字与酸性镭射贴纸空间", fileName: "557-y2k-chrome-inflatable.html"),
        StageForm(formId: "559", name: "落日合成器公路", desc: "80年代复古未来主义网格山脉、烈日切线与超跑狂飙", fileName: "559-synthwave-outrun-highway.html"),
        StageForm(formId: "561", name: "波普网点分镜", desc: "蜘蛛侠平行宇宙式3D美漫分镜框、CMYK半调网点与拟声词炸裂", fileName: "561-halftone-comic-popart.html"),
        StageForm(formId: "563", name: "体素街机厅", desc: "3D发光体素方块世界崩塌重组与16-Bit粒子爆炸", fileName: "563-pixel-arcade-voxel.html"),
        StageForm(formId: "571", name: "酸性液态镀铬", desc: "90年代Rave酸性流光纹理与扭曲液态银异形雕塑", fileName: "571-acid-techno-liquid-metal.html"),
        StageForm(formId: "572", name: "雷霆荆棘", desc: "3D带刺金属荆棘藤蔓缠绕与高压紫电击穿舞台", fileName: "572-barbed-wire-lightning.html"),
        StageForm(formId: "580", name: "丝绒歌剧院", desc: "3D暗红丝绒舞台帷幕开合、追光灯柱与漫天金箔礼花", fileName: "580-red-velvet-theater-curtain.html"),
        StageForm(formId: "582", name: "隧道远光灯", desc: "深夜无限混凝土公路隧道狂飙、顶部钠灯掠过与远光灯眩光", fileName: "582-concrete-tunnel-headlight.html"),
        StageForm(formId: "588", name: "扳机社闪光帧", desc: "Trigger扳机社夸张广角透视、十字星爆发与黑白手绘冲击帧（Impact Frames）", fileName: "588-trigger-impact-frames.html"),
        StageForm(formId: "590", name: "狂乱漫剪", desc: "顶级日漫MMV动态分镜拼贴、半调网点纸张撕裂与高速残影摇晃", fileName: "590-chainsaw-manga-collage.html"),
        StageForm(formId: "603", name: "折曲红绸", desc: "3D超现实雕塑感红色烤漆金属长带在极简暗黑空间中无限穿插", fileName: "603-folded-metal-ribbon-red.html"),
        StageForm(formId: "604", name: "百叶窗黑色电影", desc: "经典好莱坞黑色电影(Film Noir)百叶窗条纹阴影切割、烟雾缭绕与一抹惊艳主色", fileName: "604-monochrome-noir-rain-blind.html"),
        StageForm(formId: "614", name: "非欧传送门", desc: "穿过悬浮3D画框直接看到并冲入完全不同色调与几何形态的平行空间", fileName: "614-non-euclidean-portal-rooms.html"),
        StageForm(formId: "617", name: "水底教室", desc: "沉没在清澈深水中的青春教室课桌椅、丁达尔水波阳光与漂浮气泡", fileName: "617-underwater-classroom-sunbeam.html"),
        StageForm(formId: "621", name: "末日高架桥", desc: "废土斜阳下断裂的3D城市跨海高架桥、漫天蒲公英/辐射光尘与孤独剪影", fileName: "621-apocalyptic-sunset-overpass.html"),
        StageForm(formId: "627", name: "墨线暴走", desc: "红底白环剪纸，黑墨字每句换机位", fileName: "627-ink-line-rush.html"),
        StageForm(formId: "628", name: "纸页快闪", desc: "一个词一页，整页纸跟着快切", fileName: "628-paper-flash.html"),
        StageForm(formId: "629", name: "运动路径", desc: "黑字沿轨迹飞行，彩色线条乱穿", fileName: "629-motion-path.html"),
        StageForm(formId: "631", name: "星轨跟拍", desc: "镜头追着歌词，星空真实视差", fileName: "631-stellar-tracking.html"),
        StageForm(formId: "663", name: "弹簧诗行", desc: "每字一条独立弹簧，逐字错帧破土回弹，五组空间构图随句轮换，字缘微光与液态高光条贴在壁纸引擎背景上运行", fileName: "663-spring-verse.html"),
        StageForm(formId: "664", name: "歌词散字", desc: "当前行逐字淡入、按行种子散开满屏：大号行楷白字与淡紫蓝字，背景是当前歌封面压暗铺底", fileName: "664-lyric-scatter.html"),
        StageForm(formId: "F01", name: "商籁", desc: "海报外框 + 每句一切镜头的 MG 歌词 PV", fileName: "F01-folia-sonnet.html"),
        StageForm(formId: "F02", name: "凝彩", desc: "色块分割构图，鼓点墨染晕开，景深视差", fileName: "F02-folia-tempera.html"),
        StageForm(formId: "F03", name: "绘光", desc: "体积光柱 + 雾 + 线稿场景，歌词被光照亮", fileName: "F03-folia-lumiere.html"),
        StageForm(formId: "F04", name: "花火", desc: "亮色块歌词，烟花与贴纸沿词绽放", fileName: "F04-folia-hanabi.html"),
        StageForm(formId: "F05", name: "町景", desc: "微缩街角，歌词写在 LED 招牌与跑马灯上", fileName: "F05-folia-machi.html"),
        StageForm(formId: "F06", name: "隐喻", desc: "墨团融合 + 半调网屏，每句硬切机位", fileName: "F06-folia-metaphor.html"),
        StageForm(formId: "F07", name: "流光", desc: "单行居中歌词，逐字点亮", fileName: "F07-folia-liuguang.html"),
        StageForm(formId: "F08", name: "心象", desc: "字符散落成云，焦点字被光圈套住", fileName: "F08-folia-cadenza.html"),
        StageForm(formId: "F09", name: "云阶", desc: "歌词逐行向右下错落成阶梯", fileName: "F09-folia-partita.html"),
        StageForm(formId: "F10", name: "浮名", desc: "整首歌词排成文章，镜头穿行其中", fileName: "F10-folia-fume.html"),
        StageForm(formId: "F11", name: "倾诉", desc: "主行水平，副行倾斜", fileName: "F11-folia-tilt.html"),
        StageForm(formId: "F12", name: "回环", desc: "倾斜椭圆轨道，歌词骑环而行", fileName: "F12-folia-claddagh.html"),
        StageForm(formId: "F13", name: "莫奈", desc: "左侧关键字，右侧立绘的海报舞台", fileName: "F13-folia-monet.html"),
        StageForm(formId: "F14", name: "时计", desc: "左侧齿轮钟表盘，右侧歌词", fileName: "F14-folia-pendolo.html"),
        StageForm(formId: "F15", name: "镜台", desc: "多层景深歌词穿行，拍点涟漪", fileName: "F15-folia-diorama.html"),
        StageForm(formId: "F16", name: "雾笺", desc: "雨夜雾窗，指尖写字抹开雾面", fileName: "F16-folia-nebbia.html"),
        StageForm(formId: "F17", name: "影厅", desc: "坐在厅里看荧幕，歌词贴荧幕，换歌换胶片，暂停落幕", fileName: "F17-folia-cinema.html"),
        StageForm(formId: "F18", name: "九龙城寨", desc: "城寨酒吧，LED 大屏逐字点亮，霓虹招牌，全息下一句", fileName: "F18-folia-kowloon.html"),
        StageForm(formId: "F19", name: "车站", desc: "加油站停车场，货车侧屏逐字点亮，双车道过车不断", fileName: "F19-folia-station.html"),
    ]

    static func form(id: String) -> StageForm? {
        all.first { $0.formId == id }
    }

    /// 该形态能不能播（文件在 bundle 里）。
    static func isAvailable(_ form: StageForm) -> Bool {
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
