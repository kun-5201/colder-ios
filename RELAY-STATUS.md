# colder v1.0.63 接力状态（2026-12-19，用户 08:41 日志 upload-fdd244ed）

阶段：代码已改完，待推 GitHub CI 编译 → CNB → 软件源 → 源 live 后微信通知。

## 日志核查结论
- 网易试听识别生效（freeTrialInfo 转云盘/LX 整首），未动该逻辑。
- LX CancellationError 84 次全是旧歌：切歌取消后旧任务仍逐个加载 16 个源刷 WARN/ERROR，与当前歌抢 JS 队列；当前歌停下后能成功（gen38/42）。试听/直链兜底是裸 Task 不取消，旧代际继续跑。
- 歌词「超时 >8s」120 次多为切歌取消误报（耗时 0.3-5.8s）。
- 本地壁纸 file:// 加载失败 31 次、竖屏下载失败、静态全源拿不到、视频6秒未就绪全在 v1.0.61 时段（08:02 前）；v1.0.62 后同文件加载成功，该项已修，只做坏图校验加固。
- 抽帧失败 v1.0.62 后仍有：1080x1920 像素不足/Cannot Decode 同条重试 3 次拖时，多为预抽。
- QQ 上报每轮 6 路全回 500003 通道被拒刷屏。

## v1.0.63 (build72) 改动
1. LX 兜底：取消立刻停试其余源，DEBUG 不刷 WARN/ERROR，不计源失败；探活后查取消。取链编排官方/云盘/LX 三段取消静默收尾。试听/直链兜底任务存 fallbackTask，切歌一并取消。
2. 歌词：取消与真超时分开（取消 DEBUG）；QQ/Kugou 歌词、QQ 档位降档、详情、vkey 取消不再刷 WARN/降档。
3. 壁纸：抽帧确定性失败（像素不足/Cannot Decode/落盘失败）一次停；元数据不足 2K 不抽；单条时限 24→12s、源预算 40→20s、预抽 35→15s；竖屏池试 8 条、下载超时 15s；本地图/落盘帧/海报验可解码，坏图删掉重取；横幅优先有海报条目，视频未就绪 ERROR 降 WARN。
4. QQ 听歌上报只试文档构造×双 comm，失败降 DEBUG（待同步队列仍保留退避）。
5. 日志 URL 打码：只记域名+路径首段+扩展名，参数不记，本地文件只记文件名；消息内完整 URL（含 LX 脚本 console.log）统一收缩；Apple catalog 路径去 query。

待真机验：快速连切歌不再刷 CancellationError 且停下那首整首起播、歌词不再误报超时、播放页壁纸速度、抽帧不再拖十几秒、QQ 上报刷屏减少、日志无完整直链。
静态/CI 不是真机验证。

## 交付结果（2026-12-19 09:23 CST）
- 源码 commit 1cc08df4，CI run 50421042754 success，artifact 17282071245。
- IPA colder-1.0.63-b72.ipa 5,812,540 B，SHA256 b68d00f0…cd0b6，包名 app.sunrise9562.malachite5762、版本 1.0.63 build72，二进制含取消/坏图新标记。
- CNB colder-v1.0.63 上传成功，匿名整包下载大小/SHA 一致。
- kun 软件源原地替换只显示 1.0.63，Pages+raw 双路实查均为 1.0.63 CNB 直链（size 5812540）。
- 微信通知在源双路 live 后发，daemon.log 01:23 UTC reply-colder-1063.json sent（156 chars）。
- 待真机验，勿当已修。

