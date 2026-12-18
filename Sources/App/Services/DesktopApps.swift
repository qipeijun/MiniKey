#if os(macOS)
    import AppKit
    import Darwin
    import Security
    import ServiceManagement
    import SwiftUI
    import UniformTypeIdentifiers

    // All app choices are made on the target in a local file picker. Neither the
    // control protocol nor transferred profiles can add a path or a login item.
    @MainActor enum DesktopApps {
        enum Slot: String, CaseIterable {
            /// 只允许自动打开本机的 Tailscale 客户端。
            case network
            /// 用户选定的远程桌面客户端。
            case desktop
            var name: String { self == .network ? "Tailscale" : "UU 或远程桌面" }
            var symbol: String { self == .network ? "network" : "display" }
            var preference: String { "login.app." + rawValue }
        }
        struct Choice: Codable, Equatable {
            let path, bundle, team: String
            var url: URL { URL(fileURLWithPath: path) }
        }
        static let defaults = UserDefaults.standard
        static let stamp = "login.lastBoot"
        static let report = "login.lastReport"

        static func bootID() -> String? {
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
                size > 0, size < 256
            else { return nil }
            var bytes = [CChar](repeating: 0, count: size + 1)
            let result = bytes.withUnsafeMutableBytes {
                sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
            }
            guard result == 0 else { return nil }
            return UUID(uuidString: String(cString: bytes))?.uuidString
        }
        static func validate(_ source: URL) -> Choice? {
            let url = source.resolvingSymlinksInPath().standardizedFileURL
            guard url.path.hasPrefix("/Applications/"), url.pathExtension == "app",
                let bundle = Bundle(url: url)?.bundleIdentifier, bundle != Bundle.main.bundleIdentifier
            else { return nil }
            var code: SecStaticCode?
            let flags = SecCSFlags(rawValue: 0)
            guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
                let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
            else { return nil }
            var info: CFDictionary?
            guard
                SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                    == errSecSuccess,
                let details = info as? [String: Any],
                let team = details[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty
            else { return nil }
            return Choice(path: url.path, bundle: bundle, team: team)
        }
        static func choice(_ slot: Slot) -> Choice? {
            guard let raw = defaults.data(forKey: slot.preference) else { return nil }
            guard let choice = try? JSONDecoder().decode(Choice.self, from: raw),
                slot != .network || choice.path == "/Applications/Tailscale.app" else { return nil }
            return choice
        }
        static func choose(_ slot: Slot) -> String {
            let panel = NSOpenPanel()
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.applicationBundle]
            panel.allowsMultipleSelection = false
            panel.prompt = "选作" + slot.name
            guard panel.runModal() == .OK, let url = panel.url else { return "已取消选择。" }
            if slot == .network && url.resolvingSymlinksInPath().path != "/Applications/Tailscale.app" {
                return "请选择「应用程序」中的 Tailscale。"
            }
            guard let app = validate(url), let data = try? JSONEncoder().encode(app) else {
                return "请选择「应用程序」目录中签名有效的第三方应用。"
            }
            defaults.set(data, forKey: slot.preference)
            return "已选择 " + app.url.lastPathComponent
        }
        static func launch(_ app: Choice) async -> String {
            let name = app.url.deletingPathExtension().lastPathComponent
            guard validate(app.url) == app else { return name + " 路径或签名变化，请重新选择" }
            if NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).contains(
                where: {
                    $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == app.path
                })
            {
                return name + " 已运行"
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.createsNewApplicationInstance = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: app.url, configuration: config)
                return name + " 已请求启动"
            } catch { return name + " 未能打开" }
        }
        /// 登录启动已开启但尚未记录基线 bootID 时补齐，确保下次重启能自动拉起桌面应用。
        static func recordCurrentBootIfNeeded() {
            guard SMAppService.mainApp.status == .enabled,
                defaults.string(forKey: stamp) == nil,
                let boot = bootID()
            else { return }
            defaults.set(boot, forKey: stamp)
        }

        static func restore() async {
            guard SMAppService.mainApp.status == .enabled, let boot = bootID() else { return }
            guard let previous = defaults.string(forKey: stamp) else {
                defaults.set(boot, forKey: stamp)
                return
            }
            guard previous != boot else { return }
            defaults.set(boot, forKey: stamp)
            var lines = [String]()
            for slot in Slot.allCases {
                guard SMAppService.mainApp.status == .enabled, !Task.isCancelled else { return }
                if let app = choice(slot) { lines.append(await launch(app)) }
            }
            if !lines.isEmpty {
                defaults.set(Date.now.formatted() + " " + lines.joined(separator: " · "), forKey: report)
            }
        }
    }

    @MainActor struct LoginTools: View {
        @State private var state = SMAppService.mainApp.status
        @State private var message = ""
        @State private var choices = DesktopApps.Slot.allCases.map { DesktopApps.choice($0) }
        @AppStorage("login.lastReport") private var lastReport = ""

        private var loginEnabledBinding: Binding<Bool> {
            Binding(
                get: { state == .enabled },
                set: { wantEnabled in
                    if wantEnabled {
                        guard let id = DesktopApps.bootID() else {
                            message = "无法识别本次启动，未注册。"
                            return
                        }
                        DesktopApps.defaults.set(id, forKey: DesktopApps.stamp)
                        do {
                            try SMAppService.mainApp.register()
                            message = "已申请登录启动，请在系统登录项核对状态。"
                        } catch {
                            message = "请将归航放入「应用程序」目录，并检查系统登录项授权。"
                        }
                    } else {
                        do {
                            try SMAppService.mainApp.unregister()
                            DesktopApps.defaults.removeObject(forKey: DesktopApps.stamp)
                            message = "已关闭归航的登录启动。"
                        } catch {
                            message = "请在系统设置中管理登录项。"
                        }
                    }
                    state = SMAppService.mainApp.status
                }
            )
        }

        var body: some View {
            SurfaceCard(spacing: 14) {
                HStack {
                    Label("登录后自动恢复", systemImage: "power")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        title: state == .enabled ? "登录启动已开" : "未开启登录启动",
                        tone: state == .enabled ? .online : .neutral
                    )
                }

                Text("重新启动并进入桌面后，自动恢复归航接收，并按需启动 Tailscale 和远程桌面工具。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("登录桌面时自动启动归航", isOn: loginEnabledBinding)
                    .font(.callout)

                Divider()

                VStack(spacing: 10) {
                    ForEach(DesktopApps.Slot.allCases.indices, id: \.self) { i in
                        let slot = DesktopApps.Slot.allCases[i]
                        HStack(spacing: 10) {
                            if let app = choices[i] {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                                    .resizable()
                                    .frame(width: 28, height: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(app.url.deletingPathExtension().lastPathComponent)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text(slot.name)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Image(systemName: slot.symbol)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(slot.name)
                                        .font(.callout)
                                    Text("未选择（若已有系统登录项可跳过）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Button(choices[i] == nil ? "选择…" : "更换") {
                                message = DesktopApps.choose(slot)
                                choices[i] = DesktopApps.choice(slot)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if choices[i] != nil {
                                Button("移除", role: .destructive) {
                                    DesktopApps.defaults.removeObject(forKey: slot.preference)
                                    choices[i] = nil
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }

                HStack {
                    Button("打开系统登录项设置") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }

                if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !lastReport.isEmpty {
                    Text("上次恢复：" + lastReport)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            ) { _ in
                state = SMAppService.mainApp.status
            }
        }
    }

    @MainActor struct LocalSetup: View {
        @Binding var ip: String
        @Binding var prepared: Bool
        @State private var message = ""
        @State private var checkedIP = ""
        @State private var checking = false

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                stepBox(number: "1", title: "配置可持续使用的认证重启（外部工具）") {
                    HStack(spacing: 8) {
                        installed(
                            ["Password Utility"], title: "Password Utility",
                            page: "https://twocanoes.com/products/mac/password-utility/")
                        Link(
                            "查看配置说明",
                            destination: URL(
                                string: "https://twocanoes.com/knowledge-base/password-utility-admin-guide/")!
                        )
                        .font(.caption)
                    }
                }

                stepBox(number: "2", title: "启用登录前组网并核验本机屏幕共享") {
                    HStack(spacing: 8) {
                        installed(
                            ["Tailscale"], title: "Tailscale",
                            page: "https://tailscale.com/download/mac")
                        Button {
                            runCheck()
                        } label: {
                            if checking {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("检查中…")
                                }
                            } else {
                                Label(
                                    checkedIP == ip && !ip.isEmpty ? "已核验本机与共享" : "检查本机地址与共享",
                                    systemImage: checkedIP == ip && !ip.isEmpty
                                        ? "checkmark.circle.fill" : "stethoscope"
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(checkedIP == ip && !ip.isEmpty ? .green : MKTheme.brand)
                        .controlSize(.small)
                        .disabled(checking || ip.isEmpty)
                    }

                    if !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(checkedIP == ip && !ip.isEmpty ? .green : .orange)
                    }
                }

                Toggle("我已配置外部认证重启，并确认了解登录前联网条件", isOn: $prepared)
                    .font(.callout)
                    .disabled(ip.isEmpty || checkedIP != ip || checking)
            }
            .padding(12)
            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .task(id: ip) {
                prepared = false
                checkedIP = ""
                message = ""
                checking = false
                guard !ip.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !checking, checkedIP != ip else { return }
                await checkSharing(ip)
            }
        }

        private func stepBox<Content: View>(
            number: String, title: String, @ViewBuilder content: () -> Content
        ) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(number)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(MKTheme.brand, in: Circle())
                    Text(title)
                        .font(.caption.weight(.semibold))
                }
                content()
                    .padding(.leading, 26)
            }
        }

        private func runCheck() {
            Task { await checkSharing(ip) }
        }

        private func checkSharing(_ target: String) async {
            guard !checking, !Task.isCancelled else { return }
            prepared = false
            checkedIP = ""
            checking = true
            let supported = await Task.detached {
                guard !target.utf8.contains(0), MKLocalInterface(target) == 1 else {
                    return 0
                }
                return MKScreenReady(target, 0) == 1 ? 2 : 1
            }.value
            guard !Task.isCancelled, ip == target else { return }
            checking = false
            switch supported {
            case 2:
                checkedIP = target
                message = "当前地址属于本机且屏幕共享已响应，建议先在现场演练。"
            case 1:
                message = "未收到屏幕共享响应，请在系统设置开启「屏幕共享」。"
            default:
                message = "请填写或选择本机已连接的私网接口 IPv4。"
            }
        }

        @ViewBuilder private func installed(_ names: [String], title: String, page: String) -> some View {
            if let location = names.map({ URL(fileURLWithPath: "/Applications/" + $0 + ".app") }).first(
                where: { FileManager.default.fileExists(atPath: $0.path) })
            {
                Button("打开 " + title) {
                    Task {
                        guard let entry = DesktopApps.validate(location) else {
                            message = "请重新核对应用签名。"
                            return
                        }
                        do {
                            _ = try await NSWorkspace.shared.openApplication(
                                at: entry.url, configuration: NSWorkspace.OpenConfiguration())
                        } catch { message = "未能打开应用，请从「应用程序」手动打开。" }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Link(title + " 官网", destination: URL(string: page)!)
                    .font(.caption)
            }
        }
    }

    // MARK: - 方案 B：认证重启（跳过本次文件保险箱）与登录前 tailscaled 检测

    /// 认证重启运行状态快照。
    struct AuthRestartStatus: Equatable, Sendable {
        /// 本机是否开启了文件保险箱（FileVault）。
        let fileVaultOn: Bool
        /// 本机硬件与系统是否支持 fdesetup authrestart。
        let supported: Bool
        /// 是否已安装最小权限 sudoers 规则。
        let sudoersInstalled: Bool
        /// 本机钥匙串是否已保存认证重启密码。
        let passwordSaved: Bool
        /// 是否检测到系统级登录前 Tailscale 守护进程（tailscaled LaunchDaemon）。
        let preLoginTailscaleReady: Bool
        /// 是否同时运行了图形版 Tailscale.app（会与 tailscaled 抢占路由导致登录前离线和短暂断网）。
        let guiTailscaleConflict: Bool

        /// 认证重启是否已配置完成并可直接执行。
        var enabled: Bool { fileVaultOn && supported && sudoersInstalled && passwordSaved }
        /// 登录前网络是否真正无冲突就绪。
        var preLoginNetworkClean: Bool { preLoginTailscaleReady && !guiTailscaleConflict }
    }

    /// 仅在 macOS 本机管理认证重启（fdesetup authrestart）：
    /// - 密码仅存于本机登录钥匙串，不落盘、不写入命令行参数；
    /// - sudoers 规则严格限定只允许当前用户免密执行 fdesetup authrestart 两条精确命令。
    @MainActor enum AuthRestart {
        private static let sudoersPath = "/etc/sudoers.d/minikey-authrestart"
        private static let serviceName = "MiniKey.AuthRestart.v1"

        private static var validUserName: String? {
            let user = NSUserName()
            guard !user.isEmpty, user.count <= 63,
                user.range(of: "^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}$", options: .regularExpression) != nil
            else { return nil }
            return user
        }

        private static func keychainQuery(for user: String) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: user,
            ]
        }

        private static func readPassword() -> String? {
            guard let user = validUserName else { return nil }
            var query = keychainQuery(for: user)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                let data = item as? Data,
                let password = String(data: data, encoding: .utf8), !password.isEmpty
            else { return nil }
            return password
        }

        private static func savePassword(_ password: String) -> Bool {
            guard let user = validUserName, let data = password.data(using: .utf8) else { return false }
            let query = keychainQuery(for: user)
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = data
                status = SecItemAdd(add as CFDictionary, nil)
            }
            return status == errSecSuccess
        }

        private static func deletePassword() {
            guard let user = validUserName else { return }
            _ = SecItemDelete(keychainQuery(for: user) as CFDictionary)
        }

        /// 当前是否已启用认证重启（需同时存在 sudoers 规则和钥匙串密码）。
        static var isConfigured: Bool {
            FileManager.default.fileExists(atPath: sudoersPath) && readPassword() != nil
        }

        /// 异步采集本机 FileVault、认证重启与登录前 tailscaled 状态。
        static func inspect() async -> AuthRestartStatus {
            let saved = readPassword() != nil
            let sudoers = FileManager.default.fileExists(atPath: sudoersPath)
            return await Task.detached(priority: .utility) {
                let fvOn = runSimple("/usr/bin/fdesetup", args: ["isactive"]).exitCode == 0
                let supportedRes = runSimple("/usr/bin/fdesetup", args: ["supportsauthrestart"])
                let supported = supportedRes.exitCode == 0
                    && supportedRes.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
                let daemonReady = detectPreLoginTailscale()
                let guiConflict = daemonReady && detectGUITailscaleRunning()
                return AuthRestartStatus(
                    fileVaultOn: fvOn,
                    supported: supported,
                    sudoersInstalled: sudoers,
                    passwordSaved: saved,
                    preLoginTailscaleReady: daemonReady,
                    guiTailscaleConflict: guiConflict
                )
            }.value
        }

        /// 一键开启认证重启：安装最小权限 sudoers → 不重启预校验密码与 FileVault 资格 → 存入本机登录钥匙串。
        static func enable(password: String) async -> (ok: Bool, message: String) {
            guard !password.isEmpty, !password.utf8.contains(0) else {
                return (false, "请输入当前 Mac 账户的登录密码。")
            }
            guard let user = validUserName else {
                return (false, "无法识别当前 macOS 账户短名称。")
            }
            let status = await inspect()
            guard status.fileVaultOn else {
                return (false, "当前 Mac 未开启文件保险箱，无需配置认证重启。")
            }
            guard status.supported else {
                return (false, "当前系统或硬件不支持 fdesetup 认证重启。")
            }

            if !status.sudoersInstalled {
                guard installSudoers(for: user) else {
                    return (false, "未完成管理员授权，已取消开启认证重启。")
                }
            }

            // 用 -delayminutes -1 真实校验密码与 FileVault 解锁资格，不立刻重启 Mac。
            let verified = await runAuthRestart(user: user, password: password, dryVerifyOnly: true)
            guard verified.ok else {
                return (false, "密码校验未通过（请确认输入的是本机登录密码，且该账户已开启文件保险箱解锁资格）。" + (verified.detail.isEmpty ? "" : " " + verified.detail))
            }
            guard savePassword(password) else {
                return (false, "密码校验通过，但写入本机登录钥匙串失败，请解锁钥匙串后重试。")
            }
            return (true, "已开启认证重启！手机点重启时将自动跳过文件保险箱，直接到达登录界面。")
        }

        /// 一键关闭认证重启：删除钥匙串密码并清理 sudoers 规则。
        static func disable() -> (ok: Bool, message: String) {
            deletePassword()
            if FileManager.default.fileExists(atPath: sudoersPath) {
                let script = "do shell script \"/bin/rm -f \(sudoersPath)\" with administrator privileges"
                guard runAppleScript(script) else {
                    return (false, "已清除钥匙串密码，但未移除系统授权文件（你取消了管理员弹窗）。")
                }
            }
            return (true, "已关闭认证重启，后续远程重启将使用普通系统重启。")
        }

        /// 收到手机重启请求倒计时结束后调用：通过内存 Pipe 执行 fdesetup authrestart，绝不落盘。
        static func executeRestart() async -> (ok: Bool, detail: String) {
            guard let user = validUserName else {
                return (false, "无法识别当前账户名称")
            }
            guard FileManager.default.fileExists(atPath: sudoersPath) else {
                return (false, "缺少认证重启授权文件，请在 Mac 归航重新开启")
            }
            guard let password = readPassword() else {
                return (false, "读取钥匙串中的认证重启密码失败，请在 Mac 归航重新开启")
            }
            return await runAuthRestart(user: user, password: password, dryVerifyOnly: false)
        }

        private static func installSudoers(for user: String) -> Bool {
            let line = "\(user) ALL=(root) NOPASSWD: /usr/bin/fdesetup authrestart -inputplist, /usr/bin/fdesetup authrestart -delayminutes -1 -inputplist"
            let shell = """
            tmp=$(/usr/bin/mktemp /tmp/minikey-sudoers.XXXXXX) && \
            printf '%s\\n' '\(line)' > "$tmp" && \
            /usr/sbin/visudo -cf "$tmp" >/dev/null && \
            /usr/bin/install -o root -g wheel -m 0440 "$tmp" '\(sudoersPath)' && \
            /bin/rm -f "$tmp"
            """
            let escaped = shell
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return runAppleScript("do shell script \"\(escaped)\" with administrator privileges")
        }

        private static func runAppleScript(_ source: String) -> Bool {
            guard let script = NSAppleScript(source: source) else { return false }
            var error: NSDictionary?
            script.executeAndReturnError(&error)
            return error == nil
        }

        private static func runAuthRestart(user: String, password: String, dryVerifyOnly: Bool) async -> (ok: Bool, detail: String) {
            let payload: [String: String] = ["Username": user, "Password": password]
            guard let initialData = try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
            else { return (false, "无法生成认证数据") }
            return await Task.detached(priority: .userInitiated) {
                var plistData = initialData
                defer { plistData.resetBytes(in: 0..<plistData.count) }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
                proc.arguments = dryVerifyOnly
                    ? ["-n", "/usr/bin/fdesetup", "authrestart", "-delayminutes", "-1", "-inputplist"]
                    : ["-n", "/usr/bin/fdesetup", "authrestart", "-inputplist"]
                let stdinPipe = Pipe()
                let outPipe = Pipe()
                proc.standardInput = stdinPipe
                proc.standardOutput = outPipe
                proc.standardError = outPipe
                do {
                    try proc.run()
                    stdinPipe.fileHandleForWriting.write(plistData)
                    try? stdinPipe.fileHandleForWriting.close()
                } catch {
                    return (false, "启动 fdesetup 失败")
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                    if proc.isRunning { proc.terminate() }
                }
                let output = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                proc.waitUntilExit()
                return (proc.terminationStatus == 0, output)
            }.value
        }

        nonisolated private static func runSimple(_ executable: String, args: [String]) -> (exitCode: Int32, output: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do { try proc.run() } catch { return (-1, "") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        nonisolated private static func detectPreLoginTailscale() -> Bool {
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(atPath: "/Library/LaunchDaemons") {
                if files.contains(where: { $0.lowercased().contains("tailscale") && $0.hasSuffix(".plist") }) {
                    return true
                }
            }
            let ps = runSimple("/bin/ps", args: ["-eo", "comm"])
            return ps.output.split(separator: "\n").contains {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line.hasSuffix("/tailscaled") || line == "tailscaled"
            }
        }

        nonisolated private static func detectGUITailscaleRunning() -> Bool {
            let ps = runSimple("/bin/ps", args: ["-eo", "comm"])
            return ps.output.split(separator: "\n").contains { line in
                line.contains("/Applications/Tailscale.app/") || line.contains("io.tailscale.ipn.macsys")
            }
        }
    }

    /// Mac 端「方案 B：跳过文件保险箱重启」傻瓜式配置卡片。
    @MainActor struct AuthRestartCard: View {
        @State private var status: AuthRestartStatus?
        @State private var password = ""
        @State private var working = false
        @State private var feedback = ""
        @State private var feedbackIsError = false

        private let daemonSetupCommand = """
        osascript -e 'quit app "Tailscale"' && brew install tailscale && sudo $(brew --prefix)/bin/tailscaled install-system-daemon && sudo $(brew --prefix)/bin/tailscale up
        """

        private let conflictFixCommand = """
        osascript -e 'quit app "Tailscale"' && sudo rm -f /usr/local/bin/tailscale && sudo ln -sf $(brew --prefix)/bin/tailscale /usr/local/bin/tailscale && sudo launchctl kickstart -k system/com.tailscale.tailscaled && sudo tailscale up
        """

        var body: some View {
            SurfaceCard(spacing: 14) {
                HStack {
                    Label("免锁盘重启", systemImage: "lock.open.desktopcomputer")
                        .font(.headline)
                    Spacer()
                    if let status {
                        if !status.fileVaultOn {
                            StatusPill(title: "无需配置", tone: .online)
                        } else if status.enabled && status.preLoginNetworkClean {
                            StatusPill(title: "已就绪", tone: .online)
                        } else if status.guiTailscaleConflict {
                            StatusPill(title: "网络冲突", tone: .warning)
                        } else if status.enabled {
                            StatusPill(title: "待配网络", tone: .warning)
                        } else {
                            StatusPill(title: "未开启", tone: .neutral)
                        }
                    }
                }

                if let status {
                    if !status.fileVaultOn {
                        Text("这台 Mac 没有开启文件保险箱，手机重启时不会停在锁盘界面。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("保留文件保险箱加密保护，手机发起重启时自动跳过锁盘直达登录界面，再用 Jump Desktop 远程登录即可。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        // 第 1 项：认证重启
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: status.enabled ? "checkmark.circle.fill" : "circle.dashed")
                                    .foregroundStyle(status.enabled ? .green : .orange)
                                Text(status.enabled ? "1. 认证重启已开启（重启自动跳过锁盘）" : "1. 开启认证重启（输入一次本机密码）")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if status.enabled {
                                    Button("关闭", role: .destructive) {
                                        let res = AuthRestart.disable()
                                        feedback = res.message
                                        feedbackIsError = !res.ok
                                        Task { await refresh() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(working)
                                }
                            }

                            if !status.enabled {
                                HStack(spacing: 8) {
                                    SecureField("输入当前 Mac 登录密码", text: $password)
                                        .textFieldStyle(.roundedBorder)
                                        .disabled(working)
                                        .onSubmit { triggerEnable() }
                                    Button {
                                        triggerEnable()
                                    } label: {
                                        HStack(spacing: 6) {
                                            if working {
                                                MKOrbitSpinner(color: .white, size: 13, lineWidth: 1.8)
                                            }
                                            Text(working ? "验证中…" : "开启")
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(MKTheme.brand)
                                    .disabled(working || password.isEmpty)
                                }
                                Text("点击后会弹出一次系统管理员授权，仅授权执行 fdesetup authrestart，密码仅存于本机钥匙串。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(12)
                        .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        // 第 2 项：登录前 Tailscale 系统服务
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: status.preLoginNetworkClean ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(status.preLoginNetworkClean ? .green : .orange)
                                Text(status.preLoginNetworkClean
                                    ? "2. 登录前 Tailscale 已就绪"
                                    : (status.guiTailscaleConflict
                                        ? "2. 检测到图形版 Tailscale 冲突"
                                        : "2. 切换为登录前 Tailscale"))
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Button("刷新") { Task { await refresh() } }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                            }

                            if status.preLoginNetworkClean {
                                Text("Mac 到达登录界面后即可通过外网连接。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if status.guiTailscaleConflict {
                                Text("同时运行图形版 Tailscale.app 会导致登录界面离线，且登录桌面时短暂断网。请在「系统设置 → 通用 → 登录项」关闭或移除 Tailscale.app 后执行：")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                CommandSnippet(command: conflictFixCommand)
                            } else {
                                Text("图形版 Tailscale.app 登录后才会联网。请在终端切换为系统级 tailscaled（一次性配置）：")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                CommandSnippet(command: daemonSetupCommand)
                            }
                        }
                        .padding(12)
                        .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                } else {
                    HStack(spacing: 8) {
                        MKOrbitSpinner(size: 14, lineWidth: 2)
                        Text("正在检查本机文件保险箱状态…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? .orange : .green)
                }
            }
            .task { await refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refresh() }
            }
        }

        private func refresh() async {
            status = await AuthRestart.inspect()
        }

        private func triggerEnable() {
            guard !working, !password.isEmpty else { return }
            let input = password
            password = ""
            working = true
            feedback = ""
            Task {
                let res = await AuthRestart.enable(password: input)
                working = false
                feedback = res.message
                feedbackIsError = !res.ok
                await refresh()
            }
        }
    }
#endif
