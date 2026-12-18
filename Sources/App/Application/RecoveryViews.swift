import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// 重启 / 解锁进行态（flow.pending != nil）的极简三步进度卡片。
@MainActor struct RecoveryTimelineCard: View {
    let device: Device
    let flow: ConnectionCoordinator
    let isPhone: Bool
    let desktopButton: String
    @Binding var password: String
    @Binding var save: Bool
    @Binding var manual: Bool
    var focused: FocusState<Bool>.Binding
    let onUnlock: (Bool) -> Void
    let onOpenDesktop: () -> Void
    let onRequestFinish: () -> Void

    var body: some View {
        if let pending = flow.pending {
            SurfaceCard(spacing: 16) {
                header(pending)

                if flow.busy && flow.stage != .waiting {
                    MKShimmerProgressBar(tint: headerAccent(pending))
                        .transition(.opacity)
                }

                if !flow.note.isEmpty && flow.stage != .restarting && flow.stage != .sending {
                    banner(flow.note, tone: noteTone)
                }

                VStack(alignment: .leading, spacing: 0) {
                    step1Request(pending)
                    if flow.stage != .restarting && flow.stage != .sending {
                        step2BootAndUnlock(pending)
                        step3DesktopAndOnline(pending)
                    }
                }

                Divider()

                footer(pending)
            }
            .animation(.snappy(duration: 0.25), value: flow.busy)
        }
    }

    private func isBooted(_ pending: RecoveryRecord) -> Bool {
        flow.desktopEndpoint != nil || pending.returned != nil || flow.evidence == .unknown
    }

    private func headerAccent(_ pending: RecoveryRecord) -> Color {
        if flow.evidence == .locked { return .orange }
        if isBooted(pending) { return .green }
        return MKTheme.brand
    }

    private func headerSymbol(_ pending: RecoveryRecord) -> String {
        if flow.stage == .restarting || flow.stage == .sending { return "paperplane.fill" }
        if flow.evidence == .locked { return "lock.fill" }
        if isBooted(pending) { return "desktopcomputer" }
        if flow.stage == .awaitingRestart { return "power" }
        return "macmini.fill"
    }

    private func headerTitle(_ pending: RecoveryRecord) -> String {
        if flow.evidence == .locked { return "需要解锁" }
        if isBooted(pending) { return "已开机" }
        if flow.stage == .awaitingRestart { return "准备重启" }
        return pending.action == .restart ? "正在重启" : "正在解锁"
    }

    private func header(_ pending: RecoveryRecord) -> some View {
        let accent = headerAccent(pending)
        return HStack(alignment: .center, spacing: 12) {
            MKRadarRing(
                systemImage: headerSymbol(pending),
                tint: accent,
                active: flow.busy && flow.stage != .waiting,
                size: 44
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle(pending))
                    .font(.headline)
                Text("发起于 \(pending.started.formatted(date: .omitted, time: .shortened)) · \(pending.route.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(pending.started)))
                let minutes = elapsed / 60
                let seconds = elapsed % 60
                Text(String(format: "%02d:%02d", minutes, seconds))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(flow.busy ? accent : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        (flow.busy ? accent.opacity(0.12) : MKTheme.subtleFill),
                        in: Capsule(style: .continuous)
                    )
            }
        }
    }

