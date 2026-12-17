import SwiftUI

#if os(macOS)
    import AppKit
#endif

@main
@MainActor struct MiniKeyApp: App {
    @State private var flow = ConnectionCoordinator(
        library: .load(), services: .live(), journal: .live())

    #if os(macOS)
        @NSApplicationDelegateAdaptor(ReceiverOwner.self) private var owner
        @ObservedObject private var service = ReceiverService.shared
        @State private var desktopDestination: DesktopDestination = .control
    #endif

    var body: some Scene {
        #if os(macOS)
            Window("归航 · MiniKey", id: "main") {
                DesktopShell(
                    flow: flow,
                    service: service,
                    destination: $desktopDestination
                )
                .frame(minWidth: 740, idealWidth: 840, minHeight: 580, idealHeight: 680)
            }
            .windowResizability(.contentMinSize)
            .commands {
                CommandGroup(after: .appInfo) { CheckUpdateButton() }
            }

            Window("归航更新", id: "update") {
                UpdateView(flow: flow, service: service)
                    .frame(width: 400, height: 330)
            }
            .windowResizability(.contentSize)

            MenuBarExtra(
                isInserted: Binding(get: { service.config != nil || service.failed }, set: { _ in })
            ) {
                ReceiverMenu(
                    service: service,
                    onOpenReceiver: { desktopDestination = .receiver },
                    onOpenControl: { desktopDestination = .control }
                )
            } label: {
                if service.countdown > 0 {
                    Text("归航 \(service.countdown)")
                } else {
                    Label("归航", systemImage: service.online ? "desktopcomputer" : "pause.circle")
                }
            }
        #else
            WindowGroup {
                Dashboard(flow: flow)
            }
        #endif
    }
}

#if os(macOS)
    /// macOS 主窗口右侧展示模式。
    enum DesktopDestination: Hashable {
        /// 展示当前选中的受控 Mac 控制舱。
        case control
        /// 展示本机作为目标端时的接收重启与可信设备面板。
        case receiver
    }

    /// macOS 原生双栏主框架：左侧列出受控 Mac 与「本机接收重启」，右侧呈现对应操作舱。
    @MainActor struct DesktopShell: View {
        let flow: ConnectionCoordinator
        @ObservedObject var service: ReceiverService
        @Binding var destination: DesktopDestination
        @State private var createTrigger = UUID()
        @Environment(\.scenePhase) private var phase

        private enum SidebarItem: Hashable {
            case device(UUID)
            case emptyControl
            case receiver
        }

        private var selectionBinding: Binding<SidebarItem?> {
            Binding(
                get: {
                    if destination == .receiver { return .receiver }
                    if let current = flow.library.current { return .device(current.id) }
                    return .emptyControl
                },
                set: { item in
                    guard let item else { return }
                    switch item {
                    case .receiver:
                        destination = .receiver
                    case .emptyControl:
                        destination = .control
                    case .device(let id):
                        if let d = flow.library.devices.first(where: { $0.id == id }),
                            flow.selectDevice(d) { destination = .control }
                    }
                }
            )
        }

        var body: some View {
            NavigationSplitView {
                List(selection: selectionBinding) {
                    Section("受控 Mac") {
                        if flow.library.devices.isEmpty {
                            Label("添加第一台 Mac", systemImage: "macmini")
                                .tag(SidebarItem.emptyControl)
                        } else {
                            ForEach(flow.library.devices) { item in
                                DeviceRow(flow: flow, device: item,
                                    selected: destination == .control && flow.library.current?.id == item.id)
                                .padding(.vertical, 3)
                                .tag(SidebarItem.device(item.id))
                            }
                        }
                    }

                    Section("本机服务") {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(receiverTone.foreground)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("接收重启")
                                    .font(.callout.weight(.medium))
                                Text(receiverShortStatus)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Circle()
                                .fill(receiverTone.foreground)
                                .frame(width: 8, height: 8)
                        }
                        .padding(.vertical, 2)
                        .tag(SidebarItem.receiver)
                    }
                }
                .listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min: 215, ideal: 250, max: 320)
                .task(id: listScope) {
                    guard phase == .active, !flow.library.devices.isEmpty else { return }
                    await flow.monitorDeviceList(includeSelected: destination == .receiver)
                }
                .safeAreaInset(edge: .bottom) {
                    HStack {
                        if !flow.library.devices.isEmpty {
                            Button {
                                Task { await flow.refreshAllVisible() }
                            } label: {
                                if flow.checkingDevices.isEmpty { Image(systemName: "arrow.clockwise") }
                                else { ProgressView().controlSize(.small) }
                            }
                            .help("刷新全部设备")
                            .disabled(flow.busy || !flow.checkingDevices.isEmpty)
                        }
                        Button {
                            destination = .control
                            createTrigger = UUID()
                        } label: {
                            Label("添加受控 Mac", systemImage: "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .mkGlassButtonStyle()
                        .controlSize(.regular)
                        .disabled(flow.busy)
                    }
                    .padding(12)
                }
            } detail: {
                Group {
                    switch destination {
                    case .control:
                        Dashboard(
                            flow: flow,
                            embeddedInSplitView: true,
                            createTrigger: createTrigger
                        )
                    case .receiver:
                        DesktopReceiver(service: service)
                    }
                }
                .navigationTitle(detailTitle)
            }
        }

        private var listScope: String {
            [String(phase == .active), String(destination == .receiver),
                flow.library.current?.id.uuidString ?? "", String(flow.library.devices.count)].joined(separator: "|")
        }

        private var detailTitle: String {
            switch destination {
            case .receiver: return "接收重启"
            case .control: return flow.library.current?.name ?? "归航"
            }
        }

        private var receiverTone: MKStatusTone {
            if service.failed { return .danger }
            if service.countdown > 0 { return .danger }
            if service.online { return .online }
            if service.config?.paused == true { return .warning }
            return .neutral
        }

        private var receiverShortStatus: String {
            if service.countdown > 0 { return "倒计时 \(service.countdown) 秒" }
            if service.failed { return "需要处理" }
            if let cfg = service.config {
                if cfg.paused { return "已暂停 · \(cfg.peers.count) 台" }
                return service.online ? "在线 · \(cfg.peers.count) 台可信" : "等待地址恢复"
            }
            return "尚未配对"
        }
    }
#endif
