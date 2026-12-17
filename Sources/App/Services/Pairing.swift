import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SwiftUI

// Independent Ed25519 identities for a single app capability. These keys are
// never installed as login keys, exported, or shared with the FileVault path.
@MainActor enum Pairing {
    static func comparisonCode(_ key: String, token: String) -> String {
        SHA256.hash(data: Data((token + key).utf8)).prefix(4).map { String(format: "%02X", $0) }.joined()
    }

    // 本地签名没有数据保护钥匙串访问组。仅接收身份和信任列表使用 Mac 登录钥匙串。
    // 控制端私钥仍由生物识别访问控制保护，读取失败时不切换存储或重新生成。
    private static let useLoginKeychain: Bool = {
        #if os(macOS)
            guard let task = SecTaskCreateFromSelf(nil) else { return false }
            return ["com.apple.application-identifier", "keychain-access-groups", "com.apple.security.application-groups"]
                .allSatisfy { SecTaskCopyValueForEntitlement(task, $0 as CFString, nil) == nil }
        #else
            return false
        #endif
    }()

    private static func query(_ name: String) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: name,
            kSecAttrService as String: "MiniKey.Restart.v1",
        ]
        if !useLoginKeychain || name.hasPrefix("control.") {
            attributes[kSecUseDataProtectionKeychain as String] = true
            attributes[kSecAttrSynchronizable as String] = false
        }
        return attributes
    }
    private static func read(_ name: String, context: LAContext?) throws -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context { q[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        if status == errSecUserCanceled { throw AccessFailure.cancelled }
        if status == errSecInteractionNotAllowed { throw AccessFailure.unavailable }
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
            } else if !useLoginKeychain {
                q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
            q[kSecValueData as String] = key.rawRepresentation
            let status = SecItemAdd(q as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }
        return key.publicKey.rawRepresentation.base64EncodedString()
    }
    static func approve(_ d: Device, context: LAContext) async throws {
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw AccessFailure.unavailable
        }
        do {
            guard try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "确认现在重启 \(d.name) · \(d.endpoint)。不会自动提交磁盘密码。")
            else { throw AccessFailure.cancelled }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback: throw AccessFailure.cancelled
            case .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                throw AccessFailure.unavailable
            default: throw AccessFailure.denied
            }
        }
    }

    static func restartKey(_ d: Device, context: LAContext) throws -> Data {
        guard let key = try read("control." + d.id.uuidString, context: context) else {
            throw AccessFailure.missing
        }
        let publicKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey
        guard publicKey.rawRepresentation.base64EncodedString() == d.controllerKey else {
            throw AccessFailure.invalid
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
                    if !useLoginKeychain {
                        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    }
                    status = SecItemAdd(add as CFDictionary, nil)
                }
                guard status == errSecSuccess else { throw AccessFailure.denied }
            } else {
                let code = SecItemDelete(q as CFDictionary)
                guard code == errSecSuccess || code == errSecItemNotFound else { throw AccessFailure.denied }
            }
            guard try loadTrust() == config else { throw AccessFailure.denied }
        }
        static func start(_ trust: ReceiverTrust, temporary: Bool = false) throws {
            guard (temporary ? trust.peers.isEmpty : trust.valid), !trust.paused, let boot = DesktopApps.bootID(),
                var key = try read("desktop", context: nil)
            else { throw AccessFailure.unavailable }
            defer { key.resetBytes(in: 0..<key.count) }
            let receiver = try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey
                .rawRepresentation
            guard receiver.base64EncodedString() == trust.receiver else { throw AccessFailure.invalid }
            let marker = Data(SHA256.hash(data: Data(("MiniKey-boot-v1/" + boot).utf8) + receiver))
                .base64EncodedString()
            let ok = key.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
                if temporary {
                    return MKStartPairing(trust.managed ? 1 : 0, marker, trust.ip,
                        ptr.bindMemory(to: UInt8.self).baseAddress, 32)
                }
                return MKReceiverStart(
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

    extension TailNode {
        static func current() async -> TailNode? {
            await Task.detached(priority: .utility) {
                let tool = Process()
                tool.executableURL = URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
                tool.arguments = ["status", "--json", "--peers=false"]
                let pipe = Pipe()
                tool.standardOutput = pipe
                tool.standardError = FileHandle.nullDevice
                do { try tool.run() } catch { return nil }
                DispatchQueue.global().asyncAfter(deadline: .now() + 4) {
                    if tool.isRunning { tool.terminate() }
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                tool.waitUntilExit()
                return tool.terminationStatus == 0 ? TailNode.decode(data) : nil
            }.value
        }
    }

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
        @Published private(set) var lastRequestAt: Date?
        @Published private(set) var lastRequestResult = ""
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
            if countdown > 0 { lastRequestResult = "倒计时已取消，未请求系统重启" }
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
        func changeAddress(_ ip: String, route: Route, node: TailNode?) {
            guard var trust = config, !failed, !awaitingSystemRestart, countdown == 0,
                PairingInvite.validHost(ip, route: route, managed: trust.managed),
                MKLocalInterface(ip) == 1, MKStopForUpdate() == 1 else {
                warning = "当前无法更换地址，请检查本机网络和待处理的重启请求。"
                return
            }
            trust.ip = ip
            trust.preferredRoute = route
            trust.tailNodeID = route == .tail && trust.managed && node?.ip == ip ? node?.id : nil
            warning = ""
            save(trust)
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
            guard countdown == 0, !awaitingSystemRestart, MKStopForUpdate() == 1 else {
                warning = "已有重启请求，暂时无法添加设备。"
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
        /// 备注只在本机显示，修改时不重启监听、不改变授权。
        func rename(_ peer: TrustedController, to name: String) {
            guard !failed, var trust = config, let index = trust.peers.firstIndex(of: peer) else { return }
            trust.peers[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trust.valid else { warning = "请输入 1 至 48 个字符的设备名称。"; return }
            do {
                try Pairing.storeTrust(trust)
                config = trust
                warning = ""
            } catch { warning = "未能保存名称，请检查登录钥匙串后重试。" }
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
                            if let id = trust.tailNodeID {
                                status = "Tailscale 地址不可用，正在查找原节点"
                                let node = await TailNode.current()
                                guard generation == stamp, !Task.isCancelled else { return }
                                if let node, let updated = trust.following(node), MKLocalInterface(updated.ip) == 1 {
                                    save(updated)
                                    return
                                }
                                status = node != nil && node?.id != id
                                    ? "Tailscale 节点已改变，请核对后手动更新地址"
                                    : "等待 Tailscale 恢复，将自动复查"
                            } else {
                                status = "原地址不可用 · " + trust.ip + "，可更新地址并保留配对"
                            }
                        }
                        if !online {
                            do { try await Task.sleep(for: .seconds(5)) } catch { return }
                            continue
                        }
                    }
                    let state = MKReceiverState(0)
                    if state == 2 {
                        lastRequestAt = Date()
                        lastRequestResult = "已接收，正在倒计时"
                        let executed = await deliver(stamp)
                        guard generation == stamp && !Task.isCancelled else { return }
                        _ = MKReceiverState(1)
                        online = false
                        if executed {
                            awaitingSystemRestart = true
                            status = "已请求系统重启。若文稿或系统提示阻止重启，将恢复接收。"
                            do { try await Task.sleep(for: .seconds(60)) } catch { return }
                            awaitingSystemRestart = false
                            lastRequestResult = "系统尚未退出，请检查未保存的文稿或系统提示"
                        } else {
                            status = "请求已过期或系统拒绝，未重试。"
                            do { try await Task.sleep(for: .seconds(5)) } catch { return }
                        }
                        continue
                    }
                    tick += 1
                    if state == 0 || (tick % 10 == 0 && MKLocalInterface(trust.ip) != 1) {
                        guard MKStopForUpdate() == 1 else { continue }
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
            alert.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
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
            guard ContinuousClock.now < limit, MKReceiverState(0) == 2 else {
                lastRequestResult = "请求已过期，未请求系统重启"
                return false
            }
            let accepted = event("restart")
            lastRequestResult = accepted ? "已交给系统，等待重启" : "系统未接受请求，请检查自动化权限"
            return accepted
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
        @State private var renaming: TrustedController?
        @State private var newName = ""
        @State private var toRemove: TrustedController?
        @State private var clearAll = false
        @State private var invite: PairingInvite?
        @State private var route: Route = .home
        @State private var node: TailNode?
        @State private var editingAddress = false
        @State private var confirmAddress = false
        @State private var pendingKey = ""
        @State private var hostCheck: Task<Void, Never>?
        @State private var sshIssue = ""
        @State private var checkingNode = false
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
                    receiver: local, managed: managed, paused: false, peers: [],
                    tailNodeID: selectedNode?.id, preferredRoute: route)
            guard !service.failed, addressProblem == nil else { return nil }
            grant.peers.append(
                TrustedController(
                    name: label.isEmpty ? "控制端 \(grant.peers.count + 1)" : label, key: key))
            return grant.valid ? grant : nil
        }

        private var peerProblem: String {
            let key = peer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ReceiverTrust.validKey(key) { return "请完整复制 iPhone 上的控制端公钥。" }
            if key == activeReceiverKey { return "这是 Mac 自己的公钥，请复制 iPhone 上的公钥。" }
            if service.config?.peers.contains(where: { $0.key == key }) == true { return "这台设备已在可信列表中。" }
            return "设备名称最多 48 个字符，请勿包含换行。"
        }

        private var activeReceiverKey: String? {
            service.config?.receiver ?? (local.isEmpty ? nil : local)
        }

        private var receiverPage: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if service.config == nil && !service.failed {
                        trustedPeersCard
                        if !service.warning.isEmpty {
                            Label(service.warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        DisclosureGroup("连接方式 · " + route.title) {
                            listenerSetupCard
                        }
                    } else {
                        statusOverviewCard
                        if !service.failed {
                            if editingAddress { listenerSetupCard } else { trustedPeersCard }
                        }
                    }
                    DisclosureGroup("登录与启动设置") { LoginTools() }
                }
                .frame(maxWidth: 580)
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
            }
            .background(MKTheme.canvas)
            .onAppear {
                syncRoute()
                showAddForm = service.config == nil
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            ) { _ in
                autoLogin = SMAppService.mainApp.status == .enabled
                if !sshIssue.isEmpty, showAddForm, !editingAddress { showInvite() }
            }
            .onChange(of: service.config) { _, newConfig in
                autoLogin = SMAppService.mainApp.status == .enabled
                editingAddress = false
                prepared = false
                peer = ""
                name = ""
                closeInvite()
                syncRoute()
                showAddForm = newConfig == nil
            }
            .onChange(of: ip) { _, _ in prepared = false; closeInvite() }
            .onChange(of: managed) { _, _ in recommend() }
            .onChange(of: route) { _, _ in recommend() }
            .onChange(of: showAddForm) { _, open in if !open { closeInvite() } }
            .onDisappear { closeInvite() }
            .task(id: invite?.token) {
                guard let token = invite?.token else { return }
                let deadline = ContinuousClock.now.advanced(by: .seconds(120))
                while invite?.token == token && !Task.isCancelled {
                    if ContinuousClock.now >= deadline || MKLocalInterface(address) != 1 || service.countdown > 0 {
                        closeInvite()
                        problem = "配对码失效，请检查地址后重新生成。"
                        return
                    }
                    let incoming = readPendingKey()
                    if pendingKey != incoming { pendingKey = incoming }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }

        private var isRenaming: Binding<Bool> {
            Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
        }

        private var canSaveName: Bool {
            (1...48).contains(newName.trimmingCharacters(in: .whitespacesAndNewlines).count)
        }

        var body: some View {
            receiverPage
            .alert("更新监听地址并保留可信设备？", isPresented: $confirmAddress) {
                Button("更新地址") {
                    closeInvite()
                    service.changeAddress(address, route: route, node: selectedNode)
                    editingAddress = false
                    syncRoute()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("即将改为 " + address + "。请确认这是可信网络，手机可重新扫码同步地址。")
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
            .alert("修改设备备注", isPresented: isRenaming, presenting: renaming) { peer in
                TextField("设备名称", text: $newName)
                Button("保存") { service.rename(peer, to: newName) }.disabled(!canSaveName)
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("仅更改此 Mac 上显示的名称。")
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
                                            ? "已暂停" : (service.failed ? "异常" : (service.config == nil ? "未配对" : "等待网络")))),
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
                        if grant.tailNodeID != nil { Text("跟随 Tailscale 节点").font(.caption2) }
                        Button(editingAddress ? "取消修改" : "更新地址") {
                            closeInvite()
                            editingAddress.toggle()
                            syncRoute()
                            if editingAddress { recommend() }
                        }
                        .disabled(service.countdown > 0 || service.awaitingSystemRestart)
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if let date = service.lastRequestAt {
                    Label("上次请求 " + date.formatted(date: .omitted, time: .standard)
                        + " · " + service.lastRequestResult, systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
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

        private var address: String {
            if !editingAddress, let current = service.config { return current.ip }
            return ip.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var singleMac: Bool { service.config?.managed ?? managed }

        private var selectedNode: TailNode? {
            route == .tail && singleMac && node?.ip == address ? node : nil
        }

        private func syncRoute() {
            detectedIPs = LocalNetworkInterfaces.activePrivateIPv4()
            let entry = detectedIPs.first { $0.ip == service.config?.ip }
            route = service.config?.preferredRoute
                ?? (entry?.network == "Tailscale" ? .tail : (entry?.network == "NetBird" ? .netbird : .home))
            if service.config == nil { recommend() }
            checkNode()
        }

        private func checkNode() {
            guard !checkingNode else { return }
            checkingNode = true
            Task {
                node = await TailNode.current()
                checkingNode = false
                if route == .tail && singleMac && ip.isEmpty && invite == nil { recommend() }
            }
        }

        private func recommend() {
            closeInvite()
            prepared = false
            if service.config != nil && !editingAddress { return }
            if route == .tail && singleMac {
                ip = node?.ip ?? detectedIPs.first { $0.network == "Tailscale" }?.ip ?? ""
            } else if route == .netbird {
                ip = detectedIPs.first { $0.network == "NetBird" }?.ip ?? ""
            } else {
                ip = detectedIPs.first { $0.isLAN }?.ip ?? ""
            }
        }

        private var routePicker: some View {
            Picker("手机连接方式", selection: $route) {
                ForEach(Route.allCases) { item in Text(item.title).tag(item) }
            }.pickerStyle(.segmented)
        }

        private var routeHelp: String {
            switch route {
            case .tail where singleMac:
                return selectedNode?.dns != nil
                    ? "Tailscale 直连 · 已识别本机节点，可通过 MagicDNS 找回新地址。"
                    : "Tailscale 直连 · 未确认 MagicDNS，地址变化后请重新扫码。"
            case .tail: return "通过另一台常在线设备的子网路由连接，使用 Mac 的局域网地址。若要直连本机 Tailscale，请先确认单机恢复条件。"
            case .relay: return "这里用 Mac 的局域网地址。扫码后在手机填写节点小宝「自定义组网」映射 IP。"
            case .home: return "选择 iPhone 能通过同一局域网或企业 VPN 访问的 Mac 地址。"
            case .netbird: return "请确认两端均已加入同一个 NetBird 网络。"
            }
        }

        private var listenerSetupCard: some View {
            SurfaceCard(spacing: 12) {
                Label(editingAddress ? "更新地址 · 保留原配对" : "手机怎么连接这台 Mac？", systemImage: "network")
                    .font(.headline)
                routePicker
                if service.config == nil {
                    Toggle("单机模式 · 已部署外部认证重启", isOn: $managed)
                        .font(.callout)
                }
                Text(routeHelp).font(.callout).foregroundStyle(.secondary)
                HStack {
                    let entry = detectedIPs.first { $0.ip == address }
                    Text(entry?.title ?? "待选择")
                    Spacer()
                    Text(address).monospacedDigit()
                    Button("刷新", systemImage: "arrow.clockwise") {
                        node = nil
                        detectedIPs = LocalNetworkInterfaces.activePrivateIPv4()
                        recommend()
                        checkNode()
                    }.disabled(checkingNode)
                }
                DisclosureGroup("其他网卡与手动地址") {
                    ForEach(detectedIPs) { entry in
                        Button {
                            ip = entry.ip
                        } label: {
                            HStack {
                                Image(systemName: address == entry.ip ? "checkmark.circle.fill" : "circle")
                                Text(entry.title)
                                Text(entry.iface).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Text(entry.ip).monospacedDigit()
                            }.padding(6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    TextField("本机私网 IPv4", text: $ip).textFieldStyle(.roundedBorder)
                }
                if managed && service.config == nil { LocalSetup(ip: $ip, prepared: $prepared) }
                if editingAddress {
                    if let issue = addressProblem { Text(issue).foregroundStyle(.orange) }
                    Button("更新地址并保留配对") { confirmAddress = true }
                        .disabled(addressProblem != nil || checkingNode)
                }
            }
        }

        private func readPendingKey() -> String {
            var bytes = [UInt8](repeating: 0, count: 44)
            guard MKPendingController(&bytes, 44) == 1 else { return "" }
            return String(decoding: bytes, as: UTF8.self)
        }

        private func closeInvite() {
            hostCheck?.cancel()
            hostCheck = nil
            sshIssue = ""
            if invite?.token != nil { _ = MKSetInvitation("") }
            pendingKey = ""
            invite = nil
            problem = ""
        }

        private var addressProblem: String? {
            guard !address.isEmpty, !address.utf8.contains(0), MKLocalInterface(address) == 1 else {
                return "请先选择当前 Mac 可用的地址。"
            }
            if service.config?.paused == true && !editingAddress { return "请先恢复接收再配对。" }
            if (node?.ip == address || detectedIPs.contains(where: { $0.ip == address && $0.network == "Tailscale" }))
                && (route != .tail || !singleMac) {
                return "这是 Tailscale 直连地址，请先核实单机模式。子网路由请选局域网地址。"
            }
            if route == .tail && singleMac, let node, node.ip != address {
                return "与当前 Tailscale 节点地址不一致，请更新地址。"
            }
            if !PairingInvite.validHost(address, route: route, managed: singleMac) {
                return route == .tail
                    ? "这个 Tailscale 地址只适用于已验证的单机模式。使用子网路由时，请改选 Mac 的局域网地址。"
                    : "请选 Mac 的局域网地址。映射地址在 iPhone 上填写。"
            }
            if singleMac && service.config == nil && !prepared {
                return "请先完成上方的单机模式检查。"
            }
            return nil
        }

        private func showInvite() {
            guard hostCheck == nil, addressProblem == nil, !service.failed,
                !editingAddress, service.countdown == 0, !service.awaitingSystemRestart else { return }
            closeInvite()
            let inputs = inviteInputs
            hostCheck = Task {
                let result = await Task.detached(priority: .userInitiated) {
                    var bytes = [UInt8](repeating: 0, count: 50)
                    let status = MKLocalHostFingerprint(&bytes, 50)
                    return (status, String(decoding: bytes, as: UTF8.self))
                }.value
                guard !Task.isCancelled else { return }
                hostCheck = nil
                guard inputs == inviteInputs, addressProblem == nil, !service.failed,
                    !editingAddress, service.countdown == 0, !service.awaitingSystemRestart else { return }
                switch result.0 {
                case 1:
                    presentInvite(fingerprint: result.1)
                case 0:
                    sshIssue = "本机远程登录暂未响应。请在「系统设置 → 通用 → 共享」确认远程登录已开启，再返回归航。"
                default:
                    sshIssue = "无法读取本机的 ED25519 主机公钥。请稍后重新检查。如果持续失败，请检查远程登录的主机密钥配置。"
                }
            }
        }

        private func presentInvite(fingerprint: String) {
            do {
                let key = try Pairing.publicKey(controller: nil)
                guard service.config == nil || key == service.config?.receiver else {
                    problem = "接收身份与已保存的配对不一致，请先核对原有配对。"
                    return
                }
                local = key
                let name = Host.current().localizedName ?? "Mac"
                let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
                let value = PairingInvite(name: String(name.prefix(38)), host: address, user: NSUserName(),
                    route: route, managed: singleMac, receiver: key, fingerprint: fingerprint,
                    token: token, magicDNS: selectedNode?.dns)
                guard PairingInvite.decode(try value.encode()) != nil else {
                    problem = "无法生成配对码，请检查账户短名称和地址，或使用手动配对。"
                    return
                }
                if service.config == nil {
                    let temporary = ReceiverTrust(version: 1, ip: address, receiver: key,
                        managed: singleMac, paused: false, peers: [])
                    do { try Pairing.start(temporary, temporary: true) } catch {
                        problem = "配对监听启动失败，请检查地址与 TCP 42462 端口。"
                        return
                    }
                }
                guard MKSetInvitation(token) == 1 else {
                    problem = "接收端尚未就绪，请先恢复接收。"
                    return
                }
                invite = value
                problem = ""
            } catch {
                problem = "无法读取或保存接收身份，请解锁登录钥匙串后重试。\(error.localizedDescription)"
            }
        }

        // MARK: - Card 3: 可信控制端列表与新增配对

        private var trustedPeersCard: some View {
            let peers = service.config?.peers ?? []

            return SurfaceCard(spacing: 14) {
                HStack {
                    Label(peers.isEmpty ? "连接你的 iPhone" : "可信控制端（\(peers.count) / 8）", systemImage: "laptopcomputer.and.iphone")
                        .font(.headline)
                    Spacer()
                    if service.config != nil {
                        Button {
                            if !showAddForm { syncRoute() }
                            withAnimation(.snappy(duration: 0.25)) { showAddForm.toggle() }
                        } label: {
                            Label(showAddForm ? "收起配对" : "扫码配对或更新", systemImage: showAddForm ? "chevron.up" : "plus")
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

                                Button("备注") {
                                    newName = item.name
                                    renaming = item
                                }.controlSize(.small)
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
                if service.config != nil {
                    routePicker
                    Text(routeHelp).font(.caption).foregroundStyle(.secondary)
                }
                if let issue = addressProblem {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                    if service.config == nil { Text("请展开下方「连接方式」检查网络。").font(.caption) }
                } else if !pendingKey.isEmpty, let token = invite?.token {
                    VStack(spacing: 16) {
                        Image(systemName: "iphone").font(.system(size: 44)).foregroundStyle(MKTheme.brand)
                        Text("是你的 iPhone 吗？").font(.title2.bold())
                        Text(Pairing.comparisonCode(pendingKey, token: token))
                            .font(.largeTitle.monospaced().bold()).tracking(3)
                            .padding(.horizontal, 24).padding(.vertical, 12)
                            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 14))
                        Text("请确认手机上显示相同的配对码。允许后，这台手机可以请求正常重启，直到你撤销配对。")
                            .foregroundStyle(.secondary).frame(maxWidth: 340)
                        if (service.config?.peers.count ?? 0) >= 8 {
                            Text("已配对 8 台设备，请先撤销不再使用的设备。").foregroundStyle(.orange)
                        } else {
                            Button("允许这台手机") {
                                guard readPendingKey() == pendingKey else { closeInvite(); return }
                                peer = pendingKey
                                name = "iPhone · " + String(pendingKey.prefix(4))
                                if let grant = candidate { service.enroll(grant) } else { problem = peerProblem }
                                peer = ""
                            }.mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                .controlSize(.large)
                                .disabled(service.countdown > 0)
                        }
                        Button("拒绝", role: .destructive) { closeInvite() }
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
                } else if hostCheck != nil {
                    ProgressView("正在准备配对码…").frame(maxWidth: .infinity)
                } else if let invite, let pin = invite.fingerprint, let payload = try? invite.encode() {
                    VStack(spacing: 12) {
                        Text("用 iPhone 扫描配对").font(.title2.bold())
                        Text("打开归航，点「扫码配对 Mac」").foregroundStyle(.secondary)
                        QRCodeView(payload: payload, size: 224)
                        Text(invite.name).font(.headline)
                        Text("2 分钟内有效 · 请勿分享").font(.caption).foregroundStyle(.secondary)
                        Button("刷新配对码") { showInvite() }.buttonStyle(.link)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6)
                    DisclosureGroup("查看身份信息") {
                        Text("\(invite.user) · \(invite.host)").textSelection(.enabled)
                        Text(pin).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        Text("接收公钥  \(shortKeyPreview(invite.receiver))").font(.caption)
                    }
                } else if !sshIssue.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "macwindow.badge.plus").font(.largeTitle).foregroundStyle(MKTheme.brand)
                        Text("暂时无法生成配对码").font(.title2.bold())
                        Text(sshIssue)
                            .foregroundStyle(.secondary)
                        Button("打开共享设置") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }.mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                        Button("重新检查") { showInvite() }.buttonStyle(.link)
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 18)
                } else {
                    Button(problem.isEmpty ? "显示配对码" : "重新生成配对码", systemImage: "qrcode") {
                        showInvite()
                    }
                    .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                    .disabled(checkingNode || service.countdown > 0 || service.awaitingSystemRestart)
                    Text("仅向自己的手机展示。配对码含设备名称、账户短名、网络地址、公钥和主机指纹。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.orange) }
                if let key = activeReceiverKey, pendingKey.isEmpty {
                    DisclosureGroup("手动配对或使用旧版手机") {
                        Text(key).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        CopyButton(text: key, title: "复制接收公钥")
                        QRCodeView(payload: key, size: 140)
                        if addressProblem == nil { manualEnrollment }
                    }
                }
                Text("长期有效直至手动撤销，仅允许正常重启。关闭窗口仍保持接收，退出归航会停止。仅监听指定私网地址的 TCP 42462，切勿映射公网。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .task(id: inviteInputs) {
                // 等网卡选择和地址输入稳定。过期或被拒绝后不自动重开邀请。
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled, invite == nil, sshIssue.isEmpty, !checkingNode, addressProblem == nil,
                    service.config == nil || service.online, !service.failed, !editingAddress,
                    service.countdown == 0, !service.awaitingSystemRestart, problem.isEmpty else { return }
                showInvite()
            }
        }

        private var inviteInputs: String {
            [address, route.rawValue, String(singleMac), String(prepared), String(checkingNode),
                String(service.online), String(service.config?.paused == true)].joined(separator: "|")
        }

        @ViewBuilder private var manualEnrollment: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("粘贴 iPhone 上复制的控制端公钥，核对后确认配对")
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
                    Text(peerProblem)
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
        }
    }
#endif