    private var noteTone: MKStatusTone {
        if flow.outcome == .refused || flow.outcome == .wrongKey || flow.outcome == .challenge {
            return .danger
        }
        if flow.evidence == .locked || flow.outcome == .uncertain {
            return .warning
        }
        if flow.evidence == .system || flow.outcome == .unlocked || flow.outcome == .normal || flow.desktopEndpoint != nil || flow.evidence == .unknown {
            return .online
        }
        return .active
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

    // MARK: - Step 1: 已发送请求

    private func step1Request(_ pending: RecoveryRecord) -> some View {
        let sending = flow.stage == .restarting || flow.stage == .sending
        let acknowledged = pending.action == .restart
            ? pending.acknowledged
            : (pending.receipt == Outcome.normal.rawValue || pending.receipt == Outcome.unlocked.rawValue)
        let title: String = {
            if pending.action == .restart {
                return acknowledged ? "已发送重启" : "重启请求待确认"
            }
            return acknowledged ? "已提交密码" : "密码结果待确认"
        }()

        return TimelineRow(state: sending ? .active : (acknowledged ? .completed : .attention), isLast: false) {
            VStack(alignment: .leading, spacing: 4) {
                if sending {
                    HStack(spacing: 8) {
                        MKOrbitSpinner(size: 14, lineWidth: 2)
                        Text(flow.stage == .restarting ? "正在发送重启命令…" : "正在提交开机密码…")
                            .font(.subheadline.weight(.semibold))
                    }
                } else {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                }
                if pending.action == .restart && acknowledged && flow.stage == .awaitingRestart {
                    Text("Mac 上有 10 秒倒计时，倒计时结束后自动关机重启。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let r = flow.outcome ?? pending.receipt.flatMap(Outcome.init(rawValue:)),
                    device.identityBlocked != true
                {
                    Text("\(r.text.0)：\(r.text.1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Step 2: 等待开机与解锁

    private func step2BootAndUnlock(_ pending: RecoveryRecord) -> some View {
        let unlockedOrBooted =
            isBooted(pending)
            || flow.outcome == .unlocked || flow.outcome == .normal
            || pending.receipt == Outcome.unlocked.rawValue
        let state: TimelineNodeState =
            unlockedOrBooted ? .completed : (flow.evidence == .locked ? .attention : .active)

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

                if flow.busy {
                    HStack(spacing: 10) {
                        if flow.stage == .waiting {
                            Button("已连上网，立即检查") { flow.recheck(manual: true) }
                                .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                .controlSize(.small)
                        } else {
                            MKOrbitSpinner(size: 13, lineWidth: 1.8)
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
                            Button("连接网络") { flow.prepare() }
                                .mkGlassButtonStyle(prominent: true, tint: MKTheme.brand)
                                .controlSize(.small)
                            Button("取消") { flow.cancel() }
                                .mkGlassButtonStyle()
                                .controlSize(.small)
                        }
                    }
                } else if canShowInlineUnlock(pending) {
                    inlineUnlockBox
                } else {
                    Button(pending.action == .restart ? "继续等待上线" : "重新检查状态", systemImage: "arrow.clockwise") {
                        flow.reconcile()
                    }
                    .mkGlassButtonStyle(prominent: flow.desktopEndpoint == nil, tint: MKTheme.brand)
                    .controlSize(.small)
                    .disabled(flow.coolingDown || device.identityBlocked == true)
                }
            }
        }
    }

    private func step2Title(_ pending: RecoveryRecord) -> String {
        if flow.stage == .awaitingRestart { return "准备重启" }
        if flow.evidence == .locked { return "等待解锁" }
        if isBooted(pending) { return "已开机" }
        return pending.action == .restart ? "等待上线" : "等待系统启动"
    }

    private var busyDescription: String {
        switch flow.stage {
        case .checking: return "连接中…"
        case .restarting: return "发送中…"
        case .awaitingRestart: return "等待关机…"
        case .recovering: return flow.evidence == .unknown ? "等待进入桌面…" : "检测中…"
        case .authorizing: return "等待验证…"
        case .sending: return "提交中…"
        case .saving: return "保存中…"
        default: return "处理中…"
        }
    }

    private func canShowInlineUnlock(_ pending: RecoveryRecord) -> Bool {
        guard !flow.busy, flow.stage == .idle, device.identityBlocked != true else { return false }
        guard flow.canUnlock, pending.action == .restart else { return false }
        return flow.evidence == .locked
    }

    private var inlineUnlockBox: some View {
        let quick = device.saved && !manual && !flow.manualOnly
        return VStack(alignment: .leading, spacing: 10) {
            if !quick {
                SecureField("输入 Mac 登录密码", text: $password)
                    .textContentType(.password)
                    .focused(focused)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(MKTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onSubmit { if !password.isEmpty { onUnlock(false) } }
                if !device.saved && Vault.supported {
                    Toggle("解锁成功后记住密码", isOn: $save).font(.caption)
                }
            }
            PrimaryActionButton(
                title: "解锁",
                systemImage: "lock.open",
                disabled: flow.coolingDown || (!quick && password.isEmpty)
            ) {
                onUnlock(quick)
            }
            if device.saved && !flow.manualOnly {
                Button(quick ? "手动输入密码" : "使用已保存密码") {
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

    // MARK: - Step 3: 登录桌面与上线完成

    private func step3DesktopAndOnline(_ pending: RecoveryRecord) -> some View {
        let desktopReady = pending.returned != nil || flow.desktopEndpoint != nil
            || flow.monitor.status.contains("屏幕共享已响应")
        let booted = isBooted(pending)
        let state: TimelineNodeState = (desktopReady || booted) ? .active : .pending

        return TimelineRow(state: state, isLast: true) {
            VStack(alignment: .leading, spacing: 8) {
                Text("进入桌面")
                    .font(.subheadline.weight(.semibold))

                if desktopReady {
                    Text("远程桌面已就绪，登录桌面后会自动更新为在线。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    PrimaryActionButton(title: desktopButton, systemImage: "desktopcomputer") {
                        onOpenDesktop()
                    }
                } else if booted {
                    Text("网络已恢复，可直接使用 UU 远程或远程桌面登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    PrimaryActionButton(title: desktopButton, systemImage: "desktopcomputer") {
                        onOpenDesktop()
                    }
                } else {
                    Text("Mac 进入桌面后会自动更新为在线。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        onOpenDesktop()
                    } label: {
                        Label(desktopButton, systemImage: "desktopcomputer")
                    }
                    .mkGlassButtonStyle()
                    .controlSize(.small)
                    .disabled(!flow.mayOpen(device))
                }
            }
        }
    }

    private func footer(_ pending: RecoveryRecord) -> some View {
        MKGlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    flow.reconcile()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                }
                .mkGlassButtonStyle()
                .controlSize(.regular)
                .disabled(flow.busy || flow.coolingDown)

                Spacer()

                Button("关闭", role: .destructive) {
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
    /// 此步骤已完成。
    case completed
    /// 此步骤正在进行。
    case active
    /// 需要用户操作（如输入开机密码）。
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
                        MKBeaconDot(color: state.color, active: true, size: 8)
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

// MARK: - 极简使用说明

struct HelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SurfaceCard(spacing: 12) {
                        Label("三步就能用", systemImage: "sparkles")
                            .font(.headline)
                        helpRow("1. 扫码配对", "在 Mac 打开归航 → 接收重启，用手机扫描二维码，在 Mac 上点「允许这台手机」。配对一次长期有效。")
                        helpRow("2. 一键重启", "在手机首页直接点「重启 Mac」，刷一下面容或指纹。Mac 会倒计时 10 秒后重启，中途随时可在 Mac 取消。")
                        helpRow("3. 自动上线", "重启后手机会自动跟踪进度：直接进桌面会自动亮绿灯完成；如果停在开机密码界面，手机会原地弹出输入框帮你解锁。")
                    }

                    SurfaceCard(spacing: 10) {
                        Label("外网重启怎么才能自动上线？", systemImage: "network")
                            .font(.headline)
                        helpRow("最省心（推荐）", "如果这台 Mac 仅你本人使用且评估安全可行：在 Mac 关闭「文件保险箱」并开启「自动登录」，再打开归航的「登录启动」。以后外网一键重启，1～2 分钟自动回到桌面，UU 和 Tailscale 全自动上线。")
                        helpRow("保留文件保险箱", "在 Mac 所在局域网放一台常在线的 Tailscale 子网路由（如 Apple TV / 软路由），重启后外网也能直接给 Mac 输入文件保险箱密码解锁。")
                        helpRow("同一 Wi-Fi 下", "点一次底部的「测试连接」，归航会自动记住 Mac 的局域网地址，重启锁盘时可直接从手机解锁。")
                    }

                    SurfaceCard(spacing: 8) {
                        Label("安全保障", systemImage: "lock.shield")
                            .font(.headline)
                        Text("所有通信均走你的局域网或 Tailscale 私网，不经过任何第三方服务器。每次重启都需要刷脸确认，密码仅保存在本机钥匙串中。")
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
