# colder v1.0.61 接力状态（2026-12-19 03:00 CST 核查）

结论：v1.0.61 已交付上源，前一接力实际已完成大部，本次逐项实测确认，未重做。

- CNB wallpaper-portrait-v1：3604 个资产；manifest.json v2 共 3340 条（人物456/动漫1915/风景969，人物排前），总大小约2.86GB，只含 file/width/height/cat/size，无原站地址；清单文件全部在 CNB 资产中，另有263个旧资产不在清单（App 不拉）。匿名抽查4张 Range 206、JPEG 头正常。
- IPA：CNB colder-v1.0.61/colder-1.0.61-b70.ipa 匿名整包下载 5,813,262 B，SHA256 335faaae…5142d，与本地 dist/colder-1.0.61-b70.ipa 一致；Info.plist 包名 app.sunrise9562.malachite5762、版本1.0.61 build70；二进制含竖屏壁纸池/wallpaper-portrait-v1/填满标记。
- 软件源：Pages 与 raw 双路 colder 均为1.0.61，downloadURL 指向 CNB 直链，size 5813262，只显示最新版。
- 微信通知：daemon.log 2026-12-19 02:03 CST reply-colder-1061.json sent（93 chars）。注：通知时间早于源 versionDate 02:46，未重复补发以免双发。
- 代码：人物优先排序、顶部卡16:9高度+resizeAspectFill、播放页 scaledToFill、开幕/舞台 fillCard、背景降采样、预取大小校验、清单去重均在源码中。
- 待真机验：闪退是否解决、填满效果、3340张池加载速度、人物优先实际轮换。静态/CI不是真机验证。
