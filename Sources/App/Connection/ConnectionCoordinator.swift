import Foundation
import Observation

enum Verification: Int32 {
    case verified = 10
    case unavailable, mismatch, invalid, incompatible, cancelled, offline, denied
}
enum AccessFailure: Error {
    case cancelled, unavailable, missing, denied, invalid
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
    var evidence: (Device) async -> BootEvidence = { _ in .unknown }
    var bootMarker: (Device) async -> Data? = { _ in nil }
    var restartApproval: (Device) async throws -> Data = { _ in throw AccessFailure.unavailable }
    var restart: (Device, Data, Data) async -> RestartResult = { _, _, _ in .denied }
    var rest: () async -> Void = { try? await Task.sleep(for: .seconds(4)) }
}

// No credential is stored in the coordinator or retained across network preparation.
@MainActor @Observable final class ConnectionCoordinator {
    enum Stage: Equatable {
        case idle, checking, needsNetwork, waiting, authorizing, sending, saving, restarting, recovering
    }
    private(set) var stage: Stage = .idle
    private(set) var library: LibraryState
    private(set) var outcome: Outcome?
    private(set) var note = ""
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
    private(set) var checkedAt: Date?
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
        guard d == library.current, !busy, d.identityBlocked != true, desktopEndpoint == d.endpoint,
            let t = desktopChecked, now >= t, now.timeIntervalSince(t) < 90
        else { return false }
        return true
    }
    func mayRegister(_ d: Device, now: Date = Date()) -> Bool {
        guard d == library.current, stage == .idle, pending == nil, evidence == .system,
            d.identityBlocked != true, d.hasReceiver, d.recovery != .untested
        else { return false }
        if d.recovery != .managed { return true }
        guard let confirmedBoot, confirmedBoot.count == 32, let originalBoot,
            confirmedBoot != originalBoot,
            let t = trialReturn, now >= t, now.timeIntervalSince(t) < 1200, d.watch
        else { return false }
        return true
    }
    private let journal: RecoveryJournal
    var canRestart: Bool {
        guard let d = library.current else { return false }
        return stage == .idle && d.valid && d.hasReceiver && d.recovery != .untested && pending == nil
            && journal.readable
            && evidence != .receiverChanged
            && d.identityBlocked != true
    }
    var canUnlock: Bool {
        pending?.action != .unlock && journal.readable && evidence != .receiverChanged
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

    @discardableResult func replace(_ next: LibraryState) -> Bool {
        guard !committed else { return false }
        for old in library.devices where journal.get(old.id) != nil {
            guard let changed = next.devices.first(where: { $0.id == old.id }),
                old.pin == changed.pin, old.user == changed.user, old.host == changed.host,
                old.relay == changed.relay, old.receiverKey == changed.receiverKey,
                old.recovery == changed.recovery
            else {
                note = "请先核实并结束未决操作。"
                return false
            }
        }
        cancel()
        guard services.persist(next) else {
            note = "写入失败，已保留原设备档案。"
            return false
        }
        library = next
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
    func cancel() {
        resetInput = UUID()
        monitor.stop()
        guard !committed else {
            paused = true
            note = "本次请求已经交给连接模块，无法撤回。请等待结果，不会重发。"
            return
        }
        resumeCheck = nil
        let tracking = stage == .recovering
        request = UUID()
        worker?.cancel()
        timer?.cancel()
        services.invalidate()
        snapshot = nil
        stage = .idle
        note = tracking ? "已暂停检查，保留上次任务。" : "已取消本次操作。"
    }
    func leftApp() {
        resetInput = UUID()
        monitor.stop()
        if stage == .waiting {
            away = true
            return
        }
        if stage == .recovering {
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
            review || (canUnlock && outcome != .uncertain && outcome != .unlocked && outcome != .normal),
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
        note = ""
        monitor.stop(clear: true)
        stage = .checking
        worker = Task {
            guard current(token) else { return }
            let result = await services.verify(d)
            guard current(token) else { return }
            if result == .unavailable && !review {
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
        if route == .relay && d.openRelayShortcut == true {
            worker = Task {
                guard current(token), stage == .waiting else { return }
                let opened = await services.openShortcut(.relay)
                guard current(token), stage == .waiting, !opened else { return }
                note = "请手动打开节点小宝，连接自定义组网后返回。"
            }
            return
        }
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
        save: Bool, input: () -> String
    ) async {
        stage = .authorizing
        defer {
            if token == request {
                services.invalidate()
                resetInput = UUID()
                stage = .idle
            }
        }
        do {
            let once = try await services.authorize(d, quick, save, input)
            guard current(token) else { return }
            services.invalidate()
            resetInput = UUID()
            guard !once.isEmpty, !once.utf8.contains(0), once.utf8.count <= 1024 else {
                throw AccessFailure.invalid
            }
            let previous = pending
            var next = RecoveryRecord(action: .unlock, started: Date(), route: RoutePlanner.select(d))
            next.origin = previous?.origin
            next.restartAt = previous?.started
            next.restartRoute = previous?.route
            guard updateTask(next) else { return }
            stage = .sending
            let result = await services.submit(d, once)
            guard current(token), var updated = snapshot else { return }
            outcome = result
            if [.normal, .unlocked, .uncertain].contains(result) {
                var ticket = pending
                ticket?.receipt = result.rawValue
                _ = updateTask(ticket)
                evidence = nil
                checkedAt = nil
            } else {
                _ = updateTask(previous)
            }
            if result == .wrongKey {
                updated.identityBlocked = true
                updated.drillAt = nil
                updated.drillRoute = nil
                record(updated)
            }
            if result == .refused && quick { needsManual.insert(d.id) }
            if paused {
                note = "请核对本次结果，手动检查启动状态。"
                return
            }
            if save && (result == .normal || result == .unlocked) {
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
                }
            }
            if !paused && [.unlocked, .normal, .uncertain].contains(result) {
                monitor.start(updated, repeating: true)
            }
        } catch {
            guard current(token) else { return }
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
        guard !busy, pending != nil, updateTask(nil) else { return }
        trialReturn = nil
        originalBoot = nil
        confirmedBoot = nil
        outcome = nil
        note = "跟踪已结束，配对保持有效。"
        resetInput = UUID()
        monitor.stop(clear: true)
        evidence = nil
        checkedAt = nil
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
        let token = UUID()
        request = token
        snapshot = d
        stage = .checking
        worker = Task {
            let result = await services.verify(d)
            guard current(token) else { return }
            guard result == .verified else {
                stage = .idle
                if result == .mismatch { _ = accept(result, d) }
                return
            }
            let marker = await services.bootMarker(d)
            guard current(token) else { return }
            stage = .idle
            if let marker, marker.count == 32, marker != old, updateTask(nil) {
                resetDesktop()
                trialReturn = nil
                outcome = nil
                evidence = .system
                checkedAt = Date()
                note = "已核实目标进入新一次启动，接收端已恢复。请单独确认 UU。"
            }
        }
    }

    func inspect(wait: Bool = false) {
        guard stage == .idle, let d = library.current, d.valid, d.identityBlocked != true else {
            return
        }
        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        resetInput = UUID()
        monitor.stop(clear: true)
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

    // A rehearsal observes an external restart and cannot reach restartApproval,
    // submit or restart. Never treat a TCP interruption as proof of a reboot.
    func rehearse() {
        guard stage == .idle, pending == nil, let d = library.current, d.valid, d.watch,
            d.hasReceiver, d.recovery == .managed, d.identityBlocked != true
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
        stage = .recovering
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
    private func waitForDesktop(_ token: UUID, _ d: Device, trial: Bool, interrupted: Bool) async {
        let sameRoute = pending?.route == RoutePlanner.select(d)
        var down = interrupted || (!trial && sameRoute && pending?.interrupted != nil)
        var sawSSH = false
        var checkedStage = false
        let end = ContinuousClock.now.advanced(by: .seconds(240))
        for i in 1...48 {
            guard current(token) else { return }
            if ContinuousClock.now >= end { break }
            note =
                down
                ? "已观察到断开，等待原主机与屏幕共享恢复 · \(i)/48"
                : (trial ? "现在请在现场从系统菜单重启。保持归航前台，先不要登录。" : "等待原连接断开 · \(i)/48")
            await services.rest()
            guard current(token) else { return }
            if ContinuousClock.now >= end { break }
            let check = await services.verify(d)
            guard current(token) else { return }
            if check == .unavailable {
                down = true
                transitionSeen = true
                if !trial, sameRoute, var r = pending, r.interrupted == nil {
                    r.interrupted = Date()
                    _ = updateTask(r)
                }
                if !checkedStage {
                    evidence = .down
                    checkedAt = Date()
                }
                continue
            }
            guard check == .verified else {
                _ = accept(check, d)
                return
            }
            guard down else { continue }
            sawSSH = true
            if !checkedStage {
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
                    note = "目标已进入桌面，无法据此证明登录前可用。请重新演练。"
                    stage = .idle
                    return
                }
            }
            let ready = await services.screen(d.endpoint)
            guard current(token) else { return }
            if !ready { continue }
            let finalCheck = await services.verify(d)
            guard current(token) else { return }
            if finalCheck == .unavailable { continue }
            guard accept(finalCheck, d) else { return }
            let now = Date()
            desktopEndpoint = d.endpoint
            desktopChecked = now
            if trial {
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
                ? "主机和屏幕共享已恢复。请从外网实际登录桌面，等待接收恢复，再点「仅检查状态」并登记。"
                : "原主机与屏幕共享已恢复。请打开桌面并登录，单独确认 UU。"
            return
        }
        stage = .idle
        note =
            !down
            ? "未观察到连接断开，无法确认重启。请检查文稿和权限。"
            : (sawSSH ? "主机曾恢复，但未确认屏幕共享可用。请核实系统与共享设置。" : "目标尚未返回。请检查登录前组网与认证重启准备状态。")
    }

    func requestRestart(expected: Device) {
        guard canRestart, let d = library.current, d == expected else { return }
        let token = UUID()
        resetDesktop()
        request = token
        snapshot = d
        paused = false
        resetInput = UUID()
        monitor.stop(clear: true)
        note = "正在核实重启条件"
        outcome = nil
        evidence = nil
        checkedAt = nil
        stage = .checking
        worker = Task {
            guard current(token) else { return }
            let check = await services.verify(d)
            guard current(token) else { return }
            if check == .unavailable {
                stage = .needsNetwork
                note = "尚未发起重启。请先恢复网络，复查后再确认。"
                if d.automaticPreparation { prepare(automatic: true) }
                return
            }
            guard accept(check, d) else { return }
            let boot = await services.evidence(d)
            guard current(token), noteEvidence(boot) else { return }
            guard boot == .system else {
                stage = .idle
                note = "未确认已配对的桌面接收端在线，未发起重启。"
                return
            }
            let value = await services.bootMarker(d)
            guard current(token) else { return }
            guard let marker = value, marker.count == 32 else {
                stage = .idle
                note = "未获得本次启动标识。请确认两端均已升级到 0.6、模式相同且接收未暂停。"
                return
            }
            if d.recovery == .managed {
                let ready = await services.screen(d.endpoint)
                guard current(token) else { return }
                guard ready else {
                    stage = .idle
                    note = "重启前未检测到屏幕共享，已停止。"
                    return
                }
                transitionSeen = false
                trialReturn = nil
            }
            stage = .authorizing
            do {
                var key = try await services.restartApproval(d)
                defer { key.resetBytes(in: 0..<key.count) }
                guard current(token) else { return }
                services.invalidate()
                guard key.count == 32,
                    updateTask(
                        RecoveryRecord(
                            action: .restart, started: Date(), route: RoutePlanner.select(d),
                            origin: marker))
                else {
                    stage = .idle
                    return
                }
                stage = .restarting
                let result = await services.restart(d, key, marker)
                guard current(token) else { return }
                if result == .accepted {
                    var r = pending
                    r?.acknowledged = true
                    _ = updateTask(r)
                } else if result != .uncertain {
                    stage = .idle
                    note = result == .changed ? "接收端身份已变化，未提交。" : "未获接收端确认，请检查两端版本、单机模式、配对和权限。"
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
                stage = .recovering
                note = "等待 Mac 重新上线。若已在目标端取消，请结束跟踪。"
                let tracked = snapshot ?? d
                worker = Task {
                    if tracked.recovery == .managed {
                        await waitForDesktop(token, tracked, trial: false, interrupted: false)
                    } else {
                        await follow(token, tracked, wait: true, afterRestart: true)
                    }
                }
            } catch {
                guard current(token) else { return }
                services.invalidate()
                stage = .idle
                note = "重启授权未完成，未提交请求。请检查本机身份验证与配对。"
            }
        }
    }
}
