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
        case .missing: return "找不到本机配对密钥，请在设备设置中重新生成并配对。"
        case .invalid: return "本机密钥与已授权公钥不一致，请重新配对。"
        case .denied: return "身份验证或配对密钥读取失败，请检查生物识别与钥匙串权限。"
        case .cancelled: return "身份验证已中断，确认期间请保持归航在前台。"
        case .unavailable: return "生物识别或钥匙串暂不可用，请先解锁设备。"
        }
    }
    var message: String {
        switch self {
        case .cancelled: return "身份确认已取消，未提交密码。"
        case .unavailable: return "本机生物识别不可用。请检查设置或改用手动输入。"
        case .missing: return "快捷记录不存在或已失效。请移除本机记录，再用手动输入重新保存。"
        case .denied: return "身份验证或钥匙串访问失败，未提交密码。"
        case .invalid: return "请重新填写 Mac 账户密码。"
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

// No credential is stored in the coordinator or retained across network preparation.
@MainActor @Observable final class ConnectionCoordinator {
    enum Stage: Equatable {
        /// 当前无操作，可发起新的状态检查。
        case idle
        /// 正在核验主机身份、接收端或启动状态。
        case checking
        /// 所选线路暂时不可达，需要用户准备网络。
        case needsNetwork
        /// 等待用户连接网络后返回。
        case waiting
        /// 正在进行本机身份确认，尚未发送。
        case authorizing
        /// 已开始提交解锁请求，不允许重发。
        case sending
        /// 正在保存本机快捷解锁记录。
        case saving
        /// 重启请求正在发送，等待接收端回执。
        case restarting
        /// 原连接尚未断开，等待用户在 Mac 上操作或等待已下发的请求执行。
        case awaitingRestart
        /// 等待目标重新上线和桌面恢复。
        case recovering
    }
    private(set) var stage: Stage = .idle
    private(set) var refreshingPresence = false
    private(set) var deviceChecks: [UUID: DeviceCheck] = [:]
    private(set) var checkingDevices = Set<UUID>()
    private var listGeneration = UUID()
    private var listLastRefresh: Date?
    var canSwitchDevice: Bool { stage == .idle || stage == .needsNetwork || refreshingPresence }

    func hasPending(_ d: Device) -> Bool { journal.get(d.id) != nil }

    @discardableResult func selectDevice(_ d: Device) -> Bool {
        guard canSwitchDevice, library.devices.contains(d) else { return false }
        if library.current?.id == d.id { return true }
        var next = library
        next.selected = d.id
        return replace(next)
    }

    func lastCheck(_ d: Device) -> DeviceCheck? {
        if library.current == d, let checkedAt, let evidence,
            checkedAt >= (deviceChecks[d.id]?.date ?? .distantPast) {
            return DeviceCheck(device: d, evidence: evidence, permission: permission, date: checkedAt)
        }
        guard let result = deviceChecks[d.id], result.device.samePlan(d),
            result.device.controllerKey == d.controllerKey else { return nil }
        return result
    }

    /// 列表只读检查不向当前设备的操作流程写入任何授权或启动凭据。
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
        // 分批执行，避免大量离线设备同时占满连接。
        for start in stride(from: 0, to: targets.count, by: 3) {
            guard listGeneration == generation, !Task.isCancelled, canSwitchDevice else { return }
            await withTaskGroup(of: Void.self) { group in
                for d in targets[start..<min(start + 3, targets.count)] {
                    group.addTask {
                        await self.checkListDevice(d, generation: generation)
                    }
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

    private(set) var library: LibraryState
    private(set) var outcome: Outcome?
    private(set) var note = ""
    // 独立保留未发送原因，在线状态刷新不能覆盖本次操作结果。
    private(set) var restartError: String?
    private(set) var testingConnection = false
    private(set) var testFailure: String?
    private var restartInProgress = false
    func dismissRestartError() { restartError = nil }

    private func stopRestart(_ reason: String) {
        stage = .idle
        restartInProgress = false
        throttle()
        restartError = reason
        note = reason
    }
    private(set) var resetInput = UUID()
    let monitor: StartupMonitor
    private let services: ConnectionServices
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    private var request = UUID()
    private var away = false
    private var paused = false
    private var resumeCheck: UUID?
    private var automaticDeadline: ContinuousClock.Instant?
    private var snapshot: Device?
    private(set) var evidence: BootEvidence?
    @ObservationIgnored private var expiry: Task<Void, Never>?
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
    // 状态只对当前设备、线路和当前一次检查有效。即使界面定时刷新延迟，提交时也重新判断。
    func online(at now: Date = Date()) -> Bool {
        guard evidence == .system, let checkedAt, !statusExpired else { return false }
        return (0..<30).contains(now.timeIntervalSince(checkedAt))
    }

    private(set) var coolingDown = false
    @ObservationIgnored private var cooldown: Task<Void, Never>?
    private func throttle() {
        cooldown?.cancel()
        coolingDown = true
        cooldown = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.coolingDown = false
        }
    }

    private(set) var pending: RecoveryRecord?
    private(set) var trialReturn: Date?
    private var originalBoot: Data?
    private(set) var confirmedBoot: Data?
    private(set) var transitionSeen = false
    private(set) var desktopEndpoint: String?
    private(set) var desktopChecked: Date?
    private func resetDesktop() {
        desktopEndpoint = nil
        desktopChecked = nil
    }
    func mayOpen(_ d: Device, now: Date = Date()) -> Bool {
        guard d == library.current, !busy, d.identityBlocked != true, desktopEndpoint == (pending?.wifiHost ?? d.endpoint),
            let t = desktopChecked, now >= t, now.timeIntervalSince(t) < 90
        else { return false }
        if let host = pending?.wifiHost { return services.onWiFi(host) && host == d.wifiRecovery?.host }
        return true
    }
    func mayRegister(_ d: Device, now: Date = Date()) -> Bool {
        guard d == library.current, stage == .idle, evidence == .system,
            d.identityBlocked != true, d.hasReceiver, d.recovery != .untested
        else { return false }
        if let pending {
            if let ip = pending.wifiHost {
                guard pending.isWiFi, pending.acknowledged, pending.interrupted != nil, pending.assisted != true,
                    pending.unlockRequestedAt != nil, pending.receipt == Outcome.unlocked.rawValue,
                    pending.route == RoutePlanner.select(d),
                    pending.rehearsalFailure == nil, pending.restartVerifiedAt != nil, pending.returned != nil,
                    pending.origin == originalBoot, pending.returned == trialReturn, d.wifiRecovery?.host == ip,
                    d.directTailscale, d.recovery == .managed, !d.needsConnectionTest, mayOpen(d, now: now),
                    permission == .allowed, online(at: now) else { return false }
            } else {
                guard pending.isRehearsal, pending.acknowledged, pending.rehearsalFailure == nil, pending.assisted != true,
                    pending.interrupted != nil, pending.returned == trialReturn, pending.origin == originalBoot,
                    pending.route == RoutePlanner.select(d), permission == .allowed, online(at: now),
                    !d.needsConnectionTest, d.recovery == .managed else { return false }
            }
        }
        if d.recovery != .managed { return true }
        guard let confirmedBoot, confirmedBoot.count == 32, let originalBoot,
            confirmedBoot != originalBoot,
            let t = trialReturn, now >= t, now.timeIntervalSince(t) < 1200, d.watch
        else { return false }
        return true
    }

    /// 用户确认已从相应网络登录桌面后再登记。Wi-Fi 恢复不能产生外网授权。
    func registerDrill(_ d: Device) {
        guard mayRegister(d) else {
            note = "登记条件已变化，请重新核实 Mac 状态。"
            return
        }
        var verified = d
        verified.lastAssistedRestart = nil
        if pending?.isWiFi == true {
            verified.wifiRecovery?.completedAt = Date()
            var next = library
            next.put(verified)
            guard services.persist(next) else { note = "未能保存局域网演练结果，请重试。"; return }
            guard updateTask(nil) else { return }
            library = next
            originalBoot = nil
            confirmedBoot = nil
            trialReturn = nil
            transitionSeen = false
            outcome = nil
            resetDesktop()
            note = "已确认手机恢复桌面。可在同一 Wi-Fi 下重启，外网权限保持不变。"
            return
        }
        verified.registeredBoot = d.recovery == .managed ? confirmedBoot : nil
        verified.observedReturn = d.recovery == .managed ? trialReturn : nil
        verified.drillAt = Date()
        verified.drillRoute = RoutePlanner.select(d)
        var next = library
        next.put(verified)
        guard services.persist(next) else {
            note = "演练结果保存失败，请重试。"
            return
        }
        if pending != nil && !updateTask(nil) { return }
        library = next
        originalBoot = nil
        trialReturn = nil
        confirmedBoot = nil
        note = "已登记恢复演练。每次远程重启仍需单独确认。"
    }
    private let journal: RecoveryJournal
    func wifiReachable(_ d: Device) -> Bool {
        guard let host = d.wifiRecovery?.host else { return false }
        return services.onWiFi(host)
    }
    var canRestart: Bool {
        guard let d = library.current else { return false }
        return stage == .idle && d.valid && d.hasReceiver && pending == nil
            && (d.readyForRestart || (d.wifiReady && wifiReachable(d)))
            && journal.readable
            && online() && permission == .allowed && !coolingDown
            && d.identityBlocked != true
    }
    var canTestConnection: Bool {
        guard let d = library.current, let key = d.controllerKey, ReceiverTrust.validKey(key) else { return false }
        return stage == .idle && d.valid && d.hasReceiver && pending == nil && !coolingDown
            && d.identityBlocked != true && evidence != .receiverChanged && online() && permission == .allowed
    }
    /// 只供用户在现场确认后的首次直连演练使用，日常重启仍单独判断。
    var canStartRehearsal: Bool {
        guard let d = library.current else { return false }
        return d.directTailscale && d.recovery == .managed && !d.rehearsed && d.watch
            && !d.wifiReady && (d.wifiRecovery == nil || wifiReachable(d))
            && !d.needsConnectionTest && journal.readable && canTestConnection
    }
    var canUnlock: Bool {
        if let ticket = pending, let ip = ticket.wifiHost {
            return ticket.assisted != true && ticket.unlockRequestedAt == nil && ticket.interrupted != nil
                && evidence == .locked && journal.readable && services.onWiFi(ip) && ip == library.current?.wifiRecovery?.host
        }
        return pending?.action != .unlock && pending?.isRehearsal != true && journal.readable && evidence != .receiverChanged
    }
    private var needsManual = Set<UUID>()
    var manualOnly: Bool { library.current.map { needsManual.contains($0.id) } ?? false }
    var busy: Bool { stage != .idle && stage != .needsNetwork }
    var committed: Bool { stage == .sending || stage == .saving || stage == .restarting }

    init(library: LibraryState, services: ConnectionServices, journal storage: RecoveryJournal? = nil) {
        let journal = storage ?? RecoveryJournal()
        self.journal = journal
        pending = library.current.flatMap { journal.get($0.id) }
        self.library = library
        self.services = services
        monitor = StartupMonitor(screen: services.screen)
        if !journal.readable { note = "恢复记录无法读取。请先核实上次操作，暂时只允许检查。" }
    }

    @discardableResult func replace(_ proposed: LibraryState) -> Bool {
        guard !committed else { return false }
        var next = proposed
        for index in next.devices.indices {
            let device = next.devices[index]
            if let old = library.devices.first(where: { $0.id == device.id }),
                !old.samePlan(device) || old.controllerKey != device.controllerKey {
                next.devices[index].wifiRecovery = nil
            }
        }
        for old in library.devices where journal.get(old.id) != nil {
            guard let changed = next.devices.first(where: { $0.id == old.id }),
                old.pin == changed.pin, old.user == changed.user, old.host == changed.host,
                old.receiverKey == changed.receiverKey,
                old.recovery == changed.recovery, old.controllerKey == changed.controllerKey,
                journal.get(old.id)?.isWiFi != true || (old.samePlan(changed) && old.wifiRecovery == changed.wifiRecovery)
            else {
                note = "请先核实并结束未决操作。"
                return false
            }
        }
        if let d = library.current, let result = lastCheck(d) { deviceChecks[d.id] = result }
        cancel()
        guard services.persist(next) else {
            note = "写入失败，已保留原设备档案。"
            return false
        }
        library = next
        restartError = nil
        testFailure = nil
        deviceChecks = deviceChecks.filter { id, result in
            next.devices.contains { $0.id == id && $0.samePlan(result.device) && $0.controllerKey == result.device.controllerKey }
        }
        cooldown?.cancel()
        coolingDown = false
        originalBoot = nil
        confirmedBoot = nil
        trialReturn = nil
        transitionSeen = false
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
    private func record(_ d: Device) {
        library.put(d)
        snapshot = d
        if !services.persist(library) { note = "设备状态仅在本次运行中有效，请检查存储。" }
    }
    /// 可信列表已明确拒绝本机，或接收端身份改变时，重新授权也必须重新实测。
    private func invalidateWiFiProof(_ grant: PairingState) {
        guard grant == .denied || grant == .changed, var d = library.current, d.wifiRecovery != nil else { return }
        d.wifiRecovery = nil
        d.connectionTestedAt = nil
        resetDesktop()
        record(d)
    }
    func cancel() {
        refreshingPresence = false
        listGeneration = UUID()
        checkingDevices.removeAll()
        listLastRefresh = nil
        resetInput = UUID()
        monitor.stop()
        guard !committed else {
            paused = true
            note = "本次请求已经交给连接模块，无法撤回。请等待结果，不会重发。"
            return
        }
        resumeCheck = nil
        if testingConnection {
            testingConnection = false
            testFailure = "连接测试已中断，未请求重启。请保持归航在前台再试。"
        }
        let tracking = stage == .recovering || stage == .awaitingRestart
        request = UUID()
        worker?.cancel()
        timer?.cancel()
        services.invalidate()
        snapshot = nil
        stage = .idle
        note = tracking ? "已暂停检查，保留上次任务。" : "已取消本次操作。"
        if restartInProgress {
            restartInProgress = false
            restartError = "操作已中断，未发送重启请求。请保持归航在前台。"
        }
    }
    func leftApp() {
        resetInput = UUID()
        monitor.stop()
        if stage == .waiting {
            away = true
            return
        }
        if stage == .recovering || (stage == .awaitingRestart && pending != nil) {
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
            inspect(wait: true)
        }
    }
    private func current(_ token: UUID) -> Bool {
        token == request && snapshot != nil && snapshot == library.current && !Task.isCancelled
    }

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
            if !review, let host = pending?.wifiHost {
                guard let local = d.localTarget(host), await confirmLocalLock(local, token) else { return }
                await authenticate(token, d, quick: quick, save: save && !d.saved && !quick, input: input, local: local)
                return
            }
            let result = await services.verify(d)
            guard current(token) else { return }
            if result == .unavailable && !review {
                evidence = .down
                checkedAt = Date()
                resetInput = UUID()
                stage = .needsNetwork
                note = "暂时连不到 Mac。请检查中转、路由和目标网络。"
                if d.automaticPreparation { prepare(automatic: true) }
                return
            }
            guard accept(result, d, review: review) else { return }
            if review {
                stage = .idle
                note = "指纹复核通过。请重新发起解锁。"
                return
            }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            if d.recovery == .managed && boot == .unknown {
                stage = .idle
                resetInput = UUID()
                note = "单机模式未发现锁定提示，不发送密码。请检查登录窗口。"
                return
            }
            if boot == .system {
                stage = .idle
                resetInput = UUID()
                note = "系统已经运行，跳过解锁。请检查桌面。"
                return
            }
            if pending?.action == .restart && boot != .locked {
                stage = .idle
                resetInput = UUID()
                note = "重启尚未确认。请先核实系统状态。"
                return
            }
            await authenticate(token, d, quick: quick, save: save && !d.saved && !quick, input: input)
        }
    }
    private func accept(_ result: Verification, _ device: Device, review: Bool = false) -> Bool {
        var d = device
        switch result {
        case .verified:
            if review {
                d.identityBlocked = false
                d.wifiRecovery = nil
                d.connectionTestedAt = nil
                d.drillAt = nil
                d.drillRoute = nil
                evidence = nil
                checkedAt = nil
            }
            d.lastVerifiedRoute = RoutePlanner.select(d)
            d.verifiedAt = Date()
            record(d)
            return true
        case .mismatch:
            trialReturn = nil
            resetDesktop()
            d.identityBlocked = true
            d.wifiRecovery = nil
            d.connectionTestedAt = nil
            d.drillAt = nil
            d.drillRoute = nil
            record(d)
            outcome = .wrongKey
        case .unavailable: note = "仍未连通。请检查中转、路由和目标网络，或手动选择其他线路。"
        case .invalid: outcome = .invalid
        case .incompatible: note = "无法协商安全连接，请在 Mac 上核对 ED25519 主机密钥和系统版本。"
        case .offline: note = "当前设备没有可用网络。请联网后重试。"
        case .denied: note = "请在系统隐私设置中允许归航访问本地网络。"
        case .cancelled: note = "检查已停止。"
        }
        resetInput = UUID()
        stage = .idle
        return false
    }

    // Returning from an external app may only check the same host once.
    func prepare(automatic: Bool = false) {
        guard stage == .needsNetwork, let d = snapshot, d == library.current else { return }
        stage = .waiting
        away = false
        resetInput = UUID()
        automaticDeadline = nil
        let token = request
        let route = RoutePlanner.select(d)
        note = route == .home ? "确认已连接目标网络后复查。" : "请连接 \(route.title)，返回后仅复查这台 Mac。"
        guard automatic && route == .tail && d.useShortcut == true else { return }
        automaticDeadline = .now.advanced(by: .seconds(10))
        timer = Task {
            try? await Task.sleep(for: .seconds(10))
            guard current(token), stage == .waiting else { return }
            note = "自动准备已超时，请手动连接 Tailscale 后点复查。"
        }
        worker = Task {
            guard current(token), stage == .waiting else { return }
            let opened = await services.openShortcut(.tail)
            guard current(token), stage == .waiting, !opened else { return }
            timer?.cancel()
            automaticDeadline = nil
            note = "无法启动快捷指令。请手动连接 Tailscale，返回后复查。"
        }
    }
    func recheck(manual: Bool = false) {
        guard stage == .waiting, let d = snapshot, d == library.current else { return }
        away = false
        timer?.cancel()
        if !manual, let deadline = automaticDeadline, .now >= deadline {
            note = "自动准备已超时。请确认网络后手动复查。"
            return
        }
        let token = request
        stage = .checking
        note = ""
        worker = Task {
            guard current(token) else { return }
            let check = await services.verify(d)
            guard current(token) else { return }
            guard accept(check, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            stage = .idle
            note = "网络复查已完成。没有发起重启或提交密码。"
        }
    }

    private func authenticate(
        _ token: UUID, _ d: Device, quick: Bool,
        save: Bool, input: () -> String, local: Device? = nil
    ) async {
        stage = .authorizing
        var resumeLocal = false
        defer {
            if token == request {
                services.invalidate()
                resetInput = UUID()
                stage = .idle
                if resumeLocal, !paused, let current = library.current, let ticket = pending {
                    resumeWiFi(current, ticket, wait: true)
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
            var next = RecoveryRecord(action: .unlock, started: Date(), route: RoutePlanner.select(d))
            if let local {
                guard var ticket = previous, ticket.wifiHost == local.host, ticket.unlockRequestedAt == nil,
                    await confirmLocalLock(local, token) else { return }
                ticket.unlockRequestedAt = Date()
                next = ticket
            } else {
                next.origin = previous?.origin
                next.restartAt = previous?.started
                next.restartRoute = previous?.route
            }
            guard updateTask(next) else { return }
            stage = .sending
            note = "正在提交解锁请求，等待结果。"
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
                resumeLocal = local != nil
            } else {
                _ = updateTask(previous)
            }
            if result == .wrongKey {
                updated.identityBlocked = true
                updated.wifiRecovery = nil
                updated.connectionTestedAt = nil
                updated.drillAt = nil
                updated.drillRoute = nil
                record(updated)
            }
            if result == .refused && quick { needsManual.insert(d.id) }
            if paused {
                note = "请核对本次结果，手动检查启动状态。"
                return
            }
            if save && (result == .unlocked || (result == .normal && local == nil)) {
                stage = .saving
                let saved = await services.enroll(updated, once)
                guard current(token) else { return }
                if saved {
                    updated.saved = true
                    needsManual.remove(d.id)
                    note = "已启用本机生物识别快捷解锁。"
                    record(updated)
                } else {
                    note = "未能写入钥匙串。请检查签名、权限或旧记录。"
                    if var ticket = pending, ticket.isWiFi {
                        ticket.saveFailed = true
                        guard updateTask(ticket) else { resumeLocal = false; return }
                    }
                }
            }
            if !paused && local == nil && [.unlocked, .normal, .uncertain].contains(result) {
                monitor.start(updated, repeating: true)
            }
        } catch {
            guard current(token) else { return }
            throttle()
            note = ((error as? AccessFailure) ?? .denied).message
        }
    }

    private func updateTask(_ next: RecoveryRecord?) -> Bool {
        guard let id = library.current?.id, journal.put(id, next) else {
            note = "无法保存恢复记录，已停止新的操作。请核实上次请求。"
            return false
        }
        pending = next
        return true
    }
    func finishTask() {
        guard !busy, let ticket = pending, updateTask(nil) else { return }
        trialReturn = nil
        originalBoot = nil
        confirmedBoot = nil
        transitionSeen = false
        outcome = nil
        note = ticket.isRehearsal ? "演练已结束，日常远程重启未开启。" : "跟踪已结束，配对保持有效。"
        resetInput = UUID()
        monitor.stop(clear: true)
        resetDesktop()
        if ticket.isRehearsal && online() && permission == .allowed { return }
        evidence = nil
        checkedAt = nil
    }

    var canReportLocalUnlock: Bool {
        guard let ticket = pending, ticket.isRehearsal || ticket.isWiFi, ticket.assisted != true,
            ticket.interrupted != nil || ticket.rehearsalFailure != nil || ticket.restartVerifiedAt != nil
                || (ticket.isWiFi && ticket.acknowledged && stage == .idle),
            stage == .idle || stage == .recovering, let d = library.current,
            d.identityBlocked != true, evidence != .receiverChanged,
            ticket.route == RoutePlanner.select(d), ticket.origin?.count == 32 else { return false }
        return true
    }

    /// 现场输入密码后停止等待登录前的共享。只核实重启结果，绝不重发命令。
    func reportLocalUnlock() {
        guard canReportLocalUnlock, var ticket = pending, var d = library.current,
            let origin = ticket.origin else { return }
        if stage == .recovering { cancel() }
        ticket.assisted = true
        ticket.rehearsalFailure = "已记录现场解锁。核实新启动后会完成演练，日常远程重启保持关闭。"
        trialReturn = nil
        resetDesktop()
        guard updateTask(ticket) else { return }
        if ticket.isWiFi, d.wifiRecovery?.completedAt != nil {
            d.wifiRecovery?.completedAt = nil
            record(d)
        }
        if ticket.restartVerifiedAt != nil && online() && permission == .allowed && confirmedBoot != nil {
            finishAssistedRestart(ticket)
        } else {
            recheckRehearsal(d, origin: origin)
        }
    }

    private func finishAssistedRestart(_ ticket: RecoveryRecord) {
        guard ticket == pending, ticket.assisted == true, let verified = ticket.restartVerifiedAt,
            var d = library.current, !busy, online(), permission == .allowed else { return }
        d.lastAssistedRestart = verified
        d.wifiRecovery?.completedAt = nil
        var next = library
        next.put(d)
        guard services.persist(next) else {
            note = "现场恢复结果保存失败，请再次核实。"
            return
        }
        library = next
        finishTask()
        if pending == nil { note = "现场重启演练已完成。你在 Mac 上输入了密码，日常远程重启保持关闭。" }
    }
    func confirmDesktop(uu: Bool) {
        guard !busy, var r = pending, library.current?.identityBlocked != true else { return }
        if uu { r.uu = Date() } else { r.desktop = Date() }
        _ = updateTask(r)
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
            if boot == .receiverChanged {
                trialReturn = nil
                if var d = library.current {
                    d.drillAt = nil
                    d.drillRoute = nil
                    d.observedReturn = nil
                    d.wifiRecovery = nil
                    d.connectionTestedAt = nil
                    record(d)
                }
            }
            stage = .idle
            note = boot.title
            resetInput = UUID()
            return false
        default: return true
        }
    }
    // On re-opening the controller, only reconcile a previous receipt.
    // Neither returning to the app nor a new boot ever calls requestRestart.
    func reconcile() {
        guard stage == .idle, let d = library.current, d.valid, d.hasReceiver,
            d.identityBlocked != true, let ticket = pending,
            ticket.route == RoutePlanner.select(d), let old = ticket.origin, old.count == 32
        else { return }
        if ticket.isWiFi {
            guard !coolingDown else { return }
            if ticket.assisted == true { recheckRehearsal(d, origin: old) }
            else { resumeWiFi(d, ticket) }
            return
        }
        if ticket.isRehearsal {
            inspect(wait: true)
            return
        }
        let token = UUID()
        request = token
        snapshot = d
        evidence = nil
        checkedAt = nil
        stage = .checking
        note = "正在核实上次重启结果。"
        worker = Task {
            guard let marker = await checkPresence(d, token), current(token) else { return }
            guard marker != old else {
                note = "接收端在线，但启动标识未变化，暂不能确认已重启。"
                return
            }
            if updateTask(nil) {
                resetDesktop()
                trialReturn = nil
                outcome = nil
                note = "已核实目标进入新一次启动，接收端已恢复。请单独确认 UU。"
            }
        }
    }

    // 状态刷新和未决重启复核使用相同的换址规则，只有新的启动标识才能结束未决任务。
    private func checkPresence(_ d: Device, _ token: UUID) async -> Data? {
        var target = d
        var check = await services.verify(d)
        guard current(token) else { return nil }
        // 仅在旧址不可达时查找。旧址明确报错或不匹配时不可绕过原有拦截。
        if check == .unavailable, let name = d.recoveryName {
            note = "正在通过 Tailscale 查找这台 Mac"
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
                note = "新地址的 SSH 指纹不符，已保留原地址。请在 Mac 上核对。"
            } else {
                _ = accept(check, d)
                if check == .unavailable {
                    evidence = .down
                    note = pending?.isRehearsal == true
                        ? "暂未连回 Mac。请在现场查看登录界面，解锁后等待 Tailscale 和归航启动。"
                        : "未连通，请检查电源和线路。地址已变时，可在 Mac 上更新地址后重新扫码。"
                }
            }
            checkedAt = Date()
            throttle()
            return nil
        }
        if target.hasReceiver { note = "已核对 Mac 身份，正在检查接收端" }
        let marker = target.hasReceiver ? await services.bootMarker(target) : nil
        guard current(token) else { return nil }
        if marker?.count == 32 { note = "接收端在线，正在核对配对权限" }
        let grant = target.hasReceiver ? await services.permission(target) : .unknown
        guard current(token) else { return nil }
        stage = .idle
        checkedAt = Date()
        let online = marker?.count == 32
        if target.host != d.host {
            guard online, grant == .allowed else {
                evidence = .down
                note = "新地址未通过接收身份和授权核验，已保留原地址。请在 Mac 上检查配对。"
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
            note = "已核实同一台 Mac，Tailscale 地址已更新为 " + target.host
            resetDesktop()
            resetInput = UUID()
        } else {
            note = online ? "" : (d.hasReceiver
                ? "Mac 已响应远程登录。请在 Mac 打开归航，确认接收已开启、地址与手机一致。"
                : "主机可达，尚未配置重启接收端。")
        }
        permission = grant
        if grant == .changed {
            _ = noteEvidence(.receiverChanged)
            return nil
        }
        invalidateWiFiProof(grant)
        evidence = online ? .system : .unknown
        return online ? marker : nil
    }

    /// 进入设备页时只读核验主机和接收端，不调用网络快捷指令、凭据或重启接口。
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
        note = "正在确认 Mac 是否在线"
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
        if let ticket = pending, ticket.isWiFi {
            reconcile()
            return
        }
        if let ticket = pending, ticket.isRehearsal {
            resumeRehearsal(d, ticket)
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
        if d.recovery == .managed { confirmedBoot = nil }
        stage = wait ? .recovering : .checking
        worker = Task {
            if d.recovery == .managed && wait && pending?.action == .restart {
                await waitForDesktop(token, d, trial: false, interrupted: transitionSeen)
            } else {
                await follow(token, d, wait: wait, afterRestart: false)
            }
        }
    }

    private func follow(_ token: UUID, _ d: Device, wait: Bool, afterRestart: Bool) async {
        let limit = wait ? 24 : 1
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        var sawDown = false
        for i in 1...limit {
            if afterRestart || i > 1 { await services.rest() }
            guard current(token) else { return }
            if ContinuousClock.now >= deadline { break }
            note = wait ? "正在复查目标 \(i) / \(limit)" : "正在检查启动状态"
            let verified = await services.verify(d)
            guard current(token) else { return }
            if verified == .unavailable {
                sawDown = true
                evidence = .down
                checkedAt = Date()
                if wait {
                    if i == 4 && d.automaticPreparation && pending?.action == .restart {
                        stage = .needsNetwork
                        prepare(automatic: true)
                        return
                    }
                    continue
                }
                stage = .needsNetwork
                note = "暂时连不到 Mac，请检查所选线路。"
                if d.automaticPreparation { prepare(automatic: true) }
                return
            }
            guard accept(verified, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            if boot == .system && d.hasReceiver && pending == nil {
                let grant = await services.permission(d)
                guard current(token) else { return }
                permission = grant
            }
            if afterRestart && !sawDown && boot != .locked {
                // A live pre-restart session is not proof that restart happened.
                // Avoid repeated account-level probes until a transition is observed.
                if i < limit {
                    await awaitTransition(token, d)
                    return
                }
            }
            note =
                boot == .locked
                ? "已收到完整的锁定提示。解锁需单独确认。" : (boot == .system ? "可检查图形桌面，UU 状态需另行确认。" : "没有充分的启动证据。请先检查屏幕共享。")
            stage = .idle
            if d.recovery == .managed && boot == .system && trialReturn != nil {
                stage = .checking
                let marker = await services.bootMarker(d)
                guard current(token) else { return }
                confirmedBoot = nil
                guard let marker, marker.count == 32, let originalBoot, marker != originalBoot else {
                    note = marker == nil ? "请确认目标为 0.6 单机接收模式，再检查状态。" : "系统启动标识未变化，只有网络中断或重开应用不能通过演练。"
                    stage = .idle
                    return
                }
                confirmedBoot = marker
                stage = .idle
            }
            if boot != .locked && d.watch {
                if d.recovery == .managed {
                    stage = .checking
                    let ok = await services.screen(d.endpoint)
                    guard current(token) else { return }
                    if ok {
                        desktopEndpoint = d.endpoint
                        desktopChecked = Date()
                        note = "主机已核验，屏幕共享有响应。请打开桌面核实登录状态。"
                        if confirmedBoot != nil && trialReturn != nil && boot == .system {
                            note = "系统启动标识已变化，主机及共享均已响应。请确认你已从外网操作桌面，再登记演练。"
                        }
                    } else {
                        confirmedBoot = nil
                        note = "主机已核验，屏幕共享暂未响应。"
                    }
                    stage = .idle
                } else {
                    monitor.start(d, repeating: false)
                }
            }
            return
        }
        stage = .idle
        note = "等待已结束，未确认启动。可继续检查或手动切换线路，不会重发请求。"
    }
    private func awaitTransition(_ token: UUID, _ d: Device) async {
        for i in 1...8 {
            await services.rest()
            guard current(token) else { return }
            note = "等待原连接断开 \(i) / 8"
            let r = await services.verify(d)
            guard current(token) else { return }
            if r == .unavailable {
                evidence = .down
                checkedAt = Date()
                await follow(token, d, wait: true, afterRestart: false)
                return
            }
            guard r == .verified else {
                _ = accept(r, d)
                return
            }
        }
        guard current(token) else { return }
        let boot = await services.evidence(d)
        guard current(token), noteEvidence(boot) else { return }
        stage = .idle
        note = boot == .locked ? "已进入 FileVault，请重新确认解锁。" : "没有观察到重启过程。请检查是否取消或有未保存文稿。"
    }

    // 观察模式仅跟踪用户在 Mac 菜单中手动发起的重启，绝不下发命令。
    func rehearse() {
        guard stage == .idle, pending == nil, let d = library.current, d.valid, d.watch,
            d.hasReceiver, d.recovery == .managed, !d.needsConnectionTest, d.identityBlocked != true
        else { return }
        let token = UUID()
        request = token
        snapshot = d
        paused = false
        trialReturn = nil
        originalBoot = nil
        confirmedBoot = nil
        transitionSeen = false
        resetDesktop()
        resetInput = UUID()
        monitor.stop(clear: true)
        evidence = nil
        checkedAt = nil
        stage = .checking
        note = "正在核验演练起点，请先不要重启。"
        worker = Task {
            let v = await services.verify(d)
            guard current(token), accept(v, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            guard boot == .system else {
                note = "请先在目标 Mac 开启已配对的接收窗口，再开始演练。"
                stage = .idle
                return
            }
            let origin = await services.bootMarker(d)
            guard current(token) else { return }
            guard let origin, origin.count == 32 else {
                note = "请使用 0.6 目标端，在接收重启中选择单机模式。"
                stage = .idle
                return
            }
            originalBoot = origin
            let ready = await services.screen(d.endpoint)
            guard current(token) else { return }
            guard ready else {
                note = "请先启用屏幕共享并验证独立桌面入口。"
                stage = .idle
                return
            }
            await waitForDesktop(token, d, trial: true, interrupted: false)
        }
    }

    /// 演练进度跨前后台和冷启动恢复。此处只观察或复核，不调用重启接口。
    private func resumeRehearsal(_ d: Device, _ ticket: RecoveryRecord) {
        guard let origin = ticket.origin, origin.count == 32, ticket.route == RoutePlanner.select(d),
            d.recovery == .managed, d.directTailscale else {
            failRehearsal("设备或连接方式已改变，不能登记本次演练。")
            return
        }
        if ticket.rehearsalFailure != nil {
            guard !coolingDown || checkedAt == nil else { return }
            recheckRehearsal(d, origin: origin)
            return
        }
        guard !d.needsConnectionTest else {
            failRehearsal("连接方式已改变，不能登记本次演练。")
            return
        }
        if let returned = ticket.returned {
            if !(0..<1200).contains(Date().timeIntervalSince(returned)) {
                failRehearsal("本次演练已超过 20 分钟，未开启日常远程重启。")
            }
            recheckRehearsal(d, origin: origin)
            return
        }
        guard (0..<240).contains(Date().timeIntervalSince(ticket.started)) else {
            failRehearsal("未在观察期间确认登录前的屏幕共享。")
            recheckRehearsal(d, origin: origin)
            return
        }
        originalBoot = origin
        trialReturn = nil
        confirmedBoot = nil
        let token = UUID()
        request = token
        snapshot = d
        paused = false
        stage = ticket.interrupted == nil ? .awaitingRestart : .recovering
        worker = Task {
            await waitForDesktop(token, d, trial: true, interrupted: ticket.interrupted != nil)
        }
    }

    /// 兼容 0.7.5 已超时的记录。迟到的回执只能证明新启动，不能补作登录前的证据。
    private func recheckRehearsal(_ d: Device, origin: Data) {
        guard stage == .idle, pending?.isRehearsal == true || pending?.isWiFi == true,
            evidence != .receiverChanged else { return }
        let token = UUID()
        request = token
        snapshot = d
        trialReturn = nil
        confirmedBoot = nil
        evidence = nil
        checkedAt = nil
        resetDesktop()
        stage = .checking
        note = "正在核实 Mac 是否已重启，只检查连接。"
        worker = Task {
            guard current(token) else { return }
            defer { if request == token { stage = .idle; throttle() } }
            let marker = await checkPresence(d, token)
            guard current(token), var ticket = pending else { return }
            guard let marker else {
                // 登录前归航尚未启动。重开手机应用时，复核原主机的共享，避免把登录入口锁在登录之后。
                guard evidence == .unknown, permission == .unknown, ticket.rehearsalFailure == nil,
                    ticket.returned != nil, ticket.interrupted != nil, ticket.acknowledged,
                    ticket.assisted != true, library.current == d else { return }
                stage = .checking
                let ready = await services.screen(d.endpoint)
                guard current(token) else { return }
                guard ready else { note = "屏幕共享尚未恢复，请稍后复查。"; return }
                desktopEndpoint = d.endpoint
                desktopChecked = Date()
                note = "屏幕共享已响应。请先从外网登录桌面，等 Mac 上的归航启动后再核实。"
                return
            }
            guard permission == .allowed else {
                note = permission == .denied ? "这台手机已被移除，请在 Mac 核对配对。" : "配对权限未确认，请稍后复查。"
                return
            }
            guard marker != origin else {
                failRehearsal("Mac 在线，但启动标识未变。请查看是否取消了重启，或有文稿尚未保存。")
                return
            }
            if ticket.restartVerifiedAt == nil {
                ticket.restartVerifiedAt = Date()
                guard updateTask(ticket) else { return }
            }
            confirmedBoot = marker
            if ticket.assisted == true {
                finishAssistedRestart(ticket)
                return
            }
            if ticket.rehearsalFailure != nil {
                note = "已连回原来的 Mac。没有确认登录前能远程连接，日常远程重启保持关闭。"
                return
            }
            guard ticket.acknowledged, let returned = ticket.returned,
                ticket.interrupted != nil, library.current == d else {
                failRehearsal("重启回执、断开记录或原线路未核实，日常远程重启保持关闭。")
                return
            }

            // 仅保留了登录前共享证据的演练，才能继续核实无人值守恢复。
            stage = .checking
            note = "正在核对屏幕共享"
            let ready = await services.screen(d.endpoint)
            guard current(token) else { return }
            guard ready else { note = "屏幕共享尚未恢复，请稍后重试。"; return }
            originalBoot = origin
            trialReturn = returned
            desktopEndpoint = d.endpoint
            desktopChecked = Date()
            note = "已核实 Mac 重新启动。请确认全程无需现场解锁，并且能从外网操作桌面。"
        }
    }

    private func failRehearsal(_ reason: String) {
        guard var ticket = pending, ticket.isRehearsal else { return }
        confirmedBoot = nil
        trialReturn = nil
        ticket.rehearsalFailure = reason
        if updateTask(ticket) { note = reason }
    }

    private func waitForDesktop(_ token: UUID, _ d: Device, trial: Bool, interrupted: Bool) async {
        let sameRoute = pending?.route == RoutePlanner.select(d)
        let guided = pending?.isRehearsal == true
        var down = interrupted || (sameRoute && pending?.interrupted != nil)
        defer {
            if guided, request == token, stage == .idle, pending?.returned == nil {
                failRehearsal(note)
            }
        }
        var sawSSH = false
        var checkedStage = false
        let end = ContinuousClock.now.advanced(by: .seconds(240))
        for i in 1...48 {
            guard current(token) else { return }
            if ContinuousClock.now >= end { break }
            if guided, let start = pending?.started, Date().timeIntervalSince(start) >= 240 { break }
            stage = down ? .recovering : .awaitingRestart
            if down {
                note = "已观察到断开，等待原主机与屏幕共享恢复 · \(i)/48"
            } else if trial && !guided {
                note = "仅观察，手机未发送重启。请在 Mac 上从苹果菜单手动重启，先不要登录。"
            } else if pending?.acknowledged == true {
                note = "Mac 已接收，正在等待原连接断开 · \(i)/48。请留意取消倒计时和未保存的文稿。"
            } else {
                note = "未收到回执，正在等待原连接断开 · \(i)/48。不会重复发送。"
            }
            await services.rest()
            guard current(token) else { return }
            if ContinuousClock.now >= end { break }
            let check = await services.verify(d)
            guard current(token) else { return }
            if check == .unavailable {
                down = true
                transitionSeen = true
                if sameRoute, var r = pending, r.interrupted == nil {
                    r.interrupted = Date()
                    if !updateTask(r) && guided { stage = .idle; return }
                }
                evidence = .down
                checkedAt = Date()
                checkedStage = false
                continue
            }
            guard check == .verified else {
                _ = accept(check, d)
                return
            }
            guard down else { continue }
            sawSSH = true
            let ready = await services.screen(d.endpoint)
            guard current(token) else { return }
            // 共享较晚才就绪时重新核对登录阶段，不能把已经登录后的网络当成登录前可用。
            if !checkedStage || (trial && ready) {
                let boot = await services.evidence(d)
                guard current(token) else { return }
                if boot == .down { continue }
                guard noteEvidence(boot) else { return }
                checkedStage = true
                if boot == .locked {
                    note = "已停在 FileVault，单机恢复未通过。可通过已验证的独立通道解锁，或在本机处理。"
                    stage = .idle
                    return
                }
                if trial && boot == .system {
                    note = "归航已在 Mac 上启动，尚未核实登录前的连接。"
                    stage = .idle
                    if guided, let origin = pending?.origin {
                        failRehearsal(note)
                        recheckRehearsal(d, origin: origin)
                    }
                    return
                }
            }
            if !ready { continue }
            let finalCheck = await services.verify(d)
            guard current(token) else { return }
            if finalCheck == .unavailable { continue }
            guard accept(finalCheck, d) else { return }
            let now = Date()
            desktopEndpoint = d.endpoint
            desktopChecked = now
            if trial {
                if guided, var ticket = pending {
                    guard ticket.interrupted != nil, ticket.acknowledged else {
                        note = "重启回执或断开记录缺失，无法登记本次演练。请在 Mac 上核实。"
                        stage = .idle
                        return
                    }
                    ticket.returned = now
                    guard updateTask(ticket) else { stage = .idle; return }
                }
                trialReturn = now
            } else if sameRoute, var r = pending, r.interrupted != nil, r.returned == nil,
                evidence != .system
            {
                r.returned = now
                _ = updateTask(r)
            }
            stage = .idle
            note =
                trial
                ? "已检测到屏幕共享。请从外网登录桌面，等待归航恢复接收，再核实重启结果。"
                : "原主机与屏幕共享已恢复。请打开桌面并登录，单独确认 UU。"
            return
        }
        stage = .idle
        note =
            !down
            ? "未观察到断开。请在 Mac 旁检查倒计时是否已取消、是否有未保存的文稿或系统提示。"
            : (sawSSH ? "主机曾恢复，但未确认屏幕共享可用。请核实系统与共享设置。" : "等待已超时。请在 Mac 上查看是否需要输入密码。登录后等待 Tailscale 和归航启动。")
        if guided, let origin = pending?.origin {
            failRehearsal(note)
            recheckRehearsal(d, origin: origin)
        }
    }

    /// 只允许发送测试请求。测试不会创建恢复记录、排队重启或提交磁盘密码。
    func testConnection(expected: Device) {
        guard canTestConnection, var d = library.current, d == expected else { return }
        let token = UUID()
        request = token
        // 从复测开始就停用旧回执，取消、切后台或未收到新回执时不能沿用上次结果。
        if d.connectionTestedAt != nil {
            d.connectionTestedAt = nil
            record(d)
        }
        snapshot = d
        resetInput = UUID()
        outcome = nil
        restartError = nil
        testFailure = nil
        testingConnection = true
        stage = .checking
        note = "正在核对 Mac 身份，测试不会重启"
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
                testFailure = permission == .denied ? "配对已撤销，请重新扫码。"
                    : (note.isEmpty ? "未确认接收权限，请检查 Mac 的可信设备。" : note)
                return
            }
            stage = .authorizing
            note = "请确认测试连接，不会重启 Mac"
            do {
                var key = try await services.receiverApproval(target, .test)
                defer { key.resetBytes(in: 0..<key.count) }
                guard current(token) else { return }
                services.invalidate()
                guard key.count == 32 else { testFailure = AccessFailure.invalid.restartReason; return }
                stage = .checking
                note = "身份已确认，正在复查 Mac"
                let marker = await services.bootMarker(target)
                guard current(token) else { return }
                let grant = await services.permission(target)
                guard current(token) else { return }
                permission = grant
                guard marker == origin, grant == .allowed, online() else {
                    invalidateWiFiProof(grant)
                    evidence = grant == .changed ? .receiverChanged : nil
                    checkedAt = nil
                    testFailure = grant == .denied ? "配对已撤销，请重新扫码。"
                        : "Mac 状态已变化或确认超时，请重新检查。"
                    return
                }
                note = "已发送连接测试，正在等待 Mac 回执"
                let (result, addresses) = await services.testConnection(target, key, origin)
                guard current(token) else { return }
                switch result {
                case .accepted:
                    var verified = target
                    note = ""
                    if target.directTailscale && target.recovery == .managed {
                        verified.wifiRecovery = nil
                        note = addresses.isEmpty ? "请更新 Mac 端并确认已连接局域网，再测试连接。"
                            : "未核实局域网恢复地址。请让两端连接同一 Wi-Fi，允许本地网络访问后重新测试。"
                        // 仅在原 Mac 仍报告相同地址时保留离线的 Wi-Fi 记录。它不能授权当前蜂窝线路。
                        if let previous = target.wifiRecovery, addresses.contains(previous.host),
                            !services.onWiFi(previous.host) {
                            verified.wifiRecovery = previous
                            note = "Tailscale 测试通过。回到 Mac 所在的 Wi-Fi 后才能使用局域网恢复。"
                        }
                        for ip in addresses where services.onWiFi(ip) {
                            guard let local = target.localTarget(ip) else { continue }
                            let check = await services.verify(local)
                            guard current(token) else { return }
                            guard check == .verified, services.onWiFi(ip) else { continue }
                            verified.wifiRecovery = target.wifiRecovery?.host == ip ? target.wifiRecovery : WiFiRecovery(host: ip)
                            note = "已核实同一 Wi-Fi 下的 Mac，恢复地址已自动保存。"
                            break
                        }
                    }
                    verified.connectionTestedAt = Date()
                    record(verified)
                    evidence = .system
                    checkedAt = Date()
                    permission = .allowed
                case .changed:
                    _ = noteEvidence(.receiverChanged)
                    testFailure = "接收端身份变化，请在 Mac 上重新核对。"
                case .offline, .uncertain:
                    evidence = .down
                    checkedAt = Date()
                    testFailure = "未收到测试回执，请检查网络并确认 Mac 正在接收。"
                case .denied:
                    checkedAt = nil
                    evidence = nil
                    testFailure = "Mac 未接受测试。请确认两端均已更新，并在 Mac 检查可信设备。"
                }
            } catch {
                guard current(token) else { return }
                services.invalidate()
                testFailure = ((error as? AccessFailure) ?? .denied).restartReason
            }
        }
    }

    func requestRestart(expected: Device) {
        guard canRestart else { return }
        sendRestart(expected: expected, rehearsal: false)
    }

    /// 仅由现场风险确认弹窗调用，不能从恢复、刷新或重试逻辑自动发起。
    func requestRehearsal(confirmedOnSite expected: Device) {
        guard canStartRehearsal, library.current == expected else {
            if !busy && pending == nil { restartError = "未发出演练请求。请重新检查在线状态和配对权限。" }
            return
        }
        sendRestart(expected: expected, rehearsal: true)
    }

    private func sendRestart(expected: Device, rehearsal: Bool) {
        guard let d = library.current, d == expected else { return }
        let wifiHost = rehearsal || !d.readyForRestart ? d.wifiRecovery?.host : nil
        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        resetInput = UUID()
        monitor.stop(clear: true)
        restartError = nil
        testFailure = nil
        restartInProgress = true
        note = "正在核实重启条件"
        outcome = nil
        evidence = nil
        checkedAt = nil
        stage = .checking
        worker = Task {
            defer {
                if request == token && restartInProgress {
                    // 每个前置检查失败都要留下明确的未发送回显，不被回到前台后的刷新覆盖。
                    restartInProgress = false
                    restartError = "未发送重启请求。" + (outcome?.text.0 ?? note)
                }
            }
            guard current(token) else { return }
            let check = await services.verify(d)
            guard current(token) else { return }
            if check == .unavailable {
                stage = .needsNetwork
                evidence = .down
                checkedAt = Date()
                note = "请先恢复网络，复查后再确认。"
                if d.automaticPreparation { prepare(automatic: true) }
                return
            }
            guard accept(check, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            guard boot == .system else {
                stage = .idle
                note = "未确认接收端在线，请在 Mac 检查接收状态。"
                return
            }
            let value = await services.bootMarker(d)
            guard current(token) else { return }
            guard let marker = value, marker.count == 32 else {
                stage = .idle
                evidence = .unknown
                note = "未获得本次启动标识。请确认两端模式相同且接收未暂停。"
                return
            }
            let grant = await services.permission(d)
            guard current(token) else { return }
            permission = grant
            guard grant == .allowed else {
                invalidateWiFiProof(grant)
                stage = .idle
                note = grant == .denied ? "授权已撤销，请重新扫码配对。" : "未确认本机重启权限，请在 Mac 上核对可信设备。"
                return
            }
            if d.recovery == .managed {
                if let wifiHost {
                    guard await verifyLocalTarget(d, host: wifiHost, token: token) else { return }
                } else {
                    let ready = await services.screen(d.endpoint)
                    guard current(token) else { return }
                    guard ready else {
                        stage = .idle
                        note = "未检测到屏幕共享，请在 Mac 的共享设置开启后再试。"
                        return
                    }
                }
                transitionSeen = false
                trialReturn = nil
            }
            stage = .authorizing
            note = rehearsal ? "请确认现场重启演练，尚未发送请求。" : "请在本机确认重启，尚未发送请求。"
            do {
                var key = try await services.receiverApproval(d, rehearsal ? .rehearsal : .restart)
                defer { key.resetBytes(in: 0..<key.count) }
                guard current(token) else { return }
                services.invalidate()
                stage = .checking
                note = "确认接收端仍在线，正在核对启动标识。"
                if let wifiHost {
                    guard await verifyLocalTarget(d, host: wifiHost, token: token) else { return }
                }
                let latestMarker = await services.bootMarker(d)
                guard current(token) else { return }
                let latestGrant = await services.permission(d)
                guard current(token) else { return }
                permission = latestGrant
                guard latestGrant == .allowed, latestMarker == marker, online() else {
                    invalidateWiFiProof(latestGrant)
                    let reason: String
                    if latestGrant == .changed { reason = "接收端身份变化，请在 Mac 上核实。" }
                    else if latestGrant == .denied { reason = "这台手机的权限已撤销，请重新扫码配对。" }
                    else if latestMarker == nil || latestGrant != .allowed { reason = "未收到 Mac 的复查回执，请检查网络和接收状态。" }
                    else if latestMarker != marker { reason = "Mac 启动标识已改变，请重新检查。" }
                    else { reason = "本次确认超时，请重新检查。" }
                    evidence = latestGrant == .changed ? .receiverChanged : nil
                    checkedAt = nil
                    stopRestart("未发送重启请求。" + reason)
                    return
                }
                if let wifiHost, !services.onWiFi(wifiHost) {
                    stopRestart("Wi-Fi 已切换，未发送重启请求。")
                    return
                }
                guard key.count == 32 else {
                    stopRestart("未发送重启请求。本机配对密钥无效，请重新配对。")
                    return
                }
                guard updateTask(
                        RecoveryRecord(
                            action: .restart, started: Date(), route: RoutePlanner.select(d),
                            origin: marker, rehearsal: rehearsal ? true : nil, wifiHost: wifiHost))
                else {
                    stopRestart("未发送重启请求。" + note)
                    return
                }
                restartInProgress = false
                if rehearsal {
                    originalBoot = marker
                    confirmedBoot = nil
                }
                stage = .restarting
                note = "正在发送重启请求，等待 Mac 确认。"
                evidence = nil
                checkedAt = nil
                let result = await services.restart(d, key, marker)
                guard current(token) else { return }
                if result == .accepted {
                    var r = pending
                    r?.acknowledged = true
                    _ = updateTask(r)
                } else if result != .uncertain {
                    throttle()
                    stage = .idle
                    if result == .changed { _ = noteEvidence(.receiverChanged) }
                    switch result {
                    case .changed: note = "接收端身份已变化，未提交。请在 Mac 上核实。"
                    case .offline: note = "发送前连接中断，未发送重启请求。请检查 Mac 接收状态。"
                    default: note = "未通过 Mac 接收端确认。请核对可信设备、接收模式和配对密钥。"
                    }
                    restartError = note
                    _ = updateTask(nil)
                    return
                }
                evidence = nil
                checkedAt = nil
                if paused {
                    stage = .idle
                    note = "请复查上次重启。"
                    resumeCheck = d.id
                    return
                }
                stage = d.recovery == .managed ? .awaitingRestart : .recovering
                note = result == .accepted
                    ? "Mac 已接收请求，等待重启并重新上线。"
                    : "尚未收到回执，正在核实设备状态，不会重复发送。"
                let tracked = snapshot ?? d
                worker = Task {
                    if wifiHost != nil, let ticket = pending {
                        await followWiFi(token, tracked, ticket, wait: true)
                    } else if tracked.recovery == .managed {
                        await waitForDesktop(token, tracked, trial: rehearsal, interrupted: false)
                    } else {
                        await follow(token, tracked, wait: true, afterRestart: true)
                    }
                }
            } catch {
                guard current(token) else { return }
                services.invalidate()
                stopRestart("未发送重启请求。" + ((error as? AccessFailure) ?? .denied).restartReason)
            }
        }
    }
}

// MARK: - 同一 Wi-Fi 恢复

extension ConnectionCoordinator {
    /// 身份确认前后都检查当前网络、原指纹及明确的锁盘提示，禁止从在线或未知状态提交。
    private func confirmLocalLock(_ local: Device, _ token: UUID) async -> Bool {
        guard current(token) else { return false }
        stage = .checking
        note = "正在确认文件保险箱状态。"
        guard services.onWiFi(local.host) else {
            stage = .idle
            note = "Wi-Fi 已切换，未提交解锁请求。"
            return false
        }
        let check = await services.verify(local)
        guard current(token), let original = library.current else { return false }
        guard check == .verified else {
            _ = accept(check, original)
            return false
        }
        let boot = await services.evidence(local)
        guard current(token), noteEvidence(boot) else { return false }
        guard boot == .locked, services.onWiFi(local.host), canUnlock else {
            note = "网络或锁定状态已变化，未提交解锁请求。请复查。"
            stage = .idle
            return false
        }
        return true
    }

    /// 原配对负责下发和最终核验，本地地址只用于确认这台 Mac、解锁和登录桌面。
    private func verifyLocalTarget(_ d: Device, host: String, token: UUID) async -> Bool {
        guard current(token), d.wifiRecovery?.host == host, let local = d.localTarget(host),
            services.onWiFi(host) else {
            if current(token) { stopRestart("未连接已验证的 Wi-Fi，未发送重启请求。") }
            return false
        }
        let result = await services.verify(local)
        guard current(token) else { return false }
        guard result == .verified, services.onWiFi(host) else {
            stopRestart(result == .mismatch ? "局域网地址的主机身份不符，已停止。请重新测试连接。"
                : "未连通局域网恢复地址，未发送重启请求。请连接同一 Wi-Fi 并重新测试。")
            return false
        }
        let ready = await services.wifiScreen(host)
        guard current(token) else { return false }
        guard ready, services.onWiFi(host) else {
            stopRestart("未能通过 Wi-Fi 连接屏幕共享，未发送重启请求。请核对网络和 Mac 共享设置。")
            return false
        }
        return true
    }

    private func resumeWiFi(_ d: Device, _ ticket: RecoveryRecord, wait: Bool = false) {
        guard stage == .idle, !committed, pending == ticket, ticket.origin?.count == 32,
            ticket.route == RoutePlanner.select(d), ticket.wifiHost == d.wifiRecovery?.host,
            d.directTailscale, d.recovery == .managed, d.identityBlocked != true,
            evidence != .receiverChanged else {
            note = "恢复地址或配对已失效，请核实 Mac 现状，结束跟踪后重新测试连接。"
            return
        }
        let token = UUID()
        request = token
        snapshot = d
        paused = false
        stage = .checking
        note = "正在复查局域网连接，不会重发请求。"
        worker = Task {
            await followWiFi(token, d, ticket, wait: wait)
        }
    }

    private func followWiFi(_ token: UUID, _ d: Device, _ initial: RecoveryRecord, wait: Bool) async {
        guard current(token) else { return }
        defer {
            if request == token {
                stage = .idle
                if !wait && !canUnlock && trialReturn == nil { throttle() }
            }
        }
        guard let ip = initial.wifiHost, let local = d.localTarget(ip), ip == d.wifiRecovery?.host,
            let origin = initial.origin, origin.count == 32 else {
            note = "恢复地址或原启动记录失效，请在现场核实。"
            return
        }
        var ticket = initial
        trialReturn = nil
        confirmedBoot = nil
        transitionSeen = ticket.interrupted != nil
        originalBoot = origin
        evidence = nil
        checkedAt = nil
        resetDesktop()
        let start = ticket.unlockRequestedAt ?? ticket.started
        let remaining = max(0, min(240, 240 - Date().timeIntervalSince(start)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(remaining))
        let polling = ticket.returned == nil && remaining > 0 && (wait || ticket.unlockRequestedAt == nil)
        for attempt in 0..<(polling ? 48 : 1) {
            guard current(token) else { return }
            if polling {
                stage = ticket.interrupted == nil ? .awaitingRestart : .recovering
                note = ticket.interrupted == nil ? "等待 Mac 断开原连接，请留意倒计时。"
                    : (ticket.unlockRequestedAt == nil ? "正在通过 Wi-Fi 等待 Mac 启动。" : "解锁请求已提交，正在等待屏幕共享。")
                if wait || attempt > 0 { await services.rest() }
            }
            guard current(token) else { return }
            guard services.onWiFi(ip) else {
                note = "请重新连接 Mac 所在的 Wi-Fi，再点复查。不会切换到蜂窝网络。"
                return
            }
            let check = await services.verify(local)
            guard current(token) else { return }
            if check == .unavailable {
                evidence = .down
                checkedAt = Date()
                if ticket.interrupted == nil && services.onWiFi(ip) {
                    ticket.interrupted = Date()
                    transitionSeen = true
                    guard updateTask(ticket) else { return }
                }
                if ContinuousClock.now >= deadline { break }
                continue
            }
            guard check == .verified else {
                _ = accept(check, d)
                return
            }
            guard services.onWiFi(ip) else { note = "Wi-Fi 已切换，请返回原网络复查。"; return }
            let boot = await services.evidence(local)
            guard current(token) else { return }
            guard services.onWiFi(ip) else { note = "Wi-Fi 已切换，请返回原网络复查。"; return }
            if boot == .down {
                if ContinuousClock.now >= deadline { break }
                continue
            }
            guard noteEvidence(boot) else { return }
            if boot == .locked {
                // 从已核验的运行态变为同一主机的明确锁定态，也能覆盖切后台错过断开的情况。
                if ticket.interrupted == nil {
                    ticket.interrupted = Date()
                    transitionSeen = true
                    guard updateTask(ticket) else { return }
                }
                if ticket.unlockRequestedAt == nil {
                    note = ""
                    return
                }
                note = "已提交过解锁请求，结果待核实。不会重复提交。"
                if ticket.receipt != Outcome.unlocked.rawValue || !polling || ContinuousClock.now >= deadline { return }
                continue
            }
            guard ticket.interrupted != nil else {
                if ContinuousClock.now >= deadline { break }
                continue
            }
            let ready = await services.wifiScreen(ip)
            guard current(token) else { return }
            guard ready else {
                if ContinuousClock.now >= deadline { break }
                continue
            }
            guard services.onWiFi(ip) else { note = "Wi-Fi 已切换，请返回原网络复查。"; return }
            desktopEndpoint = ip
            desktopChecked = Date()
            if ticket.returned == nil {
                ticket.returned = Date()
                guard updateTask(ticket) else { return }
            }
            stage = .checking
            note = "已检测到屏幕共享，正在核实 Mac 上的归航。"
            let marker = await services.bootMarker(d)
            guard current(token) else { return }
            guard services.onWiFi(ip) else { note = "Wi-Fi 已切换，请返回原网络复查。"; return }
            guard let marker, marker.count == 32 else {
                note = "请用手机登录 Mac 桌面，等归航和 Tailscale 启动后返回复查。"
                return
            }
            guard marker != origin else {
                resetDesktop()
                note = "启动标识未变化，暂时不能确认已重启。请核对 Mac 上的提示。"
                return
            }
            let grant = await services.permission(d)
            guard current(token) else { return }
            permission = grant
            guard grant == .allowed, services.onWiFi(ip) else {
                if grant == .changed { _ = noteEvidence(.receiverChanged) }
                else { invalidateWiFiProof(grant) }
                note = "配对权限或 Wi-Fi 未通过复查，无法确认恢复。"
                return
            }
            evidence = .system
            checkedAt = Date()
            if ticket.restartVerifiedAt == nil {
                ticket.restartVerifiedAt = Date()
                guard updateTask(ticket) else { return }
            }
            guard ticket.acknowledged else { note = "已核实新启动，但未收到原重启回执，无法登记。"; return }
            guard ticket.unlockRequestedAt != nil, ticket.receipt == Outcome.unlocked.rawValue else {
                note = "已核实重启，缺少手机解锁成功回执。若在 Mac 上输入过密码，请记录现场解锁。本次不能登记 Wi-Fi 演练。"
                return
            }
            guard let returned = ticket.returned, (0..<1200).contains(Date().timeIntervalSince(returned)) else {
                note = "已确认重启，桌面确认已超过 20 分钟。本次不登记。"
                return
            }
            trialReturn = returned
            confirmedBoot = marker
            note = "Mac 已重启，归航已恢复。请确认你全程只用手机登录并操作了桌面。"
            return
        }
        note = ticket.interrupted == nil ? "未观察到重启，请检查倒计时是否取消或有文稿未保存。"
            : "尚未恢复。请检查 Mac 是否已联网或需要现场解锁，再点复查。"
    }
}