## v1.0.64 (build73) 壁纸还是那几张（2026-12-19 10:03 用户报）
根因：播放页选图按比例档+分类+4K+已缓存排序取第一，已下载几张永远最前、预取又顶进缓存；已用排除比本地文件地址 vs 池 CNB 地址从未生效；开幕袋只转12条加速池；横幅池固定序截前240+序号每启动从0；旧60张清单缓存可被当有效池。
改：竖屏3340张持久化洗牌袋逐张不重复（人物:动漫:风景3:2:1交织，重启保留，日志记编号/分类/袋剩余/重复=false），排除按文件名比；清单缓存换v2文件名且要求version>=2且>=1000条，旧60张强制失效联网拉新；横幅全池洗牌不截240、序号持久化续走；开幕全池洗牌（池缓存上限400）。
交付：commit 8ecb8a31，CI 50429954457 success，IPA colder-1.0.64-b73.ipa 5,810,351B SHA256 b1f05db9…e89d7b，包名app.sunrise9562.malachite5762，CNB colder-v1.0.64匿名整包一致，源Pages+raw双路1.0.64。
微信通知：源live后发，两次 prepare failed，失败件 state/failed-sends/reply-colder-1064.json，需用户微信发消息刷新会话后补发。
待真机验：切歌壁纸逐张换新不重复、人物优先、顶部卡片/开幕换图、日志袋剩余递减。静态/CI不是真机验证。

## v1.0.65 (build74) 排行榜第一名封面+酷狗概念版+日志问题（2026-12-19 15:05-15:12 用户定，只出一版）
改：排行榜卡封面=第一名专辑图（酷狗原榜单图标/网易原榜单图/汽水原无图后台逐榜补图，QQ/Apple本已是第一名图，波点无榜单，漫游卡不动）；新增酷狗概念版平台全功能+扫码登录（账号/凭证/设备与酷狗隔离；榜单目录与酷狗共用官方网页目录、账号密码登录与token自动续期未接如实说明）；汽水就地补网页登录+自动重试、pc路径基址修正；酷狗删歌单签名族一致两族试、取链补album参数+status2权益文案；Apple写接口401刷新授权重试（官方不支持删资料库歌单如实提示）；LX源更新镜像+退避、Cannot Open换源2轮、QQ上报指数退避、抽帧持久冷却、QQ MV榜如实提示、汽水player_info缓存跨实例。
交付：commit d99dadf3，CI 50458845248 success，IPA colder-1.0.65-b74.ipa 5,899,189B SHA256 b6e214f0…b0990，包名app.sunrise9562.malachite5762，CNB colder-v1.0.65匿名整包一致，源Pages+raw双路1.0.65。
微信通知：源live后发，prepare failed（会话过期），失败件 state/failed-sends/reply-colder-1065.json，需用户微信发消息刷新后补发。
待真机验：概念版扫码登录与全功能、排行榜第一名封面、汽水补登录、酷狗删歌单、Apple删除提示、播放换源。静态/CI不是真机验证。

## v1.0.66 (build75) 概念版只保留登录听歌领会员（2026-12-19 17:15 用户定）
撤：概念版独立平台页及推荐/搜索/排行榜/漫游/歌单/云盘/喜欢/评论/CarPlay/壁纸平台/歌词来源/内容服务注册，旧历史概念版曲目过滤；枚举保留只为凭证/设备隔离与旧数据解码。
保留/新增：「我的」酷狗概念版扫码登录（账号/凭证/设备隔离、Keychain、过期提示重扫）+ 概念版会员区（今日真实播放进度/180秒达标参考、服务端d_sec/等级、当月已领、概念版与现有酷狗到期、达标领取按钮、结果文案）；真实播放累计自动上报 diff_sec 到 /user/grade/info，领取走 /youth/v1/recharge/receive_vip_listen_song（source_id=90137,receive_day=当日）→/youth/v1/listen_song/upgrade_vip_reward，日志「概念版会员」记进度/达标/每步http/status/err/msg/回包键，不记凭证。权益绑账号、token不通用，同账号现有酷狗是否受益待真机领取后双查到期验证，不编造。
交付：commit 0444ecb8，CI 50470377897/50470377488 success，artifact 17302778445，IPA colder-1.0.66-b75.ipa 5,932,981B SHA256 80bbc3ca…2b2f75，包名app.sunrise9562.malachite5762、1.0.66 build75，二进制含概念版会员/领取接口标记；CNB colder-v1.0.66匿名整包大小/SHA一致；源Pages+raw双路1.0.66 CNB直链 size5932981（源commit cd2a37cd）。
微信通知：源live后发，prepare failed（会话过期），失败件 state/failed-sends/reply-colder-1066.json，保留不重复刷，需用户微信发消息刷新后补发。
待真机验：概念版扫码登录、今日进度累计与上报、达标领取结果、会员到期、本月已领、现有酷狗同账号是否受益、内容面无概念版。静态/CI不是真机验证。

