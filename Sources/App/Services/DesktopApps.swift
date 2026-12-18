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

        nonisolated static func runAppleScript(_ source: String) -> Bool {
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

        nonisolated static func runSimple(_ executable: String, args: [String], timeoutSeconds: Double = 6) -> (exitCode: Int32, output: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do { try proc.run() } catch { return (-1, "") }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                if proc.isRunning { proc.terminate() }
            }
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

    // MARK: - 环境与插件状态检测及一键安装

    /// 本机远程登录（SSH）检测状态。
    enum RemoteLoginState: Equatable, Sendable {
        /// 远程登录正常开启，且本机回环或所选地址验证通过。
        case ready
        /// 本机已开启远程登录，但当前所选私网地址无法验证。
        case unreachableOnSelectedIP
        /// 远程登录未开启或暂未响应。
        case off
        /// 缺少或无法解析 ED25519 主机公钥，或协议不兼容。
        case keyIssue
    }

    /// 本机屏幕共享（VNC）检测状态。
    enum ScreenSharingState: Equatable, Sendable {
        /// 屏幕共享已开启并响应。
        case ready
        /// 本机已开启，但当前所选私网地址暂不可达。
        case unreachableOnSelectedIP
        /// 屏幕共享未开启。
        case off
    }

    /// 本机 Tailscale 系统级服务（tailscaled）安装与运行状态。
    enum TailscalePluginState: Equatable, Sendable {
        /// 系统级 tailscaled 已安装运行、无图形版冲突且已在线。
        case ready(ip: String, version: String)
        /// 系统级 tailscaled 与图形版 Tailscale.app 同时运行，会抢占路由导致登录界面离线。
        case conflict
        /// 系统级 tailscaled 已运行但尚未登录或未上线，附带可选授权链接。
        case needsLogin(authURL: String?)
        /// 已安装 tailscaled LaunchDaemon，但服务当前未运行。
        case daemonStopped
        /// 已安装 tailscaled 二进制文件，但尚未注册为系统守护进程。
        case daemonNotRegistered
        /// 仅安装了图形版 Tailscale.app（登录后才联网，重启锁屏后外网连不上）。
        case guiOnly
        /// 未检测到任何 Tailscale 安装。
        case notInstalled
    }

    /// 已检测到的远程桌面工具条目。
    struct RemoteDesktopApp: Equatable, Sendable, Identifiable {
        /// 应用显示名称。
        let name: String
        /// 本地 `.app` 路径，未安装时为 nil。
        let path: String?
        /// 官网下载页地址。
        let downloadURL: String
        /// 是否正在运行（含后台服务）。
        let running: Bool

        var id: String { name }
        var installed: Bool { path != nil }
    }

    /// 本机环境与插件检测快照。
    struct EnvironmentSnapshot: Equatable, Sendable {
        /// 远程登录（SSH）状态。
        let remoteLogin: RemoteLoginState
        /// 屏幕共享（VNC）状态。
        let screenSharing: ScreenSharingState
        /// Tailscale 系统服务状态。
        let tailscale: TailscalePluginState
        /// 认证重启与文件保险箱状态。
        let authRestart: AuthRestartStatus
        /// 检测到的 Homebrew 路径，未安装时为 nil。
        let brewPath: String?
        /// 检测到的 tailscale CLI 路径，未安装时为 nil。
        let tailscaleCLIPath: String?
        /// 检测到的 tailscaled 二进制路径，未安装时为 nil。
        let tailscaledBinaryPath: String?
        /// 本机常见远程桌面工具检测结果。
        let remoteDesktops: [RemoteDesktopApp]
    }

    /// 本机插件状态检测与安装执行器（macOS 专用）。
    enum SystemEnvironment {
        private static let daemonPlist = "/Library/LaunchDaemons/com.tailscale.tailscaled.plist"
        private static let sharingSettingsURL = "x-apple.systempreferences:com.apple.Sharing-Settings.extension"

        nonisolated static func inspect(targetIP: String) async -> EnvironmentSnapshot {
            let auth = await AuthRestart.inspect()
            return await Task.detached(priority: .utility) {
                let fm = FileManager.default
                let host = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
                let hostValid = !host.isEmpty && !host.utf8.contains(0) && MKLocalInterface(host) == 1

                let ssh = inspectRemoteLogin(host: hostValid ? host : nil)
                let vnc = inspectScreenSharing(host: hostValid ? host : nil)

                let psOutput = AuthRestart.runSimple("/bin/ps", args: ["-eo", "comm"]).output
                let processes = psOutput.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }

                let brewPath = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
                    .first { fm.isExecutableFile(atPath: $0) }
                let cliPath = [
                    "/opt/homebrew/bin/tailscale",
                    "/usr/local/bin/tailscale",
                    "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                    "/usr/bin/tailscale",
                ].first { fm.isExecutableFile(atPath: $0) }
                let daemonBin = ["/opt/homebrew/bin/tailscaled", "/usr/local/bin/tailscaled"]
                    .first { fm.isExecutableFile(atPath: $0) }

                let tailscale = inspectTailscale(
                    cliPath: cliPath,
                    daemonBin: daemonBin,
                    processes: processes
                )

                let uuPath = ["/Applications/UURemote.app", "/Applications/UU远程.app"]
                    .first { fm.fileExists(atPath: $0) }
                let uuRunning = processes.contains { $0.localizedCaseInsensitiveContains("uuremote") }
                let jumpPath = ["/Applications/Jump Desktop Connect.app"]
                    .first { fm.fileExists(atPath: $0) }
                let jumpRunning = processes.contains { $0.localizedCaseInsensitiveContains("jump desktop") }

                return EnvironmentSnapshot(
                    remoteLogin: ssh,
                    screenSharing: vnc,
                    tailscale: tailscale,
                    authRestart: auth,
                    brewPath: brewPath,
                    tailscaleCLIPath: cliPath,
                    tailscaledBinaryPath: daemonBin,
                    remoteDesktops: [
                        RemoteDesktopApp(name: "UU 远程", path: uuPath, downloadURL: "https://uuyc.163.com/", running: uuRunning),
                        RemoteDesktopApp(name: "Jump Desktop Connect", path: jumpPath, downloadURL: "https://jumpdesktop.com/connect/", running: jumpRunning),
                    ]
                )
            }.value
        }

        nonisolated private static func inspectRemoteLogin(host: String?) -> RemoteLoginState {
            var bytes = [UInt8](repeating: 0, count: 50)
            let status = MKLocalHostFingerprint(&bytes, 50)
            let pin = String(decoding: bytes, as: UTF8.self)
            switch status {
            case 0:
                return .off
            case 1:
                if let host {
                    let check = Verification(rawValue: MKCheck(MKNewCheck(), host, pin, 0)) ?? .unavailable
                    switch check {
                    case .verified:
                        return .ready
                    case .incompatible, .mismatch:
                        return .keyIssue
                    default:
                        return probeLoopback(port: 22) ? .unreachableOnSelectedIP : .off
                    }
                }
                return probeLoopback(port: 22) ? .ready : .off
            default:
                return .keyIssue
            }
        }

        nonisolated private static func inspectScreenSharing(host: String?) -> ScreenSharingState {
            if let host, MKScreenReady(host, 0) == 1 {
                return .ready
            }
            if probeLoopback(port: 5900) {
                return host == nil ? .ready : .unreachableOnSelectedIP
            }
            return .off
        }

        nonisolated private static func inspectTailscale(
            cliPath: String?,
            daemonBin: String?,
            processes: [String]
        ) -> TailscalePluginState {
            let fm = FileManager.default
            let plistInstalled = fm.fileExists(atPath: daemonPlist) || ((try? fm.contentsOfDirectory(atPath: "/Library/LaunchDaemons"))?.contains {
                $0.lowercased().contains("tailscale") && $0.hasSuffix(".plist")
            } ?? false)
            let daemonRunning = processes.contains { $0.hasSuffix("/tailscaled") || $0 == "tailscaled" }
            let guiInstalled = fm.fileExists(atPath: "/Applications/Tailscale.app")
            let guiRunning = processes.contains {
                $0.contains("/Applications/Tailscale.app/") || $0.contains("io.tailscale.ipn.macsys")
            }

            if plistInstalled && guiRunning {
                return .conflict
            }
            if plistInstalled && !daemonRunning {
                return .daemonStopped
            }
            if plistInstalled && daemonRunning {
                if let cliPath {
                    let res = AuthRestart.runSimple(cliPath, args: ["status", "--json", "--peers=false"], timeoutSeconds: 4)
                    if res.exitCode == 0, let data = res.output.data(using: .utf8) {
                        if let node = TailNode.decode(data) {
                            let ver = decodeVersion(data)
                            return .ready(ip: node.ip, version: ver)
                        }
                        if let auth = decodeAuthState(data), auth.state != "Running" {
                            return .needsLogin(authURL: auth.url)
                        }
                    }
                }
                return .needsLogin(authURL: nil)
            }
            if daemonBin != nil {
                return .daemonNotRegistered
            }
            if guiInstalled {
                return .guiOnly
            }
            return .notInstalled
        }

        private struct TailscaleBrief: Decodable {
            let BackendState: String?
            let AuthURL: String?
            let Version: String?
        }

        nonisolated private static func decodeVersion(_ data: Data) -> String {
            guard let raw = (try? JSONDecoder().decode(TailscaleBrief.self, from: data))?.Version,
                !raw.isEmpty else { return "" }
            return String(raw.split(separator: "-").first ?? Substring(raw))
        }

        nonisolated private static func decodeAuthState(_ data: Data) -> (state: String, url: String?)? {
            guard let brief = try? JSONDecoder().decode(TailscaleBrief.self, from: data),
                let state = brief.BackendState else { return nil }
            let url = (brief.AuthURL?.isEmpty == false) ? brief.AuthURL : nil
            return (state, url)
        }

        /// 仅探测本机 127.0.0.1 TCP 端口，用于离线或所选私网地址不可达时区分服务开关状态。
        nonisolated static func probeLoopback(port: UInt16, timeoutMs: Int32 = 800) -> Bool {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { return true }
            guard errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard Darwin.poll(&pfd, 1, timeoutMs) > 0 else { return false }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 else { return false }
            return soError == 0
        }

        /// 生成通过终端安装或切换系统级 Tailscale 的单行命令。
        nonisolated static func installCommand(brewPath: String?) -> String {
            if let brew = brewPath {
                return "osascript -e 'quit app \"Tailscale\"' 2>/dev/null || true; \(brew) install tailscale && sudo $(\(brew) --prefix)/bin/tailscaled install-system-daemon && sudo $(\(brew) --prefix)/bin/tailscale up"
            }
            return "/bin/bash -c \"$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\" && eval \"$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv)\" && brew install tailscale && sudo $(brew --prefix)/bin/tailscaled install-system-daemon && sudo $(brew --prefix)/bin/tailscale up"
        }

        nonisolated static func runAdminShell(_ shell: String) -> Bool {
            let escaped = shell
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return AuthRestart.runAppleScript("do shell script \"\(escaped)\" with administrator privileges")
        }

        /// 在系统「终端」中执行命令；若无终端自动化权限，则自动复制到剪贴板供手动粘贴。
        @MainActor static func openInTerminal(_ command: String) -> (opened: Bool, message: String) {
            let escaped = command
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let script = """
            tell application "Terminal"
                activate
                do script "\(escaped)"
            end tell
            """
            if AuthRestart.runAppleScript(script) {
                return (true, "已在「终端」中打开安装，完成后返回归航会自动刷新。")
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            return (false, "未能自动拉起终端，已复制命令到剪贴板，请粘贴到终端执行。")
        }

        @MainActor static func openSharingSettings() {
            if let url = URL(string: sharingSettingsURL) {
                NSWorkspace.shared.open(url)
            }
        }

        nonisolated static func fixTailscaleConflict() async -> (ok: Bool, message: String) {
            await Task.detached(priority: .userInitiated) {
                _ = AuthRestart.runAppleScript("tell application \"Tailscale\" to quit")
                let shell = """
                if [ -x /opt/homebrew/bin/tailscale ]; then \
                /bin/rm -f /usr/local/bin/tailscale && /bin/ln -sf /opt/homebrew/bin/tailscale /usr/local/bin/tailscale; \
                fi && \
                (/bin/launchctl kickstart -k system/com.tailscale.tailscaled 2>/dev/null || /bin/launchctl bootstrap system \(daemonPlist))
                """
                if runAdminShell(shell) {
                    return (true, "已退出图形版并重启 tailscaled。建议同时在系统登录项中移除 Tailscale.app。")
                }
                return (false, "未完成管理员授权，已取消修复。")
            }.value
        }

        nonisolated static func startTailscaleDaemon() async -> (ok: Bool, message: String) {
            await Task.detached(priority: .userInitiated) {
                let shell = "/bin/launchctl bootstrap system \(daemonPlist) 2>/dev/null || /bin/launchctl kickstart -k system/com.tailscale.tailscaled"
                return runAdminShell(shell)
                    ? (true, "tailscaled 服务已启动。")
                    : (false, "未完成管理员授权，无法启动服务。")
            }.value
        }

        nonisolated static func registerTailscaleDaemon(binary: String) async -> (ok: Bool, message: String) {
            await Task.detached(priority: .userInitiated) {
                _ = AuthRestart.runAppleScript("tell application \"Tailscale\" to quit")
                let shell = """
                '\(binary)' install-system-daemon && \
                if [ -x /opt/homebrew/bin/tailscale ]; then \
                /bin/rm -f /usr/local/bin/tailscale && /bin/ln -sf /opt/homebrew/bin/tailscale /usr/local/bin/tailscale; \
                fi
                """
                return runAdminShell(shell)
                    ? (true, "已安装登录前 Tailscale 系统服务。")
                    : (false, "未完成管理员授权，已取消安装。")
            }.value
        }
    }

    /// Mac 端「环境与插件」统一状态检测与一键安装卡片。
    @MainActor struct EnvironmentCard: View {
        @ObservedObject var service: ReceiverService
        let targetIP: String
        let onRouteRefresh: () -> Void

        @State private var snapshot: EnvironmentSnapshot?
        @State private var refreshing = false
        @State private var busyAction = ""
        @State private var password = ""
        @State private var feedback = ""
        @State private var feedbackIsError = false
        @State private var fallbackCommand = ""
        @State private var autoLogin = SMAppService.mainApp.status == .enabled

        private var pendingCount: Int {
            guard let s = snapshot else { return 0 }
            var count = 0
            if s.remoteLogin != .ready { count += 1 }
            if s.screenSharing == .unreachableOnSelectedIP
                || (s.screenSharing == .off && !s.remoteDesktops.contains(where: \.installed)) {
                count += 1
            }
            if case .ready = s.tailscale {} else { count += 1 }
            if s.authRestart.fileVaultOn && !s.authRestart.enabled && s.authRestart.supported { count += 1 }
            if !service.automationAuthorized { count += 1 }
            if !autoLogin { count += 1 }
            return count
        }

        var body: some View {
            SurfaceCard(spacing: 12) {
                HStack(spacing: 8) {
                    Label("环境与插件", systemImage: "checklist")
                        .font(.headline)
                    Spacer()
                    if let s = snapshot {
                        if case .conflict = s.tailscale {
                            StatusPill(title: "有冲突", tone: .warning)
                        } else if pendingCount == 0 {
                            StatusPill(title: "已就绪", tone: .online)
                        } else {
                            StatusPill(title: "待配置 \(pendingCount)", tone: .warning)
                        }
                    }
                    Button {
                        Task { await refresh(syncRoute: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(refreshing)
                    .help("重新检测全部环境与插件")
                }

                if let s = snapshot {
                    VStack(spacing: 8) {
                        remoteLoginRow(s.remoteLogin)
                        screenSharingRow(s.screenSharing)
                        tailscaleRow(s)
                        authRestartRow(s.authRestart)
                        automationRow
                        autoLoginRow
                        remoteDesktopRow(s.remoteDesktops)
                    }
                } else {
                    HStack(spacing: 8) {
                        MKOrbitSpinner(size: 14, lineWidth: 2)
                        Text("正在检测本机环境与插件…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }

                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? .orange : .green)
                }
                if !fallbackCommand.isEmpty {
                    CommandSnippet(command: fallbackCommand)
                }
            }
            .task { await refresh(syncRoute: false) }
            .onChange(of: targetIP) { _, _ in
                Task { await refresh(syncRoute: false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await refresh(syncRoute: true) }
            }
        }

        // MARK: - 各项检测行

        @ViewBuilder private func remoteLoginRow(_ state: RemoteLoginState) -> some View {
            let (tone, badge, detail): (MKStatusTone, String, String) = {
                switch state {
                case .ready: return (.online, "已开启", "SSH 身份校验与磁盘解锁")
                case .unreachableOnSelectedIP: return (.warning, "地址不通", "本机已开，但所选地址无法访问")
                case .off: return (.warning, "未开启", "前往「共享 → 远程登录」开启")
                case .keyIssue: return (.danger, "密钥异常", "缺少或无法读取 ED25519 主机公钥")
                }
            }()
            envRow(icon: "terminal", title: "远程登录", detail: detail, badge: badge, tone: tone) {
                if state != .ready {
                    Button("打开设置") { SystemEnvironment.openSharingSettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }

        @ViewBuilder private func screenSharingRow(_ state: ScreenSharingState) -> some View {
            let (tone, badge, detail): (MKStatusTone, String, String) = {
                switch state {
                case .ready: return (.online, "已开启", "支持登录界面远程桌面")
                case .unreachableOnSelectedIP: return (.warning, "地址不通", "本机已开，但所选地址无法访问")
                case .off: return (.neutral, "未开启", "用 Jump Desktop 或屏幕共享时需开启")
                }
            }()
            envRow(icon: "rectangle.on.rectangle", title: "屏幕共享", detail: detail, badge: badge, tone: tone) {
                if state != .ready {
                    Button("打开设置") { SystemEnvironment.openSharingSettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }

        @ViewBuilder private func tailscaleRow(_ s: EnvironmentSnapshot) -> some View {
            let (tone, badge, detail): (MKStatusTone, String, String) = {
                switch s.tailscale {
                case .ready(let ip, let ver):
                    return (.online, "已就绪", ver.isEmpty ? ip : "\(ip) · v\(ver)")
                case .conflict:
                    return (.warning, "有冲突", "与图形版 Tailscale.app 同时运行")
                case .needsLogin:
                    return (.warning, "未登录", "系统服务已运行，需要登录账号")
                case .daemonStopped:
                    return (.warning, "未启动", "系统服务已安装但未运行")
                case .daemonNotRegistered:
                    return (.warning, "未安装服务", "需注册为登录前系统服务")
                case .guiOnly:
                    return (.warning, "仅图形版", "登录后才联网，建议切换系统服务")
                case .notInstalled:
                    return (.neutral, "未安装", s.brewPath == nil ? "将自动安装 Homebrew 与 tailscale" : "外网直连需安装系统级 tailscaled")
                }
            }()
            envRow(icon: "network", title: "Tailscale 服务", detail: detail, badge: badge, tone: tone) {
                switch s.tailscale {
                case .ready:
                    EmptyView()
                case .conflict:
                    actionButton("修复", id: "ts-fix", prominent: true) {
                        let res = await SystemEnvironment.fixTailscaleConflict()
                        showFeedback(res.message, isError: !res.ok)
                        await refresh(syncRoute: true)
                    }
                case .needsLogin(let authURL):
                    actionButton("登录", id: "ts-login", prominent: true) {
                        if let raw = authURL, let url = URL(string: raw), raw.hasPrefix("https://") {
                            NSWorkspace.shared.open(url)
                            showFeedback("已在浏览器打开 Tailscale 登录页，完成后返回刷新。", isError: false)
                        } else {
                            let cli = s.tailscaleCLIPath ?? "/opt/homebrew/bin/tailscale"
                            let cmd = "sudo \(cli) up"
                            let res = SystemEnvironment.openInTerminal(cmd)
                            fallbackCommand = res.opened ? "" : cmd
                            showFeedback(res.message, isError: !res.opened)
                        }
                    }
                case .daemonStopped:
                    actionButton("启动", id: "ts-start", prominent: true) {
                        let res = await SystemEnvironment.startTailscaleDaemon()
                        showFeedback(res.message, isError: !res.ok)
                        await refresh(syncRoute: true)
                    }
                case .daemonNotRegistered:
                    if let bin = s.tailscaledBinaryPath {
                        actionButton("安装服务", id: "ts-reg", prominent: true) {
                            let res = await SystemEnvironment.registerTailscaleDaemon(binary: bin)
                            showFeedback(res.message, isError: !res.ok)
                            await refresh(syncRoute: true)
                        }
                    }
                case .guiOnly, .notInstalled:
                    let label = s.tailscale == .guiOnly ? "切换" : "安装"
                    actionButton(label, id: "ts-install", prominent: true) {
                        let cmd = SystemEnvironment.installCommand(brewPath: s.brewPath)
                        let res = SystemEnvironment.openInTerminal(cmd)
                        fallbackCommand = res.opened ? "" : cmd
                        showFeedback(res.message, isError: !res.opened)
                    }
                }
            }
        }

        @ViewBuilder private func authRestartRow(_ auth: AuthRestartStatus) -> some View {
            VStack(alignment: .leading, spacing: 8) {
                let (tone, badge, detail): (MKStatusTone, String, String) = {
                    if !auth.fileVaultOn { return (.online, "无需配置", "文件保险箱未开启") }
                    if !auth.supported { return (.neutral, "不支持", "当前系统不支持认证重启") }
                    if auth.enabled { return (.online, "已开启", "重启时自动跳过文件保险箱") }
                    return (.warning, "未开启", "输入一次本机密码，仅存于钥匙串")
                }()
                HStack(spacing: 10) {
                    Image(systemName: "lock.open.desktopcomputer")
                        .font(.callout)
                        .foregroundStyle(tone.foreground)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text("免锁盘重启").font(.subheadline.weight(.medium))
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tone.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(tone.background, in: Capsule())
                        }
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if auth.enabled {
                        Button("关闭", role: .destructive) {
                            let res = AuthRestart.disable()
                            showFeedback(res.message, isError: !res.ok)
                            Task { await refresh(syncRoute: false) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!busyAction.isEmpty)
                    }
                }
                if auth.fileVaultOn && auth.supported && !auth.enabled {
                    HStack(spacing: 8) {
                        SecureField("输入当前 Mac 登录密码", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .disabled(busyAction == "auth-enable")
                            .onSubmit { triggerEnableAuth() }
                        Button {
                            triggerEnableAuth()
                        } label: {
                            HStack(spacing: 5) {
                                if busyAction == "auth-enable" {
                                    MKOrbitSpinner(color: .white, size: 12, lineWidth: 1.8)
                                }
                                Text(busyAction == "auth-enable" ? "验证中…" : "开启")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MKTheme.brand)
                        .controlSize(.small)
                        .disabled(!busyAction.isEmpty || password.isEmpty)
                    }
                    .padding(.leading, 32)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }

        private var automationRow: some View {
            envRow(
                icon: "hand.raised",
                title: "系统事件权限",
                detail: "允许收到请求后执行重启",
                badge: service.automationAuthorized ? "已授权" : "未授权",
                tone: service.automationAuthorized ? .online : .warning
            ) {
                if !service.automationAuthorized {
                    Button("授权") {
                        _ = service.checkAutomationPermission(openSettingsIfDenied: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                }
            }
        }

        private var autoLoginRow: some View {
            envRow(
                icon: "power",
                title: "登录自动启动",
                detail: "重启进入桌面后自动恢复接收",
                badge: autoLogin ? "已开启" : "未开启",
                tone: autoLogin ? .online : .neutral
            ) {
                if !autoLogin {
                    Button("开启") {
                        if let id = DesktopApps.bootID() {
                            DesktopApps.defaults.set(id, forKey: DesktopApps.stamp)
                        }
                        do {
                            try SMAppService.mainApp.register()
                            autoLogin = SMAppService.mainApp.status == .enabled
                            if !autoLogin {
                                showFeedback("请在系统登录项中允许归航。", isError: true)
                                SMAppService.openSystemSettingsLoginItems()
                            }
                        } catch {
                            showFeedback("请将归航放入「应用程序」目录后再开启。", isError: true)
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }

        @ViewBuilder private func remoteDesktopRow(_ apps: [RemoteDesktopApp]) -> some View {
            let installed = apps.filter(\.installed)
            let anyRunning = installed.contains(where: \.running)
            let tone: MKStatusTone = installed.isEmpty ? .neutral : .online
            let badge = installed.isEmpty ? "未安装" : (anyRunning ? "运行中" : "已安装")
            let detail = installed.isEmpty
                ? "重启到登录界面后需用远程桌面登录（任选其一）"
                : installed.map(\.name).joined(separator: " / ")
            envRow(icon: "display", title: "远程桌面", detail: detail, badge: badge, tone: tone) {
                if let first = installed.first, let path = first.path {
                    Button("打开") {
                        let url = URL(fileURLWithPath: path)
                        Task {
                            _ = try? await NSWorkspace.shared.openApplication(
                                at: url, configuration: NSWorkspace.OpenConfiguration())
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Menu("下载") {
                        ForEach(apps) { app in
                            if let url = URL(string: app.downloadURL) {
                                Link(app.name, destination: url)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }
        }

        // MARK: - 公共子视图与操作

        private func envRow<Action: View>(
            icon: String,
            title: String,
            detail: String,
            badge: String,
            tone: MKStatusTone,
            @ViewBuilder action: () -> Action
        ) -> some View {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(tone.foreground)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title).font(.subheadline.weight(.medium))
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tone.foreground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tone.background, in: Capsule())
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                action()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }

        @ViewBuilder private func actionButton(
            _ title: String,
            id: String,
            prominent: Bool = false,
            action: @escaping @MainActor () async -> Void
        ) -> some View {
            let isBusy = busyAction == id
            if prominent {
                Button {
                    guard busyAction.isEmpty else { return }
                    busyAction = id
                    Task {
                        await action()
                        busyAction = ""
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isBusy { MKOrbitSpinner(color: .white, size: 12, lineWidth: 1.8) }
                        Text(isBusy ? "处理中…" : title)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(MKTheme.brand)
                .controlSize(.small)
                .disabled(!busyAction.isEmpty)
            } else {
                Button(isBusy ? "处理中…" : title) {
                    guard busyAction.isEmpty else { return }
                    busyAction = id
                    Task {
                        await action()
                        busyAction = ""
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!busyAction.isEmpty)
            }
        }

        private func triggerEnableAuth() {
            guard busyAction.isEmpty, !password.isEmpty else { return }
            let input = password
            password = ""
            busyAction = "auth-enable"
            feedback = ""
            Task {
                let res = await AuthRestart.enable(password: input)
                busyAction = ""
                showFeedback(res.message, isError: !res.ok)
                await refresh(syncRoute: false)
            }
        }

        private func showFeedback(_ text: String, isError: Bool) {
            feedback = text
            feedbackIsError = isError
        }

        private func refresh(syncRoute: Bool) async {
            guard !refreshing else { return }
            refreshing = true
            autoLogin = SMAppService.mainApp.status == .enabled
            if !service.automationAuthorized { _ = service.checkAutomationPermission() }
            if syncRoute { onRouteRefresh() }
            let latest = await SystemEnvironment.inspect(targetIP: targetIP)
            snapshot = latest
            if case .ready = latest.tailscale { fallbackCommand = "" }
            refreshing = false
        }
    }
#endif
