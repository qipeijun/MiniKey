import CoreImage
import CryptoKit
import CoreImage.CIFilterBuiltins
import SwiftUI

private extension Device {
    var pendingPairingReference: String {
        let identity = [receiverKey ?? "", pin, user].joined(separator: "|")
        return "pairing.pending." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }
}

@MainActor struct Editor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: Device
    var openImportByDefault: Bool = false
    var devices: [Device] = []
    let onSave: (Device) -> Bool

    @State private var invite: PairingInvite?
    @State private var confirmedOnMac = false
    @State private var showingCode = false
    @State private var paired = false
    @State private var submitting = false
    @State private var startAfterScan = false
    @State private var pairingNote = ""
    @State private var pairingJob: Task<Void, Never>?
    @State private var conflict = false
    @Environment(\.scenePhase) private var phase
    @State private var cameraUnavailable = false
    @State private var openedScanner = false
    @State private var importExpanded = false
    @State private var failed = false
    @State private var publicKey = ""
    @State private var pairingError = false
    @State private var showControllerQR = false
    @State private var transfer = ""
    @State private var badTransfer = false
    @State private var badReceiverQR = false
    @State private var scanTransfer = false
    @State private var scanReceiverKey = false

    var body: some View {
        NavigationStack {
            Form {
                if let invite {
                    guidedPairing(invite)
                } else {
                    if draft.pin.isEmpty && draft.user.isEmpty {
                        importSection
                    }
                    basicIdentitySection
                    routeSection
                    pairingSection
                }

                if conflict {
                    Section {
                        Text("已保存的 Mac 身份、账户或模式不一致。请先核对原设备，未覆盖配对。")
                            .foregroundStyle(.orange)
                    }
                }
                if failed {
                    Section {
                        Label("无法保存，请先结束未决操作，并检查本机存储或钥匙串权限。", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .autocorrectionDisabled()
            #if os(iOS)
                .textInputAutocapitalization(.never)
            #endif
            .navigationTitle(invite != nil ? "配对 Mac" : (draft.pin.isEmpty && draft.user.isEmpty ? "添加设备" : "设备设置"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if !paired {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { stopPairing(); dismiss() } }
                }
                if invite == nil || (confirmedOnMac && !paired) {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            if onSave(draft.trimmed) { dismiss() } else { failed = true }
                        }
                        .fontWeight(.semibold)
                        .disabled(
                            !draft.trimmed.valid || (invite != nil && (!confirmedOnMac || publicKey.isEmpty))
                                || (!(draft.receiverKey ?? "").isEmpty && !draft.hasReceiver))
                    }
                }
            }
            .onDisappear { stopPairing() }
            .onChange(of: phase) { _, state in
                if state == .background && submitting {
                    stopPairing()
                    pairingNote = "已暂停，返回后可重新核验授权。"
                }
            }
            .onAppear {
                guard openImportByDefault, !openedScanner else { return }
                openedScanner = true
                #if os(iOS)
                    startScanner()
                #else
                    importExpanded = true
                #endif
            }
            .sheet(isPresented: $showControllerQR) {
                KeyQRCard(
                    title: "控制端公钥",
                    subtitle: "在目标 Mac「接收重启」中粘贴此公钥以长期信任本设备。",
                    publicKey: publicKey
                )
            }
            #if os(iOS)
                .sheet(isPresented: $scanTransfer, onDismiss: connectAfterScan) {
                    scannerSheet(title: "扫码配对 Mac") { payload in
                        scanTransfer = false
                        badTransfer = false
                        if let value = PairingInvite.decode(payload) {
                            beginPairing(value)
                        } else if let d = DeviceTransfer.draft(from: payload) {
                            draft = d
                            invite = nil
                            publicKey = ""
                            confirmedOnMac = false
                            importExpanded = false
                        } else {
                            badTransfer = true
                        }
                    }
                }
                .sheet(isPresented: $scanReceiverKey, onDismiss: connectAfterScan) {
                    scannerSheet(title: "扫描目标 Mac 接收公钥") { payload in
                        scanReceiverKey = false
                        let cleaned = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let value = PairingInvite.decode(cleaned) {
                            if draft.pin.isEmpty && draft.user.isEmpty {
                                beginPairing(value)
                            } else if draft.receiverKey == value.receiver || draft.receiverKey == nil,
                                draft.user == value.user, draft.pin == value.fingerprint,
                                draft.recovery == value.mode {
                                beginPairing(value)
                                badReceiverQR = false
                            } else {
                                badReceiverQR = true
                            }
                        } else if ReceiverTrust.validKey(cleaned) {
                            draft.receiverKey = cleaned
                            badReceiverQR = false
                        } else {
                            badReceiverQR = true
                        }
                    }
                }
            #endif
        }
        #if os(macOS)
            .frame(minWidth: 500, idealWidth: 530, minHeight: 620, idealHeight: 660)
        #endif
    }

    private func beginPairing(_ value: PairingInvite) {
        stopPairing()
        startAfterScan = false
        if devices.contains(where: { $0.id == draft.id }), let receiver = draft.receiverKey,
            receiver != value.receiver {
            conflict = true
            return
        }
        let current = draft.receiverKey == value.receiver && !draft.pin.isEmpty ? [draft] : []
        let saved = devices.contains { $0.receiverKey == value.receiver }
        guard var merged = value.merging(saved ? devices : current) else {
            conflict = true
            return
        }
        // 扫码后关闭页面或应用被中断，下一次仍使用同一条钥匙串记录。
        if !saved, value.fingerprint != nil {
            let ref = merged.pendingPairingReference
            if let raw = UserDefaults.standard.string(forKey: ref), let id = UUID(uuidString: raw),
                !devices.contains(where: { $0.id == id }) {
                merged.id = id
            }
        }
        conflict = false
        draft = merged
        startAfterScan = value.canConnectAfterScan(merged)
        invite = value
        pairingNote = ""
        publicKey = ""
        pairingError = false
        confirmedOnMac = false
        failed = false
    }

    // 等扫码页关闭再触发系统授权，避免相机与生物识别同时占用前台。
    private func connectAfterScan() {
        guard startAfterScan, let invite, phase == .active else { return }
        startAfterScan = false
        submitPairing(invite)
    }

    private func generateControllerKey() {
        do {
            publicKey = try Pairing.publicKey(controller: draft)
            draft.controllerKey = publicKey
            pairingError = false
        } catch { pairingError = true }
    }

    private func stopPairing() {
        pairingJob?.cancel()
        pairingJob = nil
        showingCode = false
        submitting = false
    }

    private func submitPairing(_ value: PairingInvite) {
        guard !submitting, phase == .active, draft.trimmed.valid else { return }
        showingCode = false
        failed = false
        let scanned = draft.trimmed
        submitting = true
        pairingNote = "正在核对 Mac 身份"
        pairingJob = Task {
            defer {
                if !Task.isCancelled {
                    submitting = false
                    showingCode = false
                }
            }
            let verified = await TargetVerifier().verify(scanned)
            guard !Task.isCancelled else { return }
            guard verified == .verified else {
                pairingNote = verified == .mismatch ? "SSH 指纹不符，已停止配对。"
                    : "无法验证 Mac，请检查远程登录、所选网络和本地网络权限。"
                return
            }
            guard phase != .background, draft.trimmed == scanned else { return }
            if publicKey.isEmpty {
                if let cached = scanned.controllerKey, ReceiverTrust.validKey(cached) {
                    publicKey = cached
                } else {
                    generateControllerKey()
                }
            }
            guard !publicKey.isEmpty else { pairingNote = ""; return }
            let target = draft.trimmed
            if !devices.contains(where: { $0.id == target.id }) {
                UserDefaults.standard.set(target.id.uuidString, forKey: target.pendingPairingReference)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            var waiting = false
            repeat {
                let state = await target.pairingState(token: value.token ?? "")
                guard !Task.isCancelled, phase != .background else { return }
                switch state {
                case .allowed:
                    confirmedOnMac = true
                    pairingNote = "Mac 已确认授权"
                    if onSave(target) {
                        UserDefaults.standard.removeObject(forKey: target.pendingPairingReference)
                        paired = true
                    } else { failed = true }
                    return
                case .denied:
                    pairingNote = "未获授权。请在 Mac 刷新配对码后重新扫描。"
                    return
                case .changed:
                    pairingNote = "接收端身份不符，已停止配对。"
                    return
                case .waiting:
                    waiting = true
                    showingCode = true
                    pairingNote = "两边的配对码一致时，在 Mac 上点「允许这台手机」。"
                case .unknown:
                    if !waiting {
                        pairingNote = "未收到回执，请检查 Mac 是否已升级、正在接收且配对码有效。"
                        return
                    }
                    pairingNote = "正在等待 Mac 恢复接收"
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            } while ContinuousClock.now < deadline
            pairingNote = "等待超时。若已在 Mac 确认，请重新核验。"
        }
    }

    @ViewBuilder private func guidedPairing(_ value: PairingInvite) -> some View {
        Section {
            VStack(spacing: 18) {
                Image(systemName: paired ? "checkmark.circle.fill" : "laptopcomputer.and.iphone")
                    .font(.system(size: 58, weight: .medium))
                    .foregroundStyle(MKTheme.brand)
                    .accessibilityHidden(true)
                VStack(spacing: 6) {
                    Text(paired ? "配对完成" : (showingCode ? "请在 Mac 上允许" :
                        (submitting ? "正在连接" : (failed ? "保存失败" : "连接这台 Mac"))))
                        .font(.title2.bold())
                    Text(value.name).foregroundStyle(.secondary)
                }
                if paired {
                    Text("这台 iPhone 已获授权。每次重启仍需你单独确认。")
                    PrimaryActionButton(title: "完成", systemImage: "checkmark") { dismiss() }
                } else if submitting {
                    if showingCode, let token = value.token {
                        Text(Pairing.comparisonCode(publicKey, token: token))
                            .font(.title.monospaced().bold()).tracking(3)
                            .padding(.horizontal, 20).padding(.vertical, 12)
                            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 14))
                    } else { ProgressView() }
                    Text(pairingNote)
                } else if value.fingerprint == nil {
                    Text("请在 Mac 上开启远程登录，再重新扫码。")
                } else if pairingError {
                    Text("请检查本机的生物识别设置，再试一次。")
                } else if !pairingNote.isEmpty && !failed {
                    Text(pairingNote)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
            .animation(.easeInOut(duration: 0.2), value: paired)
        }
        if !paired && !submitting {
            Section {
                if value.route == .relay {
                    TextField("节点小宝映射 IP", text: $draft.relay)
                        .disabled(submitting)
                        .onChange(of: draft.relay) { _, _ in confirmedOnMac = false }
                    Text("填写节点小宝「自定义组网」中指向这台 Mac 的映射 IP。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !draft.relay.isEmpty && MKAddress(draft.trimmed.relay, 1) != 1 {
                        Text("映射地址无效，请核对私网 IPv4。").foregroundStyle(.orange)
                    }
                }
                if value.fingerprint != nil && !confirmedOnMac {
                    PrimaryActionButton(title: pairingNote.isEmpty ? "连接 Mac" : "重新连接",
                        systemImage: "arrow.right.circle", disabled: !draft.trimmed.valid) {
                        submitPairing(value)
                    }
                }
                DisclosureGroup("连接详情") {
                    LabeledContent("连接方式", value: value.route.title)
                    if let name = value.magicDNS { LabeledContent("自动换址", value: name) }
                    LabeledContent("恢复方式", value: value.mode.title)
                    Text(value.mode.guidance).font(.caption)
                    LabeledContent("登录账户", value: value.user)
                    LabeledContent("Mac 地址", value: value.host)
                    LabeledContent("接收公钥", value: shortKeyPreview(value.receiver))
                    if let pin = value.fingerprint {
                        Text(pin).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
        }
        if !publicKey.isEmpty && !submitting && !confirmedOnMac {
            Section {
                DisclosureGroup("手动配对") {
                    Text("在 Mac「接收重启」的手动配对中粘贴公钥，确认后返回核验。")
                    CopyButton(text: publicKey, title: "复制手机公钥")
                    Text(publicKey).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        if !paired && !submitting {
            Section {
                #if os(iOS)
                    Button("重新扫码") { startScanner() }
                    if cameraUnavailable || badTransfer {
                        Text(cameraUnavailable ? "无法使用相机，请检查相机权限。" : "未识别到有效的配对码，请重试。")
                            .foregroundStyle(.orange)
                    }
                #endif
                Button("返回手动添加") {
                    draft = Device()
                    publicKey = ""
                    invite = nil
                    confirmedOnMac = false
                    pairingError = false
                    failed = false
                    conflict = false
                }
            }
        }
    }

    // MARK: - 1. 快速导入

    private var importSection: some View {
        Section {
            #if os(iOS)
                Button { startScanner() } label: {
                    Label("扫码配对 Mac", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                Text("在 Mac 打开归航 → 接收重启，用手机扫描配对码。也支持扫描旧设备的迁移码。")
                    .font(.caption).foregroundStyle(.secondary)
                if cameraUnavailable {
                    Text("相机不可用，请检查相机权限或手动填写。").foregroundStyle(.orange)
                } else if badTransfer && !importExpanded {
                    Text("未识别到配对码或迁移码，请重新扫描。").foregroundStyle(.orange)
                }
            #endif
            DisclosureGroup("粘贴已有设备资料", isExpanded: $importExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("粘贴设备资料 JSON", text: $transfer, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.system(.callout, design: .monospaced))

                    HStack(spacing: 10) {
                        Button("粘贴") {
                            if let raw = MKClipboard.paste() { transfer = raw }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("填入预览") {
                            if let d = DeviceTransfer.draft(from: transfer) {
                                draft = d
                                publicKey = ""
                                transfer = ""
                                badTransfer = false
                                importExpanded = false
                            } else {
                                badTransfer = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MKTheme.brand)
                        .controlSize(.small)
                        .disabled(transfer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if badTransfer {
                        Text("无法读取二维码或资料，请检查相机权限、格式和地址。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Text("导入仅预填名称、地址、账户与线路，导入后仍需核对并填写 SSH 主机指纹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - 2. 基本信息与主机指纹

    private var basicIdentitySection: some View {
        let trimmed = draft.trimmed
        let hostAllowsMapped: Int32 =
            (RoutePlanner.select(trimmed) == .netbird
                || (trimmed.recovery == .managed && RoutePlanner.select(trimmed) == .tail)) ? 1 : 0
        let hostInvalid = !trimmed.host.isEmpty && MKAddress(trimmed.host, hostAllowsMapped) != 1
        let pinInvalid = !trimmed.pin.isEmpty && !trimmed.pin.hasPrefix("SHA256:")

        return Section {
            TextField("名称，如家里的 Mac mini", text: $draft.name)
            TextField(
                draft.route == .netbird ? "目标 Mac 的 NetBird IPv4" : "目标内网 IPv4，如 192.168.1.20",
                text: $draft.host
            )
            .font(.system(.body, design: .monospaced))
            if hostInvalid {
                Text("请填写有效的私网或组网 IPv4 地址。")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            TextField("Mac 账户短名称（whoami 输出）", text: $draft.user)
                .font(.system(.body, design: .monospaced))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("ED25519 主机指纹")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button {
                        if let raw = MKClipboard.paste() {
                            draft.pin = MKFingerprintParser.extract(from: raw)
                        }
                    } label: {
                        Label("智能粘贴", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                TextField("SHA256:…", text: $draft.pin, axis: .vertical)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(2...4)

                if pinInvalid {
                    Text("指纹需以 SHA256: 开头（可直接粘贴整行 ssh-keygen 输出，将自动提取）。")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if draft.saved {
                    Text("修改账户或指纹会移除已保存的本机快捷解锁记录。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 2)

            DisclosureGroup("在目标 Mac 获取账户名与指纹命令") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("在目标 Mac 终端执行以下只读命令，点右侧按钮即可一键复制：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    CommandSnippet(command: "whoami")
                    CommandSnippet(command: "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("基本信息与主机身份")
        }
    }

    // MARK: - 3. 连接路径与启动检查

    private var routeSection: some View {
        let trimmed = draft.trimmed
        let relayInvalid = draft.route == .relay && !trimmed.relay.isEmpty && MKAddress(trimmed.relay, 1) != 1

        return Section {
            Picker("连接方式", selection: $draft.route) {
                ForEach(Route.allCases) { r in Text(r.title).tag(r) }
            }
            .onChange(of: draft.route) { _, _ in draft.automaticRoute = false }

            Text(
                draft.recovery == .managed && draft.route == .tail
                    ? "只有经实测可在登录窗口自动联网的客户端才适用于单机模式。"
                    : draft.route.help
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if draft.route == .netbird {
                Link(
                    "安装 NetBird 系统服务（目标 Mac）",
                    destination: URL(string: "https://docs.netbird.io/get-started/install/macos")!)
                Link(
                    "登录前联网 · Connect on Startup",
                    destination: URL(string: "https://docs.netbird.io/client/connect-on-startup")!)
            }

            if draft.route == .relay {
                TextField("节点小宝映射 IP", text: $draft.relay)
                    .font(.system(.body, design: .monospaced))
                if relayInvalid {
                    Text("请填写有效的节点小宝映射 IPv4 地址。")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Toggle(
                    "准备网络时打开节点小宝",
                    isOn: Binding(
                        get: { draft.openRelayShortcut == true },
                        set: { draft.openRelayShortcut = $0 }))
                if draft.openRelayShortcut == true {
                    Toggle(
                        "目标不可达时自动打开一次",
                        isOn: Binding(
                            get: { draft.promptRelayOnFailure == true },
                            set: { draft.promptRelayOnFailure = $0 }))
                }
                Text("需先在快捷指令中创建 MiniKey Relay（动作：打开节点小宝）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if draft.route == .tail {
                Toggle(
                    "连接失败时运行 MiniKey Connect",
                    isOn: Binding(
                        get: { draft.useShortcut == true },
                        set: { draft.useShortcut = $0 }))
                Text("建议优先开启 Tailscale 按需连接；若已有其他 VPN，请关闭备用快捷指令。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let last = draft.lastVerifiedRoute {
                Toggle(
                    "沿用上次核验的线路（\(last.title)）",
                    isOn: Binding(
                        get: { draft.automaticRoute == true },
                        set: { draft.automaticRoute = $0 }))
            }

            Toggle("检查屏幕共享是否启动", isOn: $draft.watch)
        } header: {
            Text("连接路径与启动检查")
        } footer: {
            Text("屏幕共享检测仅读取服务问候，不发送密码，也不等同于桌面已登录或 UU 在线。")
        }
    }

    // MARK: - 4. 远程重启与长期配对

    private var pairingSection: some View {
        Section {
            Picker("恢复方式", selection: Binding(get: { draft.recovery }, set: { draft.mode = $0 })) {
                ForEach(RecoveryMode.allCases, id: \.self) { m in Text(m.title).tag(m) }
            }

            Text(draft.recovery.guidance)
                .font(.caption)
                .foregroundStyle(.secondary)

            if draft.recovery != .untested {
                if draft.recovery == .managed {
                    if !draft.watch {
                        Label("单机演练需要开启「检查屏幕共享是否启动」。", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Link(
                        "了解 Password Utility 的支持条件",
                        destination: URL(
                            string: "https://twocanoes.com/knowledge-base/password-utility-admin-guide/")!)
                } else {
                    Link(
                        "节点小宝 · 自定义组网说明",
                        destination: URL(
                            string:
                                "https://iepose.com/helpcenter_v3/docs/7.2-%E8%87%AA%E5%AE%9A%E4%B9%89%E7%BB%84%E7%BD%91.html"
                        )!)
                }

                // 步骤 A：导出控制端公钥
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("1. 本机控制端公钥")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if publicKey.isEmpty {
                            Button("生成 / 显示") {
                                generateControllerKey()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MKTheme.brand)
                            .controlSize(.small)
                        }
                    }

                    if pairingError {
                        Text("配对密钥不可用，请确认应用签名与生物识别设置。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !publicKey.isEmpty {
                        Text(publicKey)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        HStack(spacing: 10) {
                            CopyButton(text: publicKey, title: "复制公钥")
                            Button {
                                showControllerQR = true
                            } label: {
                                Label("二维码", systemImage: "qrcode")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(MKTheme.subtleFill, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)

                            ShareLink(item: publicKey) {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(MKTheme.subtleFill, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 4)

                // 步骤 B：填入目标 Mac 接收公钥
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("2. 目标 Mac 接收公钥")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button {
                            if let raw = MKClipboard.paste() {
                                draft.receiverKey = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                                badReceiverQR = false
                            }
                        } label: {
                            Label("粘贴", systemImage: "doc.on.clipboard")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        #if os(iOS)
                            if DataScannerViewController.isSupported {
                                Button {
                                    requestCamera { ok in
                                        badReceiverQR = !ok
                                        scanReceiverKey = ok
                                    }
                                } label: {
                                    Label("扫码", systemImage: "qrcode.viewfinder")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(MKTheme.brand)
                                .controlSize(.mini)
                            }
                        #endif
                    }

                    TextField(
                        "粘贴或扫描目标 Mac 的接收公钥",
                        text: Binding(
                            get: { draft.receiverKey ?? "" },
                            set: {
                                draft.receiverKey = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                                badReceiverQR = false
                            }),
                        axis: .vertical
                    )
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(2...3)

                    if badReceiverQR {
                        Text("无法匹配配对码，请核对地址、模式和主机指纹，或扫描 Mac 手动配对区的公钥码。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if !(draft.receiverKey ?? "").isEmpty && !draft.hasReceiver {
                        Text("接收公钥格式不正确，请确认完整复制了 32 字节 Base64 公钥。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if draft.hasReceiver {
                        Label("接收公钥格式有效", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("远程重启 · 长期配对（可选）")
        } footer: {
            if draft.recovery != .untested {
                Text("双方各核对一次公钥并在目标 Mac 点「配对并长期允许」，日后只需在本机用生物识别确认重启。")
            }
        }
    }

    #if os(iOS)
        private func startScanner() {
            badTransfer = false
            guard DataScannerViewController.isSupported else {
                cameraUnavailable = true
                importExpanded = true
                return
            }
            requestCamera { ok in
                cameraUnavailable = !ok
                scanTransfer = ok
            }
        }

        private func requestCamera(_ completion: @escaping @MainActor (Bool) -> Void) {
            Task { @MainActor in
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                completion(allowed && DataScannerViewController.isAvailable)
            }
        }

        private func scannerSheet(title: String, onScan: @escaping (String) -> Void) -> some View {
            NavigationStack {
                CodeReader(receive: onScan)
                    .safeAreaInset(edge: .bottom) {
                        if scanTransfer {
                            Label("对准 Mac 上归航「接收重启」里的二维码", systemImage: "qrcode.viewfinder")
                                .font(.callout.weight(.medium))
                                .padding().frame(maxWidth: .infinity).background(.regularMaterial)
                        }
                    }
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") {
                                scanTransfer = false
                                scanReceiverKey = false
                            }
                        }
                    }
            }
        }
    #endif
}

struct TransferCard: View {
    @Environment(\.dismiss) private var dismiss
    let payload: String

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                QRCodeView(payload: payload, size: 230)

                VStack(spacing: 6) {
                    Text("迁移设备资料到另一台控制端")
                        .font(.headline)
                    Text("在另一台设备点「添加设备 → 从另一台控制端导入」。二维码仅含名称、私网地址与账户，不含密码与密钥，请勿公开分享。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: 330)

                HStack(spacing: 12) {
                    CopyButton(text: payload, title: "复制资料")
                    ShareLink(item: payload) {
                        Label("分享资料", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(MKTheme.subtleFill, in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(24)
            .navigationTitle("设备迁移二维码")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 380, minHeight: 460)
        #endif
    }
}

#if os(iOS)
    import AVFoundation
    import UIKit
    import Vision
    import VisionKit

    @MainActor struct CodeReader: UIViewControllerRepresentable {
        let receive: (String) -> Void
        @MainActor final class Handler: NSObject, DataScannerViewControllerDelegate {
            let deliver: (String) -> Void
            var completed = false
            init(_ send: @escaping (String) -> Void) { deliver = send }
            func dataScanner(
                _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                allItems: [RecognizedItem]
            ) {
                guard !completed else { return }
                for item in addedItems {
                    if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                        completed = true
                        dataScanner.stopScanning()
                        deliver(text)
                        return
                    }
                }
            }
        }
        func makeCoordinator() -> Handler { Handler(receive) }
        func makeUIViewController(context: Context) -> DataScannerViewController {
            let reader = DataScannerViewController(
                recognizedDataTypes: [.barcode(symbologies: [.qr])], recognizesMultipleItems: false)
            reader.delegate = context.coordinator
            return reader
        }
        func updateUIViewController(_ reader: DataScannerViewController, context: Context) {
            guard !reader.isScanning, !context.coordinator.completed else { return }
            do { try reader.startScanning() } catch {
                context.coordinator.completed = true
                Task { @MainActor in receive("") }
            }
        }
        static func dismantleUIViewController(_ reader: DataScannerViewController, coordinator: Handler) {
            reader.stopScanning()
        }
    }
#endif