## v1.0.67 (build76) 自动领取合并+概念版歌单合并（2026-12-19 17:56-18:01 用户定，只出一版）
改：①自动领取合并一个功能一个开关（默认开，「我的」自动领取区集中显示）：酷狗概念版听歌达标自动领会员（启动/进我的页/播放达标触发，当天已领不重复，失败30分钟冷却可手动）、网易云打开软件自动签到（dailyTask安卓+网页经验+云贝签到，当天不重复，未登录跳过）、波点/汽水自动检查会员状态——核查无可接官方领取/广告接口（波点每日登录领会员/看广告换1天、汽水看广告解锁都在官方App内），区内如实显示+官方App入口真实观看，绝不伪造广告完成。②酷狗概念版歌单合并显示到酷狗音乐歌单列表（接酷狗歌单后，副标题标酷狗概念版，同名两边都显示，点进取曲播放走概念版账号，概念版未登录只显示酷狗不报错；酷狗未登录概念版已登录也显示）。
交付：commit 0fe3dc0b，CI 50474459339 success，artifact 17303923576，IPA colder-1.0.67-b76.ipa 5,986,331B SHA256 e1084ad7…90aa，包名app.sunrise9562.malachite5762、1.0.67 build76，二进制含自动领取/网易签到/歌单合并标记（ldid缺libplist改zsign ad-hoc签）；CNB colder-v1.0.67匿名整包大小/SHA一致；源Pages+raw双路1.0.67 CNB直链 size5986331（源commit 2a79d8a9）。
微信通知：源live后发，prepare failed（会话过期），失败件 state/failed-sends/reply-colder-1067.json，需用户微信发消息刷新后补发。
待真机验：打开软件自动签到/达标自动领取结果、自动领取开关、波点/汽水状态与官方入口、概念版歌单合并显示与点播。静态/CI不是真机验证。

## v1.0.68 (build77) 日志修复（2026-12-19 18:27 用户日志 upload-655e5b99）
根因：概念版grade 502是把开源项目本地路由名当酷狗上游路径，正确接口 get_grade_info 已核清改；当月已领400同理改 get_month_vip_record，领取参数位置一并修。汽水无榜单目录接口、/luna/pc/charts是详情前缀须带榜单ID，改内置官方4榜+详情解析。听歌时长任何平台真实播放都算（现有实现已全平台累计），界面写明。
交付：IPA colder-1.0.68-b77.ipa 5,988,986B SHA256 14b01533…c803，包名app.sunrise9562.malachite5762；CNB colder-v1.0.68匿名整包大小/SHA一致（接手任务实下复核）；源Pages+raw双路1.0.68 CNB直链。
微信通知：源live后发，prepare failed会话过期，失败件 state/failed-sends/reply-colder-1068.json，需用户微信发消息刷新后补发。
待真机验：概念版进度查询/达标自动领取/当月已领、汽水排行榜出榜、任何平台听歌累计。静态/CI不是真机验证。

