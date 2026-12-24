import SwiftUI

/// 登录页：入口在“我”页，UI 组直接调用 `LoginSheet(platform:)`。
/// 要求调用方在视图层级里注入 `.environmentObject(ColderState)`
/// （ColderApp 已在根视图注入，`state.auth` 即登录态）。
/// 扫码页状态机：loading → waiting → scanned（已扫，带昵称）→ expired（刷新按钮）
/// → saving（禁止交互关闭）→ success（关闭）/ failed。
/// 轮询随视图消失取消；过期不自动换码，由用户点刷新。
@MainActor
struct LoginSheet: View {
    let platform: Platform

    init(platform: Platform) {
        self.platform = platform
    }

    @EnvironmentObject private var state: ColderState
    @Environment(\.dismiss) private var dismiss

    @State private var flow: (any QRLoginFlow)?
    @State private var phase: Phase = .loading
    @State private var pollTask: Task<Void, Never>?
    @State private var errorMessage: String?
    /// 打开时已是登录态：拦截不取码、不出二维码（正常走向在 MeView
    /// 已分流到账号信息页，这里是防其他入口误弹的兜底）。
    /// 只在 startFlow 里按打开瞬间判定，扫码登录成功后不会翻成这个状态。
    @State private var alreadyLoggedIn = false
    /// 汽水网页登录兜底（官方页面 WKWebView，见 QishuiWebLoginView）
    @State private var showWebLogin = false
    @State private var webSupplemented = false

    private enum Phase: Equatable {
        case loading
        case waiting
        case scanned(nickname: String?)
        case expired
        case saving
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                PlatformIconView(platform: platform, size: 56)
                Text(platform.displayName)
                    .font(.headline)
                if alreadyLoggedIn {
                    Text("已登录\(state.auth.accounts[platform].map { "：\($0.nickname)" } ?? "")，\(platform == .dj ? "无需重复登录" : "无需扫码")")
                        .foregroundColor(.secondary)
                    if platform == .qishui {
                        // ticket 已登录仍可能缺网页 cookie（榜单/
                        // 歌单写操作被挡）：这里能直接补，不用退出。
                        Text(webSupplemented || QishuiAPIService.hasStoredWebSession
                             ? "网页登录已补全，排行榜和歌单操作可用。"
                             : "排行榜、自建歌单详情、新建/删除歌单还要补一次网页登录，不用退出当前账号。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        Button("网页登录汽水（补全）") {
                            AppLog.info("登录", "已登录汽水打开网页登录补全")
                            showWebLogin = true
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("关闭") { dismiss() }
                        .buttonStyle(.borderedProminent)
                } else if platform == .dj {
                    DJLoginSection()
                } else if platform == .apple {
                    AppleMusicLoginSection()
                } else if platform == .lx {
                    // 落雪自定义源无需登录（用户自己加源）
                    Text("落雪自定义源无需登录")
                        .foregroundColor(.secondary)
                    Text("在设置里添加自定义源脚本即可使用。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    qrArea
                    statusLine
                    if phase == .expired {
                        Button("重新获取二维码") { refreshQR() }
                            .buttonStyle(.borderedProminent)
                    }
                    if case .failed(let message) = phase {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                        Button("重新获取二维码") { refreshQR() }
                            .buttonStyle(.bordered)
                    }
                    Text(flow?.scanHint ?? "")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    if platform == .qishui {
                        // 汽水兜底：扫码链任何一步失败都能改走官方网页登录
                        Button("网页登录（抖音扫码页）") {
                            AppLog.info("登录", "汽水改走网页登录兜底 当前阶段=\(AppLog.scrub(String(describing: phase)))")
                            stopPolling()
                            showWebLogin = true
                        }
                        .buttonStyle(.bordered)
                        .disabled(phase == .saving)
                    }
                }
                Spacer()
            }
            .padding(.top, 24)
            .navigationTitle("登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(phase == .saving)
                }
            }
            .interactiveDismissDisabled(phase == .saving)
            .sheet(isPresented: $showWebLogin, onDismiss: {
                if alreadyLoggedIn {
                    // 补全入口进来的：关掉网页页后停在本页显示状态，
                    // 不连带关掉登录页、更不重新取码。
                } else if state.auth.isLoggedIn(platform) {
                    // 网页登录成功：连登录页一起关
                    dismiss()
                } else if !alreadyLoggedIn {
                    // 网页登录没登上就关掉：恢复扫码轮询（重新取码）
                    refreshQR()
                }
            }) {
                QishuiWebLoginView(auth: state.auth) {
                    webSupplemented = true
                    AppLog.info("登录", "汽水网页登录成功\(alreadyLoggedIn ? "（补全）" : "，关闭登录页")")
                }
            }
            .task { startFlow() }
            .onDisappear { stopPolling() }
        }
    }

