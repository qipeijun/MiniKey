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
#endif