## v1.0.69 (build78) 领取加固+直达官方App+换号隔离（2026-12-19 20:28-20:44）
背景：源上 v1.0.68；用户同意深挖波点/汽水官方领取路线，结论无可接接口（波点每日领/看广告、汽水看广告解锁都在官方 App 广告组件内，汽水 ExcitingVideoActivity；bodian-music-api 全端点无会员/任务，qishui-api 无福利/广告，官网无网页活动页）。用户追问听歌领会员：波点免费机制是新用户 90 天福利会员每天登录领、之后每天看 3 个短广告换 1 天，另有签到/任务/金币，均在官方 App 内、无可接接口/网页页；汽水看约 80 秒广告解锁全天畅听，网传签到/听歌 30 分钟打卡多为 SEO 站不可靠，不引用。不能按概念版同款接，不伪造广告观看。
日志证据（colder-log-20261219-203151.log，1.0.68）：概念版 grade 查询 http=200 status=1（20:24-20:31 多次）、今日已领取不重复、汽水 vip=false、波点/汽水检查如实报无可接接口引导官方 App；概念版链路真机已通。
换号根因（用户 20:34 报换号不自动领取）：今日已领取标记 colder.conceptVip.lastClaimDay 是全局单键不分账号，A 号领过误判 B 号今日已领，自动/手动领取全跳过；自动冷却、已上报秒数、服务端 d_sec/等级/当月已领同样全局，登录换号后无重跑检查。日志佐证：20:30 grade d_sec/等级换成另一账号后仍报今日已领取不重复。
改：①领取加固（commit 8deea906：打卡与 grade 解耦、分片上报、成功判定只看领取步、失败显示官方 err/msg）。②直达官方 App（commit 529bc3f2：LSApplicationQueriesSchemes qishui/bodian，openOfficialApp 走 qishui:///bodian:// canOpenURL 判断，没装落 App Store 波点 id1541981555，日志记直达/未装）。③换号隔离（commit b5e8fa2f）：领取标记/冷却/已上报/服务端数据按概念版 userid 分账（colder.conceptVip.acct.<userid>.*），今日秒数是本机真实播放各账号未上报=今日实际-该账号已上报；概念版登录完成/退出立即切账重查，未领且达标自动领；服务端当月记录含今日判该账号已领；忙碌中换号结束后补跑；上报/领取/刷新途中换号结果不串账。旧全局账本不知归属不迁移领取/冷却/已上报。
交付：CI 50488124446 success，artifact 17309841871；IPA colder-1.0.69-b78.ipa 5,998,424B SHA256 ef0248c7…be39fe5，包名 app.sunrise9562.malachite5762、1.0.69 build78、LSApplicationQueriesSchemes=[qishui,bodian]，二进制含直达/未装/分账/当月记录标记；CNB colder-v1.0.69 匿名整包大小/SHA 一致；kun 源原地替换只显示 1.0.69（源 commit 22b68426），Pages+raw 双路实查均为 1.0.69 CNB 直链 size5998424（CDN 传播中曾短暂回旧版，最终双路一致）。
微信通知：源双路 live 后发，daemon.log 12:44 UTC prepare failed（会话过期），失败件 state/failed-sends/reply-colder-1069.json，需用户微信发消息刷新后补发。
待真机验：换号后立即自动领取（未领达标）、切回旧号不重复领、直达波点/汽水官方 App、领取加固。静态/CI 不是真机验证。

## v1.0.70 (build79) 反编译汽水音乐找领取接口（2026-12-19 20:52 用户定）
包：应用宝官方 com.luna.music 22.1.0 APK（125,943,236B，MD5 12ec1ea0…与应用宝公示一致，kun 机器下载 ~/workspace/qishui-decompile/）。21 个 dex 字符串+androguard 定位：RedeemApi.applyFreeVip() 无参数 → POST api.qishui.com/luna/commerce/v2/apply_free_vip；ApplyFreeVipStatus 0成功/1风控/2设备达上限/3今日已领取/13不在活动期，回包 apply_status+toast。无凭证实测：apply_free_vip 回 status_code=1000003 未登录；commerce_info 回 treasure 配置（含 listen_music ack_time）；advert/incentive/config 可达。广告解锁 advert/incentive/retrieve+done 仍须官方 App 真实观看，不伪造。
改：QishuiAPIService.applyFreeVip() 走网页 cookie 同 pc 路；自动领取区汽水打开软件自动领取每日免费会员，当天按账号+日期记不重复、换号分账、失败30分钟冷却，状态文案如实显示；波点不变直达官方 App。
交付：commit 64c10ec6，CI 50491568845 success，artifact 17311835214；IPA colder-1.0.70-b79.ipa 6,001,731B SHA256 534960b2…b9a3，包名 app.sunrise9562.malachite5762，二进制含 apply_free_vip 标记；CNB colder-v1.0.70 匿名整包大小/SHA 一致；kun 源原地替换只显示 1.0.70（源 commit 6c8d094f），Pages+raw 双路实查均为 1.0.70 CNB 直链 size6001731。
微信通知：源双路 live 后排队发送，微信桥 daemon 当时不在运行、未送达，失败件 state/failed-sends/reply-colder-1070.json 保留，需用户微信发消息刷新会话后补发（只补最新版）。
待真机验：装 1.0.70 打开软件汽水自动领取结果（日志「自动领取」apply_status）、今日已领取不重复、会员状态刷新。静态/CI 不是真机验证。