    // MARK: 二维码区

    @ViewBuilder
    private var qrArea: some View {
        ZStack {
            if let flow {
                if let content = flow.qrContent {
                    QRCodeImage(content: content, size: 220)
                } else if let data = flow.qrImageData {
                    QRImageDataView(data: data, size: 220)
                } else {
                    ProgressView()
                        .frame(width: 220, height: 220)
                }
            } else {
                ProgressView()
                    .frame(width: 220, height: 220)
            }
            // 已扫：毛玻璃遮罩 + 绿勾 + “请在手机上确认”；过期：遮罩 + 刷新提示
            switch phase {
            case .scanned:
                RoundedRectangle(cornerRadius: 12)
                    .fill(.ultraThinMaterial)
                    .frame(width: 220, height: 220)
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.largeTitle)
                                .foregroundColor(.green)
                            Text("已扫码，请在手机上确认")
                                .font(.caption)
                        }
                    )
            case .expired:
                RoundedRectangle(cornerRadius: 12)
                    .fill(.ultraThinMaterial)
                    .frame(width: 220, height: 220)
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("二维码已过期")
                                .font(.caption)
                        }
                    )
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch phase {
        case .loading:
            Text("正在获取二维码…").foregroundColor(.secondary)
        case .waiting:
            Text("等待扫码…").foregroundColor(.secondary)
        case .scanned(let nickname):
            if let nickname, !nickname.isEmpty {
                Text("已扫码：\(nickname)，请在手机上确认").foregroundColor(.green)
            } else {
                Text("已扫码，请在手机上确认").foregroundColor(.green)
            }
        case .expired:
            Text("二维码已过期，请刷新").foregroundColor(.orange)
        case .saving:
            HStack(spacing: 8) {
                ProgressView()
                Text("正在保存登录…")
            }
        case .failed:
            Text("登录失败").foregroundColor(.red)
        }
    }

    // MARK: 流程驱动

    private func makeFlow() -> (any QRLoginFlow)? {
        switch platform {
        case .netease: return NeteaseAuth()
        case .qq: return QQAuth()
        case .kugou: return KugouAuth()
        case .kugouLite: return KugouAuth(platform: .kugouLite)
        case .qishui: return QishuiAuth()
        case .bodian: return BodianAuth()
        case .apple, .lx, .dj: return nil
        }
    }

    private func startFlow() {
        AppLog.info("登录", "打开登录页 平台=\(platform.displayName)")
        guard !state.auth.isLoggedIn(platform) else {
            // 已登录还弹到登录页：拦截，不取码不出二维码。
            alreadyLoggedIn = true
            AppLog.warn("登录", "已登录却打开登录页，拦截不取码 平台=\(platform.displayName) 走向=已登录提示")
            return
        }
        guard platform != .lx, platform != .apple, platform != .dj else {
            AppLog.info("登录", "\(platform.displayName)不走扫码登录，不取码")
            return
        }
        guard flow == nil else {
            AppLog.debug("登录", "登录页 flow 已存在（平台=\(platform.displayName)），不重复取码")
            return
        }
        flow = makeFlow()
        refreshQR()
    }

    private func refreshQR() {
        stopPolling()
        phase = .loading
        errorMessage = nil
        guard let flow else {
            AppLog.warn("登录", "刷新二维码但 flow 为空 平台=\(platform.displayName)")
            return
        }
        AppLog.info("登录", "开始取二维码 平台=\(platform.displayName)")
        pollTask = Task { @MainActor in
            do {
                try await flow.fetchQR()
                guard !Task.isCancelled else { return }
                AppLog.info("登录", "取二维码成功 平台=\(platform.displayName) 内容码=\(flow.qrContent != nil) 图片码=\(flow.qrImageData != nil) 轮询间隔=\(flow.pollInterval)s")
                phase = .waiting
                await pollLoop(flow: flow)
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError { return }
                AppLog.error("登录", "取二维码失败 平台=\(platform.displayName)：\(AppLog.scrub(error.localizedDescription))")
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func pollLoop(flow: any QRLoginFlow) async {
        // 判死上限：连续失败 8 次、或总时长超 3 分钟，报错停轮，
        // 不能抛错一律继续轮、永不判死（二维码早过期了还在转圈）。
        let startedAt = Date()
        var consecutiveFailures = 0
        var lastLoggedState = ""
        AppLog.debug("登录", "开始轮询扫码状态 平台=\(platform.displayName) 间隔=\(flow.pollInterval)s")
        while !Task.isCancelled {
            if Date().timeIntervalSince(startedAt) > 180 {
                AppLog.error("登录", "扫码轮询超时（>180s）平台=\(platform.displayName)，停轮")
                phase = .failed("扫码超时，请重新获取二维码")
                return
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(flow.pollInterval * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            do {
                let state = try await flow.pollOnce()
                consecutiveFailures = 0
                // 只在状态变化时记，避免每轮刷屏
                let stateName: String
                switch state {
                case .waiting: stateName = "waiting"
                case .scanned(let nickname): stateName = "scanned(带昵称=\(!(nickname ?? "").isEmpty))"
                case .expired: stateName = "expired"
                case .confirmed: stateName = "confirmed"
                case .failed(let message): stateName = "failed:\(message)"
                }
                if stateName != lastLoggedState {
                    lastLoggedState = stateName
                    AppLog.info("登录", "扫码状态变化 平台=\(platform.displayName) 状态=\(AppLog.scrub(stateName))")
                }
                switch state {
                case .waiting:
                    phase = .waiting
                case .scanned(let nickname):
                    phase = .scanned(nickname: nickname)
                case .expired:
                    phase = .expired
                    return
                case .confirmed:
                    await finish(flow: flow)
                    return
                case .failed(let message):
                    phase = .failed(message)
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError { return }
                // 单轮网络抖动不判死：继续下一轮；连续 8 次失败判死停轮
                consecutiveFailures += 1
                AppLog.warn("登录", "扫码轮询单轮失败 平台=\(platform.displayName) 连续失败=\(consecutiveFailures)/8：\(AppLog.scrub(error.localizedDescription))")
                if consecutiveFailures >= 8 {
                    AppLog.error("登录", "扫码轮询连续失败 8 次判死 平台=\(platform.displayName)，停轮")
                    phase = .failed("轮询多次失败：\(error.localizedDescription)，请重新获取二维码")
                    return
                }
                if case .scanned(_) = phase {
                    // 已扫状态不被一轮抖动打回等待
                } else {
                    phase = .waiting
                }
            }
        }
    }

    private func finish(flow: any QRLoginFlow) async {
        phase = .saving
        AppLog.info("登录", "扫码已确认，开始换凭证/保存 平台=\(platform.displayName)")
        do {
            let account = try await flow.finishLogin(auth: state.auth)
            AppLog.info("登录", "登录保存成功 平台=\(platform.displayName) 昵称=\(account.nickname) vip=\(account.vipLabel ?? "无/未知")")
            dismiss()
        } catch {
            AppLog.error("登录", "换凭证/保存失败 平台=\(platform.displayName)：\(AppLog.scrub(error.localizedDescription))")
            phase = .failed(error.localizedDescription)
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        flow?.cancel()
    }
}


/// Apple Music 登录区：StoreKit 系统授权（不扫码），公开网页 token
/// 自动现抠，用户自贴开发者 token 可选且优先（只存本机钥匙串）。
@MainActor
private struct AppleMusicLoginSection: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appleAuth = AppleMusicAuth.shared
    @State private var busy = false
    @State private var message: String?
    @State private var pastedToken = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("用设备 Apple ID 授权登录，订阅有效即可整首播放；资料库、官方歌词、喜欢同步也走这个登录。")
                .font(.caption).foregroundColor(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal)
            Text("状态：\(appleAuth.isLoggedIn ? "已登录" : "未登录") · \(appleAuth.subscriptionText)\(appleAuth.storefrontText.isEmpty ? "" : " · 地区 \(appleAuth.storefrontText)")")
                .font(.caption).foregroundColor(.secondary)
            if let message {
                Text(message).font(.caption).foregroundColor(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal)
            }
            Button(busy ? "授权中…" : "用 Apple ID 授权登录") {
                busy = true; message = nil
                Task { @MainActor in
                    let result = await appleAuth.signIn()
                    busy = false
                    message = result.message
                    if result.success {
                        state.auth.setAccount(.init(
                            platform: .apple, nickname: "Apple Music",
                            avatarURL: nil,
                            vipLabel: result.subscriptionValid ? "订阅有效" : "订阅未确认"))
                        MembershipStore.shared.refresh(platform: .apple, force: true)
                        dismiss()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy)
            Divider().padding(.horizontal)
            Text(appleAuth.hasPastedDevToken
                 ? "已保存自贴开发者 token（优先使用）"
                 : "开发者 token 默认用公开网页 token 自动现抠；有自己的可粘贴（优先使用，只存本机）")
                .font(.caption).foregroundColor(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal)
            SecureField("粘贴开发者 token（可选）", text: $pastedToken)
                .textFieldStyle(.roundedBorder).padding(.horizontal)
            HStack(spacing: 12) {
                Button("保存 token") {
                    appleAuth.savePastedDevToken(pastedToken)
                    pastedToken = ""
                    message = "已保存到本机钥匙串"
                }.buttonStyle(.bordered)
                if appleAuth.hasPastedDevToken {
                    Button("清除自贴 token", role: .destructive) {
                        appleAuth.savePastedDevToken("")
                        message = "已清除，改用公开网页 token"
                    }.buttonStyle(.bordered)
                }
            }
        }
        .task { _ = await appleAuth.deviceStorefrontCode() }
    }
}


/// DJ串烧登录区：手机号 + 短信验证码（发码/登录见 DJAuth）。
@MainActor
private struct DJLoginSection: View {
    @EnvironmentObject private var state: ColderState
    @Environment(\.dismiss) private var dismiss
    @State private var phone = ""
    @State private var code = ""
    @State private var sending = false
    @State private var loggingIn = false
    @State private var countdown = 0
    @State private var message: String?
    @State private var isError = false

    var body: some View {
        VStack(spacing: 16) {
            Text("用 DJ串烧集账号的手机号登录，验证码短信发送。")
                .font(.caption).foregroundColor(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal)
            TextField("手机号", text: $phone)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .textFieldStyle(.roundedBorder).padding(.horizontal)
            HStack(spacing: 12) {
                TextField("验证码", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .textFieldStyle(.roundedBorder)
                Button(countdown > 0 ? "\(countdown)s 后重发" : (sending ? "发送中…" : "获取验证码")) {
                    sendCode()
                }
                .buttonStyle(.bordered)
                .disabled(sending || countdown > 0 || phone.filter { $0.isNumber }.count < 7)
            }
            .padding(.horizontal)
            if let message {
                Text(message).font(.caption)
                    .foregroundColor(isError ? .red : .secondary)
                    .multilineTextAlignment(.center).padding(.horizontal)
            }
            Button(loggingIn ? "登录中…" : "登录") { login() }
                .buttonStyle(.borderedProminent)
                .disabled(loggingIn || phone.filter { $0.isNumber }.count < 7 || code.isEmpty)
        }
    }

    private func sendCode() {
        sending = true; message = nil
        Task { @MainActor in
            do {
                try await DJAuth.sendSMS(phone: phone)
                message = "验证码已发送，请查收短信"
                isError = false
                countdown = 60
                while countdown > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    countdown -= 1
                }
            } catch {
                message = error.localizedDescription
                isError = true
                AppLog.warn("登录-DJ串烧", "发码失败：\(AppLog.scrub(error.localizedDescription))")
            }
            sending = false
        }
    }

    private func login() {
        loggingIn = true; message = nil
        Task { @MainActor in
            do {
                _ = try await DJAuth.loginBySMS(phone: phone, code: code, auth: state.auth)
                MembershipStore.shared.refresh(platform: .dj, force: true)
                dismiss()
            } catch {
                message = error.localizedDescription
                isError = true
                AppLog.warn("登录-DJ串烧", "登录失败：\(AppLog.scrub(error.localizedDescription))")
            }
            loggingIn = false
        }
    }
}
