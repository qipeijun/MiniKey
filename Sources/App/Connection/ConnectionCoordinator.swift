import Foundation
import Observation

enum Verification: Int32 {
    case verified = 10
    case unavailable, mismatch, invalid, incompatible, cancelled, offline, denied
}

enum AccessFailure: Error {
    case cancelled, unavailable, missing, denied, invalid
    var restartReason: String {
        switch self {
        case .missing: return "找不到本机配对密钥，请重新扫码配对。"
        case .invalid: return "本机密钥与 Mac 配对记录不一致，请重新扫码配对。"
        case .denied: return "身份验证或钥匙串读取失败，请重试。"
        case .cancelled: return "已取消身份确认，没有发送重启。"
        case .unavailable: return "面容或触控 ID 暂不可用，请先解锁设备。"
        }
    }
    var message: String {
        switch self {
        case .cancelled: return "已取消身份确认，没有提交密码。"
        case .unavailable: return "面容或触控 ID 不可用，请改用手动输入密码。"
        case .missing: return "保存的密码记录已失效，请改用手动输入并重新保存。"
        case .denied: return "身份验证失败，没有提交密码。"
        case .invalid: return "请重新输入 Mac 登录密码。"
        }
    }
}

@MainActor struct ConnectionServices {
    var verify: (Device) async -> Verification
    var authorize: @MainActor (Device, Bool, Bool, () -> String) async throws -> String
    var invalidate: () -> Void
    var submit: (Device, String) async -> Outcome
    var enroll: (Device, String) async -> Bool
    var persist: (LibraryState) -> Bool
    var openShortcut: (Route) async -> Bool
    var screen: (String) async -> Bool
    var wifiScreen: (String) async -> Bool
    var evidence: (Device) async -> BootEvidence = { _ in .unknown }
    var bootMarker: (Device) async -> Data? = { _ in nil }
    var permission: (Device) async -> PairingState = { _ in .unknown }
    var resolve: (String) async -> String? = { _ in nil }
    var receiverApproval: (Device, ReceiverOperation) async throws -> Data = { _, _ in throw AccessFailure.unavailable }
    var testConnection: (Device, Data, Data) async -> (RestartResult, [String]) = { _, _, _ in (.denied, []) }
    var onWiFi: (String) -> Bool = { _ in false }
    var restart: (Device, Data, Data) async -> RestartResult = { _, _, _ in .denied }
    var rest: () async -> Void = { try? await Task.sleep(for: .seconds(4)) }
}

// 凭据不驻留于协调器，也不跨网络准备流程保留。
@MainActor @Observable final class ConnectionCoordinator {
    enum Stage: Equatable {
        /// 当前空闲，可随时发起重启、解锁或检查。
        case idle
        /// 正在核验主机身份、接收端或启动状态。
        case checking
        /// 暂时连不到 Mac，等待用户确认网络。
        case needsNetwork
        /// 等待用户切回网络后自动复查。
        case waiting
        /// 正在进行本机面容/指纹确认，尚未发出请求。
        case authorizing
        /// 正在提交磁盘解锁密码，不可重复发送。
        case sending
        /// 正在将密码存入本机钥匙串。
        case saving
        /// 正在发送重启请求，等待 Mac 确认。
        case restarting
        /// Mac 已收到请求，等待倒计时结束并开始关机。
        case awaitingRestart
        /// Mac 重启中，自动等待开机、解锁或重新上线。
        case recovering
    }

    private(set) var stage: Stage = .idle
    private(set) var refreshingPresence = false
    private(set) var deviceChecks: [UUID: DeviceCheck] = [:]
    private(set) var checkingDevices = Set<UUID>()
    private var listGeneration = UUID()
    private var listLastRefresh: Date?

    private(set) var library: LibraryState
    private(set) var outcome: Outcome?
    private(set) var note = ""
    /// 最近一次重启未发出的原因，独立展示，不被后台刷新覆盖。
    private(set) var restartError: String?
    /// 最近一次成功完成重启上线的时间，用于在首页给出清晰完成回显。
    private(set) var lastRestartCompletedAt: Date?
    private(set) var testingConnection = false
    private(set) var testFailure: String?
    private var restartInProgress = false
    private(set) var resetInput = UUID()

    let monitor: StartupMonitor
    private let services: ConnectionServices
    private let journal: RecoveryJournal
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var cooldown: Task<Void, Never>?

    private var request = UUID()
    private var away = false
    private var paused = false
    private var resumeCheck: UUID?
    private var automaticDeadline: ContinuousClock.Instant?
    private var snapshot: Device?