## v1.0.71 (build80) 不跳转官方+点击领取+广告内嵌+长按卡片+关于页版本号（2026-12-19 22:31-22:44 用户定，只出一版）
波点反编译6.0.8（应用宝官方包cn.wenyu.bodian，161,164,577B MD5与条目一致）：advert/free/config状态、activity/v4/new_user/vip/receive/v2新人90天每日领、popup/login/welfare+activity/welfare/receive登录福利已接colder内自动/点击领取；看广告换VIP须官方App内TME广告SDK verifyContent服务端校验，自接穿山甲/优量汇换不到波点VIP，入口已删除不跳转。汽水广告：穿山甲主路奖励归汽水appId第三方接不了；Luna兜底广告素材retrieve+fallback/done/info领post_done_extra，colder内AVPlayer真播满时长+done结算is_valid为准，已接点击看广告（真机实测待验，风控可能判无效）。删：去波点/汽水官方App按钮、openOfficialApp、itms-apps、LSApplicationQueriesSchemes。留：概念版/网易/波点福利/汽水免费会员点击领取+汽水广告内嵌。长按卡片（TrackCardView/TrackRowView共用）：下一首播放插入队列+加入歌单选单，全平台。关于页显示v版本号。
交付：commit f89b6858，CI 50501273196 success，IPA colder-1.0.71-b80.ipa 6,025,205B SHA256 4c034f5c…6b35a，包名app.sunrise9562.malachite5762，二进制含apply_free_vip/advert/free/config/receive/v2/incentive/done、无openOfficialApp/itms-apps；CNB colder-v1.0.71匿名整包大小/SHA一致；源Pages+raw双路1.0.71 CNB直链（源commit f921d0c4）。
微信通知：源live后发，prepare failed会话过期，失败件state/failed-sends/reply-colder-1071.json，只补最新版。
待真机验：波点点击/自动领取结果、汽水广告真播结算is_valid、长按菜单、关于页v1.0.71。静态/CI不是真机验证。

## v1.0.72 (build81) 汽水网页登录补全修复（2026-12-19 23:41 用户日志+无法补全）
日志证据：波点领取真机成功；汽水 apply_free_vip/广告反复报需网页登录；用户打开账号页网页登录补全两次，页面加载 sso/douyin/www.qishui 后无「网页 cookie 已变化」记录，校验从未触发。根因：补全只认 qishui 域 sessionid 且只拼 qishui 域 cookie，抖音域登录会话被丢；隐藏建会话只加载 www.qishui.com 宣传页不落 qishui session；无 session 时静默 return 日志无痕；自动领取区无补全入口，用户只能反复点领取。
改：全域（qishui+douyin）cookie 去重捕获（同名优先 qishui 域）一起验 /luna/pc/me；隐藏建会话 www 与 api.qishui.com/luna/pc/me 双路轮换，session 变化/每约15秒/手动重新校验都触发；cookie 清单（名@域名）与补全每一步记日志；1000016/1000003 允许建会话后同串重验；自动领取区无网页会话或领取报需登录时直达补全入口，补全成功自动重试领取（账号页补全同样）；apply_free_vip/广告不再本地拦截，pc 请求一并带 ticket guard 兜底，1000003 映射需网页登录。cookie 验过落 Keychain，重启保留，扫码重登保留合并。
交付：commit a86388c2，CI 50506876311 success，artifact 17317956334；IPA colder-1.0.72-b81.ipa 6,032,838B SHA256 2bf3bf99…a9ba，包名 app.sunrise9562.malachite5762、1.0.72 build81，二进制含补全清单/隐藏建会话/自动重试标记；CNB colder-v1.0.72 匿名整包大小/SHA 一致；源 Pages+raw 双路 1.0.72 CNB 直链（源 commit 6a0a75df）。
微信通知：源 live 后发，prepare failed 会话过期，失败件 state/failed-sends/reply-colder-1072.json，只补最新版，需用户微信发消息刷新。
待真机验：补全页扫码后自动完成、汽水免费会员领取、看广告、重启后不掉。静态/CI 不是真机验证。

