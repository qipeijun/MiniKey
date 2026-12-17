import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// 控制端设备舱与状态驱动首页，供 iOS 独立视图与 macOS 双栏详情区共用。
@MainActor struct Dashboard: View {
    private enum ActionTab: String, CaseIterable, Identifiable {
        case restart = "远程重启"
        case unlock = "磁盘解锁"
        var id: String { rawValue }
    }

    let flow: ConnectionCoordinator
    /// macOS 嵌入 NavigationSplitView 时为 true，由外层容器提供导航与设备列表。
    var embeddedInSplitView: Bool = false
    /// 外部（如 macOS 侧边栏）请求新建设备时的触发令牌。
    var createTrigger: UUID = UUID()

    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    @State private var actionTab: ActionTab = .restart
    @State private var drill: Device?
    @State private var onSiteTarget: Device?
    @State private var finish = false
    @State private var showCode = false
    @State private var showDrillSheet = false
    @State private var draft: Device?
    @State private var openImportInEditor = false
    @State private var password = ""
    @State private var save = false
    @State private var manual = false
    @State private var removal: Device?
    @State private var showDevices = false
    @State private var editAfterList: Device?
    @State private var removeAfterList: Device?
    @State private var review = false
    @State private var showHelp = false
    @State private var showUpdate = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if embeddedInSplitView {
                scrollContent
            } else {
                NavigationStack {
                    scrollContent
                        .navigationTitle("归航")
                        #if os(iOS)
                            .navigationBarTitleDisplayMode(.large)
                        #endif
                        .toolbar {
                            toolbarContent
                        }
                }
            }
        }
        .sheet(isPresented: $showCode) {
            if let d = flow.library.current, let text = try? DeviceTransfer(d).encode() {
                TransferCard(payload: text)
            }
        }
        .sheet(isPresented: $showDrillSheet) {
            if let d = flow.library.current {
                DrillSheet(
                    device: d,
                    flow: flow,
                    onRegisterRequest: { drill = d },
                    onRevokeDrill: { revokeDrill(d) },
                    onRevokeWiFi: {
                        var next = d
                        next.wifiRecovery?.completedAt = nil
                        _ = update(next)
                    },
                    onEditDevice: {
                        reset()
                        openImportInEditor = false
                        draft = d
                    }
                )
                .presentationDetents([.medium, .large])
            }
        }
        #if os(iOS)
            .sheet(isPresented: $showUpdate) {
                UpdateView().presentationDetents([.medium, .large])
            }
        #endif
        .sheet(isPresented: $showHelp) {
            HelpSheet()
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $draft, onDismiss: {
            if phase == .active { refreshCurrentDevice() }
        }) { value in
            Editor(
                draft: value,
                openImportByDefault: openImportInEditor,
                devices: flow.library.devices,
                onSave: update
            )
        }
        .sheet(isPresented: $showDevices, onDismiss: {
            if let edit = editAfterList {
                openImportInEditor = false
                draft = edit
                editAfterList = nil
            } else if let target = removeAfterList {
                removal = target
                removeAfterList = nil
            } else { refreshCurrentDevice() }
        }) {
            DeviceManager(flow: flow, edit: { editAfterList = $0 }, remove: { removeAfterList = $0 })
        }
        .confirmationDialog("移除「" + (removal?.name ?? "") + "」并删除本机保存的密码和配对密钥？",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible, presenting: removal
        ) { target in
            Button("移除设备", role: .destructive) { deleteDevice(target) }
        } message: { target in
            Text(target.endpoint + " · 不会撤销其他手机的权限。")
        }
        .alert("重启未启动", isPresented: Binding(
            get: { flow.restartError != nil && phase == .active },
            set: { if !$0 { flow.dismissRestartError() } }
        )) {
            Button("知道了", role: .cancel) { flow.dismissRestartError() }
        } message: {
            Text(flow.restartError ?? "")
        }
        .alert("请在 Mac 本机比对 ED25519 指纹", isPresented: $review) {
            Button("已核对，仅复查主机") { flow.begin(quick: false, review: true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(flow.library.current?.pin ?? "")
        }
        .alert(
            "确认现场重启这台 Mac？",
            isPresented: Binding(get: { onSiteTarget != nil }, set: { if !$0 { onSiteTarget = nil } }),
            presenting: onSiteTarget
        ) { target in
            Button("我在 Mac 旁，确认重启", role: .destructive) {
                guard phase == .active else { return }
                reset()
                flow.requestRehearsal(confirmedOnSite: target)
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("\(target.name)（\(target.host)）将真实重启。请保存文稿，确保能在现场解锁文件保险箱。验证身份后，Mac 有约 10 秒可取消。")
        }
        .alert(
            flow.pending?.isWiFi == true ? "确认全程只用手机恢复？" : "登记已完成的外网演练？",
            isPresented: Binding(get: { drill != nil }, set: { if !$0 { drill = nil } }),
            presenting: drill
        ) { target in
            Button(flow.pending?.isWiFi == true ? "我已用手机操作 Mac 桌面" : "我已完成外网重启并恢复桌面") {
                flow.registerDrill(target)
                syncDefaultTab(for: flow.library.current)
            }
            Button("尚未验证", role: .cancel) {}
        } message: { target in
            Text(
                flow.pending?.isWiFi == true
                    ? "仅在没有到 Mac 前输入密码，并已用手机登录和操作桌面时确认。仅开启同一 Wi-Fi 下的重启。"
                    : target.recovery == .managed
                    ? "只有全程无需在 Mac 前输入密码，并且已从外网看到登录窗口、远程登录并操作桌面，才可确认。若在现场解锁过，请选「尚未验证」。"
                    : "确认通过独立中转从外网实际完成了重启、解锁和进入桌面。仅当前可达不能证明重启后可恢复。")
        }
        .alert(flow.pending?.isRehearsal == true ? "结束演练，不开启日常远程重启？" : "结束跟踪并允许新操作？", isPresented: $finish) {
            Button(flow.pending?.isRehearsal == true ? "结束演练" : "已核实结果，结束跟踪") { flow.finishTask() }
            Button("继续保留", role: .cancel) {}
        } message: {
            Text("仅清除本机未决记录，不能撤回已经提交的操作。请先在目标端核实结果，避免重复操作。")
        }
        .onAppear {
            syncDefaultTab(for: flow.library.current)
            if phase == .active { refreshCurrentDevice() }
        }
        .onChange(of: flow.library.current) { old, current in
            guard let current, old?.samePlan(current) != true else { return }
            syncDefaultTab(for: current)
            if phase == .active { refreshCurrentDevice() }
        }
        .onChange(of: flow.statusExpired) { _, expired in
            guard expired, phase == .active, actionTab == .restart || flow.library.current?.hasReceiver == true,
                flow.pending == nil || flow.pending?.rehearsalFailure != nil,
                password.isEmpty, !focused, !showDrillSheet, !showHelp, !showUpdate,
                !showCode, !review, removal == nil, !finish, flow.outcome == nil else { return }
            refreshCurrentDevice()
        }
        .onChange(of: flow.evidence) { _, evidence in
            if evidence == .locked {
                withAnimation(.snappy(duration: 0.25)) { actionTab = .unlock }
            }
        }
        .onChange(of: flow.resetInput) { _, _ in reset() }
        .onChange(of: createTrigger) { _, _ in
            guard !flow.busy else { return }
            reset()
            openImportInEditor = false
            draft = Device()
        }
        .onChange(of: phase) { _, p in
            if p == .active {
                flow.returned()
                refreshCurrentDevice()
            }
            if p == .background {
                reset()
                flow.leftApp()
            }
            #if os(macOS)
                if p == .inactive && flow.stage != .authorizing {
                    reset()
                    flow.leftApp()
                }
            #endif
        }
        .onDisappear {
            reset()
            flow.leftApp()
        }
    }

    private func refreshCurrentDevice() {
        guard !flow.busy, draft == nil, !showDevices, removal == nil else { return }
        if flow.pending != nil { flow.reconcile() }
        else { flow.refreshPresence(automatic: true) }
    }

    private var scrollContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let d = flow.library.current {
                        heroDeviceCard(d).id("top")

                        if d.valid {
                            coreArea(d).id("unlock")
                            if let ticket = flow.pending, ticket.isRehearsal || ticket.isWiFi,
                                d.identityBlocked == true || flow.evidence == .receiverChanged {
                                Button(ticket.isRehearsal ? "结束演练" : "结束跟踪", role: .destructive) { finish = true }
                                    .disabled(flow.busy)
                            }

                            if flow.pending == nil && d.identityBlocked != true
                                && flow.evidence != .receiverChanged
                            {
                                quickToolsSection(d).id("status")
                            }
                        } else {
                            invalidDeviceCard(d)
                        }
                    } else {
                        emptyWelcomeCard.id("top")
                    }
                }
                .frame(maxWidth: 540)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .background(MKTheme.canvas)
            .refreshable {
                guard phase == .active, !flow.busy, !focused, draft == nil, password.isEmpty else { return }
                await flow.refreshSelected()
            }
            .animation(.snappy(duration: 0.28), value: flow.stage)
            .animation(.snappy(duration: 0.28), value: flow.pending != nil)
            .animation(.snappy(duration: 0.28), value: flow.evidence)
            .onOpenURL { url in
                guard url.scheme == "minikey", let path = url.host,
                    ["devices", "unlock", "status"].contains(path), !flow.busy, draft == nil
                else { return }
                reset()
                if path == "devices" && flow.library.current != nil {
                    showDevices = true
                    return
                }
                if path == "unlock" {
                    actionTab = .unlock
                }
                withAnimation(.snappy(duration: 0.25)) {
                    proxy.scrollTo(
                        path == "devices" || flow.library.current == nil ? "top" : path,
                        anchor: .top)
                }
            }
        }
        .toolbar {
            if embeddedInSplitView {
                toolbarContent
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            #if os(iOS)
                if !flow.library.devices.isEmpty {
                    Button("我的设备", systemImage: "laptopcomputer.and.iphone") {
                        reset()
                        showDevices = true
                    }.disabled(!flow.canSwitchDevice)
                }
                Menu {
                    Button("使用说明", systemImage: "questionmark.circle") { showHelp = true }
                    Button("检查更新", systemImage: "arrow.down.circle") { showUpdate = true }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .disabled(flow.busy)
            #else
                Button("使用说明", systemImage: "questionmark.circle") { showHelp = true }
                    .disabled(flow.busy)
            #endif

            Button {
                reset()
                openImportInEditor = false
                draft = Device()
            } label: {
                Label("添加设备", systemImage: "plus")
            }
            .disabled(flow.busy)
        }
    }

    // MARK: - 顶部设备舱（Hero Card）

    private func heroDeviceCard(_ d: Device) -> some View {
        let currentRoute = RoutePlanner.select(d)
        let badge = heroStatus(d)

        return VStack(alignment: .leading, spacing: 14) {
            if d.hasReceiver {
                HStack {
                    if flow.pending?.assisted == true {
                        Text("已在现场解锁 · 等待核实重启")
                    } else if flow.permission == .denied {
                        Text("配对已撤销")
                    } else if flow.pending?.isWiFi == true {
                        Text(flow.wifiReachable(d) ? "同一 Wi-Fi 恢复" : "请重新连接 Mac 所在的 Wi-Fi")
                    } else if d.wifiReady && !d.readyForRestart {
                        Text(flow.wifiReachable(d) ? "仅限同一 Wi-Fi 重启" : "请连接 Mac 所在的 Wi-Fi")
                    } else if flow.pending?.isRehearsal == true {
                        Text(flow.pending?.rehearsalFailure == nil ? "现场重启演练 · 日常重启待验证" : "日常远程重启未开启")
                    } else if d.lastAssistedRestart != nil && !d.readyForRestart && flow.permission == .allowed {
                        Text("上次需现场解锁 · 日常重启未开启")
                    } else if d.directTailscale && d.recovery == .managed && !d.needsConnectionTest
                        && !d.rehearsed && flow.online() && flow.permission == .allowed {
                        Text("已配对 · 待现场演练")
                    } else if !d.readyForRestart {
                        Text(flow.permission == .denied ? "配对已撤销" :
                            (flow.online() && flow.permission == .allowed ? "已配对 · 远程重启未开启" : "未开启远程重启"))
                    } else {
                        Text(!flow.online() ? "重启权限待核实" : (flow.permission == .allowed
                            ? "本机已获授权" : (flow.permission == .denied ? "本机未获授权" : "重启权限待核实")))
                    }
                    Spacer()
                    if d.recoveryName != nil { Text("MagicDNS 自动换址") }
                }.font(.caption)
            }

            MKGlassContainer(spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    Button {
                        reset()
                        showDevices = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "macmini.fill")
                                .font(.title3)
                            Text(d.name)
                                .font(.headline)
                                .lineLimit(1)
                            if flow.library.devices.count > 1 {
                                Text("\(flow.library.devices.count)").font(.caption.bold())
                                    .padding(.horizontal, 6).background(.white.opacity(0.2), in: Capsule())
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.bold))
                                .opacity(0.8)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .mkHeroGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换与管理设备，当前为 " + d.name)

                    Spacer(minLength: 6)

                    StatusPill(
                        title: badge.title,
                        tone: badge.tone,
                        onDark: true,
                        pulsing: flow.busy
                    )

                    Menu {
                        Button {
                            reset()
                            openImportInEditor = false
                            draft = d
                        } label: {
                            Label("编辑设备与配对", systemImage: "slider.horizontal.3")
                        }
                        Button {
                            showDrillSheet = true
                        } label: {
                            Label("恢复方式与演练", systemImage: "checklist")
                        }
                        Divider()
                        Button {
                            reset()
                            showCode = true
                        } label: {
                            Label("显示设备迁移二维码", systemImage: "qrcode")
                        }
                        if let text = try? DeviceTransfer(d).encode() {
                            ShareLink(item: text) {
                                Label("共享地址与账户（无密码）", systemImage: "square.and.arrow.up")
                            }
                        }
                        if d.saved {
                            Divider()
                            Button(role: .destructive) {
                                forget(d)
                            } label: {
                                Label("移除本机保存的密码", systemImage: "key.slash")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            removal = d
                        } label: {
                            Label("移除设备", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 30, height: 30)
                            .mkHeroGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("管理设备")
                }
            }

            HStack(spacing: 8) {
                Text("\(d.user)@\(d.endpoint)")
                    .font(.system(.callout, design: .monospaced))
                    .opacity(0.92)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if let t = flow.checkedAt {
                    Text("检查 " + t.formatted(date: .omitted, time: .standard))
                        .font(.caption2)
                        .opacity(0.7)
                }
            }

            MKGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(Route.allCases) { r in
                            Button {
                                var changed = d
                                changed.route = r
                                changed.automaticRoute = false
                                reset()
                                if changed.valid { _ = update(changed) } else {
                                    openImportInEditor = false
                                    draft = changed
                                }
                            } label: {
                                Label(
                                    r.title,
                                    systemImage: r == currentRoute ? "checkmark" : routeSymbol(r))
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: routeSymbol(currentRoute))
                                .font(.caption2)
                            Text(currentRoute.title)
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .opacity(0.8)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .mkHeroGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showDrillSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(
                                systemName: d.rehearsed || d.wifiReady
                                    ? "checkmark.seal.fill"
                                    : (d.recovery == .untested ? "lock.shield" : "exclamationmark.circle")
                            )
                            .font(.caption2)
                            .foregroundStyle(
                                d.rehearsed || d.wifiReady
                                    ? Color(red: 0.40, green: 0.95, blue: 0.62)
                                    : (d.recovery == .untested
                                        ? .white.opacity(0.85) : Color(red: 1.0, green: 0.80, blue: 0.35))
                            )
                            Text(recoveryShortLabel(d))
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .mkHeroGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(20)
        .foregroundStyle(.white)
        .tint(.white)
        .background(
            MKTheme.heroGradient,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.08), radius: 12, x: 0, y: 6)
        .disabled(flow.busy)
    }

    private func heroStatus(_ d: Device) -> (title: String, tone: MKStatusTone) {
        if d.identityBlocked == true || flow.evidence == .receiverChanged {
            return ("身份待复核", .danger)
        }
        if flow.busy {
            return (shortStageTitle, .active)
        }
        if flow.stage == .needsNetwork {
            return ("网络未通", .warning)
        }
        if flow.statusExpired { return ("状态已过期", .neutral) }
        switch flow.evidence {
        case .system: return ("接收端在线", .online)
        case .locked: return ("等待解锁", .warning)
        case .down: return ("离线或不可达", .warning)
        case .unknown: return ("主机可达", .active)
        case .changed, .receiverChanged: return ("身份异常", .danger)
        case nil: return (flow.checkedAt == nil ? "未检查" : "未确认在线", .neutral)
        }
    }

    private var shortStageTitle: String {
        switch flow.stage {
        case .checking: return "检查中"
        case .restarting: return "发送重启"
        case .awaitingRestart: return flow.pending == nil ? "等待手动操作" : "等待重启"
        case .recovering: return "等待上线"
        case .authorizing: return "等待确认"
        case .sending: return "提交中"
        case .saving: return "保存中"
        case .waiting: return "等待网络"
        default: return "处理中"
        }
    }

    private func routeSymbol(_ route: Route) -> String {
        switch route {
        case .home: return "wifi"
        case .tail: return "point.3.connected.trianglepath.dotted"
        case .retired: return "exclamationmark.triangle"
        }
    }

    private func recoveryShortLabel(_ d: Device) -> String {
        switch d.recovery {
        case .untested: return "仅检查与解锁"
        case .gateway: return d.rehearsed ? "局域网或子网路由 · 已演练" : "局域网或子网路由 · 未演练"
        case .managed:
            if d.rehearsed { return "单机模式 · 已演练" }
            if d.wifiReady { return "Wi-Fi 恢复已验证" }
            if d.wifiRecovery != nil { return "Wi-Fi 恢复待验证" }
            if d.lastAssistedRestart != nil || flow.pending?.assisted == true { return "单机模式 · 需现场解锁" }
            return flow.pending?.isRehearsal == true ? "单机模式" : "单机模式 · 未演练"
        }
    }

    // MARK: - 动态核心区（按状态互斥展示）

    @ViewBuilder
    private func coreArea(_ d: Device) -> some View {
        if d.identityBlocked == true {
            blockedIdentityCard(d)
        } else if flow.evidence == .receiverChanged {
            receiverChangedCard(d)
        } else if flow.pending != nil {
            RecoveryTimelineCard(
                device: d,
                flow: flow,
                isPhone: isPhone,
                desktopButton: desktopButton,
                password: $password,
                save: $save,
                manual: $manual,
                focused: $focused,
                onUnlock: start(quick:),
                onOpenDesktop: { openDesktop(d) },
                onRegisterDrill: { drill = d },
                onRequestFinish: { finish = true }
            )
        } else if flow.busy {
            busyProgressCard
        } else if flow.stage == .needsNetwork {
            needsNetworkCard(d)
        } else {
            idleActionDeck(d)
        }
    }

    // 状态：安全阻断（SSH 主机指纹不符）
    private func blockedIdentityCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12, tint: .red) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("无法确认是你的 Mac，已停止")
                        .font(.headline)
                        .foregroundStyle(.red)
                    Text("切换线路不会清除警示。请在目标 Mac 本机核对指纹后再复查。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(
                title: "比对并复核指纹",
                systemImage: "checkmark.shield",
                tint: .red
            ) {
                review = true
            }
        }
    }

    // 状态：接收端公钥变更
    private func receiverChangedCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12, tint: .orange) {
            HStack(spacing: 10) {
                Image(systemName: "key.radiowaves.forward.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("接收端公钥已变化")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("为防连接到陌生主机，当前已暂停重启与解锁，请在现场核对并重新配对。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(
                title: "打开设备设置重新配对",
                systemImage: "slider.horizontal.3",
                tint: .orange
            ) {
                reset()
                openImportInEditor = false
                draft = d
            }
        }
    }

    // 状态：忙碌中（非 pending 时的检查 / 等待网络 / 发送）
    private var busyProgressCard: some View {
        SurfaceCard(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: flow.stage == .waiting ? "wifi.exclamationmark" : "antenna.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(MKTheme.brand)
                    .symbolEffect(.pulse, isActive: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(flow.testingConnection ? "测试连接 · 不会重启" : stepTitle).font(.headline)
                    if !flow.note.isEmpty {
                        Text(flow.note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if flow.stage != .waiting && flow.stage != .awaitingRestart {
                    ProgressView().controlSize(.regular)
                }
            }

            if flow.stage == .waiting {
                PrimaryActionButton(title: "已连接网络，立即复查", systemImage: "arrow.clockwise") {
                    flow.recheck(manual: true)
                }
            }

            if !flow.committed {
                Button("取消本次操作") { flow.cancel() }
                    .mkGlassButtonStyle()
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // 状态：网络未就绪
    private func needsNetworkCard(_ d: Device) -> some View {
        let route = RoutePlanner.select(d)
        return SurfaceCard(spacing: 14, tint: .orange) {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("暂时连不到 \(d.name)")
                        .font(.headline)
                    Text(flow.note.isEmpty ? "请先连接 \(route.title)，确认可抵达目标私网后再复查。" : flow.note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(title: "准备连接网络", systemImage: "network") {
                flow.prepare()
            }
            Button("结束本次连接") { flow.cancel() }
                .mkGlassButtonStyle()
                .frame(maxWidth: .infinity)
        }
    }

    // 状态：日常待命主操作舱
    private func idleActionDeck(_ d: Device) -> some View {
        let supportsRestart = d.hasReceiver && (d.readyForRestart || d.wifiReady)

        return VStack(alignment: .leading, spacing: 14) {
            // 若有最新状态回执或说明，以轻横幅形式置顶反馈，避免与主按钮混在一起
            if let notice = latestNotice(d) {
                noticeBanner(title: notice.title, detail: notice.detail, tone: notice.tone, time: flow.checkedAt)
            }

            if d.hasReceiver && flow.evidence != .locked {
                connectionTestCard(d)
            }

            if d.hasReceiver && !supportsRestart && flow.evidence != .locked {
                if !flow.online() {
                    DisclosureGroup("文件保险箱解锁") { unlockActionView(d) }
                }
            } else {
                SurfaceCard(spacing: 16) {
                    if supportsRestart {
                        Picker("操作模式", selection: $actionTab) {
                            ForEach(ActionTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    } else {
                        HStack {
                            Label("文件保险箱解锁", systemImage: "lock.shield")
                                .font(.headline)
                            Spacer()
                            Button("配置远程重启 ›") {
                                reset()
                                openImportInEditor = false
                                draft = d
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(MKTheme.brand)
                        }
                    }

                    if supportsRestart && actionTab == .restart {
                        restartActionView(d)
                    } else {
                        unlockActionView(d)
                    }
                }
            }
        }
    }

    private func connectionTestCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12) {
            if let failure = flow.testFailure {
                Label("连接测试未通过", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                Text(failure).font(.callout)
            } else if let date = d.connectionTestedAt {
                Label("上次连接测试通过 · " + date.formatted(date: .abbreviated, time: .standard),
                    systemImage: "checkmark.circle.fill").font(.callout)
            } else if flow.online() && flow.permission == .allowed {
                Text("已配对，先试一次连接").font(.headline)
                Text("用 " + Vault.label + " 确认，Mac 收到后会回执。").font(.callout).foregroundStyle(.secondary)
            }

            if flow.online() && flow.permission == .allowed {
                if Vault.supported && d.connectionTestedAt != nil {
                    Button("重新测试连接 · 不重启", systemImage: "checkmark.message") {
                        guard phase == .active else { return }
                        reset()
                        flow.testConnection(expected: d)
                    }
                    .disabled(!flow.canTestConnection)
                } else if Vault.supported {
                    PrimaryActionButton(title: "测试连接 · 不重启", systemImage: "checkmark.message",
                        disabled: !flow.canTestConnection) {
                        guard phase == .active else { return }
                        reset()
                        flow.testConnection(expected: d)
                    }
                } else {
                    Text("请先在本机启用 Face ID 或 Touch ID。").foregroundStyle(.orange)
                }
            } else {
                if flow.online() && flow.testFailure == nil {
                    Text(flow.permission == .denied ? "这台手机已被移除，请重新扫码。" : "配对权限待确认，请在 Mac 开启接收并重新扫码。")
                        .foregroundStyle(.orange)
                }
                HStack {
                    Button("重新检查", systemImage: "arrow.clockwise") { flow.refreshPresence() }
                        .disabled(flow.coolingDown)
                    #if os(iOS)
                        Button("重新扫码", systemImage: "qrcode.viewfinder") {
                            openImportInEditor = true
                            draft = d
                        }
                    #endif
                }
            }

            if d.directTailscale && !d.readyForRestart && !d.wifiReady {
                if d.recovery == .untested {
                    Text("当前只测试连接。需要远程重启时，在 Mac「接收重启 → 更新地址」配置单机恢复，再扫码同步。")
                        .font(.caption).foregroundStyle(.secondary)
                    #if os(iOS)
                        if flow.online() && flow.permission == .allowed {
                            Button("同步 Mac 的新设置", systemImage: "qrcode.viewfinder") {
                                openImportInEditor = true
                                draft = d
                            }
                        }
                    #endif
                } else if d.needsConnectionTest {
                    Text(d.rehearsed ? "已登记恢复演练，请重新测试连接。" : "直连重启前，先测试连接，再验证重启后能恢复桌面。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !d.rehearsed {
                    if !d.watch {
                        Text("请在设备设置开启「检查屏幕共享是否启动」。").font(.callout)
                        Button("打开设备设置") { openImportInEditor = false; draft = d }
                    } else if flow.online() && flow.permission == .allowed {
                        Divider()
                        if d.wifiRecovery != nil {
                            Label("同一 Wi-Fi 恢复", systemImage: "wifi").font(.headline)
                            if flow.wifiReachable(d) {
                                Text("请留在 Mac 旁，先保存文稿。重启后按提示解锁文件保险箱，再用" + (isPhone ? " Jump Desktop " : "屏幕共享") + "登录。")
                                    .font(.callout).foregroundStyle(.secondary)
                                PrimaryActionButton(title: "同一 Wi-Fi 重启演练", systemImage: "arrow.clockwise",
                                    role: .destructive, disabled: !flow.canStartRehearsal || !Vault.supported) {
                                    onSiteTarget = d
                                }
                            } else {
                                Text("请连接 Mac 所在的 Wi-Fi。地址变更后重新测试连接。").font(.callout)
                            }
                        } else if let verified = d.lastAssistedRestart {
                            Label("上次重启已核实 · " + verified.formatted(date: .abbreviated, time: .shortened),
                                systemImage: "checkmark.circle.fill").font(.subheadline.weight(.semibold))
                            Text("上次需要现场解锁。两端更新后，连接同一 Wi-Fi 并重新测试连接，即可自动获取局域网恢复地址。")
                                .font(.callout).foregroundStyle(.secondary)
                            DisclosureGroup("已解决登录前联网和解锁问题，再次演练") {
                                rehearsalActions(d)
                            }
                        } else {
                            Text("升级两端并在同一 Wi-Fi 下重新测试连接，自动获取恢复地址。")
                            DisclosureGroup("已验证登录前联网，使用外网演练") { rehearsalActions(d) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func rehearsalActions(_ d: Device) -> some View {
        Text("保存文稿，用蜂窝网络连接 Tailscale。演练会真的重启 Mac。如果需要现场输入密码，日常远程重启会保持关闭。")
            .font(.callout).foregroundStyle(.secondary)
        PrimaryActionButton(title: "现场重启演练", systemImage: "arrow.clockwise",
            role: .destructive, disabled: !flow.canStartRehearsal || !Vault.supported) {
            onSiteTarget = d
        }
        Button("用 Mac 菜单手动演练", systemImage: "eye") { showDrillSheet = true }
            .font(.caption)
    }

    private func latestNotice(_ d: Device) -> (title: String, detail: String?, tone: MKStatusTone)? {
        if let failure = flow.restartError { return ("没有发起重启", failure, .warning) }
        if flow.statusExpired {
            return ("状态已过期", "请重新检查，确认接收端在线后再操作。", .neutral)
        }
        if let outcome = flow.outcome, d.identityBlocked != true {
            let tone: MKStatusTone = {
                switch outcome {
                case .unlocked, .normal: return .online
                case .uncertain: return .warning
                case .refused, .wrongKey, .challenge, .invalid: return .danger
                case .offline: return .neutral
                }
            }()
            return (outcome.text.0, outcome.text.1, tone)
        }
        if !flow.note.isEmpty {
            let tone: MKStatusTone =
                flow.evidence == .system ? .online : (flow.evidence == .locked ? .warning : .active)
            return (flow.evidence?.title ?? "最新检查", flow.note, tone)
        }
        if let evidence = flow.evidence {
            let tone: MKStatusTone =
                evidence == .system ? .online : (evidence == .locked ? .warning : .neutral)
            return (evidence.title, nil, tone)
        }
        return nil
    }

    private func noticeBanner(title: String, detail: String?, tone: MKStatusTone, time: Date?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: tone == .online ? "checkmark.circle.fill" : (tone == .danger ? "exclamationmark.triangle.fill" : "info.circle.fill"))
                .foregroundStyle(tone.foreground)
                .font(.body)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer()
                    if let time {
                        Text(time.formatted(date: .omitted, time: .standard))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(MKTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tone.foreground.opacity(0.25), lineWidth: 1)
        )
    }

    // 分页 1：一键远程重启
    private func restartActionView(_ d: Device) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("将请求重启 **\(d.name)**（\(d.endpoint)），目标端有约 10 秒可取消，请先保存文稿。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if d.wifiReady && !d.readyForRestart {
                Text(flow.wifiReachable(d) ? "仅限同一 Wi-Fi。重启前会再次核对局域网连接和屏幕共享。"
                    : "当前不在已验证的局域网，请连接 Mac 所在的 Wi-Fi。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !d.rehearsed {
                Button {
                    showDrillSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("此线路尚未登记外网演练，建议先在现场测试")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("去演练 ›")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            PrimaryActionButton(
                title: d.wifiReady && !d.readyForRestart ? "同一 Wi-Fi 重启 · \(Vault.label)" : "重启并恢复连接 · \(Vault.label)",
                systemImage: "arrow.clockwise",
                role: .destructive,
                disabled: !flow.canRestart || !Vault.supported
            ) {
                guard phase == .active else { return }
                reset()
                flow.requestRestart(expected: d)
            }

            if d.recovery == .managed && d.readyForRestart {
                Text("单机模式依赖外部认证重启与登录前联网，归航无法校验外部授权是否仍有效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // 分页 2：FileVault 磁盘解锁
    private func unlockActionView(_ d: Device) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if flow.outcome == .uncertain || flow.outcome == .normal || flow.outcome == .unlocked {
                Text("本次解锁已提交，请通过「仅检查状态」或远程桌面核实系统启动。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if flow.online() {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("macOS 已在运行，当前无需解锁磁盘。")
                        .font(.callout)
                }
            } else if !flow.canUnlock {
                Text("当前仅可检查连接，请先核实上次操作与设备身份。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                let quick = d.saved && !manual && !flow.manualOnly
                if !quick {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        SecureField("输入 Mac 密码或使用「密码」填充", text: $password)
                            .textContentType(.password)
                            .focused($focused)
                            .textFieldStyle(.plain)
                            .onSubmit { if !password.isEmpty { start(quick: false) } }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if !d.saved && Vault.supported {
                        Toggle("验证成功后存入本机钥匙串", isOn: $save)
                            .font(.callout)
                    }
                }

                PrimaryActionButton(
                    title: quick ? "检查并解锁 · \(Vault.label)" : "检查并解锁",
                    systemImage: quick ? "faceid" : "lock.open",
                    disabled: flow.coolingDown || (!quick && password.isEmpty)
                ) {
                    start(quick: quick)
                }

                if d.saved && !flow.manualOnly {
                    Button(quick ? "改用手动输入密码" : "返回 \(Vault.label) 快捷解锁") {
                        withAnimation(.snappy(duration: 0.2)) {
                            manual.toggle()
                            password = ""
                        }
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(MKTheme.brand)
                }

                Text(
                    d.recovery == .managed
                        ? "仅在识别到 FileVault 锁定提示时才会请求密码。"
                        : "先核验主机指纹，再按系统认证提示提交一次磁盘密码。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 底部轻量快捷栏 & 屏幕共享状态条

    private func quickToolsSection(_ d: Device) -> some View {
        let check = flow.monitor
        let canOpenDesktop =
            d.recovery == .managed
            ? (!flow.busy && flow.desktopEndpoint != nil)
            : (!isPhone && !flow.busy)

        return VStack(alignment: .leading, spacing: 10) {
            MKGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    QuickTileButton(
                        title: "仅检查状态",
                        systemImage: "magnifyingglass",
                        disabled: flow.stage != .idle || flow.coolingDown
                    ) {
                        if flow.pending == nil && !flow.online() && d.hasReceiver {
                            flow.refreshPresence()
                        } else { flow.inspect() }
                    }

                    QuickTileButton(
                        title: "等待上线",
                        systemImage: "clock.arrow.circlepath",
                        disabled: flow.stage != .idle
                    ) {
                        flow.inspect(wait: true)
                    }

                    if d.recovery == .managed || !isPhone {
                        QuickTileButton(
                            title: isPhone ? "Jump 桌面" : "屏幕共享",
                            systemImage: "desktopcomputer",
                            highlight: d.recovery == .managed && flow.desktopEndpoint != nil,
                            disabled: !canOpenDesktop
                        ) {
                            openDesktop(d)
                        }
                    } else if d.watch {
                        QuickTileButton(
                            title: check.running ? "停止检查" : "查屏幕共享",
                            systemImage: check.running ? "stop.circle" : "display",
                            highlight: check.running,
                            disabled: flow.busy
                        ) {
                            if check.running { check.stop() } else { check.start(d, repeating: false) }
                        }
                    }
                }
            }

            // 屏幕共享检查中或有最新响应时，展示紧凑的一行反馈条，不另起沉重大卡片
            if check.running || !check.status.isEmpty || (d.recovery == .managed && flow.desktopChecked != nil) {
                HStack(spacing: 10) {
                    if check.running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(
                            systemName: (flow.desktopChecked != nil || check.status.contains("已响应"))
                                ? "desktopcomputer" : "display"
                        )
                        .foregroundStyle(
                            (flow.desktopChecked != nil || check.status.contains("已响应"))
                                ? .green : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        if d.recovery == .managed, let t = flow.desktopChecked {
                            Text("屏幕共享已响应 · \(t.formatted(date: .omitted, time: .standard))")
                                .font(.caption.weight(.medium))
                            Text("桌面入口 90 秒内有效，请核对远程画面并确认 UU 在线。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(check.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if check.running {
                        Button("停止") { check.stop() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(MKTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(MKTheme.border, lineWidth: 1)
                )
            }
        }
    }

    // MARK: - 异常配置 & 空状态

    private func invalidDeviceCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12, tint: .orange) {
            Label(RoutePlanner.select(d) == .retired ? "原连接方式已停用" : "设备配置不完整", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(RoutePlanner.select(d) == .retired ? Route.retired.help : "当前设备的地址、账户或主机指纹有误，请编辑修正后再连接。")
                .font(.callout)
                .foregroundStyle(.secondary)
            PrimaryActionButton(title: "编辑设备配置", systemImage: "pencil") {
                reset()
                openImportInEditor = false
                draft = d
            }
        }
    }

    private var emptyWelcomeCard: some View {
        SurfaceCard(spacing: 16, padding: 24) {
            VStack(alignment: .leading, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(MKTheme.heroGradient)
                        .frame(width: 56, height: 56)
                    Image(systemName: "macmini.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("添加你的第一台 Mac")
                        .font(.title2.bold())
                    Text(isPhone
                        ? "在 Mac 上打开归航，选择「接收重启」。扫描屏幕上的二维码，再到 Mac 上允许配对。"
                        : "在另一台 Mac 打开归航，选择「接收重启」，展开手动配对后添加这台设备。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 10) {
                    #if os(iOS)
                        PrimaryActionButton(title: "扫码配对 Mac", systemImage: "qrcode.viewfinder") {
                            openImportInEditor = true
                            draft = Device()
                        }
                        Button("手动添加或粘贴设备资料") {
                            openImportInEditor = false
                            draft = Device()
                        }
                        .mkGlassButtonStyle()
                    #else
                        PrimaryActionButton(title: "手动添加设备", systemImage: "plus") {
                            openImportInEditor = false
                            draft = Device(name: "Mac mini")
                        }
                        Button("粘贴已有设备资料") {
                            openImportInEditor = true
                            draft = Device()
                        }
                        .mkGlassButtonStyle()
                    #endif
                }
            }
        }
    }

    // MARK: - 辅助逻辑与原有安全操作

    private var stepTitle: String {
        switch flow.stage {
        case .checking: return "正在检查目标 Mac"
        case .restarting: return "正在发送重启请求"
        case .awaitingRestart: return flow.pending == nil ? "请在 Mac 上手动重启" : "等待 Mac 开始重启"
        case .recovering: return "等待目标重新上线"
        case .authorizing: return "目标可达，等待本机确认"
        case .sending: return "正在提交，请勿重复操作"
        case .saving: return "正在保存本机记录"
        case .waiting: return "等待连接目标网络"
        default: return "准备连接"
        }
    }

    private var isPhone: Bool {
        #if os(iOS)
            return true
        #else
            return false
        #endif
    }

    private var desktopButton: String {
        isPhone ? "用 Jump Desktop 查看登录窗口" : "打开系统屏幕共享"
    }

    private func syncDefaultTab(for d: Device?) {
        guard let d else { return }
        if flow.evidence == .locked || !d.hasReceiver || d.recovery == .untested {
            actionTab = .unlock
        } else {
            actionTab = .restart
        }
    }

    private func openDesktop(_ d: Device) {
        if d.recovery == .managed {
            guard flow.mayOpen(d), let host = flow.desktopEndpoint,
                let target = host == d.host ? d : d.localTarget(host),
                let url = target.desktopURL(isPhone: isPhone) else {
                flow.report(flow.pending?.isWiFi == true ? "请点「复查恢复进度」重新核验 Wi-Fi 和屏幕共享。"
                    : "请先点「仅检查状态」重新核验主机和屏幕共享。")
                return
            }
            openURL(url) { ok in
                if !ok {
                    Task { @MainActor in
                        guard flow.library.current == d else { return }
                        flow.report("无法打开桌面客户端。请确认已安装客户端，或在受信任的应用中手动连接。")
                    }
                }
            }
        } else {
            #if os(macOS)
                if let url = URL(string: "vnc://" + d.endpoint), !NSWorkspace.shared.open(url) {
                    flow.report("请在屏幕共享 App 中打开 \(d.endpoint)。")
                }
            #endif
        }
    }

    private func revokeDrill(_ d: Device) {
        var next = d
        next.registeredBoot = nil
        next.observedReturn = nil
        next.drillAt = nil
        next.drillRoute = nil
        _ = update(next)
    }

    private func reset() {
        password = ""
        save = false
        focused = false
        manual = false
    }

    private func start(quick: Bool) {
        guard phase == .active else { return }
        focused = false
        flow.begin(quick: quick, save: save) { password }
    }

    private func update(_ input: Device) -> Bool {
        var d = input
        var next = flow.library
        guard !flow.busy, d.valid else { return false }
        if let old = next.devices.first(where: { $0.id == d.id }) {
            if flow.hasPending(old)
                && (old.account != d.account || old.host != d.host
                    || old.receiverKey != d.receiverKey || old.recovery != d.recovery)
            {
                return false
            }
            if !old.samePlan(d) || old.controllerKey != d.controllerKey {
                d.connectionTestedAt = nil
                d.lastAssistedRestart = nil
                d.wifiRecovery = nil
                d.registeredBoot = nil
                d.observedReturn = nil
                d.drillAt = nil
                d.drillRoute = nil
            }
            if old.account != d.account || old.host != d.host {
                d.lastVerifiedRoute = nil
                d.verifiedAt = nil
                d.automaticRoute = false
            }
            d.identityBlocked = old.identityBlocked
            guard d.valid else { return false }
            if old.saved && old.account != d.account {
                guard Vault.forget(old) else { return false }
                d.saved = false
            }
        }
        reset()
        next.put(d)
        return flow.replace(next)
    }

    private func forget(_ d: Device) {
        guard !flow.busy else { return }
        guard Vault.forget(d) else {
            flow.report("删除失败，请检查钥匙串权限。")
            return
        }
        var changed = d
        changed.saved = false
        if update(changed) { flow.report("已移除本机快捷解锁记录。") }
    }

    private func deleteDevice(_ d: Device) {
        guard flow.library.devices.contains(d), !flow.busy else { return }
        guard !flow.hasPending(d) else {
            flow.report("请先核实并结束未决操作。")
            return
        }
        guard Pairing.forget(d) else {
            flow.report("未能删除本机配对记录。")
            return
        }
        guard !d.saved || Vault.forget(d) else {
            flow.report("未能移除钥匙串项目。保留设备以便重试。")
            return
        }
        var next = flow.library
        next.devices.removeAll { $0.id == d.id }
        if flow.library.current?.id == d.id { next.selected = next.devices.first?.id }
        reset()
        flow.replace(next)
    }
}

/// 侧边栏和设备管理页共用状态展示，过期记录保留时间，避免误读为实时在线。
@MainActor struct DeviceRow: View {
    let flow: ConnectionCoordinator
    let device: Device
    let selected: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let result = flow.lastCheck(device)
            let checking = flow.checkingDevices.contains(device.id)
                || (flow.library.current?.id == device.id && flow.refreshingPresence)
            let state = status(result, now: context.date)
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "macmini.fill")
                    .foregroundStyle(selected ? MKTheme.brand : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name).font(.body.weight(.medium)).lineLimit(1)
                    Text(RoutePlanner.select(device).title + " · " + device.endpoint)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack(spacing: 5) {
                        if checking { ProgressView().controlSize(.mini) }
                        else { Circle().fill(state.1.foreground).frame(width: 7, height: 7) }
                        Text(checking ? "检查中" : state.0)
                        if let result {
                            Text(result.date, format: .dateTime.hour().minute().second())
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }.font(.caption2)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func status(_ check: DeviceCheck?, now: Date) -> (String, MKStatusTone) {
        if device.identityBlocked == true { return ("身份待复核", .danger) }
        if !device.valid { return ("待完善配置", .warning) }
        if flow.hasPending(device) { return ("有待核实操作", .warning) }
        guard let check else { return ("尚未检查", .neutral) }
        guard check.fresh(at: now) else { return ("状态已过期", .neutral) }
        switch check.evidence {
        case .system: return (check.title, check.permission == .allowed ? .online : .warning)
        case .changed, .receiverChanged: return (check.title, .danger)
        case .down, .locked: return (check.title, .warning)
        case .unknown: return (check.title, .neutral)
        }
    }
}

@MainActor private struct DeviceManager: View {
    let flow: ConnectionCoordinator
    let edit: (Device) -> Void
    let remove: (Device) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var search = ""

    private var matches: [Device] {
        flow.library.devices.filter { item in
            search.isEmpty || [item.name, item.endpoint, RoutePlanner.select(item).title]
                .contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("受控 Mac（\(flow.library.devices.count)）") {
                    ForEach(matches) { item in
                        HStack {
                            Button {
                                if flow.selectDevice(item) { dismiss() }
                            } label: {
                                DeviceRow(flow: flow, device: item, selected: flow.library.current?.id == item.id)
                            }.buttonStyle(.plain).disabled(!flow.canSwitchDevice)
                            Menu {
                                Button("编辑设备与配对", systemImage: "pencil") { edit(item); dismiss() }
                                Button("移除设备", systemImage: "trash", role: .destructive) { remove(item); dismiss() }
                                    .disabled(flow.hasPending(item))
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.title3).padding(6)
                            }
                            .accessibilityLabel("管理 " + item.name)
                            .disabled(flow.busy)
                        }.padding(.vertical, 4)
                    }
                    if matches.isEmpty { Text("没有匹配的设备").foregroundStyle(.secondary) }
                }
                Button("添加设备", systemImage: "plus") { edit(Device()); dismiss() }
                    .disabled(flow.busy)
            }
            .searchable(text: $search, prompt: "搜索名称、地址或线路")
            .navigationTitle("我的设备")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新全部", systemImage: "arrow.clockwise") {
                        Task { await flow.refreshAllVisible() }
                    }.disabled(!flow.checkingDevices.isEmpty || flow.busy)
                }
            }
            .refreshable { await flow.refreshAllVisible() }
            .task(id: phase) {
                guard phase == .active else { return }
                await flow.monitorDeviceList(includeSelected: true)
            }
        }
        #if os(macOS)
            .frame(minWidth: 430, minHeight: 420)
        #endif
    }
}