    private(set) var evidence: BootEvidence?
    private(set) var statusExpired = false
    private(set) var permission: PairingState = .unknown
    private(set) var checkedAt: Date? {
        didSet {
            expiry?.cancel()
            statusExpired = false
            guard checkedAt != nil else { permission = .unknown; return }
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.statusExpired = true
            }
        }
    }

    private(set) var coolingDown = false
    private(set) var pending: RecoveryRecord?
    private(set) var desktopEndpoint: String?
    private(set) var desktopChecked: Date?
    private var needsManual = Set<UUID>()

    var canSwitchDevice: Bool { stage == .idle || stage == .needsNetwork || refreshingPresence }
    var manualOnly: Bool { library.current.map { needsManual.contains($0.id) } ?? false }
    var busy: Bool { stage != .idle && stage != .needsNetwork }
    var committed: Bool { stage == .sending || stage == .saving || stage == .restarting }

    func hasPending(_ d: Device) -> Bool { journal.get(d.id) != nil }
    func dismissRestartError() { restartError = nil }

    func online(at now: Date = Date()) -> Bool {
        guard evidence == .system, let checkedAt, !statusExpired else { return false }
        return (0..<30).contains(now.timeIntervalSince(checkedAt))
    }

    func wifiReachable(_ d: Device) -> Bool {
        guard let host = d.wifiRecovery?.host else { return false }
        return services.onWiFi(host)
    }

    /// 只要设备已配对、身份正常且无未决任务，随时可点「重启 Mac」，点击后自动先核验在线状态。
    var canRestart: Bool {
        guard let d = library.current else { return false }
        return stage == .idle && d.readyForRestart && pending == nil
            && journal.readable && !coolingDown
            && evidence != .receiverChanged && permission != .denied
    }

    var canTestConnection: Bool {
        guard let d = library.current, let key = d.controllerKey, ReceiverTrust.validKey(key) else { return false }
        return stage == .idle && d.valid && d.hasReceiver && pending == nil && !coolingDown
            && d.identityBlocked != true && evidence != .receiverChanged && permission != .denied
    }

    var canUnlock: Bool {
        guard journal.readable, evidence != .receiverChanged,
            library.current?.identityBlocked != true
        else { return false }
        if let ticket = pending {
            if ticket.action == .unlock { return false }
            if ticket.unlockRequestedAt != nil,
                ticket.receipt == Outcome.unlocked.rawValue || ticket.receipt == Outcome.normal.rawValue
                    || ticket.receipt == Outcome.uncertain.rawValue
            {
                return false
            }
        }
        return true
    }

    /// 只要设备有效且身份正常，随时可打开远程桌面（优先使用已探测到的活跃地址）。
    func mayOpen(_ d: Device) -> Bool {
        d == library.current && !busy && d.valid && d.identityBlocked != true
    }

    func preferredDesktopHost(for d: Device) -> String {
        if let active = desktopEndpoint, !active.isEmpty { return active }
        if let wifi = pending?.wifiHost ?? d.wifiRecovery?.host, services.onWiFi(wifi) { return wifi }
        return d.endpoint
    }

    init(library: LibraryState, services: ConnectionServices, journal storage: RecoveryJournal? = nil) {
        let journal = storage ?? RecoveryJournal()
        self.journal = journal
        pending = library.current.flatMap { journal.get($0.id) }
        self.library = library
        self.services = services
        monitor = StartupMonitor(screen: services.screen)
        if !journal.readable { note = "恢复记录无法读取，暂时只允许查看状态。" }
    }

    // MARK: - 设备切换与列表检查

    @discardableResult func selectDevice(_ d: Device) -> Bool {
        guard canSwitchDevice, library.devices.contains(d) else { return false }
        if library.current?.id == d.id { return true }
        var next = library
        next.selected = d.id
        return replace(next)
    }

    func lastCheck(_ d: Device) -> DeviceCheck? {
        if library.current == d, let checkedAt, let evidence,
            checkedAt >= (deviceChecks[d.id]?.date ?? .distantPast)
        {
            return DeviceCheck(device: d, evidence: evidence, permission: permission, date: checkedAt)
        }
        guard let result = deviceChecks[d.id], result.device.samePlan(d),
            result.device.controllerKey == d.controllerKey
        else { return nil }
        return result
    }

    func refreshDevices(force: Bool = false, includeSelected: Bool = false) async {
        guard canSwitchDevice, checkingDevices.isEmpty, !Task.isCancelled else { return }
        let now = Date()
        if let last = listLastRefresh, (0..<1).contains(now.timeIntervalSince(last)) { return }
        let targets = library.devices.filter { d in
            d.valid && d.identityBlocked != true && !hasPending(d)
                && (d.id != library.current?.id || (includeSelected && !refreshingPresence))
                && (force || lastCheck(d)?.fresh(at: now) != true)
        }
        guard !targets.isEmpty else { return }
        let generation = UUID()
        listGeneration = generation
        listLastRefresh = now
        checkingDevices = Set(targets.map(\.id))
        defer { if listGeneration == generation { checkingDevices.removeAll() } }
        for start in stride(from: 0, to: targets.count, by: 3) {
            guard listGeneration == generation, !Task.isCancelled, canSwitchDevice else { return }
            await withTaskGroup(of: Void.self) { group in
                for d in targets[start..<min(start + 3, targets.count)] {
                    group.addTask { await self.checkListDevice(d, generation: generation) }
                }
            }
        }
    }

    func refreshSelected() async {
        guard !Task.isCancelled, stage == .idle, !coolingDown else { return }
        if pending != nil { reconcile() }
        else { refreshPresence() }
        if stage == .checking { await worker?.value }
    }

    func refreshAllVisible() async {
        guard stage == .idle, checkingDevices.isEmpty, !coolingDown else { return }
        async let rows: Void = refreshDevices(force: true)
        await refreshSelected()
        await rows
    }

    func monitorDeviceList(includeSelected: Bool = false) async {
        while !Task.isCancelled {
            await refreshDevices(includeSelected: includeSelected)
            let deadline = library.devices.compactMap { d -> Date? in
                guard d.valid, d.identityBlocked != true, !hasPending(d),
                    includeSelected || d.id != library.current?.id else { return nil }
                return lastCheck(d)?.date.addingTimeInterval(30) ?? Date()
            }.min()
            let delay = max(5, min(30, deadline?.timeIntervalSinceNow ?? 30))
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    private func checkListDevice(_ d: Device, generation: UUID) async {
        func active() -> Bool {
            !Task.isCancelled && generation == listGeneration && canSwitchDevice
                && library.devices.contains(d) && !hasPending(d)
        }
        guard active() else { return }
        let result = await services.verify(d)
        guard active() else { return }
        var state: BootEvidence
        var grant: PairingState = .unknown
        switch result {
        case .verified:
            state = .unknown
            if d.hasReceiver {
                let marker = await services.bootMarker(d)
                guard active() else { return }
                grant = await services.permission(d)
                guard active() else { return }
                if grant == .changed { state = .receiverChanged }
                else if marker?.count == 32 { state = .system }
            }
        case .mismatch: state = .changed
        case .cancelled: return
        default: state = .down
        }
        deviceChecks[d.id] = DeviceCheck(device: d, evidence: state, permission: grant, date: Date())
        checkingDevices.remove(d.id)
    }

    // MARK: - 档案更新与生命周期

    @discardableResult func replace(_ proposed: LibraryState) -> Bool {
        guard !committed else { return false }
        var next = proposed
        for index in next.devices.indices {
            let device = next.devices[index]
            if let old = library.devices.first(where: { $0.id == device.id }),
                !old.samePlan(device) || old.controllerKey != device.controllerKey
            {
                next.devices[index].wifiRecovery = nil
            }
        }
        for old in library.devices where journal.get(old.id) != nil {
            guard let changed = next.devices.first(where: { $0.id == old.id }),
                old.pin == changed.pin, old.user == changed.user, old.host == changed.host,
                old.receiverKey == changed.receiverKey, old.controllerKey == changed.controllerKey
            else {
                note = "请先关闭或完成当前的重启进度，再修改设备信息。"
                return false
            }
        }
        if let d = library.current, let result = lastCheck(d) { deviceChecks[d.id] = result }
        cancel()
        guard services.persist(next) else {
            note = "保存设备信息失败，已保留原设置。"
            return false
        }
        library = next
        restartError = nil
        testFailure = nil
        lastRestartCompletedAt = nil
        deviceChecks = deviceChecks.filter { id, result in
            next.devices.contains { $0.id == id && $0.samePlan(result.device) && $0.controllerKey == result.device.controllerKey }
        }
        cooldown?.cancel()
        coolingDown = false
        resetDesktop()
        pending = next.current.flatMap { journal.get($0.id) }
        evidence = nil
        checkedAt = nil
        outcome = nil
        monitor.stop(clear: true)
        note = ""
        return true
    }

    func report(_ text: String) { note = text }

    func cancel() {
        refreshingPresence = false
        listGeneration = UUID()
        checkingDevices.removeAll()
        listLastRefresh = nil
        resetInput = UUID()
        monitor.stop()
        guard !committed else {
            paused = true
            note = "请求已经发出，请等待结果，不会重复发送。"
            return
        }
        resumeCheck = nil
        if testingConnection {
            testingConnection = false
            testFailure = "连接测试已取消。"
        }
        let tracking = stage == .recovering || stage == .awaitingRestart
        request = UUID()
        worker?.cancel()
        timer?.cancel()
        services.invalidate()
        snapshot = nil
        stage = .idle
        note = tracking ? "已暂停自动刷新，随时可点「继续等待」。" : ""
        if restartInProgress {
            restartInProgress = false
            restartError = "操作已取消，没有发送重启请求。"
        }
    }

    func leftApp() {
        resetInput = UUID()
        monitor.stop()
        if stage == .waiting {
            away = true
            return
        }
        if stage == .recovering || stage == .awaitingRestart {
            let id = library.current?.id
            cancel()
            resumeCheck = id
        } else if busy || stage == .needsNetwork {
            cancel()
        }
    }

    func returned() {
        if stage == .waiting && away {
            recheck()
            return
        }
        if let id = resumeCheck, id == library.current?.id, stage == .idle {
            resumeCheck = nil
            if pending != nil { reconcile() }
            else { inspect(wait: true) }
        }
    }

    func finishTask() {
        guard !busy, pending != nil, updateTask(nil) else { return }
        outcome = nil
        note = ""
        resetInput = UUID()
        monitor.stop(clear: true)
        resetDesktop()
        evidence = nil
        checkedAt = nil
    }

    func confirmDesktop(uu: Bool) {
        guard !busy, var r = pending, library.current?.identityBlocked != true else { return }
        if uu { r.uu = Date() } else { r.desktop = Date() }
        _ = updateTask(r)
    }

    // MARK: - 在线状态与核验

    func refreshPresence(automatic: Bool = false) {
        guard stage == .idle, pending == nil, !coolingDown, journal.readable,
            let d = library.current, d.valid, d.identityBlocked != true, evidence != .receiverChanged,
            !automatic || checkedAt == nil || statusExpired
        else { return }
        let token = UUID()
        request = token
        snapshot = d
        outcome = nil
        stage = .checking
        refreshingPresence = true
        note = "正在检查状态…"
        evidence = nil
        checkedAt = nil
        resetDesktop()
        monitor.stop(clear: true)
        worker = Task {
            guard current(token) else { return }
            let result = await checkPresence(d, token)
            if request == token { refreshingPresence = false }
            guard current(token) else { return }
            if !automatic || result == nil { throttle() }
        }
    }

    func inspect(wait: Bool = false) {
        guard stage == .idle, let d = library.current, d.valid, d.identityBlocked != true,
            wait || !coolingDown else { return }
        if pending?.action == .restart {
            reconcile()
            return
        }
        if !wait { throttle() }
        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        resetInput = UUID()
        monitor.stop(clear: true)
        if pending == nil { outcome = nil }
        note = ""
        evidence = nil
        checkedAt = nil
        stage = wait ? .recovering : .checking
        worker = Task {
            await followStandalone(token, d, wait: wait)
        }
    }

    /// 回到前台、点击「立即检查」或有未决任务时统一调用，自动续跑重启跟踪，绝不重发命令。
    func reconcile() {
        guard stage == .idle, let d = library.current, d.valid,
            d.identityBlocked != true, let ticket = pending
        else { return }
        if ticket.action == .restart {
            let token = UUID()
            request = token
            snapshot = d
            paused = false
            stage = ticket.interrupted == nil ? .awaitingRestart : .recovering
            note = "正在检查 Mac 重启进度…"
            worker = Task {
                await trackRestart(token, d, initial: ticket)
            }
            return
        }
        // 未决解锁记录：检查是否已恢复上线，上线即自动关闭记录。
        let token = UUID()
        request = token
        snapshot = d
        stage = .checking
        note = "正在检查 Mac 是否已开机…"
        worker = Task {
            let marker = await checkPresence(d, token)
            guard current(token) else { return }
            if marker != nil {
                if updateTask(nil) {
                    outcome = nil
                    note = "Mac 已开机上线！"
                }
            }
        }
    }

    // MARK: - 一键重启 Mac

    func requestRestart(expected: Device) {
        guard canRestart, let d = library.current, d == expected else { return }
        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        resetInput = UUID()
        monitor.stop(clear: true)
        restartError = nil
        testFailure = nil
        lastRestartCompletedAt = nil
        restartInProgress = true
        note = "正在连接 Mac…"
        outcome = nil
        evidence = nil
        checkedAt = nil
        stage = .checking
        worker = Task {
            defer {
                if request == token && restartInProgress {
                    restartInProgress = false
                    restartError = note.isEmpty ? "没有发送重启请求，请稍后再试。" : note
                }
            }
            guard current(token) else { return }
            let marker = await checkPresence(d, token)
            guard current(token) else { return }
            guard let target = snapshot else { return }
            guard let marker, marker.count == 32 else {
                stage = .idle
                if evidence == .down {
                    note = "暂时连不到 Mac，请确认 Mac 已开机且网络（如 Tailscale）已连接。"
                } else if note.isEmpty {
                    note = "Mac 上的归航尚未运行，请在 Mac 上打开归航后再试。"
                }
                return
            }
            guard permission == .allowed else {
                stage = .idle
                note = permission == .denied ? "这台手机的授权已被移除，请在 Mac 上重新扫码配对。" : "未能确认手机授权，请检查 Mac 接收设置。"
                return
            }

            stage = .authorizing
            note = "请验证身份"
            do {
                var key = try await services.receiverApproval(target, .restart)
                defer { key.resetBytes(in: 0..<key.count) }
                guard current(token) else { return }
                services.invalidate()

                guard key.count == 32 else {
                    stopRestart("本机配对密钥无效，请重新扫码配对。")
                    return
                }
                // 身份确认后快速确认一次 Mac 状态没变，再发送重启请求。
                stage = .checking
                note = "身份已确认，正在发送重启…"
                let latestMarker = await services.bootMarker(target)
                guard current(token) else { return }
                let latestGrant = await services.permission(target)
                guard current(token) else { return }
                permission = latestGrant
                guard latestGrant == .allowed, latestMarker == marker else {
                    let reason: String
                    if latestGrant == .changed { reason = "Mac 接收端身份变化，请重新配对。" }
                    else if latestGrant == .denied { reason = "手机授权已被撤销，请重新配对。" }
                    else if latestMarker != nil && latestMarker != marker { reason = "Mac 已经重新启动，无需重复发送。" }
                    else { reason = "连接中断，请确认网络后重试。" }
                    evidence = latestGrant == .changed ? .receiverChanged : nil
                    checkedAt = nil
                    stopRestart(reason)
                    return
                }

                // 静默附带缓存的局域网地址，方便同一 Wi-Fi 下自动无缝解锁 FileVault 或登桌面。
                let cachedWiFi = target.wifiRecovery?.host
                let initialTicket = RecoveryRecord(
                    action: .restart,
                    started: Date(),
                    route: RoutePlanner.select(target),
                    origin: marker,
                    wifiHost: cachedWiFi
                )
                guard updateTask(initialTicket) else {
                    stopRestart(note)
                    return
                }

                restartInProgress = false
                stage = .restarting
                note = "正在发送重启…"
                evidence = nil
                checkedAt = nil

                let result = await services.restart(target, key, marker)
                guard current(token) else { return }

                if result == .accepted {
                    var ack = initialTicket
                    ack.acknowledged = true
                    _ = updateTask(ack)
                } else if result != .uncertain {
                    throttle()
                    stage = .idle
                    if result == .changed { _ = noteEvidence(.receiverChanged) }
                    switch result {
                    case .changed: note = "Mac 接收端身份变化，请重新配对。"
                    case .offline: note = "发送前连接中断，请确认 Mac 在线后重试。"
                    default: note = "Mac 拒绝了本次重启，请在 Mac 检查配对列表与重启权限。"
                    }
                    restartError = note
                    _ = updateTask(nil)
                    return
                }

                evidence = nil
                checkedAt = nil
                if paused {
                    stage = .idle
                    note = "请求已发出，返回后点「继续等待」即可查看进度。"
                    resumeCheck = target.id
                    return
                }

                let activeTicket = pending ?? initialTicket
                stage = .awaitingRestart
                note = result == .accepted
                    ? "已收到请求，约 10 秒后重启"
                    : "已发送请求，等待 Mac 响应"
                worker = Task {
                    await trackRestart(token, target, initial: activeTicket)
                }
            } catch {
                guard current(token) else { return }
                services.invalidate()
                stopRestart(((error as? AccessFailure) ?? .denied).restartReason)
            }
        }
    }

    // MARK: - 统一智能重启上线跟踪（自动登录 / FileVault 锁盘 / 登录窗口全覆盖）

    private func trackRestart(_ token: UUID, _ initialDevice: Device, initial: RecoveryRecord) async {
        guard current(token) else { return }
        defer {
            if request == token {
                stage = .idle
                // 停在 FileVault 锁盘等待用户立即输入密码时，不触发防抖冷却。
                if evidence != .locked { throttle() }
            }
        }
        var target = initialDevice
        var ticket = initial
        let origin = ticket.origin
        let maxRounds = 60
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))

        for round in 1...maxRounds {
            guard current(token) else { return }
            if ContinuousClock.now >= deadline { break }

            stage = ticket.interrupted == nil ? .awaitingRestart : .recovering
            if ticket.interrupted == nil {
                note = ticket.acknowledged
                    ? "已收到请求，约 10 秒后重启"
                    : "正在确认是否已开始重启"
            } else if ticket.returned != nil || desktopEndpoint != nil {
                note = "Mac 已开机，可使用远程桌面或 UU 远程登录"
            } else if evidence == .unknown {
                note = "Mac 已开机，可使用 UU 远程登录"
            } else if ticket.unlockRequestedAt != nil {
                note = "已提交解锁密码，等待进入系统"
            } else {
                note = "正在重启，通常需要 1～2 分钟"
            }

            // 首轮若距离发起已超过 15 秒或已观测到断开（例如从 UU 切回前台），立即探测不白等。
            let shouldWaitBeforeProbe = round > 1 || (ticket.interrupted == nil && Date().timeIntervalSince(ticket.started) < 15)
            if shouldWaitBeforeProbe {
                await services.rest()
                guard current(token) else { return }
            }

            // 1. 探测主线路（若主线路不可达且有 MagicDNS，每 2 轮自动尝试找回新 IP）
            var check = await services.verify(target)
            guard current(token) else { return }

            if check == .unavailable, round % 2 == 0, let dns = target.recoveryName {
                if let resolvedIP = await services.resolve(dns), current(token),
                    Route.isDirectIP(resolvedIP), resolvedIP != target.host
                {
                    var candidate = target
                    candidate.host = resolvedIP
                    if candidate.valid {
                        let resolvedCheck = await services.verify(candidate)
                        guard current(token) else { return }
                        if resolvedCheck == .verified {
                            target = candidate
                            check = .verified
                        }
                    }
                }
            }

            if check == .mismatch {
                _ = accept(.mismatch, initialDevice)
                return
            }

            if check == .verified {
                // 主地址 SSH 可达：优先查 42462 接收端启动标识
                let marker = target.hasReceiver ? await services.bootMarker(target) : nil
                guard current(token) else { return }

                if let marker, marker.count == 32 {
                    if let origin, marker == origin {
                        // 仍是重启前的旧启动：Mac 还在倒计时或尚未关机，继续等断开
                        continue
                    }
                    // 检测到全新启动标识：重启已经成功完成并回到桌面！
                    let grant = await services.permission(target)
                    guard current(token) else { return }
                    permission = grant
                    if grant == .changed {
                        _ = noteEvidence(.receiverChanged)
                        return
                    }
                    if target.host != initialDevice.host {
                        var next = library
                        next.put(target)
                        if services.persist(next) {
                            library = next
                            snapshot = target
                        }
                    }
                    evidence = .system
                    checkedAt = Date()
                    outcome = nil
                    resetDesktop()
                    lastRestartCompletedAt = Date()
                    _ = updateTask(nil)
                    note = "已上线"
                    return
                }

                // SSH 已通但 42462 尚未运行：判断是否停在 FileVault 锁盘或系统登录窗口
                let boot = await services.evidence(target)
                guard current(token) else { return }
                if boot == .changed {
                    _ = accept(.mismatch, initialDevice)
                    return
                }
                if boot == .receiverChanged {
                    _ = noteEvidence(.receiverChanged)
                    return
                }
                if boot == .locked {
                    if ticket.interrupted == nil {
                        ticket.interrupted = Date()
                        _ = updateTask(ticket)
                    }
                    evidence = .locked
                    checkedAt = Date()
                    if ticket.unlockRequestedAt == nil || ticket.receipt == Outcome.refused.rawValue {
                        note = "停在文件保险箱界面，请输入开机密码"
                        return
                    }
                    // 刚提交过解锁，可能系统正在解密过渡，继续稍等
                    continue
                }

                // SSH 已通且不是锁盘（42462 尚未启动）：即便中途切后台漏抓了断线，也立即回显「已开机」。
                if ticket.interrupted == nil {
                    ticket.interrupted = Date()
                    _ = updateTask(ticket)
                }
                evidence = .unknown
                checkedAt = Date()
                if desktopEndpoint == nil {
                    let ready = await services.screen(target.endpoint)
                    guard current(token) else { return }
                    if ready {
                        desktopEndpoint = target.endpoint
                        desktopChecked = Date()
                        if ticket.returned == nil {
                            ticket.returned = Date()
                            _ = updateTask(ticket)
                        }
                        note = "Mac 已开机，可使用远程桌面或 UU 远程登录"
                    } else {
                        note = "Mac 已开机，可使用 UU 远程登录"
                    }
                }
                continue
            }

            if check != .unavailable {
                _ = accept(check, initialDevice)
                return
            }

            // 主地址不可达：确认已断开
            evidence = .down
            checkedAt = Date()
            if ticket.interrupted == nil {
                ticket.interrupted = Date()
                _ = updateTask(ticket)
            }

            // 2. 同一 Wi-Fi 旁路自动探测（无需用户切换设置，只要连着同一 Wi-Fi 自动接管解锁和桌面登录）
            if let wifiIP = ticket.wifiHost ?? target.wifiRecovery?.host,
                services.onWiFi(wifiIP), let local = target.localTarget(wifiIP)
            {
                let localCheck = await services.verify(local)
                guard current(token) else { return }
                if localCheck == .mismatch {
                    _ = accept(.mismatch, initialDevice)
                    return
                }
                if localCheck == .verified {
                    let localBoot = await services.evidence(local)
                    guard current(token) else { return }
                    if localBoot == .changed {
                        _ = accept(.mismatch, initialDevice)
                        return
                    }
                    if localBoot == .locked {
                        if ticket.wifiHost != wifiIP {
                            ticket.wifiHost = wifiIP
                            _ = updateTask(ticket)
                        }
                        evidence = .locked
                        checkedAt = Date()
                        if ticket.unlockRequestedAt == nil || ticket.receipt == Outcome.refused.rawValue {
                            note = "已通过局域网检测到文件保险箱，请输入开机密码"
                            return
                        }
                        continue
                    }
                    if localBoot != .down {
                        evidence = .unknown
                        checkedAt = Date()
                        if desktopEndpoint != wifiIP {
                            let ready = await services.wifiScreen(wifiIP)
                            guard current(token) else { return }
                            if ready {
                                desktopEndpoint = wifiIP
                                desktopChecked = Date()
                                if ticket.wifiHost != wifiIP || ticket.returned == nil {
                                    ticket.wifiHost = wifiIP
                                    ticket.returned = ticket.returned ?? Date()
                                    _ = updateTask(ticket)
                                }
                                note = "Mac 已开机，可使用远程桌面或 UU 远程登录"
                            } else {
                                note = "Mac 已开机，可使用 UU 远程登录"
                            }
                        }
                    }
                }
            }
        }

        // 达到最大等待时间：不判失败、不锁死设备，给大白话提示并允许随时点「刷新」
        if ticket.interrupted == nil {
            note = "未检测到关机，请检查 Mac 是否有弹窗或取消了重启"
        } else if desktopEndpoint != nil || evidence == .unknown {
            note = "Mac 已开机，可使用远程桌面或 UU 远程登录"
        } else {
            note = "等待超时，Mac 可能仍在开机或尚未联网"
        }
    }

    // MARK: - 双向连接测试（可选工具，自动静默缓存局域网恢复地址）

    func testConnection(expected: Device) {
        guard canTestConnection, let d = library.current, d == expected else { return }
        let token = UUID()
        request = token
        snapshot = d
        resetInput = UUID()
        outcome = nil
        restartError = nil
        testFailure = nil
        testingConnection = true
        stage = .checking
        note = "正在连接 Mac（测试不会重启）…"
        worker = Task { [d] in
            defer {
                if token == request {
                    testingConnection = false
                    if testFailure != nil { note = "" }
                    stage = .idle
                    throttle()
                }
            }
            guard current(token) else { return }
            let origin = await checkPresence(d, token)
            guard current(token) else { return }
            guard let origin, let target = snapshot, permission == .allowed else {
                testFailure = permission == .denied ? "配对已被移除，请重新扫码。"
                    : (note.isEmpty ? "暂时连不到 Mac，请确认网络和归航已打开。" : note)
                return
            }
            stage = .authorizing
            note = "请验证身份以测试连接"
            do {
                var key = try await services.receiverApproval(target, .test)
                defer { key.resetBytes(in: 0..<key.count) }
                guard current(token) else { return }
                services.invalidate()
                guard key.count == 32 else {
                    testFailure = AccessFailure.invalid.restartReason
                    return
                }
                stage = .checking
                note = "正在等待 Mac 回执…"
                let (result, addresses) = await services.testConnection(target, key, origin)
                guard current(token) else { return }
                switch result {
                case .accepted:
                    var verified = target
                    // 顺手静默记录同一 Wi-Fi 下验证通过的局域网 IP，供重启锁盘时自动无缝切换。
                    for ip in addresses where services.onWiFi(ip) {
                        guard let local = target.localTarget(ip) else { continue }
                        let check = await services.verify(local)
                        guard current(token) else { return }
                        if check == .verified {
                            verified.wifiRecovery = WiFiRecovery(host: ip, completedAt: Date())
                            break
                        }
                    }
                    verified.connectionTestedAt = Date()
                    record(verified)
                    evidence = .system
                    checkedAt = Date()
                    permission = .allowed
                    note = "连接测试通过"
                case .changed:
                    _ = noteEvidence(.receiverChanged)
                    testFailure = "Mac 接收端身份已变化，请重新扫码配对。"
                case .offline, .uncertain:
                    evidence = .down
                    checkedAt = Date()
                    testFailure = "未收到 Mac 回执，请检查网络并确认 Mac 上的归航正在运行。"
                case .denied:
                    checkedAt = nil
                    evidence = nil
                    testFailure = "Mac 未接受测试，请在 Mac 检查可信设备列表。"
                }
            } catch {
                guard current(token) else { return }
                services.invalidate()
                testFailure = ((error as? AccessFailure) ?? .denied).restartReason
            }
        }
    }

    // MARK: - 文件保险箱磁盘解锁（支持主地址与同一 Wi-Fi 局域网自动无缝切换）

    func begin(
        quick: Bool, save: Bool = false, review: Bool = false,
        input: @escaping () -> String = { "" }
    ) {
        guard
            review || (!coolingDown && canUnlock && outcome != .uncertain && outcome != .unlocked && outcome != .normal),
            stage == .idle,
            let d = library.current, d.valid,
            (d.identityBlocked == true) == review,
            !quick || (d.saved && !manualOnly)
        else { return }

        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        outcome = nil
        evidence = nil
        checkedAt = nil
        note = ""
        monitor.stop(clear: true)
        stage = .checking

        worker = Task {
            guard current(token) else { return }

            // 1. 身份指纹复核入口
            if review {
                let result = await services.verify(d)
                guard current(token), accept(result, d, review: true) else { return }
                stage = .idle
                note = "主机指纹核对通过，现在可以继续操作了。"
                return
            }

            // 2. 自动决定解锁走主地址还是同一 Wi-Fi 局域网地址
            var unlockTarget = d
            var useLocal = false
            if let wifiIP = pending?.wifiHost ?? d.wifiRecovery?.host,
                services.onWiFi(wifiIP), let local = d.localTarget(wifiIP)
            {
                let mainCheck = await services.verify(d)
                guard current(token) else { return }
                if mainCheck == .mismatch {
                    _ = accept(.mismatch, d)
                    return
                }
                if mainCheck == .unavailable {
                    let localCheck = await services.verify(local)
                    guard current(token) else { return }
                    if localCheck == .verified {
                        unlockTarget = local
                        useLocal = true
                    } else if localCheck == .mismatch {
                        _ = accept(.mismatch, d)
                        return
                    }
                } else if !accept(mainCheck, d) {
                    return
                }
            } else {
                let result = await services.verify(d)
                guard current(token) else { return }
                if result == .unavailable {
                    evidence = .down
                    checkedAt = Date()
                    resetInput = UUID()
                    stage = .needsNetwork
                    note = "暂时连不到 Mac，请确认已连上家庭 Wi-Fi 或 Tailscale。"
                    if d.automaticPreparation { prepare(automatic: true) }
                    return
                }
                guard accept(result, d) else { return }
            }

            // 3. 检查当前启动阶段（如果系统已经在线运行，跳过不必要的密码提交）
            let boot = await services.evidence(unlockTarget)
            guard current(token), noteEvidence(boot) else { return }
            if boot == .system {
                stage = .idle
                resetInput = UUID()
                note = "Mac 已经在正常运行中，不需要解锁磁盘。"
                return
            }

            await authenticate(
                token, d, quick: quick, save: save && !d.saved && !quick,
                input: input, local: useLocal ? unlockTarget : nil
            )
        }
    }

    private func authenticate(
        _ token: UUID, _ d: Device, quick: Bool,
        save: Bool, input: () -> String, local: Device? = nil
    ) async {
        stage = .authorizing
        var resumeRestartTracking = false
        defer {
            if token == request {
                services.invalidate()
                resetInput = UUID()
                stage = .idle
                if resumeRestartTracking, !paused, let currentDevice = library.current,
                    let ticket = pending, ticket.action == .restart
                {
                    let nextToken = UUID()
                    request = nextToken
                    snapshot = currentDevice
                    stage = .recovering
                    worker = Task {
                        await trackRestart(nextToken, currentDevice, initial: ticket)
                    }
                }
            }
        }
        do {
            let once = try await services.authorize(local ?? d, quick, save, input)
            guard current(token) else { return }
            services.invalidate()
            resetInput = UUID()
            guard !once.isEmpty, !once.utf8.contains(0), once.utf8.count <= 1024 else {
                throw AccessFailure.invalid
            }

            let previous = pending
            var next: RecoveryRecord
            if var restartTicket = previous, restartTicket.action == .restart {
                restartTicket.unlockRequestedAt = Date()
                if let local { restartTicket.wifiHost = local.host }
                next = restartTicket
            } else {
                next = RecoveryRecord(action: .unlock, started: Date(), route: RoutePlanner.select(d))
                next.origin = previous?.origin
                next.restartAt = previous?.started
                next.restartRoute = previous?.route
            }
            guard updateTask(next) else { return }

            stage = .sending
            note = "正在提交开机密码…"
            let result = await services.submit(local ?? d, once)
            guard current(token), var updated = snapshot else { return }
            outcome = result
            note = ""
            throttle()

            if [.normal, .unlocked, .uncertain].contains(result) {
                var ticket = pending
                ticket?.receipt = result.rawValue
                guard updateTask(ticket) else { return }
                evidence = nil
                checkedAt = nil
                if ticket?.action == .restart { resumeRestartTracking = true }
            } else {
                // 密码错误或网络抖动：恢复之前的重启进度，允许用户修正密码重试
                if var restartTicket = previous, restartTicket.action == .restart {
                    restartTicket.unlockRequestedAt = nil
                    restartTicket.receipt = result.rawValue
                    _ = updateTask(restartTicket)
                } else {
                    _ = updateTask(previous)
                }
            }

            if result == .wrongKey {
                updated.identityBlocked = true
                updated.wifiRecovery = nil
                updated.connectionTestedAt = nil
                record(updated)
            }
            if result == .refused && quick { needsManual.insert(d.id) }
            if paused {
                note = "请查看解锁结果并刷新状态。"
                return
            }
            if save && (result == .unlocked || result == .normal) {
                stage = .saving
                let saved = await services.enroll(updated, once)
                guard current(token) else { return }
                if saved {
                    updated.saved = true
                    needsManual.remove(d.id)
                    note = "密码已保存到本机钥匙串，下次可直接刷脸解锁。"
                    record(updated)
                } else {
                    note = "未能保存到钥匙串，下次仍需手动输入。"
                }
            }
            if !paused && !resumeRestartTracking && [.unlocked, .normal, .uncertain].contains(result) {
                monitor.start(updated, repeating: true)
            }
        } catch {
            guard current(token) else { return }
            throttle()
            note = ((error as? AccessFailure) ?? .denied).message
        }
    }

    // MARK: - 网络准备快捷指令

    func prepare(automatic: Bool = false) {
        guard stage == .needsNetwork, let d = snapshot, d == library.current else { return }
        stage = .waiting
        away = false
        resetInput = UUID()
        automaticDeadline = nil
        let token = request
        let route = RoutePlanner.select(d)
        note = route == .home ? "请连接 Mac 所在的 Wi-Fi 后点复查。" : "请打开 \(route.title)，返回后自动复查。"
        guard automatic && route == .tail && d.useShortcut == true else { return }
        automaticDeadline = .now.advanced(by: .seconds(10))
        timer = Task {
            try? await Task.sleep(for: .seconds(10))
            guard current(token), stage == .waiting else { return }
            note = "自动连接超时，请手动打开 Tailscale 后点复查。"
        }
        worker = Task {
            guard current(token), stage == .waiting else { return }
            let opened = await services.openShortcut(.tail)
            guard current(token), stage == .waiting, !opened else { return }
            timer?.cancel()
            automaticDeadline = nil
            note = "无法打开快捷指令，请手动连接 Tailscale 后返回复查。"
        }
    }

    func recheck(manual: Bool = false) {
        guard stage == .waiting, let d = snapshot, d == library.current else { return }
        away = false
        timer?.cancel()
        if !manual, let deadline = automaticDeadline, .now >= deadline {
            note = "自动连接超时，请手动确认网络后点复查。"
            return
        }
        let token = request
        stage = .checking
        note = "正在重新连接 Mac…"
        worker = Task {
            guard current(token) else { return }
            let check = await services.verify(d)
            guard current(token) else { return }
            guard accept(check, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            stage = .idle
            note = "网络已连通！"
        }
    }

    // MARK: - 内部通用检查

    private func followStandalone(_ token: UUID, _ d: Device, wait: Bool) async {
        let limit = wait ? 30 : 1
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        for i in 1...limit {
            if i > 1 { await services.rest() }
            guard current(token) else { return }
            if ContinuousClock.now >= deadline { break }
            note = wait ? "等待 Mac 上线…" : "正在检查状态…"
            let verified = await services.verify(d)
            guard current(token) else { return }
            if verified == .unavailable {
                evidence = .down
                checkedAt = Date()
                if wait { continue }
                stage = .needsNetwork
                note = "暂时连不到 Mac，请确认已连上 Wi-Fi 或 Tailscale。"
                if d.automaticPreparation { prepare(automatic: true) }
                return
            }
            guard accept(verified, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            if boot == .system && d.hasReceiver {
                let grant = await services.permission(d)
                guard current(token) else { return }
                permission = grant
                if grant == .changed {
                    _ = noteEvidence(.receiverChanged)
                    return
                }
            }
            if boot != .locked && d.watch {
                let ready = await services.screen(d.endpoint)
                guard current(token) else { return }
                if ready {
                    desktopEndpoint = d.endpoint
                    desktopChecked = Date()
                }
            }
            stage = .idle
            switch boot {
            case .locked:
                note = "Mac 正在等待输入开机密码（文件保险箱）。"
            case .system:
                note = "Mac 在线，归航已就绪。"
            default:
                note = desktopEndpoint != nil ? "Mac 已开机，可打开远程桌面登录。" : "Mac 已联网，归航尚未启动。"
            }
            return
        }
        stage = .idle
        note = "等待超时，请稍后再点检查。"
    }

    private func checkPresence(_ d: Device, _ token: UUID) async -> Data? {
        var target = d
        var check = await services.verify(d)
        guard current(token) else { return nil }
        if check == .unavailable, let name = d.recoveryName {
            note = "正在通过 Tailscale 查找这台 Mac…"
            if let ip = await services.resolve(name), current(token), Route.isDirectIP(ip), ip != d.host {
                target.host = ip
                target.connectionTestedAt = nil
                target.wifiRecovery = nil
                if target.valid { check = await services.verify(target) }
            }
        }
        guard current(token) else { return nil }
        guard check == .verified else {
            if target.host != d.host && check == .mismatch {
                stage = .idle
                evidence = .down
                note = "新地址的指纹不匹配，已保留原地址。"
            } else {
                _ = accept(check, d)
                if check == .unavailable {
                    evidence = .down
                    note = "暂时连不到 Mac，请确认 Mac 已开机且网络已通。"
                }
            }
            checkedAt = Date()
            throttle()
            return nil
        }

        if target.hasReceiver { note = "已连上 Mac，正在确认接收状态…" }
        let marker = target.hasReceiver ? await services.bootMarker(target) : nil
        guard current(token) else { return nil }
        let grant = target.hasReceiver ? await services.permission(target) : .unknown
        guard current(token) else { return nil }

        stage = .idle
        checkedAt = Date()
        let isOnline = marker?.count == 32

        if target.host != d.host {
            guard isOnline, grant == .allowed else {
                evidence = .down
                note = "新地址未通过验证，已保留原地址。"
                throttle()
                return nil
            }
            var next = library
            next.put(target)
            guard services.persist(next) else {
                note = "无法保存新地址，已保留原地址。"
                return nil
            }
            library = next
            snapshot = target
            note = "已自动更新 Mac 的 Tailscale 地址为 " + target.host
            resetDesktop()
            resetInput = UUID()
        } else {
            note = isOnline ? "" : (d.hasReceiver
                ? "Mac 已开机，但归航还没打开。请登录桌面或打开 Mac 上的归航。"
                : "Mac 在线（尚未配对远程重启）。")
        }

        permission = grant
        if grant == .changed {
            _ = noteEvidence(.receiverChanged)
            return nil
        }
        evidence = isOnline ? .system : .unknown
        return isOnline ? marker : nil
    }

    private func accept(_ result: Verification, _ device: Device, review: Bool = false) -> Bool {
        var d = device
        switch result {
        case .verified:
            if review {
                d.identityBlocked = false
                evidence = nil
                checkedAt = nil
            }
            d.lastVerifiedRoute = RoutePlanner.select(d)
            d.verifiedAt = Date()
            record(d)
            return true
        case .mismatch:
            resetDesktop()
            d.identityBlocked = true
            d.wifiRecovery = nil
            d.connectionTestedAt = nil
            record(d)
            outcome = .wrongKey
        case .unavailable: note = "暂时连不到 Mac，请检查网络或 Tailscale 是否已连接。"
        case .invalid: outcome = .invalid
        case .incompatible: note = "无法建立安全连接，请检查 Mac 远程登录设置。"
        case .offline: note = "手机当前没有网络，请联网后再试。"
        case .denied: note = "请在 iPhone 设置中允许归航访问「本地网络」。"
        case .cancelled: note = "检查已取消。"
        }
        resetInput = UUID()
        stage = .idle
        return false
    }

    private func noteEvidence(_ boot: BootEvidence) -> Bool {
        evidence = boot
        checkedAt = Date()
        switch boot {
        case .changed:
            if let d = library.current { _ = accept(.mismatch, d) }
            return false
        case .down, .receiverChanged:
            resetDesktop()
            if boot == .receiverChanged, var d = library.current {
                d.wifiRecovery = nil
                d.connectionTestedAt = nil
                record(d)
            }
            stage = .idle
            note = boot.title
            resetInput = UUID()
            return false
        default: return true
        }
    }

    private func stopRestart(_ reason: String) {
        stage = .idle
        restartInProgress = false
        throttle()
        restartError = reason
        note = reason
    }

    private func record(_ d: Device) {
        library.put(d)
        snapshot = d
        if !services.persist(library) { note = "保存设备状态失败，请检查存储空间。" }
    }

    private func updateTask(_ next: RecoveryRecord?) -> Bool {
        guard let id = library.current?.id, journal.put(id, next) else {
            note = "无法保存进度记录，已停止新操作。"
            return false
        }
        pending = next
        return true
    }

    private func resetDesktop() {
        desktopEndpoint = nil
        desktopChecked = nil
    }

    private func current(_ token: UUID) -> Bool {
        token == request && snapshot != nil && snapshot == library.current && !Task.isCancelled
    }

    private func throttle() {
        cooldown?.cancel()
        coolingDown = true
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.coolingDown = false
        }
    }
}