## v1.0.73 (build82) 汽水补全仍失败（2026-12-20 00:19 用户日志 colder-log-20261220-001930）
日志证据：cookie清单61条全抖音域、qishui条数=0；/luna/pc/me反复回HTTP200 status_code=1000006 ERR_REQUEST_FORBIDDEN；apply_free_vip pc POST回http=403字节=0。kun侧无凭证实测：apply_free_vip带pc参数（aid=386088&app_name=luna_pc&device_platform=windows+LunaPC UA）回403空包，裸请求/安卓形态回200 status_code=1000003未登录——403是pc形态被风控，不是缺guard头。
改：commerce/advert改qishuiApp安卓形态请求（无pc query、cookie-only先打，官方回1000003/1000016/1000006且有ticket时带按真实路径签名的ticket-guard重试一次，日志记每路http/status_code/msg）；finishWebLogin pc/me回1000006/1000016/1000003且已有ticket画像时先落网页cookie、领取由commerce回包判定，不再被验资料挡死。
交付：commit 1ccfee85，CI 50510795459 success，artifact 17319406086；IPA colder-1.0.73-b82.ipa 6,039,408B SHA256 d511916c…3782，包名app.sunrise9562.malachite5762、1.0.73 build82，二进制含apply_free_vip/先落网页cookie标记，zip完整；CNB colder-v1.0.73匿名整包大小/SHA一致；kun源Pages+raw双路1.0.73 CNB直链（源commit 1c3d9ef5）。
微信通知：源live后发，prepare failed会话过期，失败件state/failed-sends/reply-colder-1073.json，只补最新版，需用户微信发消息刷新。
待真机验：补全一次成功落盘、汽水免费会员领取apply_status、广告领取、重启不掉。静态/CI不是真机验证。

## v1.0.74 (build83) 进行中（2026-12-20 01:35-01:42 用户多轮定，未上源）
背景：v1.0.73真机汽水补全成功落盘，但apply_free_vip/advert两路均1000006；安卓签名在libmetasec_ml.so黑盒。用户先定删汽水领取/广告入口，随后改向先下iOS版汽水IPA拆签名，能接恢复入口、接不了再删，只出一版。
已改代码（本地，未推GitHub/未上源，推送曾启动已停、CI无新run）：①删自动领取区汽水免费会员/看广告行与点击/自动触发，删applyFreeVip/qishuiAdMaterial/qishuiAdDone/qishuiApp代码路径，网页补全保留（歌单/评论等仍需）文案不再承诺领取；②版本号1.0.74 build83，关于行右侧外面显示v1.0.74（读Bundle自动跟随，关于页内保留）；③搜索历史只记真正提交（键盘搜索/点历史/点热门），防抖自动搜不记、语音碎片不进，存量碎片（前缀链）+去重进页清理，热门/历史区可滚动底部留140，导航栏明确可见标题不被返回按钮压；④我的页底部加120留白段，关于行不被迷你播放器挡。
IPA找包（kun侧非TG渠道）：iOS包名com.soda.music（非com.luna.music）、App Store id1605585211、国区现版22.1.0、447.5MB。decrypt.stream无国区（details/lookup均App not found，抖音国区同样），decrypt.day 403，armconverter无，archive.org无，88ipa只有1.5.0旧版。TG公开频道找到砸壳包：t.me/TrollStoreKios/9431 汽水音乐_20.0.0[🅡星].ipa 197.5MB全量全权限砸壳（另iosrxwy有13.1.0秒过激励版）；TG网页下载走云浏览器env2（主agent派），拿到包后拆：查Frameworks有无metasec类原生签名、strings查apply_free_vip/advert/incentive与X-Argus族/ticket-guard，判定能接恢复入口或按删除路线出v1.0.74上源+微信。
待：IPA到手拆签名结论→定版→CI→CNB→源双路→微信。静态不是真机验证。

