import SwiftUI

#if os(macOS)
    struct CheckUpdateButton: View {
        @Environment(\.openWindow) private var open

        var body: some View {
            Button("检查更新…") {
                open(id: "update")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
#endif

struct UpdateView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var result: ReleaseCheck?
    @State private var problem: String?
    @State private var request = UUID()
    #if os(macOS)
        let flow: ConnectionCoordinator
        @ObservedObject var service: ReceiverService
        @State private var downloading = false
        @State private var installing = false

        private var blocked: Bool {
            flow.busy || flow.pending != nil || service.countdown > 0 || service.awaitingSystemRestart
        }
    #endif

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 40))
                    .foregroundStyle(MKTheme.brand)
                Text("归航 · 当前版本 \(ReleaseCheck.installed ?? "未知")")
                    .foregroundStyle(.secondary)
                if let problem {
                    Text(problem)
                    Button("重试") {
                        self.problem = nil
                        result = nil
                        request = UUID()
                    }
                    .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                } else {
                    content
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    #if os(macOS)
                        .disabled(installing)
                    #endif
            }
            .frame(maxWidth: .infinity)
            .multilineTextAlignment(.center)
            .padding(24)
        }
        .task(id: request) {
            do {
                let release = try await ReleaseCheck.latest()
                if !Task.isCancelled { result = release }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
        #if os(macOS)
            .task(id: downloading) {
                if downloading, case .available(let version, let url) = result {
                    await install(version, url: url)
                }
            }
        #endif
    }

    @ViewBuilder private var content: some View {
        switch result {
        case nil:
            ProgressView("正在检查更新…")
        case .unpublished:
            Text("暂无公开正式版")
        case .current:
            Text("当前已是最新版本")
        case .available(let version, let url):
            Text("发现新版本 \(version)").font(.headline)
            #if os(iOS)
                Text("下载后，请沿用原团队和应用标识，先为小组件签名，再为主应用签名并覆盖安装。")
                Link("下载未签名 IPA", destination: url)
                    .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
            #else
                if downloading {
                    ProgressView(installing ? "正在重新打开归航…" : "正在下载并验证更新…")
                } else if Bundle.main.object(forInfoDictionaryKey: "MiniKeyUpdatePublicKey") == nil {
                    Text("此构建未配置更新公钥。请手动安装正式版，后续即可在应用内升级。")
                    Link("下载 Mac 安装包", destination: url)
                } else {
                    Text(blocked ? "请先完成当前设备任务。" : "更新时接收服务会短暂中断，Mac 不会重启。")
                    Button("安装并重新打开归航") { downloading = true }
                        .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                        .disabled(blocked)
                }
            #endif
        }
    }

    #if os(macOS)
        private func install(_ version: String, url: URL) async {
            defer { downloading = false }
            guard let key = Bundle.main.object(forInfoDictionaryKey: "MiniKeyUpdatePublicKey") as? String,
                let bundleID = Bundle.main.bundleIdentifier else {
                problem = "无法读取更新公钥或应用标识。"
                return
            }
            let update = MacUpdate(version: version, archive: url, publicKey: key, bundleID: bundleID)
            let current = Bundle.main.bundleURL
            let files = FileManager.default
            do {
                let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                    appropriateFor: current, create: true)
                // 只移除空目录，回退失败时必须保留目录内的旧应用。
                defer { _ = rmdir(work.path) }
                let staged: URL
                do {
                    staged = try await update.prepare(in: work)
                    try Task.checkCancellation()
                    // 下载期间可能新收到重启请求，交换前同时核对界面和接收端队列。
                    guard !blocked, MKStopForUpdate() == 1 else {
                        throw MacUpdate.failure("设备任务进行中，请完成后重试。")
                    }
                } catch {
                    try? files.removeItem(at: work)
                    throw error
                }
                installing = true
                service.shutdown()
                do {
                    try await MacUpdate.replace(current: current, staged: staged) {
                        let configuration = NSWorkspace.OpenConfiguration()
                        configuration.createsNewApplicationInstance = true
                        _ = try await NSWorkspace.shared.openApplication(at: current, configuration: configuration)
                    }
                } catch {
                    service.restore()
                    installing = false
                    throw error
                }
                NSApp.terminate(nil)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    #endif
}
