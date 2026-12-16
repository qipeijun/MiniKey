import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

// Independent Ed25519 identities for a single app capability. These keys are
// never installed as login keys, exported, or shared with the FileVault path.
@MainActor enum Pairing {
    private static func query(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: name,
            kSecAttrService as String: "MiniKey.Restart.v1",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }
    private static func read(_ name: String, context: LAContext?) throws -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context { q[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            throw AccessFailure.denied
        }
        return data
    }
    static func publicKey(controller: Device?) throws -> String {
        let name = controller.map { "control." + $0.id.uuidString } ?? "desktop"
        let key: Curve25519.Signing.PrivateKey
        if let raw = try read(name, context: nil) {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        } else {
            key = Curve25519.Signing.PrivateKey()
            var q = query(name)
            if controller != nil {
                var error: Unmanaged<CFError>?
                guard
                    let acl = SecAccessControlCreateWithFlags(
                        nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .biometryCurrentSet, &error)
                else { throw AccessFailure.unavailable }
                q[kSecAttrAccessControl as String] = acl
            } else {
                q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
            q[kSecValueData as String] = key.rawRepresentation
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw AccessFailure.denied }
        }
        return key.publicKey.rawRepresentation.base64EncodedString()
    }
    static func approve(_ d: Device, context: LAContext) async throws -> Data {
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw AccessFailure.unavailable
        }
        guard
            try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "确认现在重启 \(d.name) · \(d.endpoint)。不会自动提交磁盘密码。")
        else { throw AccessFailure.cancelled }
        try Task.checkCancellation()
        guard let key = try read("control." + d.id.uuidString, context: context) else {
            throw AccessFailure.missing
        }
        return key
    }
    static func forget(_ d: Device) -> Bool {
        let code = SecItemDelete(query("control." + d.id.uuidString) as CFDictionary)
        return code == errSecSuccess || code == errSecItemNotFound
    }
    #if os(macOS)
        private static var trustQuery: [String: Any] { query("receiver.trust.v1") }
        static func loadTrust() throws -> ReceiverTrust? {
            var q = trustQuery
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var ref: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &ref)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = ref as? Data else { throw AccessFailure.denied }
            let config = try JSONDecoder().decode(ReceiverTrust.self, from: data)
            guard config.valid else { throw AccessFailure.invalid }
            return config
        }
        static func storeTrust(_ config: ReceiverTrust?) throws {
            let q = trustQuery
            if let config {
                guard config.valid else { throw AccessFailure.invalid }
                let data = try JSONEncoder().encode(config)
                var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                if status == errSecItemNotFound {
                    var add = q
                    add[kSecValueData as String] = data
                    add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    status = SecItemAdd(add as CFDictionary, nil)
                }
                guard status == errSecSuccess else { throw AccessFailure.denied }
            } else {
                let code = SecItemDelete(q as CFDictionary)
                guard code == errSecSuccess || code == errSecItemNotFound else { throw AccessFailure.denied }
            }
            guard try loadTrust() == config else { throw AccessFailure.denied }
        }
        static func start(_ trust: ReceiverTrust) throws {
            guard trust.valid, !trust.paused, let boot = DesktopApps.bootID(),
                var key = try read("desktop", context: nil)
            else { throw AccessFailure.unavailable }
            defer { key.resetBytes(in: 0..<key.count) }
            let receiver = try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey
                .rawRepresentation
            guard receiver.base64EncodedString() == trust.receiver else { throw AccessFailure.invalid }
            let marker = Data(SHA256.hash(data: Data(("MiniKey-boot-v1/" + boot).utf8) + receiver))
                .base64EncodedString()
            let ok = key.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
                MKReceiverStart(
                    trust.managed ? 1 : 0, marker, trust.ip, trust.peerList,
                    ptr.bindMemory(to: UInt8.self).baseAddress, 32)
            }
            guard ok == 1 else { throw AccessFailure.unavailable }
        }
    #endif
}

