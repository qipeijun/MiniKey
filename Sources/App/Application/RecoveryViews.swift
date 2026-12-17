import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// 恢复进行态（flow.pending != nil）的统一时间轴卡片，
/// 将原先分散在「文件保险箱」「重启与恢复」「启动状态」三张卡片中的进度合并为 4 步线性视图。
@MainActor struct RecoveryTimelineCard: View {
    let device: Device
    let flow: ConnectionCoordinator
    let isPhone: Bool
    let desktopButton: String
    @Binding var password: String
    @Binding var save: Bool
    @Binding var manual: Bool
    @State private var confirmAssistance = false
    var focused: FocusState<Bool>.Binding
    let onUnlock: (Bool) -> Void
    let onOpenDesktop: () -> Void
    let onRegisterDrill: () -> Void
    let onRequestFinish: () -> Void

    var body: some View {
        if let pending = flow.pending {
            SurfaceCard(spacing: 16) {
                header(pending)

                if !flow.note.isEmpty && flow.stage != .restarting && flow.stage != .sending {
                    banner(flow.note, tone: noteTone)
                } else if let failure = pending.rehearsalFailure {
                    banner(failure, tone: .warning)
                }

                VStack(alignment: .leading, spacing: 0) {
                    step1Request(pending)
                    if pending.rehearsalFailure != nil {
                        lateRecovery(pending)
                    } else if pending.isWiFi {
                        if !flow.committed || flow.stage == .saving { wifiRecovery(pending) }
                    } else if flow.stage != .restarting && flow.stage != .sending {
                        step2OnlineOrUnlock(pending)
                        if !pending.isRehearsal || pending.returned != nil {
                            step3Desktop(pending)
                        }
                        if pending.isRehearsal {
                            rehearsalConfirmation(pending)
                        } else {
                            step4Verify(pending)
                        }
                    }
                }

                if flow.canReportLocalUnlock {
                    Button(pending.isWiFi ? "我用 Mac 键盘解锁了" : "我已在 Mac 上输入密码",
                        systemImage: "person.crop.circle.badge.checkmark") {
                        if pending.isWiFi { confirmAssistance = true }
                        else { flow.reportLocalUnlock() }
                    }
                    .mkGlassButtonStyle(prominent: !pending.isWiFi && pending.restartVerifiedAt != nil && !flow.mayRegister(device),
                        tint: pending.isWiFi ? nil : MKTheme.brand)
                    .alert("确认在 Mac 上手动解锁？", isPresented: $confirmAssistance) {
                        Button("记录现场解锁") { flow.reportLocalUnlock() }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("将停止手机解锁并关闭日常 Wi-Fi 重启。若只在手机上输入密码，请选「取消」。")
                    }
                }

                Divider()

                footer(pending)
            }
        }
    }

    private var noteTone: MKStatusTone {
        if flow.outcome == .refused || flow.outcome == .wrongKey || flow.outcome == .challenge {
            return .danger
        }
        if (flow.pending?.rehearsalFailure != nil && !flow.busy) || flow.evidence == .locked || flow.outcome == .uncertain {
            return .warning
        }
        if flow.evidence == .system || flow.outcome == .unlocked || flow.outcome == .normal {
            return .online
        }
        return .active
    }

