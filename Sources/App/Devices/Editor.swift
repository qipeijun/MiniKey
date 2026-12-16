import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor struct Editor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: Device
    var openImportByDefault: Bool = false
    let onSave: (Device) -> Bool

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
                if draft.pin.isEmpty && draft.user.isEmpty {
                    importSection
                }

                basicIdentitySection
                routeSection
                pairingSection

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
            .navigationTitle(draft.pin.isEmpty && draft.user.isEmpty ? "添加设备" : "设备设置")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if onSave(draft.trimmed) { dismiss() } else { failed = true }
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        !draft.trimmed.valid
                            || (!(draft.receiverKey ?? "").isEmpty && !draft.hasReceiver))
                }
            }
            .onAppear {
                if openImportByDefault { importExpanded = true }
            }
            .sheet(isPresented: $showControllerQR) {
                KeyQRCard(
                    title: "控制端公钥",
                    subtitle: "在目标 Mac「接收重启」中粘贴此公钥以长期信任本设备。",
                    publicKey: publicKey
                )
            }
            #if os(iOS)
                .sheet(isPresented: $scanTransfer) {
                    scannerSheet(title: "扫描设备资料") { payload in
                        scanTransfer = false
                        if let d = DeviceTransfer.draft(from: payload) {
                            draft = d
                            badTransfer = false
                            importExpanded = false
                        } else {
                            badTransfer = true
                        }
                    }
                }
                .sheet(isPresented: $scanReceiverKey) {
                    scannerSheet(title: "扫描目标 Mac 接收公钥") { payload in
                        scanReceiverKey = false
                        let cleaned = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                        if ReceiverTrust.validKey(cleaned) {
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

    // MARK: - 1. 快速导入

    private var importSection: some View {
        Section {
            DisclosureGroup("从另一台控制端导入", isExpanded: $importExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    #if os(iOS)
                        if DataScannerViewController.isSupported {
                            Button {
                                requestCamera { ok in
                                    badTransfer = !ok
                                    scanTransfer = ok
                                }
                            } label: {
                                Label("扫描设备迁移二维码", systemImage: "qrcode.viewfinder")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MKTheme.brand)
                        }
                    #endif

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
                                do {
                                    publicKey = try Pairing.publicKey(controller: draft)
                                    pairingError = false
                                } catch { pairingError = true }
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
                        Text("未能识别有效公钥二维码，请扫描目标 Mac「接收重启」中的接收公钥二维码。")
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
        private func requestCamera(_ completion: @escaping @MainActor (Bool) -> Void) {
            Task { @MainActor in
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                completion(allowed && DataScannerViewController.isAvailable)
            }
        }

        private func scannerSheet(title: String, onScan: @escaping (String) -> Void) -> some View {
            NavigationStack {
                CodeReader(receive: onScan)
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