## v1.0.74 (build83) 定版交付（2026-12-20 08:13-08:29 用户定，只出一包）
合并：①删汽水/波点领取广告入口、版本号关于行右侧、搜索历史去重清碎片（本地已有改动完整保留，SearchView/BodianAPI 未动）；②动态视频壁纸全删改静态图：首页顶部/开幕/播放页背景/舞台控制器背景全用 CNB 竖屏静态池 3340 张（人物优先 3:2:1 交织、洗牌袋逐张不重复、填满无模糊边），滑切换平台/切歌换图保留；删 LoopingVideoView/PlayerLayerView/WallpaperProxyLoader/抽帧/视频池清单与预取/Looksets/MoeWalls/MyLiveWallpapers/哲风动态与原图代码及 HaoCookieView，静态图本地 file:// 直读保留，日志只记静态图来源/结果；舞台歌词特效保留只删视频背景。③我的页只留我的下载/日志/关于（版本号关于行右侧外面），其余入口全删；自动领取入口删、逻辑保留后台自动恒开（打开软件/播放达标触发，无开关无手动）。
交付：源码 commit a2f0719b，CI 50558833180 success，artifact 17338546790；IPA colder-1.0.74-b83.ipa 5,663,111B SHA256 50a1a827…a37b17，包名 app.sunrise9562.malachite5762、1.0.74 build83、arm64，包内无视频文件，二进制含静态壁纸池/开幕静态图/搜索历史清理/后台自动执行标记，无 looksets/moewalls/mylivewallpapers/haowallpaper/apply_free_vip；CNB colder-v1.0.74 匿名整包下载大小/SHA 一致；kun 源只改 colder 一条（源 commit d4e1da88，deadman 未动），Pages+raw 双路 1.0.74，7 应用链接抽样 206 且总长与源 size 一致。
微信通知：源双路 live 后发，prepare failed 会话过期，失败件 state/failed-sends/reply-colder-1074.json，只补最新版，需用户微信发消息刷新。
待真机验：首页顶部/开幕/播放页/舞台静态图填满显示、滑切换平台与切歌换图不重复、我的页只三项且关于行右侧 v1.0.74、自动领取后台日志、搜索历史。静态/CI 不是真机验证，勿当已修。

## v1.0.75/v1.0.76 (build84/85) 等级+听歌足迹+恢复动态壁纸与配置（2026-12-20 09:40-11:49 用户多轮定）
v1.0.75已上源后用户纠正删视频是deadman、配置误删，v1.0.76同日恢复：动态壁纸（首页顶部/开幕/播放页/舞台背景，Looksets主路线）与我的页全部配置（账号/自动领取概念版+网易/网盘/音源/播放/定时/歌词/下载/缓存/日志/关于，版本号关于行右侧，波点汽水领取保持删除）。
账号行VIP徽章后平台等级（网易user/detail level、QQ主页creator等级字段、酷狗/概念版get_grade_info p_grade、汽水画像等级字段，拿不到不显示，Apple/波点无）+总听歌时长。
听歌足迹：全平台colder整合总时长、周/月/年柱状、已听天数、单曲/音乐人TOP3、唱片墙、海报分享；每日账本+播放历史账本自本版起记重启保留；网易官方eapi /content/activity/listen/data/total与/report{type week/month/year}取总时长/周期/夜猫子/每日明细，字段递归解析并记日志键名待真机核对；曲风/年代/语言无真实字段如实标注。
修加入歌单：长按/播放页弹窗未观察ColderState，loadPlaylists拉到不刷新，已改@ObservedObject。
壁纸候选验证：WaifuX(Wallhaven已接入池；4kwallpapers横屏静态爬站；livewallpapers4free动态仅854x480低于2K)、mengkunsoft 360壁纸API(横屏桌面图、url_mobile空、最新2022)、WallpaperMaker/GiantappMan(Windows本地视频无源接口)、chenpp001(小程序前端apiUrl指127.0.0.1无后端)、kysonzhu(2015旧App无公开接口)——均不接，证据见汇报。
交付v1.0.76：commit a75b5f3d，CI 50577085416 success artifact 17345813177；IPA colder-1.0.76-b85.ipa 6,044,207B SHA256 c06a1d75…38337，包名app.sunrise9562.malachite5762；CNB colder-v1.0.76匿名整包大小/SHA一致；源Pages+raw双路1.0.76（源commit 5a35ba21）。
微信通知prepare failed会话过期未送达，失败件reply-colder-1076.json，只补最新版。
待真机验：动态壁纸各处、我的页配置齐全、等级各平台、足迹官方总时长数值与周月年、加入歌单弹窗出歌单。静态/CI不是真机验证。

