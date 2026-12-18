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
    static func approve(_ d: Device, operation: ReceiverOperation, context: LAContext) async throws {
        let reason: String
        switch operation {
        case .test: reason = "测试与 \(d.name) 的连接，不会重启或解锁。"
        case .rehearsal: reason = "现场演练将立即请求重启 \(d.name)。请留在 Mac 旁，必要时手动解锁。"
        case .restart: reason = "确认现在重启 \(d.name) · \(d.endpoint)。不会自动提交磁盘密码。"
        }
        context.localizedFallbackTitle = ""
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw AccessFailure.unavailable
        }
        do {
            guard try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: reason)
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
        /// 优先使用系统级 Homebrew tailscale CLI（避免与旧图形版冲突），再回退 App 路径。
        private static let cliCandidates = [
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/bin/tailscale",
        ]

        static func current() async -> TailNode? {
            await Task.detached(priority: .utility) {
                guard let path = cliCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
                else { return nil }
                let tool = Process()
                tool.executableURL = URL(fileURLWithPath: path)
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
        @Published private(set) var lastTestAt: Date?
        @Published private(set) var lastRequestAt: Date?
        @Published private(set) var lastRequestResult = ""
        /// 系统已接受重启请求，等待退出或恢复接收期间禁止安装更新。
        @Published private(set) var awaitingSystemRestart = false
        @Published private(set) var failed = false
        @Published private(set) var online = false
        @Published private(set) var warning = ""
        /// 标识是否已具备通过 System Events 发起重启的自动化权限。
        @Published private(set) var automationAuthorized = true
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
            lastTestAt = nil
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
        func changeAddress(_ ip: String, path: ReceiverPath, node: TailNode?, managed: Bool, prepared: Bool) -> Bool {
            guard var trust = config, !failed, !awaitingSystemRestart, countdown == 0,
                path.matches(ip, interfaces: LocalNetworkInterfaces.activePrivateIPv4(), node: node) else {
                warning = "请检查当前网络连接后重试。"
                return false
            }
            trust.managed = managed
            trust.ip = ip
            trust.preferredRoute = path.route
            trust.tailNodeID = path == .direct && node?.ip == ip ? node?.id : nil
            automationAuthorized = event("get name")
            if !automationAuthorized {
                warning = "请先在「系统设置 → 隐私与安全性 → 自动化」中允许归航控制系统事件。"
                return false
            }
            guard MKStopForUpdate() == 1 else {
                warning = "有待处理的重启请求，暂时无法修改。"
                return false
            }
            warning = ""
            save(trust)
            return !failed && config == trust
        }

        /// 检查或触发系统自动化授权；被拒时可一键跳转到系统设置对应面板。
        @discardableResult
        func checkAutomationPermission(openSettingsIfDenied: Bool = false) -> Bool {
            let ok = event("get name")
            automationAuthorized = ok
            if ok {
                if warning.contains("系统事件") || warning.contains("自动化") { warning = "" }
            } else if openSettingsIfDenied,
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            {
                NSWorkspace.shared.open(url)
            }
            return ok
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
            automationAuthorized = event("get name")
            guard automationAuthorized else {
                warning = "请在弹出的系统窗口中允许归航控制「系统事件」，或在系统设置 → 隐私与安全性 → 自动化中勾选。"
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
            DesktopApps.recordCurrentBootIfNeeded()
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
            guard let path = ReceiverPath.saved(trust) else {
                status = "原线路已停用，请更新地址并重新扫码"
                return
            }
            let stamp = generation
            worker = Task {
                var tick = 0
                while generation == stamp && !Task.isCancelled {
                    if !online {
                        if MKLocalInterface(trust.ip) == 1 {
                            let currentNode = path == .direct ? await TailNode.current() : nil
                            guard generation == stamp, !Task.isCancelled else { return }
                            guard path.matches(trust.ip, interfaces: LocalNetworkInterfaces.activePrivateIPv4(), node: currentNode),
                                currentNode == nil || trust.tailNodeID == nil || currentNode?.id == trust.tailNodeID else {
                                status = "原网卡或节点无法确认，请更新地址并重新扫码"
                                try? await Task.sleep(for: .seconds(5))
                                continue
                            }
                            do {
                                try Pairing.start(trust)
                                online = true
                                tick = 0
                                automationAuthorized = AuthRestart.isConfigured || event("get name")
                                status = automationAuthorized ? ("正在接收 · " + trust.ip) : "已在线，但缺少重启权限（请点击上方授权）"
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
                    if MKTakeConnectionTest() == 1 { lastTestAt = Date() }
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
            countdown = RestartCountdown.seconds
            let cancel: () -> Void = { [weak self] in
                guard let self, self.generation == stamp else { return }
                self.cancelRequest()
            }
            let content = NSHostingView(rootView: Countdown(timer: nil, cancel: cancel))
            alert.contentView = content
            panel = alert
            alert.center()
            alert.orderFrontRegardless()
            // 先完整呈现 10 秒，再开始计时。显示和请求共用同一个单调时钟。
            let timer = RestartCountdown(start: .now)
            content.rootView = Countdown(timer: timer, cancel: cancel)
            while generation == stamp && !Task.isCancelled {
                let remaining = timer.reading(at: .now).seconds
                guard remaining > 0 else { break }
                countdown = remaining
                status = "配对设备已确认 · 还有 \(remaining) 秒"
                do { try await Task.sleep(until: timer.nextTick(after: remaining), clock: .continuous) }
                catch { return false }
            }
            guard generation == stamp, !Task.isCancelled else { return false }
            panel?.orderOut(nil)
            panel = nil
            countdown = 0
            guard ContinuousClock.now < limit, MKReceiverState(0) == 2 else {
                lastRequestResult = "请求已过期，未请求系统重启"
                return false
            }
            // 若已开启认证重启且本机启用了 FileVault，执行 fdesetup authrestart 跳过锁盘；
            // 失败时绝不降级为普通重启，防止把 Mac 锁死在文件保险箱界面。
            if AuthRestart.isConfigured {
                let fvStatus = await AuthRestart.inspect()
                if fvStatus.fileVaultOn {
                    let result = await AuthRestart.executeRestart()
                    if result.ok {
                        warning = ""
                        lastRequestResult = "已执行认证重启（跳过文件保险箱），正在重启"
                        return true
                    }
                    warning = "认证重启失败，已阻止普通重启以免锁死文件保险箱：" + result.detail
                    lastRequestResult = "认证重启失败：" + (result.detail.isEmpty ? "请重新开启认证重启" : result.detail)
                    return false
                }
            }
            let accepted = event("restart")
            lastRequestResult = accepted ? "已交给系统，等待重启" : "系统未接受请求，请检查自动化权限"
            return accepted
        }
    }

    /// 浮窗只有表盘按帧刷新，取消按钮和提示保持原位。
    @MainActor struct Countdown: View {
        let timer: RestartCountdown?
        let cancel: () -> Void
        @Environment(\.colorScheme) private var scheme

        private var ink: Color { scheme == .dark ? .white : Color(white: 0.12) }
        private var accent: Color {
            scheme == .dark ? Color(red: 0.24, green: 0.79, blue: 0.8) : Color(red: 0.03, green: 0.43, blue: 0.46)
        }

        private func ringColor(for seconds: Int) -> Color {
            if seconds <= 3 { return Color(red: 0.94, green: 0.27, blue: 0.24) }
            if seconds <= 6 { return Color(red: 0.92, green: 0.54, blue: 0.08) }
            return accent
        }

        var body: some View {
            HStack(spacing: 20) {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                    let reading = timer?.reading(at: .now) ?? (seconds: RestartCountdown.seconds, fraction: 1)
                    ZStack {
                        Circle().strokeBorder(ink.opacity(0.12), lineWidth: 6)
                        Circle().inset(by: 3)
                            .trim(from: 0, to: reading.fraction)
                            .stroke(ringColor(for: reading.seconds), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 0) {
                            Text(verbatim: String(reading.seconds))
                                .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                            Text("秒").font(.caption).foregroundStyle(ink.opacity(0.72))
                        }
                        .fixedSize()
                    }
                    .transaction { $0.animation = nil }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("距离重启还有 \(reading.seconds) 秒")
                }
                .frame(width: 88, height: 88)

                VStack(alignment: .leading, spacing: 9) {
                    Text("这台 Mac 即将重启").font(.title3.weight(.semibold))
                    Text("已配对的设备发起了重启。未保存的文稿可能会阻止重启。")
                        .font(.callout)
                        .foregroundStyle(ink.opacity(0.76))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: cancel) {
                        Text("取消本次重启")
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 16).frame(height: 32)
                            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                            .background(accent, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(20)
            .frame(width: 396, height: 162)
            .foregroundStyle(ink)
            .background(Color(white: scheme == .dark ? 0.16 : 0.98))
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
        @State private var managed = false
        @State private var prepared = false
        @State private var local = ""
        @State private var problem = ""
        @State private var proposal: ReceiverTrust?
        @State private var renaming: TrustedController?
        @State private var newName = ""
        @State private var toRemove: TrustedController?
        @State private var clearAll = false
        @State private var invite: PairingInvite?
        @State private var path: ReceiverPath = .lan
        private var route: Route { path.route }
        private var checkOnly: Bool { false }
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
                        DisclosureGroup("连接方式 · " + path.rawValue) {
                            listenerSetupCard
                        }
                    } else {
                        statusOverviewCard
                        if !service.failed {
                            if editingAddress { listenerSetupCard } else { trustedPeersCard }
                        }
                    }
                    EnvironmentCard(service: service, targetIP: address) { syncRoute() }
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
                if !service.automationAuthorized { _ = service.checkAutomationPermission() }
                if !sshIssue.isEmpty, showAddForm, !editingAddress { showInvite() }
            }
            .onChange(of: service.config) { previous, newConfig in
                autoLogin = SMAppService.mainApp.status == .enabled
                editingAddress = false
                prepared = false
                peer = ""
                name = ""
                closeInvite()
                syncRoute()
                showAddForm = newConfig == nil || (previous != nil && (previous?.ip != newConfig?.ip
                    || previous?.managed != newConfig?.managed || previous?.preferredRoute != newConfig?.preferredRoute))
            }
            .onChange(of: ip) { _, _ in prepared = false; closeInvite() }
            .onChange(of: managed) { _, _ in recommend() }
            .onChange(of: path) { _, _ in recommend() }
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
                    if service.changeAddress(address, path: path, node: selectedNode, managed: singleMac, prepared: prepared) {
                        editingAddress = false
                        syncRoute()
                        showAddForm = true
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("即将改为 " + address + "，请用手机重新扫码同步地址。")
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
                Text("请核对手机上的控制端公钥。允许后，这台手机可以直接远程重启这台 Mac，随时可撤销。\n"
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
                    let savedPath = ReceiverPath.saved(grant)
                    let pathConfirmed = service.online || savedPath?.matches(grant.ip, interfaces: detectedIPs, node: node) == true
                    HStack(spacing: 10) {
                        Label(
                            pathConfirmed ? (savedPath?.rawValue ?? "原线路已停用") : "原地址待核对",
                            systemImage: grant.managed ? "macmini" : "network"
                        )
                        Text("·").foregroundStyle(.secondary)
                        Text("\(grant.ip)（TCP 42462）")
                            .font(.system(.caption, design: .monospaced))
                        Spacer()
                        if grant.tailNodeID != nil { Image(systemName: "arrow.triangle.2.circlepath").help("跟随 Tailscale 节点") }
                        Button(editingAddress ? "取消修改" : "更新地址") {
                            closeInvite()
                            editingAddress.toggle()
                            syncRoute()
                        }
                        .disabled(service.countdown > 0 || service.awaitingSystemRestart)
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if let date = service.lastTestAt {
                    Label("收到连接测试 · " + date.formatted(date: .omitted, time: .standard) + " · 未重启",
                        systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.callout)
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

                if !service.automationAuthorized && !service.failed {
                    HStack(spacing: 8) {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                        Text("尚未获得「系统事件」重启权限，收到手机请求后将无法执行重启。")
                            .font(.caption)
                        Spacer()
                        Button("立即授权") {
                            service.checkAutomationPermission(openSettingsIfDenied: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

        private var singleMac: Bool { path == .direct }
        private var needsSetup: Bool { false }

        private var selectedNode: TailNode? {
            path == .direct && node?.ip == address ? node : nil
        }

        private var choices: [LocalInterfaceAddress] { path.choices(detectedIPs, node: node) }

        private func syncRoute() {
            managed = service.config?.managed ?? false
            detectedIPs = LocalNetworkInterfaces.activePrivateIPv4()
            let preferred: ReceiverPath = ReceiverPath.direct.choices(detectedIPs, node: node).isEmpty ? .lan : .direct
            if let trust = service.config, let saved = ReceiverPath.saved(trust),
                !editingAddress || saved.matches(trust.ip, interfaces: detectedIPs, node: node) {
                path = saved
            } else {
                path = preferred
            }
            recommend()
            checkNode()
        }

        private func checkNode() {
            guard !checkingNode else { return }
            checkingNode = true
            Task {
                node = await TailNode.current()
                checkingNode = false
                if path == .direct && invite == nil && ip != choices.first?.ip { recommend() }
            }
        }

        private func recommend() {
            closeInvite()
            prepared = false
            if service.config != nil && !editingAddress { return }
            ip = choices.first?.ip ?? ""
        }

        private var routeHelp: String {
            switch path {
            case .direct:
                return selectedNode?.dns != nil
                    ? "手机和 Mac 登录同一 Tailscale 即可直连，支持自动找回新地址。"
                    : "手机和 Mac 登录同一 Tailscale 即可直连。"
            case .subnet: return "通过家里或公司另一台 Tailscale 子网路由访问本机局域网地址。"
            case .lan: return "手机与这台 Mac 连在同一个 Wi-Fi / 局域网时使用。"
            }
        }

        private var listenerSetupCard: some View {
            SurfaceCard(spacing: 12) {
                Label(editingAddress ? "切换网络地址" : "选择连接方式", systemImage: "network")
                    .font(.headline)
                Picker("连接方式", selection: $path) {
                    ForEach(ReceiverPath.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.pickerStyle(.segmented)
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
                if choices.count > 1 {
                    Picker("本机地址", selection: $ip) {
                        ForEach(choices) { entry in
                            Text(entry.title + " · " + entry.ip).tag(entry.ip)
                        }
                    }
                }
                if editingAddress {
                    if let issue = addressProblem { Text(issue).foregroundStyle(.orange) }
                    Button("保存地址") { confirmAddress = true }
                        .buttonStyle(.borderedProminent)
                        .tint(MKTheme.brand)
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
            if !editingAddress, let trust = service.config {
                if trust.paused { return "请先恢复接收再配对。" }
                if ReceiverPath.saved(trust) != path || !path.matches(address, interfaces: detectedIPs, node: node) {
                    return "原地址不属于可用线路。请点「更新地址」，保存后再扫码。"
                }
            }
            guard path.matches(address, interfaces: detectedIPs, node: node), MKLocalInterface(address) == 1 else {
                return path == .direct ? "未找到本机 Tailscale 地址，请连接后刷新。" : "请连接 Wi-Fi 或网线后刷新。"
            }
            if needsSetup && !prepared {
                return "请先完成上方的单机模式检查。"
            }
            return nil
        }

        private func showInvite() {
            guard hostCheck == nil, addressProblem == nil, !service.failed,
                !editingAddress, service.countdown == 0, !service.awaitingSystemRestart else { return }
            closeInvite()
            let inputs = inviteInputs
            let host = address
            hostCheck = Task {
                let result = await Task.detached(priority: .userInitiated) {
                    var bytes = [UInt8](repeating: 0, count: 50)
                    let status = MKLocalHostFingerprint(&bytes, 50)
                    let pin = String(decoding: bytes, as: UTF8.self)
                    guard status == 1 else { return (status, pin, Verification.unavailable) }
                    // 已有公钥文件不代表远程登录仍在工作。只核验本机所选地址，不进行登录。
                    guard MKLocalInterface(host) == 1 else { return (status, pin, Verification.offline) }
                    let check = Verification(rawValue: MKCheck(MKNewCheck(), host, pin, 0)) ?? .invalid
                    return (status, pin, check)
                }.value
                guard !Task.isCancelled else { return }
                hostCheck = nil
                guard inputs == inviteInputs, addressProblem == nil, !service.failed,
                    !editingAddress, service.countdown == 0, !service.awaitingSystemRestart else { return }
                switch result.0 {
                case 1:
                    guard result.2 == .verified else {
                        sshIssue = result.2 == .mismatch
                            ? "所选地址返回的主机指纹与本机不同。请核对当前连接方式和远程登录服务。"
                            : "无法在所选地址验证远程登录。请检查「共享 → 远程登录」和当前网络后重试。"
                        return
                    }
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
                // 确保首次配对生成的配置里 managed 与当前路径一致。
                managed = singleMac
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
                    Text(path.rawValue + " · " + address).font(.headline)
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
                        Text("请确认手机上显示相同的配对码。允许后，这台手机可以直接远程重启这台 Mac，随时可在列表中撤销。")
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
                        if service.config == nil {
                            Text(path.rawValue + " · " + address).font(.callout)
                            Text(routeHelp).font(.caption).foregroundStyle(.secondary)
                        }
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
                Text("配对长期有效，可随时撤销。关闭窗口仍保持接收，退出归航会停止。仅监听指定私网地址的 TCP 42462，切勿映射公网。")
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