    private func header(_ pending: RecoveryRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(pending.isWiFi ? (pending.isRehearsal ? "Wi-Fi 重启演练" : "Wi-Fi 重启与恢复")
                    : pending.isRehearsal ? "现场重启演练" : (pending.action == .restart ? "重启与恢复进度" : "磁盘解锁进度"))
                    .font(.headline)
                Text("\(pending.started.formatted(date: .omitted, time: .shortened)) · \(pending.isWiFi ? "同一 Wi-Fi" : pending.route.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if flow.busy {
                StatusPill(title: stepShortTitle, systemImage: "arrow.triangle.2.circlepath", tone: .active, pulsing: true)
            } else if pending.rehearsalFailure != nil {
                StatusPill(title: pending.restartVerifiedAt == nil ? "待核实" : "已重启",
                    tone: pending.restartVerifiedAt == nil ? .warning : .online)
            } else if pending.isWiFi && !flow.wifiReachable(device) {
                StatusPill(title: "待连接", tone: .warning)
            } else if flow.canUnlock && flow.evidence == .locked {
                StatusPill(title: "等待解锁", tone: .warning)
            } else if pending.isWiFi && flow.mayOpen(device) && pending.restartVerifiedAt == nil {
                StatusPill(title: "可登录", tone: .online)
            } else if (pending.isRehearsal || pending.isWiFi) && pending.returned != nil {
                StatusPill(title: flow.mayRegister(device) ? "待确认" : "待核实", tone: .warning)
            } else {
                StatusPill(title: "跟踪中", tone: .warning)
            }
        }
    }

    private func wifiRecovery(_ pending: RecoveryRecord) -> some View {
        let ready = flow.mayOpen(device)
        let confirmed = flow.mayRegister(device)
        return TimelineRow(state: confirmed ? .completed : (flow.busy ? .active : .attention), isLast: true) {
            VStack(alignment: .leading, spacing: 10) {
                if flow.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(busyDescription).font(.callout)
                        Spacer()
                        if !flow.committed {
                            Button("暂停") { flow.cancel() }.mkGlassButtonStyle()
                        }
                    }
                } else {
                    if canShowInlineUnlock(pending) {
                        Text("解锁 Mac 文件保险箱").font(.headline)
                        Text("只提交一次 Mac 登录密码。解锁后还需要登录桌面。")
                            .font(.caption).foregroundStyle(.secondary)
                        inlineUnlockBox
                    } else if confirmed {
                        PrimaryActionButton(title: pending.isRehearsal ? "确认已恢复桌面" : "确认恢复完成",
                            systemImage: "checkmark.circle") {
                            onRegisterDrill()
                        }
                        Button("再次打开桌面", systemImage: "desktopcomputer") { onOpenDesktop() }
                            .mkGlassButtonStyle()
                    } else if ready {
                        PrimaryActionButton(title: isPhone ? "用 Jump Desktop 登录" : desktopButton,
                            systemImage: "desktopcomputer") { onOpenDesktop() }
                    } else if flow.note.isEmpty {
                        Text(pending.unlockRequestedAt == nil ? "等待 Mac 恢复连接" : "等待屏幕共享恢复")
                            .font(.subheadline.weight(.semibold))
                    }
                    if !confirmed && device.wifiRecovery?.host == pending.wifiHost {
                        Button("复查恢复进度", systemImage: "arrow.clockwise") { flow.reconcile() }
                            .mkGlassButtonStyle()
                            .disabled(flow.coolingDown)
                    }
                }
            }
        }
    }

    private var stepShortTitle: String {
        switch flow.stage {
        case .checking: return "检查中"
        case .restarting: return "发送重启"
        case .awaitingRestart: return "等待重启"
        case .recovering: return "等待上线"
        case .authorizing: return "等待确认"
        case .sending: return "提交中"
        case .saving: return "保存中"
        case .waiting: return "等待网络"
        default: return "处理中"
        }
    }

    private func banner(_ text: String, tone: MKStatusTone) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: tone == .danger ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(tone.foreground)
                .padding(.top, 2)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(tone.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Step 1: 已发起请求
    private func step1Request(_ pending: RecoveryRecord) -> some View {
        let sending = flow.stage == .restarting || flow.stage == .sending
        let acknowledged = pending.action == .restart
            ? pending.acknowledged : (pending.receipt == Outcome.normal.rawValue || pending.receipt == Outcome.unlocked.rawValue)
        let confirmed = pending.restartVerifiedAt != nil
        return TimelineRow(state: sending ? .active : (acknowledged || confirmed ? .completed : .attention), isLast: false) {
            VStack(alignment: .leading, spacing: 4) {
                if sending {
                    ProgressView(flow.stage == .restarting ? "正在发送重启请求，等待回执…" : "正在提交解锁请求…")
                        .controlSize(.small)
                } else {
                    Text(pending.headline)
                        .font(.subheadline.weight(.semibold))
                }
                if let verified = pending.restartVerifiedAt {
                    Text("核实时间 · " + verified.formatted(date: .omitted, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                } else if let restartAt = pending.restartAt {
                    Text(
                        "前次重启 · \(restartAt.formatted(date: .omitted, time: .standard)) · \(pending.restartRoute?.title ?? "")"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if pending.action == .restart && pending.acknowledged && flow.stage == .awaitingRestart {
                    Text("目标端约有 10 秒可取消，未保存的文稿可能暂停重启。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if pending.isWiFi && pending.receipt == Outcome.unlocked.rawValue {
                    Label("手机已解锁文件保险箱", systemImage: "lock.open")
                        .font(.caption).foregroundStyle(.secondary)
                    if pending.saveFailed == true {
                        Text("未能保存到本机钥匙串，下次仍需手动输入。").font(.caption).foregroundStyle(.orange)
                    }
                } else if let r = flow.outcome ?? pending.receipt.flatMap(Outcome.init(rawValue:)),
                    device.identityBlocked != true {
                    Text("\(r.text.0)：\(r.text.1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func lateRecovery(_ pending: RecoveryRecord) -> some View {
        TimelineRow(state: flow.busy ? .active : .attention, isLast: true) {
            VStack(alignment: .leading, spacing: 8) {
                Text(pending.assisted == true ? "已记录现场解锁" : "未验证无人值守恢复")
                    .font(.subheadline.weight(.semibold))
                Text(pending.assisted == true
                    ? "连回原来的 Mac 并核实新启动后，将自动完成本次演练。"
                    : "如果在 Mac 上输入过密码，请在下方确认。无需再次重启。")
                    .font(.caption).foregroundStyle(.secondary)
                if flow.busy {
                    ProgressView("正在复查连接…").controlSize(.small)
                } else if pending.restartVerifiedAt == nil || !flow.online() || flow.permission != .allowed
                    || pending.assisted == true {
                    Button("重新检查 · 不重启", systemImage: "arrow.clockwise") { flow.reconcile() }
                        .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                        .disabled(flow.coolingDown)
                }
            }
        }
    }

    // MARK: - Step 2: 等待上线或解锁 FileVault
    private func step2OnlineOrUnlock(_ pending: RecoveryRecord) -> some View {
        let unlockedOrSystem =
            (flow.online() && pending.action != .restart) || pending.returned != nil
            || flow.outcome == .unlocked || flow.outcome == .normal
        let state: TimelineNodeState =
            unlockedOrSystem ? .completed : (flow.evidence == .locked ? .attention : .active)

        return TimelineRow(state: state, isLast: false) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(step2Title(pending))
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let t = flow.checkedAt {
                        Text(t.formatted(date: .omitted, time: .standard))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let evidence = flow.evidence {
                    Text(flow.statusExpired ? "上次检查：\(evidence.title)" : evidence.title)
                        .font(.caption)
                        .foregroundStyle(evidence == .locked ? .orange : .secondary)
                }

                if flow.busy {
                    HStack(spacing: 10) {
                        if flow.stage == .waiting {
                            Button("已连接，复查目标") { flow.recheck(manual: true) }
                                .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                .controlSize(.small)
                        } else {
                            ProgressView().controlSize(.small)
                            Text(busyDescription).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !flow.committed {
                            Button("暂停") { flow.cancel() }
                                .mkGlassButtonStyle()
                                .controlSize(.small)
                        }
                    }
                } else if flow.stage == .needsNetwork {
                    MKGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button("准备连接网络") { flow.prepare() }
                                .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                .controlSize(.small)
                            Button("结束连接") { flow.cancel() }
                                .mkGlassButtonStyle()
                                .controlSize(.small)
                        }
                    }
                } else {
                    MKGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            if pending.isRehearsal {
                                if !flow.mayRegister(device) {
                                    Button(pending.returned == nil ? "继续观察" : "复查连接和重启结果") { flow.reconcile() }
                                        .disabled(flow.coolingDown)
                                        .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                }
                            } else {
                                Button("仅检查状态") { flow.inspect() }
                                    .disabled(flow.coolingDown)
                                    .mkGlassButtonStyle()
                                    .controlSize(.small)
                                Button("等待重新上线") { flow.inspect(wait: true) }
                                    .mkGlassButtonStyle()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(flow.stage != .idle || device.identityBlocked == true)
                }

                // 当目标停在 FileVault 锁定界面且允许解锁时，直接在此步骤内联解锁，无需跳转卡片
                if canShowInlineUnlock(pending) {
                    inlineUnlockBox
                }
            }
        }
    }

    private func step2Title(_ pending: RecoveryRecord) -> String {
        if flow.stage == .awaitingRestart { return "等待 Mac 开始重启" }
        if pending.isRehearsal && pending.returned != nil {
            return flow.mayRegister(device) ? "已核实新启动" : "已重新连接，等待核实新启动"
        }
        if flow.statusExpired { return "状态已过期，请复查" }
        if flow.evidence == .locked { return "等待 FileVault 磁盘解锁" }
        if flow.online() {
            return pending.action == .restart ? "接收端在线，重启结果待核实" : "接收端在线"
        }
        return pending.action == .restart ? "等待目标重启与上线" : "核实磁盘解锁状态"
    }

    private var busyDescription: String {
        switch flow.stage {
        case .checking: return "正在核验主机与启动阶段…"
        case .restarting: return "正在发送重启请求…"
        case .awaitingRestart: return "正在观察原连接是否断开…"
        case .recovering: return "正在等待目标重新上线…"
        case .authorizing: return "等待本机身份确认…"
        case .sending: return "正在提交，请勿重复操作…"
        case .saving: return "正在保存本机记录…"
        default: return "处理中…"
        }
    }

    private func canShowInlineUnlock(_ pending: RecoveryRecord) -> Bool {
        guard !flow.busy, flow.stage == .idle, device.identityBlocked != true else { return false }
        guard flow.canUnlock else { return false }
        guard pending.action != .unlock else { return false }
        guard flow.outcome != .uncertain, flow.outcome != .normal, flow.outcome != .unlocked else {
            return false
        }
        guard flow.evidence != .system else { return false }
        if pending.action == .restart && flow.evidence != .locked { return false }
        return true
    }

    private var inlineUnlockBox: some View {
        let quick = device.saved && !manual && !flow.manualOnly
        return VStack(alignment: .leading, spacing: 10) {
            if !quick {
                SecureField("输入或从「密码」填充", text: $password)
                    .textContentType(.password)
                    .focused(focused)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onSubmit { if !password.isEmpty { onUnlock(false) } }
                if !device.saved && Vault.supported {
                    Toggle("验证成功后存入本机钥匙串", isOn: $save).font(.caption)
                }
            }
            PrimaryActionButton(
                title: quick ? "解锁磁盘 · \(Vault.label)" : "检查并解锁磁盘",
                systemImage: quick ? "faceid" : "lock.open",
                disabled: flow.coolingDown || (!quick && password.isEmpty)
            ) {
                onUnlock(quick)
            }
            if device.saved && !flow.manualOnly {
                Button(quick ? "改用密码输入" : "返回快捷解锁") {
                    withAnimation(.snappy(duration: 0.2)) {
                        manual.toggle()
                        password = ""
                    }
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(MKTheme.brand)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Step 3: 屏幕共享与远程桌面
    private func step3Desktop(_ pending: RecoveryRecord) -> some View {
        let check = flow.monitor
        let ready =
            pending.returned != nil || flow.desktopChecked != nil
            || check.status.contains("屏幕共享已响应")
        let state: TimelineNodeState =
            ready ? .completed : (check.running ? .active : .pending)

        return TimelineRow(state: state, isLast: false) {
            VStack(alignment: .leading, spacing: 8) {
                Text("屏幕共享与登录桌面")
                    .font(.subheadline.weight(.semibold))

                if let returned = pending.returned {
                    Text("已观察到原主机与共享恢复 · \(returned.formatted(date: .omitted, time: .standard))")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if !check.status.isEmpty {
                    Text(check.status)
                        .font(.caption)
                        .foregroundStyle(ready ? .green : .secondary)
                } else if let t = flow.desktopChecked {
                    Text("共享已响应 · \(t.formatted(date: .omitted, time: .standard))（90 秒内可打开）")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Text(device.watch ? "目标上线后可检查屏幕共享并打开远程桌面。" : "已关闭屏幕共享检查。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                MKGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if device.watch && device.recovery != .managed {
                            if check.running {
                                ProgressView().controlSize(.small)
                                Button("停止检查") { check.stop() }
                                    .mkGlassButtonStyle()
                                    .controlSize(.small)
                            } else {
                                Button("检查屏幕共享") { check.start(device, repeating: false) }
                                    .mkGlassButtonStyle()
                                    .controlSize(.small)
                                    .disabled(flow.busy || device.identityBlocked == true)
                            }
                        }

                        if device.recovery == .managed {
                            Button {
                                onOpenDesktop()
                            } label: {
                                Label(desktopButton, systemImage: "desktopcomputer")
                            }
                            .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                            .controlSize(.small)
                            .disabled(flow.busy || device.identityBlocked == true || flow.desktopEndpoint == nil)
                        } else {
                            #if os(macOS)
                                Button {
                                    if let url = URL(string: "vnc://" + device.endpoint),
                                        !NSWorkspace.shared.open(url)
                                    {
                                        flow.report("请在屏幕共享 App 中打开 \(device.endpoint)。")
                                    }
                                } label: {
                                    Label("打开系统屏幕共享", systemImage: "desktopcomputer")
                                }
                                .mkGlassButtonStyle()
                                .controlSize(.small)
                                .disabled(flow.busy || device.identityBlocked == true)
                            #endif
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 4: 核实桌面与 UU
    private func rehearsalConfirmation(_ pending: RecoveryRecord) -> some View {
        TimelineRow(state: flow.mayRegister(device) ? .active : .pending, isLast: true) {
            VStack(alignment: .leading, spacing: 6) {
                Text("确认日后不用到场也能恢复").font(.subheadline.weight(.semibold))
                if flow.mayRegister(device) {
                    PrimaryActionButton(title: "确认恢复并开启日常远程重启", systemImage: "checkmark.shield") {
                        onRegisterDrill()
                    }
                } else {
                    Text(pending.returned == nil
                        ? "请留在 Mac 旁，先不要登录。若只能现场输入密码，登录后请在这里确认。"
                        : "请在 20 分钟内从外网登录并操作桌面，再回到归航核实。若已现场解锁，请在下方确认。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func step4Verify(_ pending: RecoveryRecord) -> some View {
        let bothDone = pending.desktop != nil && pending.uu != nil
        let state: TimelineNodeState =
            bothDone ? .completed : ((pending.desktop != nil || pending.uu != nil) ? .active : .pending)

        return TimelineRow(state: state, isLast: true) {
            VStack(alignment: .leading, spacing: 8) {
                Text("人工确认桌面与远程工具")
                    .font(.subheadline.weight(.semibold))

                MKGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        confirmChip(
                            title: pending.desktop == nil ? "标记桌面可操作" : "桌面已确认",
                            checked: pending.desktop != nil
                        ) {
                            flow.confirmDesktop(uu: false)
                        }
                        confirmChip(
                            title: pending.uu == nil ? "标记 UU 已连通" : "UU 已确认",
                            checked: pending.uu != nil
                        ) {
                            flow.confirmDesktop(uu: true)
                        }
                    }
                }
                .disabled(flow.busy || device.identityBlocked == true)

                if pending.origin != nil {
                    Text("目标重新登录桌面并恢复接收后，返回归航会自动核实新启动标识。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func confirmChip(title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: checked ? "checkmark.circle.fill" : "circle")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .foregroundStyle(checked ? .green : .primary)
                .mkControlGlass(
                    in: Capsule(style: .continuous),
                    tint: checked ? .green.opacity(0.20) : nil,
                    interactive: true,
                    fallbackFill: checked ? Color.green.opacity(0.14) : MKTheme.subtleFill,
                    fallbackStroke: .clear
                )
        }
        .buttonStyle(.plain)
    }

    private func footer(_ pending: RecoveryRecord) -> some View {
        MKGlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                if pending.origin != nil && !pending.isRehearsal && !pending.isWiFi {
                    Button {
                        flow.reconcile()
                    } label: {
                        Label("核实重启结果", systemImage: "checkmark.shield")
                            .font(.callout.weight(.medium))
                    }
                    .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                    .controlSize(.regular)
                    .disabled(flow.busy)
                }
                Spacer()
                Button(pending.isRehearsal ? "结束演练" : "结束跟踪", role: .destructive) {
                    onRequestFinish()
                }
                .mkGlassButtonStyle()
                .controlSize(.regular)
                .disabled(flow.busy)
            }
        }
    }
}

// MARK: - 时间轴节点样式

private enum TimelineNodeState {
    /// 此步骤已有确认结果。
    case completed
    /// 此步骤正在进行。
    case active
    /// 结果待核实或需要用户操作。
    case attention
    /// 尚未开始。
    case pending

    var color: Color {
        switch self {
        case .completed: return .green
        case .active: return MKTheme.brand
        case .attention: return .orange
        case .pending: return .secondary.opacity(0.35)
        }
    }
}

private struct TimelineRow<Content: View>: View {
    let state: TimelineNodeState
    let isLast: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                ZStack {
                    if state == .completed {
                        Circle()
                            .fill(state.color)
                            .frame(width: 18, height: 18)
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                    } else if state == .active || state == .attention {
                        Circle()
                            .fill(state.color.opacity(0.2))
                            .frame(width: 18, height: 18)
                        Circle()
                            .fill(state.color)
                            .frame(width: 9, height: 9)
                    } else {
                        Circle()
                            .strokeBorder(state.color, lineWidth: 1.5)
                            .frame(width: 16, height: 16)
                    }
                }
                .frame(width: 20, height: 20)

                if !isLast {
                    Rectangle()
                        .fill(state == .completed ? Color.green.opacity(0.35) : MKTheme.border)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 3)
                }
            }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, isLast ? 2 : 18)
        }
    }
}

// MARK: - 独立的恢复方式与单机演练抽屉

@MainActor struct DrillSheet: View {
    @Environment(\.dismiss) private var dismiss
    let device: Device
    let flow: ConnectionCoordinator
    let onRegisterRequest: () -> Void
    let onRevokeDrill: () -> Void
    let onRevokeWiFi: () -> Void
    let onEditDevice: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SurfaceCard(spacing: 10) {
                        HStack {
                            Label(device.recovery.title, systemImage: "arrow.triangle.branch")
                                .font(.headline)
                            Spacer()
                            if device.rehearsed || device.wifiReady {
                                StatusPill(title: device.rehearsed ? "已演练" : "Wi-Fi 已通过",
                                    systemImage: "checkmark.seal.fill", tone: .online)
                            } else if device.recovery != .untested {
                                StatusPill(title: "待演练", tone: .warning)
                            }
                        }
                        Text(device.recovery.guidance)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button {
                            dismiss()
                            onEditDevice()
                        } label: {
                            Label("修改恢复方式与长期配对", systemImage: "slider.horizontal.3")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if device.directTailscale && device.recovery == .managed {
                        SurfaceCard(spacing: 10) {
                            Label("同一 Wi-Fi 恢复", systemImage: "wifi").font(.headline)
                            if device.wifiReady, let verified = device.wifiRecovery?.completedAt {
                                Text("上次确认 · " + verified.formatted(date: .abbreviated, time: .shortened))
                                Text("仅在 Mac 所在的 Wi-Fi 下有效，外网需单独演练。")
                                    .font(.callout).foregroundStyle(.secondary)
                                Button("撤销 Wi-Fi 演练记录", role: .destructive) { onRevokeWiFi() }
                                    .disabled(flow.busy || flow.pending != nil)
                            } else {
                                Text("连接 Mac 所在的 Wi-Fi，在设备页测试连接，再按提示完成手机解锁和桌面登录。")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if device.recovery != .untested && flow.pending == nil {
                        drillSection
                    }
                }
                .padding(20)
            }
            .background(MKTheme.canvas)
            .navigationTitle("恢复方式与演练")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, idealWidth: 500, minHeight: 460)
        #endif
    }

    private var drillSection: some View {
        SurfaceCard(spacing: 14) {
            Label("外网恢复演练", systemImage: "checklist")
                .font(.headline)

            if device.rehearsed, let date = device.drillAt {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已登记外网演练")
                            .font(.subheadline.weight(.semibold))
                        Text("登记时间 · \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("撤销演练记录", role: .destructive) {
                    onRevokeDrill()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if !device.hasReceiver {
                Text("请先在「设备设置」中完成与目标 Mac 的长期配对，再进行外网演练。")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if device.recovery == .managed {
                managedDrillContent
            } else {
                gatewayDrillContent
            }
        }
    }

    private var managedDrillContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if device.needsConnectionTest {
                Text("请先回到设备页，点「测试连接 · 不重启」。收到 Mac 回执后，再来这里演练。")
                    .font(.callout)
            } else if !device.watch {
                Text("单机演练需要先在设备设置中开启「检查屏幕共享是否启动」。")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 留在目标 Mac 旁，使用外网/蜂窝网络，确认接收端在线。").font(.caption)
                    Text("2. 确认外网在登录前可用，再点下方按钮，按提示用 Mac 菜单重启。").font(.caption)
                    Text("3. 观察到恢复后实际远程登录桌面，点「仅检查状态」，20 分钟内完成登记。").font(.caption)
                }
                .foregroundStyle(.secondary)

                if !flow.note.isEmpty {
                    Text(flow.note)
                        .font(.callout)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                if flow.busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(flow.stage == .awaitingRestart ? "等待在 Mac 上操作" : "正在检查演练进度…").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("停止") { flow.cancel() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                } else {
                    PrimaryActionButton(
                        title: "我在 Mac 上重启 · 手机仅观察",
                        systemImage: "eye"
                    ) {
                        flow.rehearse()
                    }
                }

                if let t = flow.trialReturn {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("已观察到目标与共享返回 · \(t.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                    }
                    Button("仅检查状态（核实新启动）") { flow.inspect() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(flow.busy)
                }

                Divider()
                Button("登记已完成的演练") {
                    dismiss()
                    onRegisterRequest()
                }
                .buttonStyle(.borderedProminent)
                .tint(MKTheme.brand)
                .disabled(!flow.mayRegister(device))
            }
        }
    }

    private var gatewayDrillContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("先在现场使用蜂窝网络通过 Tailscale 子网路由实际完成一次重启、解锁和进入桌面，再点「仅检查状态」核实接收端上线，即可登记演练。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("仅检查状态") { flow.inspect() }
                                .disabled(flow.coolingDown)
                    .buttonStyle(.bordered)
                    .disabled(flow.busy)
                Button("登记已完成的演练") {
                    dismiss()
                    onRegisterRequest()
                }
                .buttonStyle(.borderedProminent)
                .tint(MKTheme.brand)
                .disabled(!flow.mayRegister(device))
            }
        }
    }
}

// MARK: - 结构化帮助抽屉（替代长文本 Alert）

struct HelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SurfaceCard(spacing: 10) {
                        Label("先选对连接方式", systemImage: "network")
                            .font(.headline)
                        helpRow("局域网或子网路由", "通过局域网或常在线的 Tailscale 子网路由直达目标，支持重启后原生 SSH 解锁 FileVault。")
                        helpRow("单机模式", "先在同一 Wi-Fi 下测试连接并演练手机解锁。外网恢复还需登录前联网和单独的外网演练。")
                        helpRow("Tailscale 直连", "可开启按需连接。未配置单机恢复时仅支持配对和检查，无法远程重启。")
                    }

                    SurfaceCard(spacing: 10) {
                        Label("几个常见时间窗口", systemImage: "clock")
                            .font(.headline)
                        helpRow("长期配对", "无 24 小时期限，直到手动撤销或本机生物识别变更。")
                        helpRow("10 秒倒计时", "目标 Mac 收到重启请求后留给本地取消的缓冲时间。")
                        helpRow("90 秒桌面入口", "单机模式核实屏幕共享后，跳转桌面客户端的有效窗口。")
                        helpRow("20 分钟演练登记", "单机演练观察到恢复后，用于完成登记的时间窗口。")
                    }

                    SurfaceCard(spacing: 8) {
                        Label("安全提醒", systemImage: "lock.shield")
                            .font(.headline)
                        Text("仅在本人拥有或获准管理的私网与设备上操作，切勿将 SSH、接收端口（TCP 42462）或屏幕共享直接映射到公网。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
            .background(MKTheme.canvas)
            .navigationTitle("使用说明")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 440, idealWidth: 480, minHeight: 460)
        #endif
    }

    private func helpRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}