## v1.0.77 (build86) QQ等级+足迹官方block解析（2026-12-20 12:14 用户日志）
日志证据：QQ平台等级 level=0 creator键=空（主页接口creator回空），网易level=9酷狗11正常；网易总时长解析秒=9646779对上截图2679小时，周报告周期秒=45960每日条数=0夜猫子无，键含listenTimeDistributionBlock.durationDetails/achievementTitle、topStyleBlock/topAgeBlock/topLanguageBlock/topSongBlock/topArtistBlock。
改：QQ等级换音响力接口music.soundPower.SoundPowerSvr/QueryLevelDetailPage（data.powerInfo.level，musicu同会员口径），主页c6兜底，日志记code/powerInfo键。足迹：durationDetails每日（日期条目或纯数组按startTime顺序）、achievementTitle称号、夜猫子占比（文案xx%晚上/circleTimePeriodDurations夜间占比）、topStyle/Age/Language占比递归解析界面显示（网易官方标注），拿不到仍如实标注。
交付：commit 58012976，CI 50580405658 success artifact 17347925249；IPA colder-1.0.77-b86.ipa 6,061,351B SHA256 8d4a53db…ee94，包名app.sunrise9562.malachite5762、1.0.77 build86，二进制含SoundPowerSvr/QueryLevelDetailPage/achievementTitle标记；CNB colder-v1.0.77匿名整包大小/SHA一致；源Pages+raw双路1.0.77（源commit 3a88deb5）。
微信通知：源live后发，prepare failed会话过期，失败件reply-colder-1077.json，只补最新版，需用户微信发消息刷新。
待真机验：QQ等级显示数值、足迹每日柱状/夜猫子/曲风年代语言。静态/CI不是真机验证。

## v1.0.78 (build87) 听歌足迹点击播放（2026-12-20 12:49 用户报无法点击歌曲）
改：足迹单曲TOP3行改Button，点击播该歌、周期全部歌曲整列作队列；唱片墙封面改Button，点击播该歌、整墙作队列；音乐人TOP3点击播放该音乐人本周期歌曲整列队列。日志记点击播放歌名/平台/队列数。periodTracks由播放历史账本去重聚合（平台/sid/歌名/歌手/专辑/封面）。
交付：commit 50f4edd6，CI 50583102176 success artifact 17348109935；IPA colder-1.0.78-b87.ipa 6,072,028B SHA256 c9576de1…019b8a，包名app.sunrise9562.malachite5762、1.0.78 build87，二进制含点击播放标记；CNB colder-v1.0.78匿名整包大小/SHA一致；源Pages+raw双路1.0.78 CNB直链（源commit 0db152e2）。
微信通知：源live后发，prepare failed会话过期未送达，失败件reply-colder-1078.json，只补最新版，需用户微信发消息刷新。
待真机验：足迹单曲/唱片墙/音乐人点击出声与队列连播。静态/CI不是真机验证。

## v1.0.79 (build88) 排行榜卡片删副标题+汽水榜单1000006（2026-12-20 13:08 用户定+日志）
改：排行榜卡片删副标题（巅峰榜/地区榜灰字）只留榜名，全平台同改（ChartsView boardCard 删 subtitle 行）。汽水4榜 pc GET 带网页cookie+ticket-guard 头恒回1000006（日志 colder-log-20261220-130830）；kun侧无凭证实测 /luna/pc/charts/<id> 匿名直接回50首，改匿名取数（不带cookie/guard头）优先、失败落pc路，日志记匿名 http/status_code。
交付：commit a69fd889，CI 50584728943 success artifact 17349596283；IPA colder-1.0.79-b88.ipa 6,106,268B SHA256 a5629fe0…f29，包名app.sunrise9562.malachite5762、1.0.79 build88，二进制含匿名标记、无巅峰榜/地区榜字样；CNB colder-v1.0.79匿名整包大小/SHA一致；源Pages+raw双路1.0.79 CNB直链（源commit d2b04d06）。
微信通知：源live后发，prepare failed会话过期未送达，失败件reply-colder-1079.json，只补最新版，需用户微信发消息刷新。
待真机验：排行榜卡片只剩榜名、汽水4榜详情出歌与第一名封面。静态/CI不是真机验证。