#if os(macOS)
    import AppKit
    import ServiceManagement

    @MainActor final class ReceiverOwner: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            ReceiverService.shared.restore()
            Task { await DesktopApps.restore() }
        }
        func applicationWillTerminate(_ notification: Notification) {
            ReceiverService.shared.shutdown()
        }
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    }

    // The app owns the receiver. Closing a settings window has no effect on it.
    // Never restore a request or countdown at launch. Only restore trusted peers.
    @MainActor final class ReceiverService: ObservableObject {
        static let shared = ReceiverService()
        @Published private(set) var config: ReceiverTrust?
        @Published private(set) var status = "尚未配对"
        @Published private(set) var countdown = 0
        /// 系统已接受重启请求，等待退出或恢复接收期间禁止安装更新。
        @Published private(set) var awaitingSystemRestart = false
        @Published private(set) var failed = false
        @Published private(set) var online = false
        @Published private(set) var warning = ""
        private var worker: Task<Void, Never>?
        private var panel: NSPanel?
        private var generation = UUID()

        func shutdown() {
            generation = UUID()
            worker?.cancel()
            worker = nil
            _ = MKReceiverState(1)
            online = false
            panel?.orderOut(nil)
            panel = nil
            countdown = 0
            awaitingSystemRestart = false
        }
        func restore() {
            shutdown()
            do {
                config = try Pairing.loadTrust()
                failed = false
                listen()
            } catch {
                failed = true
                status = "钥匙串暂时不可用，已停止接收。请解锁后重试或清除配对。"
            }
        }
        private func save(_ new: ReceiverTrust?) {
            shutdown()
            do {
                try Pairing.storeTrust(new)
                config = new
                failed = false
                listen()
            } catch {
                failed = true
                status = "写入钥匙串失败，当前监听已停止。修改未确认，请重试，以免下次启动恢复旧设置。"
            }
        }
        func enroll(_ proposed: ReceiverTrust) {
            guard !failed, proposed.valid, MKLocalInterface(proposed.ip) == 1 else {
                warning = "请检查本机私网地址、公钥及设备名称。"
                return
            }
            if let old = config {
                guard old.ip == proposed.ip, old.managed == proposed.managed,
                    old.receiver == proposed.receiver,
                    proposed.peers.dropLast().elementsEqual(old.peers), old.paused == proposed.paused
                else { return }
            } else if proposed.peers.count != 1 {
                return
            }
            guard event("get name") else {
                warning = "请在系统设置的隐私与安全性中允许归航控制系统事件。"
                return
            }
            warning = ""
            if config == nil && SMAppService.mainApp.status != .enabled {
                do { try SMAppService.mainApp.register() } catch {
                    warning = "登录启动未启用。请将归航放在「应用程序」，检查系统登录项。"
                }
            }
            save(proposed)
        }
        func revoke(_ peer: TrustedController) {
            guard let current = config, current.peers.contains(peer) else { return }
            save(current.removing(peer.key))
        }
        func clear() { save(nil) }
        func togglePause() {
            guard var trust = config, !failed else { return }
            trust.paused.toggle()
            save(trust)
        }
        func cancelRequest() {
            guard countdown > 0 else { return }
            shutdown()
            listen()
        }
        private func event(_ action: String) -> Bool {
            guard let script = NSAppleScript(source: "tell application \"System Events\" to " + action) else {
                return false
            }
            var error: NSDictionary?
            script.executeAndReturnError(&error)
            return error == nil
        }
        private func listen() {
            guard let trust = config else {
                status = "尚未配对"
                return
            }
            guard !trust.paused else {
                status = "已暂停，重开应用后仍保持暂停"
                return
            }
            let stamp = generation
            worker = Task {
                var tick = 0
                while generation == stamp && !Task.isCancelled {
                    if !online {
                        if MKLocalInterface(trust.ip) == 1 {
                            do {
                                try Pairing.start(trust)
                                online = true
                                tick = 0
                                status = "正在接收 · " + trust.ip
                            } catch AccessFailure.invalid {
                                failed = true
                                status = "本机接收密钥已变化，请清除后重新配对。"
                                return
                            } catch { status = "等待钥匙串或端口可用，将自动重试。" }
                        } else {
                            status = "等待原私网地址恢复 · " + trust.ip
                        }
                        if !online {
                            do { try await Task.sleep(for: .seconds(5)) } catch { return }
                            continue
                        }
                    }
                    let state = MKReceiverState(0)
                    if state == 2 {
                        let executed = await deliver(stamp)
                        guard generation == stamp && !Task.isCancelled else { return }
                        _ = MKReceiverState(1)
                        online = false
                        if executed {
                            awaitingSystemRestart = true
                            status = "已请求系统重启。若文稿或系统提示阻止重启，将恢复接收。"
                            do { try await Task.sleep(for: .seconds(60)) } catch { return }
                            awaitingSystemRestart = false
                        } else {
                            status = "请求已过期或系统拒绝，未重试。"
                            do { try await Task.sleep(for: .seconds(5)) } catch { return }
                        }
                        continue
                    }
                    tick += 1
                    if state == 0 || (tick % 10 == 0 && MKLocalInterface(trust.ip) != 1) {
                        _ = MKReceiverState(1)
                        online = false
                        continue
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
        private func deliver(_ stamp: UUID) async -> Bool {
            let limit = ContinuousClock.now.advanced(by: .seconds(16))
            let alert = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 396, height: 162),
                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            alert.title = "归航 · 远程重启"
            alert.level = .floating
            alert.hidesOnDeactivate = false
            if #available(macOS 26.0, *) {
                alert.isOpaque = false
                alert.backgroundColor = .clear
            }
            alert.contentView = NSHostingView(rootView: Countdown(service: self))
            panel = alert
            alert.center()
            alert.orderFrontRegardless()
            for i in (1...10).reversed() {
                countdown = i
                status = "配对设备已确认 · 还有 \(i) 秒"
                do { try await Task.sleep(for: .seconds(1)) } catch { return false }
            }
            guard generation == stamp, !Task.isCancelled else { return false }
            panel?.orderOut(nil)
            panel = nil
            countdown = 0
            guard ContinuousClock.now < limit, MKReceiverState(0) == 2 else { return false }
            return event("restart")
        }
    }

    /// 10 秒远程重启环形倒计时浮窗（支持点击或按 Esc 立即取消）。
    @MainActor private struct Countdown: View {
        @ObservedObject var service: ReceiverService

        private var progress: CGFloat {
            CGFloat(max(0, min(10, service.countdown))) / 10.0
        }

        private var ringColor: Color {
            service.countdown <= 3 ? .red : (service.countdown <= 6 ? .orange : MKTheme.brand)
        }

        var body: some View {
            HStack(spacing: 18) {
                ZStack {
                    Circle()
                        .stroke(ringColor.opacity(0.18), lineWidth: 7)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(ringColor, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.9), value: service.countdown)
                    Text("\(service.countdown)")
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText())
                        .foregroundStyle(ringColor)
                }
                .frame(width: 72, height: 72)

                VStack(alignment: .leading, spacing: 8) {
                    Text("配对设备请求重启这台 Mac")
                        .font(.headline)
                    Text("将在 \(service.countdown) 秒后请求系统正常重启。未保存的文稿可能阻止重启。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("取消本次重启", role: .destructive) {
                        service.cancelRequest()
                    }
                    .mkGlassButtonStyle(prominent: true, tint: .red)
                    .controlSize(.regular)
                    .keyboardShortcut(.cancelAction)
                }
            }
            .padding(20)
            .frame(width: 396, height: 162)
            .modifier(CountdownGlassBackground())
        }
    }

    private struct CountdownGlassBackground: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else {
                content.background(.ultraThickMaterial)
            }
        }
    }

    @MainActor struct ReceiverMenu: View {
        @ObservedObject var service: ReceiverService
        var onOpenReceiver: () -> Void = {}
        var onOpenControl: () -> Void = {}
        @Environment(\.openWindow) private var open

        var body: some View {
            Text(service.status)
            if service.countdown > 0 {
                Button("取消本次重启") { service.cancelRequest() }
                Divider()
            }
            Button("打开归航控制端") {
                onOpenControl()
                open(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("管理可信设备与接收") {
                onOpenReceiver()
                open(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            if let grant = service.config, !service.failed {
                Button(grant.paused ? "恢复接收" : "暂停接收") { service.togglePause() }
            }
            Divider()
            CheckUpdateButton()
            Button("退出归航") { NSApp.terminate(nil) }
        }
    }

    /// macOS 本机「接收重启」与可信设备卡片面板（嵌入双栏主窗口）。
    @MainActor struct DesktopReceiver: View {
        @ObservedObject var service: ReceiverService
        @State private var ip = UserDefaults.standard.string(forKey: "receiver.lastIP") ?? ""
        @State private var peer = UserDefaults.standard.string(forKey: "receiver.lastPeer") ?? ""
        @State private var name = ""
        @State private var managed = UserDefaults.standard.bool(forKey: "receiver.lastManaged")
        @State private var prepared = false
        @State private var local = ""
        @State private var problem = ""
        @State private var proposal: ReceiverTrust?
        @State private var toRemove: TrustedController?
        @State private var clearAll = false
        @State private var showReceiverQR = false
        @State private var showAddForm = false
        @State private var detectedIPs: [LocalInterfaceAddress] = []
        @State private var autoLogin = SMAppService.mainApp.status == .enabled

        private var candidate: ReceiverTrust? {
            let key = peer.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var grant =
                service.config
                ?? ReceiverTrust(
                    version: 1, ip: ip.trimmingCharacters(in: .whitespacesAndNewlines),
                    receiver: local, managed: managed, paused: false, peers: [])
            guard !service.failed, service.config != nil || !managed || prepared else { return nil }
            grant.peers.append(
                TrustedController(
                    name: label.isEmpty ? "控制端 \(grant.peers.count + 1)" : label, key: key))
            return grant.valid ? grant : nil
        }

        private var activeReceiverKey: String? {
            service.config?.receiver ?? (local.isEmpty ? nil : local)
        }

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusOverviewCard

                    if !service.failed {
                        if service.config == nil {
                            listenerSetupCard
                        }
                        trustedPeersCard
                    }

                    LoginTools()
                }
                .frame(maxWidth: 580)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
            }
            .background(MKTheme.canvas)
            .onAppear {
                detectedIPs = LocalNetworkInterfaces.activePrivateIPv4()
                if service.config == nil {
                    showAddForm = true
                    if ip.isEmpty, let first = detectedIPs.first {
                        ip = first.ip
                    }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            ) { _ in
                autoLogin = SMAppService.mainApp.status == .enabled
            }
            .onChange(of: service.config) { _, newConfig in
                autoLogin = SMAppService.mainApp.status == .enabled
                prepared = false
                peer = ""
                name = ""
                showAddForm = (newConfig == nil)
            }
            .sheet(isPresented: $showReceiverQR) {
                if let key = activeReceiverKey {
                    KeyQRCard(
                        title: "这台 Mac 的接收公钥",
                        subtitle: "在 iPhone 端「设备设置 → 远程重启」点「扫码」即可自动填入。",
                        publicKey: key
                    )
                }
            }
            .alert(
                "长期信任这台控制端？",
                isPresented: Binding(get: { proposal != nil }, set: { if !$0 { proposal = nil } }),
                presenting: proposal
            ) { proposed in
                Button("确认配对") {
                    guard candidate == proposed else { return }
                    service.enroll(proposed)
                    if service.config == proposed {
                        for k in ["receiver.lastManaged", "receiver.lastIP", "receiver.lastPeer"] {
                            UserDefaults.standard.removeObject(forKey: k)
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: { proposed in
                Text(
                    "请核对控制端公钥。信任后，该设备可在本机登录期间请求正常重启，直至撤销。\n"
                        + (proposed.peers.last?.key ?? ""))
            }
            .alert(
                "撤销配对并取消待执行请求？",
                isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }),
                presenting: toRemove
            ) { peer in
                Button("撤销", role: .destructive) { service.revoke(peer) }
                Button("取消", role: .cancel) {}
            } message: { peer in
                Text(peer.name + " · " + peer.key)
            }
            .alert("清除本机全部可信设备？", isPresented: $clearAll) {
                Button("清除", role: .destructive) { service.clear() }
                Button("取消", role: .cancel) {}
            }
        }

        // MARK: - Card 1: 服务运行总览

        private var statusOverviewCard: some View {
            let tone: MKStatusTone = {
                if service.failed || service.countdown > 0 { return .danger }
                if service.online { return .online }
                if service.config?.paused == true { return .warning }
                return .neutral
            }()

            return SurfaceCard(spacing: 14, tint: service.countdown > 0 || service.failed ? .red : nil) {
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(tone.background)
                            .frame(width: 48, height: 48)
                        Image(systemName: service.online ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                            .font(.title2)
                            .foregroundStyle(tone.foreground)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("本机接收重启")
                                .font(.headline)
                            StatusPill(
                                title: service.countdown > 0
                                    ? "倒计时 \(service.countdown) 秒"
                                    : (service.online
                                        ? "在线监听"
                                        : (service.config?.paused == true
                                            ? "已暂停" : (service.failed ? "异常" : "未配对"))),
                                tone: tone,
                                pulsing: service.countdown > 0
                            )
                        }
                        Text(service.status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if service.countdown > 0 {
                        Button("取消重启", role: .destructive) { service.cancelRequest() }
                            .mkGlassButtonStyle(prominent: true, tint: .red)
                    } else if let grant = service.config, !service.failed {
                        Button(grant.paused ? "恢复接收" : "暂停接收") {
                            service.togglePause()
                        }
                        .mkGlassButtonStyle()
                    }
                }

                if let grant = service.config, !service.failed {
                    HStack(spacing: 10) {
                        Label(
                            grant.managed ? "单机模式" : "独立中转或企业 VPN",
                            systemImage: grant.managed ? "macmini" : "network"
                        )
                        Text("·").foregroundStyle(.secondary)
                        Text("\(grant.ip)（TCP 42462）")
                            .font(.system(.caption, design: .monospaced))
                        Spacer()
                        Text("换地址或模式需先撤销全部配对")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if !service.warning.isEmpty {
                    Label(service.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }

                if service.config != nil && !autoLogin && !service.failed {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        Text("登录启动未开启，重启登录桌面后需手动打开归航才会恢复接收。")
                            .font(.caption)
                        Spacer()
                        Button("系统登录项") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if service.failed {
                    HStack(spacing: 10) {
                        Button("重新读取钥匙串") { service.restore() }
                            .buttonStyle(.borderedProminent)
                            .tint(MKTheme.brand)
                        Button("清除全部配对", role: .destructive) { clearAll = true }
                            .buttonStyle(.bordered)
                    }
                }
            }
        }

        // MARK: - Card 2: 本机监听配置（未配对时显示）

        private var listenerSetupCard: some View {
            SurfaceCard(spacing: 12) {
                HStack {
                    Label("监听地址与模式", systemImage: "network")
                        .font(.headline)
                    Spacer()
                    Button {
                        detectedIPs = LocalNetworkInterfaces.activePrivateIPv4()
                    } label: {
                        Label("刷新网卡", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if !detectedIPs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("点选本机活跃私网地址：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            MKGlassContainer(spacing: 8) {
                                HStack(spacing: 8) {
                                    ForEach(detectedIPs) { entry in
                                        let selected = ip.trimmingCharacters(in: .whitespacesAndNewlines) == entry.ip
                                        Button {
                                            ip = entry.ip
                                        } label: {
                                            HStack(spacing: 6) {
                                                Text(entry.iface)
                                                    .font(.caption2.bold())
                                                    .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                                Text(entry.ip)
                                                    .font(.system(.caption, design: .monospaced).weight(.medium))
                                            }
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .foregroundStyle(selected ? .white : .primary)
                                            .mkControlGlass(
                                                in: Capsule(style: .continuous),
                                                tint: selected ? MKTheme.brand : nil,
                                                interactive: true,
                                                fallbackFill: selected ? MKTheme.brand : MKTheme.subtleFill,
                                                fallbackStroke: .clear
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                TextField("本机私网或组网 IPv4（如 192.168.1.20）", text: $ip)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                Toggle("单机模式 · 已部署外部认证重启", isOn: $managed)
                    .font(.callout)
                    .onChange(of: managed) { _, _ in prepared = false }

                if managed {
                    LocalSetup(ip: $ip, prepared: $prepared)
                }
            }
        }

        // MARK: - Card 3: 可信控制端列表与新增配对

        private var trustedPeersCard: some View {
            let peers = service.config?.peers ?? []

            return SurfaceCard(spacing: 14) {
                HStack {
                    Label("可信控制端（\(peers.count) / 8）", systemImage: "iphone.and.laptop")
                        .font(.headline)
                    Spacer()
                    if service.config != nil && peers.count < 8 {
                        Button {
                            withAnimation(.snappy(duration: 0.25)) { showAddForm.toggle() }
                        } label: {
                            Label(showAddForm ? "收起配对" : "添加控制端", systemImage: showAddForm ? "chevron.up" : "plus")
                                .font(.caption.weight(.semibold))
                        }
                        .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                        .controlSize(.small)
                    }
                }

                if !peers.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(peers) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.name.localizedCaseInsensitiveContains("iphone") ? "iphone" : "laptopcomputer")
                                    .font(.body)
                                    .foregroundStyle(MKTheme.brand)
                                    .frame(width: 30, height: 30)
                                    .background(MKTheme.brand.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.callout.weight(.semibold))
                                    Text(shortKeyPreview(item.key))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }

                                Spacer()

                                CopyButton(text: item.key, compact: true)

                                Button("撤销", role: .destructive) {
                                    toRemove = item
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }

                if showAddForm || service.config == nil {
                    if !peers.isEmpty { Divider() }
                    addControllerSection
                }
            }
        }

        private var addControllerSection: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(service.config == nil ? "首次配对控制端" : "配对新的控制端")
                    .font(.subheadline.weight(.semibold))

                // 步骤 1：展示这台 Mac 的接收公钥（支持复制与二维码给 iPhone 扫）
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("1. 将本机接收公钥填回控制端")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if activeReceiverKey == nil {
                            Button("生成并显示接收公钥") {
                                do {
                                    local = try Pairing.publicKey(controller: nil)
                                    problem = ""
                                } catch {
                                    problem = "无法使用本机钥匙串，请检查签名和登录状态。"
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if let key = activeReceiverKey {
                        Text(key)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        HStack(spacing: 10) {
                            CopyButton(text: key, title: "复制公钥")
                            Button {
                                showReceiverQR = true
                            } label: {
                                Label("显示二维码（供 iPhone 扫码）", systemImage: "qrcode")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(MKTheme.brand.opacity(0.12), in: Capsule(style: .continuous))
                                    .foregroundStyle(MKTheme.brand)
                            }
                            .buttonStyle(.plain)

                            ShareLink(item: key) {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(MKTheme.subtleFill, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !problem.isEmpty {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                // 步骤 2：填入控制端公钥与备注名
                VStack(alignment: .leading, spacing: 8) {
                    Text("2. 填入控制端公钥")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField("设备名称，如我的 iPhone（选填）", text: $name)
                        .textFieldStyle(.roundedBorder)

                    HStack(spacing: 8) {
                        TextField("粘贴控制端公钥", text: $peer)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                        Button("粘贴") {
                            if let raw = MKClipboard.paste() {
                                peer = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    if !peer.isEmpty && candidate == nil {
                        Text("请检查本机地址、重复公钥、单机准备项及是否已达 8 台上限。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                PrimaryActionButton(
                    title: "配对并长期允许",
                    systemImage: "checkmark.shield",
                    disabled: candidate == nil || service.countdown > 0
                ) {
                    proposal = candidate
                }

                Text("长期有效直至手动撤销，仅允许正常重启。关闭窗口仍保持接收，退出归航会停止。仅监听指定私网地址的 TCP 42462，切勿映射公网。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
#endif
