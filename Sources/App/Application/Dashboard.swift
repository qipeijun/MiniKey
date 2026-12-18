import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// 控制端设备舱与状态驱动首页，供 iOS 独立视图与 macOS 双栏详情区共用。
@MainActor struct Dashboard: View {
    private enum ActionTab: String, CaseIterable, Identifiable {
        case restart = "重启"
        case unlock = "解锁"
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
    @State private var finish = false
    @State private var showCode = false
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
            } else {
                refreshCurrentDevice()
            }
        }) {
            DeviceManager(flow: flow, edit: { editAfterList = $0 }, remove: { removeAfterList = $0 })
        }
        .confirmationDialog(
            "移除「" + (removal?.name ?? "") + "」并删除本机保存的密码和配对密钥？",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            titleVisibility: .visible, presenting: removal
        ) { target in
            Button("移除设备", role: .destructive) { deleteDevice(target) }
        } message: { target in
            Text(target.endpoint + " · 不会影响其他已配对手机。")
        }
        .alert(
            "没有发送重启",
            isPresented: Binding(
                get: { flow.restartError != nil && phase == .active },
                set: { if !$0 { flow.dismissRestartError() } }
            )
        ) {
            Button("知道了", role: .cancel) { flow.dismissRestartError() }
        } message: {
            Text(flow.restartError ?? "")
        }
        .alert("请在 Mac 本机核对 SSH 主机指纹", isPresented: $review) {
            Button("已核对无误，重新连接") { flow.begin(quick: false, review: true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(flow.library.current?.pin ?? "")
        }
        .alert("关闭当前的重启进度？", isPresented: $finish) {
            Button("关闭进度", role: .destructive) { flow.finishTask() }
            Button("继续保留", role: .cancel) {}
        } message: {
            Text("仅关闭手机上的进度显示，不会撤回已经发出的重启。")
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
            guard expired, phase == .active, flow.pending == nil,
                password.isEmpty, !focused, !showHelp, !showUpdate,
                !showCode, !review, removal == nil, !finish, flow.outcome == nil
            else { return }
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

                            if flow.pending != nil,
                                d.identityBlocked == true || flow.evidence == .receiverChanged
                            {
                                Button("关闭当前进度", role: .destructive) { finish = true }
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
                    if flow.permission == .denied {
                        Text("授权已移除 · 请重新扫码")
                    } else if flow.online() && flow.permission == .allowed {
                        Text("已配对")
                    } else {
                        Text("已配对")
                    }
                    Spacer()
                    if d.recoveryName != nil { Text("MagicDNS") }
                }
                .font(.caption)
                .opacity(0.9)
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
                        #if os(iOS)
                            Button {
                                reset()
                                openImportInEditor = true
                                draft = d
                            } label: {
                                Label("重新扫码更新地址", systemImage: "qrcode.viewfinder")
                            }
                        #endif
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
                    Text(t.formatted(date: .omitted, time: .standard))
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
                                if changed.valid { _ = update(changed) }
                                else {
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

                    if let wifiIP = d.wifiRecovery?.host, flow.wifiReachable(d) {
                        HStack(spacing: 4) {
                            Image(systemName: "wifi").font(.caption2)
                            Text("同一 Wi-Fi · " + wifiIP).font(.caption2.monospacedDigit())
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .mkHeroGlassCapsule(interactive: false)
                    }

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
            return ("身份异常", .danger)
        }
        if flow.busy {
            if flow.evidence == .unknown && (flow.stage == .recovering || flow.stage == .awaitingRestart) {
                return ("已开机", .online)
            }
            if flow.desktopEndpoint != nil && (flow.stage == .recovering || flow.stage == .awaitingRestart) {
                return ("已开机", .online)
            }
            return (shortStageTitle, .active)
        }
        if flow.stage == .needsNetwork {
            return ("网络未通", .warning)
        }
        switch flow.evidence {
        case .system: return ("在线", .online)
        case .locked: return ("待解锁", .warning)
        case .down: return ("离线", .warning)
        case .unknown: return ("已开机", .active)
        case .changed, .receiverChanged: return ("身份异常", .danger)
        case nil: return ("未检查", .neutral)
        }
    }

    private var shortStageTitle: String {
        switch flow.stage {
        case .checking: return "连接中"
        case .restarting: return "发送中"
        case .awaitingRestart: return "准备重启"
        case .recovering: return "等待上线"
        case .authorizing: return "验证中"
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

    // MARK: - 动态核心区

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
                    Text("为了安全，请在 Mac 本机核对 SSH 主机指纹后再继续。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(
                title: "核对指纹并恢复",
                systemImage: "checkmark.shield",
                tint: .red
            ) {
                review = true
            }
        }
    }

    private func receiverChangedCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12, tint: .orange) {
            HStack(spacing: 10) {
                Image(systemName: "key.radiowaves.forward.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mac 配对信息已变更")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("请重新扫描 Mac 屏幕上的二维码即可恢复连接。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(
                title: isPhone ? "重新扫码配对" : "打开设备设置",
                systemImage: isPhone ? "qrcode.viewfinder" : "slider.horizontal.3",
                tint: .orange
            ) {
                reset()
                openImportInEditor = isPhone
                draft = d
            }
        }
    }

    private var busyProgressCard: some View {
        let symbol: String = {
            switch flow.stage {
            case .waiting: return "wifi.exclamationmark"
            case .authorizing: return "faceid"
            case .restarting: return "arrow.clockwise"
            case .sending: return "lock.open.fill"
            case .saving: return "key.fill"
            default: return "antenna.radiowaves.left.and.right"
            }
        }()
        let tint: Color = flow.stage == .waiting ? .orange : MKTheme.brand

        return SurfaceCard(spacing: 14) {
            HStack(spacing: 14) {
                MKRadarRing(
                    systemImage: symbol,
                    tint: tint,
                    active: flow.stage != .waiting,
                    size: 46
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(flow.testingConnection ? "正在测试连接（不会重启）" : stepTitle)
                        .font(.headline)
                    if !flow.note.isEmpty {
                        Text(flow.note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }

            if flow.stage != .waiting {
                MKShimmerProgressBar(tint: tint)
            }

            if flow.stage == .waiting {
                PrimaryActionButton(title: "已连上网，立即检查", systemImage: "arrow.clockwise") {
                    flow.recheck(manual: true)
                }
            }

            if !flow.committed {
                Button("取消") { flow.cancel() }
                    .mkGlassButtonStyle()
                    .frame(maxWidth: .infinity)
            }
        }
    }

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
                    Text(flow.note.isEmpty ? "请确认手机已连上 \(route.title)，再点检查。" : flow.note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            PrimaryActionButton(title: "连接网络后复查", systemImage: "network") {
                flow.prepare()
            }
            Button("返回") { flow.cancel() }
                .mkGlassButtonStyle()
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - 傻瓜式主操作区

    private func idleActionDeck(_ d: Device) -> some View {
        let supportsRestart = d.hasReceiver

        return VStack(alignment: .leading, spacing: 14) {
            if let notice = latestNotice(d) {
                noticeBanner(title: notice.title, detail: notice.detail, tone: notice.tone, time: flow.checkedAt)
            }

            if flow.permission == .denied && d.hasReceiver {
                SurfaceCard(spacing: 12, tint: .orange) {
                    Label("这台手机的授权已被移除", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    Text("请在 Mac 上打开归航 → 接收重启，重新扫码即可恢复一键重启。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    #if os(iOS)
                        PrimaryActionButton(title: "重新扫码配对", systemImage: "qrcode.viewfinder") {
                            reset()
                            openImportInEditor = true
                            draft = d
                        }
                    #endif
                }
            }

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
                        Label("解锁磁盘（文件保险箱）", systemImage: "lock.shield")
                            .font(.headline)
                        Spacer()
                        Button("扫码配对重启 ›") {
                            reset()
                            openImportInEditor = isPhone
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

    private func latestNotice(_ d: Device) -> (title: String, detail: String?, tone: MKStatusTone)? {
        if let failure = flow.restartError { return ("重启未发出", failure, .warning) }
        if let testFailure = flow.testFailure { return ("连接测试未通过", testFailure, .warning) }
        if let completedAt = flow.lastRestartCompletedAt, flow.evidence == .system {
            return ("已上线", "完成于 " + completedAt.formatted(date: .omitted, time: .standard), .online)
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
            return (flow.evidence?.title ?? "最新状态", flow.note, tone)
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

    // 分页 1：重启
    private func restartActionView(_ d: Device) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("验证身份后，**\(d.name)** 将在 10 秒后重启。")
                .font(.callout)
                .foregroundStyle(.secondary)

            PrimaryActionButton(
                title: "重启",
                systemImage: "arrow.clockwise",
                role: .destructive,
                disabled: !flow.canRestart || !Vault.supported
            ) {
                guard phase == .active else { return }
                reset()
                flow.requestRestart(expected: d)
            }

            if !Vault.supported {
                Text("请先在系统设置中开启生物识别。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let date = d.connectionTestedAt {
                Text("上次测试通过 · " + date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // 分页 2：文件保险箱磁盘解锁
    private func unlockActionView(_ d: Device) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if flow.outcome == .uncertain || flow.outcome == .normal || flow.outcome == .unlocked {
                Text("开机密码已提交，点下方「刷新状态」或「远程桌面」查看 Mac。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if flow.online() {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Mac 已在正常运行，当前无需解锁磁盘。")
                        .font(.callout)
                }
            } else if !flow.canUnlock {
                Text("当前暂不可提交密码，请先刷新状态。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                let quick = d.saved && !manual && !flow.manualOnly
                if !quick {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        SecureField("输入 Mac 开机登录密码", text: $password)
                            .textContentType(.password)
                            .focused($focused)
                            .textFieldStyle(.plain)
                            .onSubmit { if !password.isEmpty { start(quick: false) } }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if !d.saved && Vault.supported {
                        Toggle("解锁成功后记住密码", isOn: $save)
                            .font(.callout)
                    }
                }

                PrimaryActionButton(
                    title: "解锁",
                    systemImage: "lock.open",
                    disabled: flow.coolingDown || (!quick && password.isEmpty)
                ) {
                    start(quick: quick)
                }

                if d.saved && !flow.manualOnly {
                    Button(quick ? "手动输入密码" : "使用已保存密码") {
                        withAnimation(.snappy(duration: 0.2)) {
                            manual.toggle()
                            password = ""
                        }
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(MKTheme.brand)
                }

                Text("当 Mac 重启停在文件保险箱密码界面时，可在这里输入 Mac 密码远程解锁。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 底部轻量工具栏

    private func quickToolsSection(_ d: Device) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MKGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    QuickTileButton(
                        title: "刷新",
                        systemImage: "arrow.clockwise",
                        disabled: flow.stage != .idle || flow.coolingDown
                    ) {
                        if d.hasReceiver { flow.refreshPresence() }
                        else { flow.inspect() }
                    }

                    if d.hasReceiver {
                        QuickTileButton(
                            title: "测试连接",
                            systemImage: "checkmark.message",
                            disabled: !flow.canTestConnection || !Vault.supported
                        ) {
                            guard phase == .active else { return }
                            reset()
                            flow.testConnection(expected: d)
                        }
                    } else {
                        QuickTileButton(
                            title: "等待上线",
                            systemImage: "clock.arrow.circlepath",
                            disabled: flow.stage != .idle
                        ) {
                            flow.inspect(wait: true)
                        }
                    }

                    QuickTileButton(
                        title: isPhone ? "远程桌面" : "屏幕共享",
                        systemImage: "desktopcomputer",
                        highlight: flow.desktopEndpoint != nil,
                        disabled: !flow.mayOpen(d)
                    ) {
                        openDesktop(d)
                    }
                }
            }
        }
    }

    // MARK: - 异常配置 & 空状态

    private func invalidDeviceCard(_ d: Device) -> some View {
        SurfaceCard(spacing: 12, tint: .orange) {
            Label(RoutePlanner.select(d) == .retired ? "原连接方式已停用" : "设备信息不完整", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(RoutePlanner.select(d) == .retired ? Route.retired.help : "请重新扫码或检查设备地址、账户与指纹。")
                .font(.callout)
                .foregroundStyle(.secondary)
            PrimaryActionButton(title: isPhone ? "重新扫码配对" : "编辑设备", systemImage: isPhone ? "qrcode.viewfinder" : "pencil") {
                reset()
                openImportInEditor = isPhone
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
                    Text("添加你的 Mac")
                        .font(.title2.bold())
                    Text(isPhone
                        ? "在 Mac 打开归航 → 接收重启，扫一下屏幕上的二维码即可开始使用。"
                        : "在另一台 Mac 打开归航 → 接收重启，添加后即可远程管理。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 10) {
                    #if os(iOS)
                        PrimaryActionButton(title: "扫码配对 Mac", systemImage: "qrcode.viewfinder") {
                            openImportInEditor = true
                            draft = Device()
                        }
                        Button("手动添加") {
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

    // MARK: - 辅助逻辑

    private var stepTitle: String {
        switch flow.stage {
        case .checking: return "正在连接"
        case .restarting: return "正在发送"
        case .awaitingRestart: return "准备重启"
        case .recovering: return "等待上线"
        case .authorizing: return "等待验证"
        case .sending: return "正在提交"
        case .saving: return "正在保存"
        case .waiting: return "等待网络"
        default: return "处理中"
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
        isPhone ? "打开远程桌面" : "打开屏幕共享"
    }

    private func syncDefaultTab(for d: Device?) {
        guard let d else { return }
        if flow.evidence == .locked || !d.hasReceiver {
            actionTab = .unlock
        } else {
            actionTab = .restart
        }
    }

    private func openDesktop(_ d: Device) {
        let host = flow.preferredDesktopHost(for: d)
        let target = host == d.host ? d : (d.localTarget(host) ?? d)
        guard let url = target.desktopURL(isPhone: isPhone) else {
            flow.report("无法生成远程桌面地址，请检查设备配置。")
            return
        }
        openURL(url) { ok in
            if !ok {
                Task { @MainActor in
                    guard flow.library.current == d else { return }
                    flow.report(isPhone
                        ? "未检测到 Jump Desktop，请在 App Store 安装 Jump Desktop 或手动连接 \(host):5900。"
                        : "请在系统「屏幕共享」中手动连接 \(host)。")
                }
            }
        }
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
                    || old.receiverKey != d.receiverKey)
            {
                return false
            }
            if !old.samePlan(d) || old.controllerKey != d.controllerKey {
                d.connectionTestedAt = nil
                d.wifiRecovery = nil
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
        if update(changed) { flow.report("已移除本机保存的密码。") }
    }

    private func deleteDevice(_ d: Device) {
        guard flow.library.devices.contains(d), !flow.busy else { return }
        guard !flow.hasPending(d) else {
            flow.report("请先关闭当前重启进度再移除设备。")
            return
        }
        guard Pairing.forget(d) else {
            flow.report("未能删除本机配对记录。")
            return
        }
        guard !d.saved || Vault.forget(d) else {
            flow.report("未能移除钥匙串密码，已保留设备以便重试。")
            return
        }
        var next = flow.library
        next.devices.removeAll { $0.id == d.id }
        if flow.library.current?.id == d.id { next.selected = next.devices.first?.id }
        reset()
        flow.replace(next)
    }
}

/// 侧边栏和设备管理页共用状态展示。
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
        if device.identityBlocked == true { return ("身份异常", .danger) }
        if !device.valid { return ("待完善配置", .warning) }
        if flow.hasPending(device) { return ("重启跟踪中", .warning) }
        guard let check else { return ("待检查", .neutral) }
        guard check.fresh(at: now) else { return ("状态待刷新", .neutral) }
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
                Section("我的 Mac（\(flow.library.devices.count)）") {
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
            .searchable(text: $search, prompt: "搜索名称、地址或网络")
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
