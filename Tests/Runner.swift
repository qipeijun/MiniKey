import Foundation

@MainActor final class Sim {
    var checks: [Verification] = [.verified]
    var calls = [String]()
    var markers = [Data]()
    var grants = [PairingState]()
    var listResults: [UUID: Verification] = [:]
    var resolved: String?
    var persistOK = true
    var screens = [Bool]()
    var boots = [BootEvidence]()
    var countEvidence = false
    var restartResult = RestartResult.accepted
    var abortApproval = false
    var restartFailure: AccessFailure?
    var journal: RecoveryJournal?
    var response: Outcome = .unlocked
    var authError: AccessFailure?
    var saveOK = true
    var suspendAt = ""
    var pending: CheckedContinuation<Void, Never>?
    func step(_ label: String) async {
        calls.append(label)
        if label == suspendAt {
            await withCheckedContinuation { pending = $0 }
        }
    }
    func resume() {
        pending?.resume()
        pending = nil
    }
    /// 用一次真实的只读状态检查准备前置条件，保留原用例对后续重启调用次数的断言。
    func confirmOnline(_ flow: ConnectionCoordinator) async {
        checks.insert(.verified, at: 0)
        markers.insert(Data(repeating: 5, count: 32), at: 0)
        let previous = calls
        flow.refreshPresence(automatic: true)
        await Runner.until { !flow.busy }
        precondition(calls == previous + ["verify"] && flow.canRestart)
        calls = previous
    }
    func flow(_ d: Device) -> ConnectionCoordinator {
        let services = ConnectionServices(
            verify: { target in
                if let result = self.listResults[target.id] {
                    await self.step("list-" + target.name)
                    return result
                }
                precondition(target.endpoint == d.endpoint || target.endpoint == self.resolved)
                await self.step("verify")
                return self.checks.removeFirst()
            },
            authorize: { _, quick, _, input in
                await self.step("auth")
                if let error = self.authError { throw error }
                if quick {
                    self.calls.append("read")
                    return "fixture"
                }
                return input()
            }, invalidate: {},
            submit: { _, value in
                precondition(value == "fixture")
                await self.step("send")
                return self.response
            },
            enroll: { _, _ in
                self.calls.append("save")
                return self.saveOK
            },
            persist: { _ in self.persistOK },
            openShortcut: { route in
                self.calls.append(route.rawValue)
                return true
            },
            screen: { _ in
                self.calls.append("screen")
                return self.screens.isEmpty ? true : self.screens.removeFirst()
            },
            evidence: { _ in
                if self.countEvidence { await self.step("stage") }
                return self.boots.isEmpty ? .unknown : self.boots.removeFirst()
            },
            bootMarker: { _ in
                self.markers.isEmpty ? Data(repeating: 5, count: 32) : self.markers.removeFirst()
            },
            permission: { _ in self.grants.isEmpty ? .allowed : self.grants.removeFirst() },
            resolve: { _ in self.resolved },
            restartApproval: { _ in
                await self.step("approveRestart")
                if self.abortApproval { throw AccessFailure.cancelled }
                if let reason = self.restartFailure { throw reason }
                return Data(repeating: 7, count: 32)
            },
            restart: { d, key, marker in
                precondition(marker.count == 32)
                precondition(key.count == 32)
                if let journal = self.journal {
                    precondition(journal.get(d.id)?.action == .restart && journal.get(d.id)?.origin == marker)
                }
                await self.step("restart")
                return self.restartResult
            }, rest: { await Task.yield() })
        return ConnectionCoordinator(
            library: LibraryState(devices: [d], selected: d.id), services: services, journal: journal)
    }
}

@MainActor @main struct Runner {
    static let pin = "SHA256:" + String(repeating: "A", count: 43)
    static let mac = Device(
        name: "test", host: "192.168.1.20", user: "mini", pin: pin, watch: false, saved: true)
    static func until(_ predicate: () -> Bool) async {
        for _ in 0..<5000 {
            if predicate() { return }
            await Task.yield()
        }
        fatalError("timed out")
    }
    static func main() async {
        let handle = MKNewCheck()
        MKCancelCheck(handle)
        precondition(MKCheck(handle, mac.host, pin) == Verification.cancelled.rawValue)
        precondition(mac.valid && MKAddress("8.8.8.8", 0) == 0)
        try! pairingInvites()
        migration()
        await presenceTests()
        await relocationTests()
        await deviceListTests()
        await restartFeedbackTests()
        await recoveryTests()
        await trustTests()
        print("PASS C bridge, profile validation, v1/v2 migration and corrupt input preservation")

        for kind in [
            Verification.offline, .denied, .unavailable, .mismatch, .incompatible, .cancelled, .invalid,
        ] {
            let sim = Sim()
            sim.checks = [kind]
            let flow = sim.flow(mac)
            flow.begin(quick: true)
            await until { !flow.busy }
            precondition(sim.calls == ["verify"])
            if kind == .mismatch {
                var changed = flow.library.current!
                precondition(changed.identityBlocked == true)
                changed.route = .tail
                flow.replace(LibraryState(devices: [changed]))
                flow.begin(quick: true)
                precondition(flow.stage == .idle)
                sim.checks = [.verified]
                flow.begin(quick: false, review: true)
                await until { !flow.busy }
                precondition(
                    flow.library.current?.identityBlocked == false && sim.calls == ["verify", "verify"])
            }
        }
        print("PASS seven preflight failures, cross-route block and explicit review")
        for route in [Route.tail, .relay] {
            var d = mac
            d.route = route
            d.relay = "100.66.1.9"
            d.useShortcut = true
            d.openRelayShortcut = true
            let sim = Sim()
            sim.checks = [.unavailable, route == .tail ? .verified : .mismatch]
            let flow = sim.flow(d)
            flow.begin(quick: true)
            if route == .tail {
                await until { sim.calls.contains("tail") }
            } else {
                await until { flow.stage == .needsNetwork }
                flow.prepare()
                await until { sim.calls.contains("relay") }
            }
            flow.prepare(automatic: true)
            flow.leftApp()
            flow.returned()
            flow.returned()
            await until { flow.stage == .idle }
            precondition(sim.calls == ["verify", route.rawValue, "verify"])
            precondition((flow.library.current?.identityBlocked == true) == (route == .relay))
        }
        print("PASS bounded network preparation, one return check, no submission")
        for result in [Outcome.uncertain, .normal, .unlocked, .refused, .wrongKey, .challenge] {
            let sim = Sim()
            sim.response = result
            let flow = sim.flow(mac)
            flow.begin(quick: true)
            flow.begin(quick: true)
            await until { !flow.busy }
            precondition(flow.outcome == result)
            precondition(sim.calls == ["verify", "auth", "read", "send"])
            precondition(flow.library.current?.verifiedAt != nil)
            if result == .refused { precondition(flow.manualOnly) }
            if result == .wrongKey { precondition(flow.library.current?.identityBlocked == true) }
        }
        print("PASS double-tap, one credential read and one send, distinct outcomes")
        for error in [AccessFailure.missing, .denied, .unavailable, .cancelled] {
            let sim = Sim()
            sim.authError = error
            let flow = sim.flow(mac)
            flow.begin(quick: true)
            await until { !flow.busy }
            precondition(sim.calls == ["verify", "auth"] && flow.note == error.message)
        }
        for ok in [true, false] {
            var d = mac
            d.saved = false
            let sim = Sim()
            sim.saveOK = ok
            let flow = sim.flow(d)
            flow.begin(quick: false, save: true) { "fixture" }
            await until { !flow.busy }
            precondition(flow.library.current?.saved == ok && flow.outcome == .unlocked)
            precondition(sim.calls == ["verify", "auth", "send", "save"])
        }
        print("PASS authentication errors and explicit enrollment success/failure")
        for label in ["verify", "auth", "send"] {
            let sim = Sim()
            sim.suspendAt = label
            let flow = sim.flow(mac)
            flow.begin(quick: true)
            await until { sim.pending != nil }
            flow.leftApp()
            var b = mac
            b.id = UUID()
            let changed = flow.replace(LibraryState(devices: [b]))
            precondition(changed == (label != "send"))
            sim.resume()
            await until { !flow.busy }
            for _ in 0..<30 { await Task.yield() }
            if label == "send" {
                precondition(flow.outcome == .unlocked && sim.calls.filter { $0 == "send" }.count == 1)
            } else {
                precondition(
                    !sim.calls.contains("send") && flow.outcome == nil && flow.library.current == b)
            }
        }
        print("PASS late checks and approvals ignored, committed request cannot be resubmitted")
        var d = mac
        var count = 0
        let monitor = StartupMonitor(
            screen: { _ in
                count += 1
                return false
            }, pause: {})
        monitor.start(d, repeating: true)
        precondition(!monitor.running && count == 0)
        d.watch = true
        monitor.start(d, repeating: true)
        await until { !monitor.running }
        precondition(count == 10)
        monitor.start(d, repeating: false)
        await until { !monitor.running }
        precondition(count == 11)
        monitor.start(d, repeating: true)
        monitor.stop()
        await Task.yield()
        precondition(count == 11)
        print("PASS startup monitor disabled, capped, manual and stopped")
    }
    static func migration() {
        let suite = "test.MiniKey." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "personalMac.v1"
        let old = ["host": mac.host, "user": mac.user, "pin": mac.pin]
        defaults.set(try! JSONEncoder().encode(old), forKey: key)
        let one = LibraryState.load(defaults: defaults)
        precondition(one.current?.host == mac.host && one.persist(defaults: defaults))
        precondition(defaults.object(forKey: key) == nil)
        let v2 = LibraryState.load(defaults: defaults)
        precondition(v2.current == one.current && v2.current?.verifiedAt == nil)
        let corrupt = Data([0xff])
        defaults.set(corrupt, forKey: "devices.v2")
        precondition(!LibraryState().persist(defaults: defaults))
        precondition(defaults.data(forKey: "devices.v2") == corrupt)
        var d = mac
        d.lastVerifiedRoute = .relay
        d.verifiedAt = Date()
        d.relay = "100.66.1.9"
        precondition(d.endpoint == mac.host)
        d.automaticRoute = true
        precondition(d.endpoint == d.relay)
    }
}

extension Runner {
    static func recoveryTests() async {
        var d = mac
        d.mode = .gateway
        d.receiverKey = Data(repeating: 1, count: 32).base64EncodedString()
        let empty = Sim()
        var unpaired = d
        unpaired.receiverKey = nil
        let blocked = empty.flow(unpaired)
        blocked.requestRestart(expected: unpaired)
        precondition(empty.calls.isEmpty && !blocked.canRestart)
        d.drillAt = Date()
        d.drillRoute = d.route
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let sim = Sim()
        sim.countEvidence = true
        sim.journal = RecoveryJournal(url: file)
        sim.checks = [.verified, .unavailable, .verified, .verified]
        sim.boots = [.system, .locked, .locked]
        let flow = sim.flow(d)
        await sim.confirmOnline(flow)
        flow.requestRestart(expected: d)
        flow.requestRestart(expected: d)
        await until { !flow.busy }
        precondition(
            sim.calls == ["verify", "stage", "approveRestart", "restart", "verify", "verify", "stage"])
        precondition(flow.pending?.acknowledged == true && flow.evidence == .locked && !flow.canRestart)
        flow.begin(quick: true)
        await until { !flow.busy }
        precondition(
            flow.pending?.restartAt != nil && flow.pending?.receipt == Outcome.unlocked.rawValue)
        precondition(sim.calls.filter { $0 == "send" }.count == 1)
        let restored = Sim()
        restored.journal = RecoveryJournal(url: file)
        let relaunched = restored.flow(d)
        relaunched.begin(quick: true)
        relaunched.requestRestart(expected: d)
        precondition(!relaunched.canRestart && !relaunched.canUnlock && restored.calls.isEmpty)
        relaunched.confirmDesktop(uu: false)
        precondition(relaunched.pending?.uu == nil && relaunched.pending?.desktop != nil)
        relaunched.confirmDesktop(uu: true)
        precondition(relaunched.pending?.uu != nil)
        relaunched.finishTask()
        precondition(!relaunched.canRestart && RecoveryJournal(url: file).get(d.id) == nil)
        print(
            "PASS paired restart → offline → locked → explicit single unlock, durable recovery and separate desktop/UU"
        )
        for b in [BootEvidence.locked, .unknown, .changed, .receiverChanged, .down] {
            let sim = Sim()
            sim.boots = [b]
            let flow = sim.flow(d)
            await sim.confirmOnline(flow)
            flow.requestRestart(expected: d)
            await until { !flow.busy }
            precondition(sim.calls == ["verify"] && flow.pending == nil)
        }
        let online = Sim()
        online.boots = [.system]
        let up = online.flow(d)
        up.begin(quick: true)
        await until { !up.busy }
        precondition(up.evidence == .system && online.calls == ["verify"])
        let external = Sim()
        external.checks = [.unavailable, .verified]
        external.boots = [.locked]
        let follow = external.flow(d)
        follow.inspect(wait: true)
        await until { !follow.busy }
        precondition(follow.evidence == .locked && external.calls == ["verify", "verify"])
        print(
            "PASS missing pairing, ambiguous state, identity mismatch, booted skip and external recovery"
        )
        for cause in ["cancel", "auth", "network", "declined", "late", "unknown", "timeout"] {
            let sim = Sim()
            sim.boots = [.system, .unknown, .unknown]
            sim.checks = Array(repeating: .verified, count: 15)
            if cause == "cancel" { sim.abortApproval = true }
            if cause == "auth" { sim.suspendAt = "approveRestart" }
            if cause == "network" { sim.checks = [.unavailable] }
            if cause == "declined" { sim.restartResult = .denied }
            if cause == "late" { sim.suspendAt = "restart" }
            if cause == "unknown" { sim.restartResult = .uncertain }
            if cause == "timeout" { sim.checks = [.verified] + Array(repeating: .unavailable, count: 24) }
            let flow = sim.flow(d)
            await sim.confirmOnline(flow)
            flow.requestRestart(expected: d)
            if !sim.suspendAt.isEmpty {
                await until { sim.pending != nil }
                flow.leftApp()
                sim.resume()
            }
            await until { !flow.busy }
            let sends = sim.calls.filter { $0 == "restart" }.count
            precondition(sends == (["cancel", "auth", "network"].contains(cause) ? 0 : 1))
            precondition(!sim.calls.contains("read") && !sim.calls.contains("send"))
            if ["unknown", "late", "timeout"].contains(cause) {
                precondition(flow.pending != nil && !flow.canRestart)
            }
            if cause == "timeout" { precondition(sim.calls.filter { $0 == "verify" }.count == 25) }
        }
        print(
            "PASS interrupted approval, network failure, denied request, late ACK, missing ACK and timeout without retry"
        )
        var managed = d
        managed.mode = .managed
        managed.route = .tail
        managed.drillRoute = .tail
        managed.host = "100.65.1.11"
        precondition(managed.valid && !managed.rehearsed)
        managed.watch = true
        precondition(!managed.rehearsed)  // migrated manual-only 0.4 confirmation
        managed.registeredBoot = Data(repeating: 5, count: 32)
        managed.observedReturn = managed.drillAt
        precondition(managed.rehearsed)
        await singleTests(managed)
        let managedSim = Sim()
        managedSim.checks = [.verified, .unavailable, .verified, .verified]
        managedSim.boots = [.system, .unknown]
        let single = managedSim.flow(managed)
        await managedSim.confirmOnline(single)
        single.requestRestart(expected: managed)
        await until { !single.busy }
        precondition(single.pending?.acknowledged == true && single.library.current?.rehearsed == true)
        precondition(single.pending?.returned != nil)
        managedSim.checks = [.verified, .verified]
        managedSim.markers = [Data(repeating: 5, count: 32), Data(repeating: 7, count: 32)]
        single.reconcile()
        await until { !single.busy }
        precondition(single.pending != nil && !single.canRestart)
        single.reconcile()
        await until { !single.busy }
        precondition(single.canRestart && single.pending == nil && single.library.current!.rehearsed)
        precondition(managedSim.calls.filter { $0 == "restart" }.count == 1)
        print(
            "PASS same boot keeps pending, changed boot clears only after pinned reconciliation without resending"
        )
        var mapped = d
        mapped.route = .relay
        mapped.drillRoute = .relay
        mapped.relay = "100.66.1.33"
        mapped.openRelayShortcut = true
        mapped.promptRelayOnFailure = true
        let reconnect = Sim()
        reconnect.checks = [.unavailable, .verified]
        reconnect.boots = [.system]
        let retry = reconnect.flow(mapped)
        await reconnect.confirmOnline(retry)
        retry.requestRestart(expected: mapped)
        await until { reconnect.calls.contains("relay") }
        retry.leftApp()
        retry.returned()
        await until { !retry.busy }
        precondition(reconnect.calls == ["verify", "relay", "verify"] && retry.pending == nil)
        let cancelled = Sim()
        cancelled.suspendAt = "verify"
        let suspended = cancelled.flow(d)
        suspended.inspect(wait: true)
        await until { cancelled.pending != nil }
        suspended.leftApp()
        cancelled.resume()
        for _ in 0..<30 { await Task.yield() }
        cancelled.suspendAt = ""
        cancelled.checks = [.verified]
        cancelled.boots = [.locked]
        suspended.returned()
        await until { !suspended.busy }
        precondition(cancelled.calls == ["verify", "verify"] && suspended.evidence == .locked)
        print(
            "PASS managed reusable pairing, automatic relay return without reboot, foreground check-only resume"
        )
        try! Data("bad".utf8).write(to: file)
        let corrupt = Sim()
        corrupt.journal = RecoveryJournal(url: file)
        let bad = corrupt.flow(d)
        bad.requestRestart(expected: d)
        bad.begin(quick: true)
        precondition(corrupt.calls.isEmpty)
        let writeFails = Sim()
        writeFails.journal = RecoveryJournal(url: file.appendingPathComponent("blocked.json"))
        writeFails.boots = [.system]
        let noWrite = writeFails.flow(d)
        await writeFails.confirmOnline(noWrite)
        noWrite.requestRestart(expected: d)
        await until { !noWrite.busy }
        precondition(!writeFails.calls.contains("restart"))
        let json = try! DeviceTransfer(d).encode()
        let draft = DeviceTransfer.draft(from: json)!
        precondition(
            draft.id != d.id && !draft.saved && draft.pin.isEmpty && !draft.hasReceiver
                && !draft.rehearsed)
        precondition(!json.contains(d.pin) && !json.contains(d.receiverKey!))
        precondition(DeviceTransfer.draft(from: "bad") == nil)
        var overlay = d
        overlay.host = "100.70.1.2"
        overlay.route = .tail
        overlay.automaticRoute = false
        overlay.mode = .managed
        let imported = DeviceTransfer.draft(from: try! DeviceTransfer(overlay).encode())!
        precondition(imported.host == overlay.host && imported.recovery == .untested && !imported.valid)
        overlay.host = "8.8.8.8"
        precondition(DeviceTransfer.draft(from: try! DeviceTransfer(overlay).encode()) == nil)
        print("PASS journal corruption/write failure and untrusted non-credential import")
    }
}

extension Runner {
    static func singleTests(_ original: Device) async {
        var d = original
        d.route = .netbird
        d.drillRoute = nil
        d.observedReturn = nil
        d.drillAt = nil
        precondition(d.valid && !d.rehearsed)
        let imported = DeviceTransfer.draft(from: try! DeviceTransfer(d).encode())!
        precondition(
            imported.route == .netbird && imported.recovery == .untested && !imported.hasReceiver)
        let sim = Sim()
        sim.checks = [.verified, .verified, .unavailable, .verified, .verified, .verified, .verified]
        sim.boots = [.system, .unknown, .system]
        sim.markers = [Data(repeating: 8, count: 32)]
        sim.screens = [true, false, true]
        let f = sim.flow(d)
        f.rehearse()
        f.rehearse()
        await until { !f.busy }
        precondition(f.trialReturn != nil && f.mayOpen(f.library.current!))
        precondition(!f.mayOpen(f.library.current!, now: Date().addingTimeInterval(91)))
        precondition(!f.mayRegister(f.library.current!) && !f.canRestart)
        f.inspect()
        await until { !f.busy }
        var verified = f.library.current!
        precondition(
            f.mayRegister(verified) && !f.mayRegister(verified, now: Date().addingTimeInterval(1201)))
        verified.registeredBoot = f.confirmedBoot
        verified.observedReturn = f.trialReturn
        verified.drillAt = Date()
        verified.drillRoute = .netbird
        precondition(f.replace(LibraryState(devices: [verified])) && !f.canRestart)
        precondition(
            !sim.calls.contains("send") && !sim.calls.contains("restart") && !sim.calls.contains("auth"))
        print(
            "PASS NetBird rehearsal, delayed screen, explicit registration, no secrets or reboot, expiry and import"
        )

        for fault in ["noBreak", "locked", "pinChange", "noScreen", "lateChange", "signedIn", "lost"] {
            let s = Sim()
            s.checks = [.verified, .unavailable, .verified, .verified]
            s.boots = [.system, .unknown]
            switch fault {
            case "noBreak": s.checks = Array(repeating: .verified, count: 49)
            case "locked": s.boots = [.system, .locked]
            case "pinChange": s.checks[2] = .mismatch
            case "lateChange": s.checks[3] = .mismatch
            case "noScreen":
                s.checks += Array(repeating: .verified, count: 49)
                s.screens = [true] + Array(repeating: false, count: 49)
            case "signedIn": s.boots = [.system, .system]
            default: s.checks = [.verified] + Array(repeating: .unavailable, count: 48)
            }
            let scenario = s.flow(d)
            scenario.rehearse()
            await until { !scenario.busy }
            precondition(
                scenario.trialReturn == nil && scenario.desktopEndpoint == nil)
            if fault.contains("Change") {
                precondition(scenario.library.current?.identityBlocked == true)
            }
        }
        print(
            "PASS no outage, locked disk, changed host before or after RFB, login already completed, outage and RFB timeout"
        )
        let unchanged = Sim()
        unchanged.checks = [.verified, .unavailable, .verified, .verified, .verified]
        unchanged.boots = [.system, .unknown, .system]
        let same = unchanged.flow(d)
        same.rehearse()
        await until { !same.busy }
        same.inspect()
        await until { !same.busy }
        precondition(same.confirmedBoot == nil && !same.mayRegister(same.library.current!))
        let stale = Sim()
        stale.boots = [.system]
        stale.markers = [Data()]
        let different = stale.flow(verified)
        await stale.confirmOnline(different)
        different.requestRestart(expected: verified)
        await until { !different.busy }
        precondition(!stale.calls.contains("approveRestart") && !stale.calls.contains("restart"))
        precondition(
            d.desktopURL(isPhone: true)?.absoluteString
                == "jump://?host=100.65.1.11&protocol=vnc&port=5900")
        precondition(d.desktopURL(isPhone: false)?.absoluteString == "vnc://100.65.1.11")
        var invalid = d
        invalid.identityBlocked = true
        precondition(invalid.desktopURL(isPhone: true) == nil)
        print(
            "PASS unchanged boot, missing live marker, private-only credential-free desktop handoff"
        )
        let denied = Sim()
        denied.boots = [.system]
        denied.screens = [false]
        let blocked = denied.flow(verified)
        await denied.confirmOnline(blocked)
        blocked.requestRestart(expected: verified)
        await until { !blocked.busy }
        precondition(!denied.calls.contains("approveRestart") && !denied.calls.contains("restart"))
        let unknown = Sim()
        let u = unknown.flow(d)
        u.begin(quick: true)
        await until { !u.busy }
        precondition(!unknown.calls.contains("auth") && !unknown.calls.contains("send"))
        print(
            "PASS preflight stops before approval on missing RFB and suppresses password on unknown managed stage"
        )
    }
}

extension Runner {
    static func trustTests() async {
        func key(_ id: UInt8) -> String { Data(repeating: id, count: 32).base64EncodedString() }
        let a = TrustedController(name: "iPhone", key: key(1))
        let b = TrustedController(name: "MacBook", key: key(2))
        let grant = ReceiverTrust(
            version: 1, ip: "100.70.0.5", receiver: key(3), managed: true, paused: false, peers: [a, b])
        let raw = try! JSONEncoder().encode(grant)
        var restored = try! JSONDecoder().decode(ReceiverTrust.self, from: raw)
        precondition(restored == grant && restored.permits(a.key) && restored.permits(b.key))
        restored.paused = true
        precondition(!restored.permits(a.key))
        restored.paused = false
        let reduced = restored.removing(a.key)!
        precondition(!reduced.permits(a.key) && reduced.permits(b.key) && reduced.removing(b.key) == nil)
        restored.peers.append(a)
        precondition(!restored.valid)
        restored.peers = [TrustedController(name: "self", key: grant.receiver)]
        precondition(!restored.valid)
        restored.peers = (10...18).map { TrustedController(name: "test", key: key(UInt8($0))) }
        precondition(!restored.valid)
        print(
            "PASS durable trust, pause, separate revocation, last key removal, duplicates, self and capacity")
        var d = mac
        d.mode = .managed
        d.watch = true
        d.receiverKey = grant.receiver
        let s = Sim()
        s.journal = RecoveryJournal()
        var flow = s.flow(d)
        for i in 1...2 {
            s.checks = [.verified, .unavailable, .verified, .verified]
            s.boots = [.system, .unknown]
            s.markers = Array(repeating: Data(repeating: UInt8(i), count: 32), count: 2)
            if !flow.canRestart { await s.confirmOnline(flow) }
            precondition(flow.canRestart && !flow.library.current!.rehearsed)
            let target = flow.library.current!
            flow.requestRestart(expected: target)
            flow.requestRestart(expected: target)
            await until { !flow.busy }
            precondition(flow.pending?.origin == Data(repeating: UInt8(i), count: 32))
            flow = s.flow(d)
            s.checks = [.verified]
            s.markers = [Data(repeating: UInt8(i + 1), count: 32)]
            flow.reconcile()
            await until { !flow.busy }
            precondition(flow.canRestart && flow.pending == nil)
        }
        precondition(s.calls.filter { $0 == "approveRestart" }.count == 2)
        precondition(s.calls.filter { $0 == "restart" }.count == 2)
        precondition(!s.calls.contains("send") && !s.calls.contains("read"))
        print(
            "PASS two successive boots with one pairing, fresh biometric callback per request, duplicate taps and cold resume"
        )
    }
}

extension Runner {
    static func pairingInvites() throws {
        let key = Data(repeating: 13, count: 32).base64EncodedString()
        let defaultPin = pin
        func code(_ host: String, _ route: Route, managed: Bool = false, fingerprint: String? = defaultPin,
            receiver: String = key) throws -> String {
            try PairingInvite(name: "Mac", host: host, user: "mini", route: route, managed: managed,
                receiver: receiver, fingerprint: fingerprint).encode()
        }
        let lan = "192.168.1.4"
        let overlay = "100.70.1.2"
        let payload = try code(lan, .home)
        let device = PairingInvite.decode(payload)!.draft
        precondition(device.valid && device.hasReceiver && device.recovery == .gateway)
        precondition(!device.saved && !device.rehearsed && device.drillAt == nil)
        precondition(DeviceTransfer.draft(from: payload) == nil)
        precondition(PairingInvite.decode(try! DeviceTransfer(device).encode()) == nil)
        var relay = PairingInvite.decode(try code(lan, .relay))!.draft
        precondition(!relay.valid && relay.relay.isEmpty)
        relay.relay = overlay
        precondition(relay.valid && relay.endpoint == overlay)
        let tail = PairingInvite.decode(try code(overlay, .tail, managed: true))!.draft
        precondition(tail.valid && tail.recovery == .managed && !tail.rehearsed)
        let missing = PairingInvite.decode(try code(lan, .home, fingerprint: nil))!.draft
        precondition(!missing.valid && missing.pin.isEmpty)
        for invalid in try [code(overlay, .tail), code("8.8.8.8", .home), code(lan, .home, receiver: "bad"),
            code(lan, .home, fingerprint: "bad"), code(lan, .home, fingerprint: pin + "\0"),
            payload.replacingOccurrences(of: "MiniKeyPair:1:", with: "MiniKeyPair:2:"), String(repeating: "A", count: 2050)] {
            precondition(PairingInvite.decode(invalid) == nil)
        }
        print("PASS 配对码预填、线路限制、节点小宝映射、缺失指纹和非法输入")
    }
}

extension Runner {
    static func presenceTests() async {
        var d = mac
        d.mode = .gateway
        d.receiverKey = Data(repeating: 1, count: 32).base64EncodedString()
        let offline = Sim()
        offline.checks = [.unavailable]
        let lost = offline.flow(d)
        lost.requestRestart(expected: d)
        precondition(!lost.canRestart && offline.calls.isEmpty)
        lost.refreshPresence()
        lost.refreshPresence()
        await until { !lost.busy }
        lost.requestRestart(expected: d)
        lost.refreshPresence()
        precondition(!lost.canRestart && lost.evidence == .down && offline.calls == ["verify"])

        let unconfirmed = Sim()
        unconfirmed.markers = [Data()]
        let host = unconfirmed.flow(d)
        host.refreshPresence()
        await until { !host.busy }
        precondition(host.evidence == .unknown && !host.canRestart)

        let sim = Sim()
        let active = sim.flow(d)
        await sim.confirmOnline(active)
        precondition(!active.online(at: active.checkedAt!.addingTimeInterval(30)))
        active.refreshPresence(automatic: true)
        precondition(sim.calls.isEmpty)
        var other = d
        other.id = UUID()
        precondition(active.replace(LibraryState(devices: [other])))
        precondition(!active.canRestart && active.checkedAt == nil)
        active.requestRestart(expected: d)
        precondition(sim.calls.isEmpty)

        for marker in [Data(), Data(repeating: 6, count: 32)] {
            let changed = Sim()
            let controller = changed.flow(d)
            await changed.confirmOnline(controller)
            changed.boots = [.system]
            changed.markers = [Data(repeating: 5, count: 32), marker]
            controller.requestRestart(expected: d)
            await until { !controller.busy }
            precondition(changed.calls == ["verify", "approveRestart"])
            precondition(controller.pending == nil && !controller.canRestart)
        }
        let sending = Sim()
        sending.boots = [.system]
        sending.suspendAt = "restart"
        sending.restartResult = .denied
        let waiting = sending.flow(d)
        await sending.confirmOnline(waiting)
        waiting.requestRestart(expected: d)
        await until { sending.pending != nil }
        precondition(waiting.stage == .restarting && waiting.committed && waiting.pending?.acknowledged == false)
        waiting.requestRestart(expected: waiting.library.current!)
        waiting.refreshPresence()
        precondition(sending.calls.filter { $0 == "restart" }.count == 1)
        sending.resume()
        await until { !waiting.busy }
        precondition(waiting.pending == nil && !waiting.canRestart && waiting.coolingDown)
        print("PASS 未检查、离线、重复刷新、过期、切换设备和认证后断开或启动变化均不下发")
        print("PASS 等待回执时保持发送状态、拦截重复点击，明确拒绝后要求重新检查")
    }
}

extension Runner {
    static func relocationTests() async {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let controller = Data(repeating: 2, count: 32).base64EncodedString()
        let json = #"{"BackendState":"Running","Self":{"ID":"node","TailscaleIPs":["100.90.0.2","fd00::1"],"DNSName":"Mini.example.ts.net."},"CurrentTailnet":{"MagicDNSEnabled":true}}"#
        let node = TailNode.decode(Data(json.utf8))!
        precondition(node.dns == "mini.example.ts.net" && node.ip == "100.90.0.2")
        precondition(TailNode.decode(Data(json.replacingOccurrences(of: "true", with: "false").utf8))?.dns == nil)
        for name in ["x.y.ts.net.attacker", "bad..ts.net", "-x.y.ts.net", "host.local", "x/y.a.ts.net"] {
            precondition(!PairingInvite.validDNS(name))
        }
        var trust = ReceiverTrust(version: 1, ip: "100.90.0.1", receiver: key, managed: true,
            paused: false, peers: [TrustedController(name: "phone", key: controller)],
            tailNodeID: "node", preferredRoute: .tail)
        let changed = trust.following(node)!
        precondition(changed.ip == node.ip && changed.peers == trust.peers)
        precondition(trust.following(TailNode(id: "other", ip: node.ip, dns: node.dns)) == nil)
        trust.paused = true
        precondition(trust.following(node) == nil)
        let invite = PairingInvite(name: "mini", host: node.ip, user: mac.user, route: .tail, managed: true,
            receiver: key, fingerprint: mac.pin, token: controller, magicDNS: node.dns)
        var d = invite.draft
        d.host = trust.ip
        d.saved = true
        d.controllerKey = controller
        let merged = invite.merging([d])!
        precondition(invite.canConnectAfterScan(merged))
        var oldCode = invite
        oldCode.token = nil
        precondition(!oldCode.canConnectAfterScan(merged))
        let relayCode = PairingInvite(name: "test", host: mac.host, user: mac.user,
            route: .relay, managed: false, receiver: key, fingerprint: mac.pin, token: controller)
        var relay = relayCode.draft
        precondition(!relayCode.canConnectAfterScan(relay))
        relay.relay = "10.1.1.9"
        precondition(relayCode.canConnectAfterScan(relay))
        relay.identityBlocked = true
        precondition(!relayCode.canConnectAfterScan(relay))
        precondition(merged.id == d.id && merged.saved && merged.host == node.ip && merged.controllerKey == controller)
        var other = d
        other.pin = "SHA256:" + String(repeating: "B", count: 43)
        precondition(invite.merging([other]) == nil && invite.merging([d, d]) == nil)
        for scenario in ["ok", "ssh", "marker", "revoked", "storage", "oldMismatch", "public", "wrongReceiver"] {
            let sim = Sim()
            sim.checks = [scenario == "oldMismatch" ? .mismatch : .unavailable,
                scenario == "ssh" ? .mismatch : .verified]
            sim.resolved = scenario == "public" ? "8.8.8.8" : node.ip
            if scenario == "marker" { sim.markers = [Data()] }
            if scenario == "revoked" { sim.grants = [.denied] }
            if scenario == "wrongReceiver" { sim.grants = [.changed] }
            sim.persistOK = scenario != "storage"
            let flow = sim.flow(d)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(flow.library.current?.host == (scenario == "ok" ? node.ip : d.host))
            precondition(flow.library.current?.id == d.id && flow.library.current?.saved == true)
            precondition(flow.canRestart == (scenario == "ok"))
            precondition(sim.calls == (["oldMismatch", "public"].contains(scenario) ? ["verify"] : ["verify", "verify"]))
        }
        for grants: [PairingState] in [[.unknown], [.denied], [.allowed, .denied], [.allowed, .allowed, .denied]] {
            let sim = Sim()
            sim.checks = [.verified, .verified]
            sim.grants = grants
            sim.boots = [.system]
            let flow = sim.flow(d)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(flow.online() && flow.canRestart == (grants.first == .allowed))
            flow.requestRestart(expected: d)
            await until { !flow.busy }
            precondition(flow.pending == nil && !sim.calls.contains("restart") && !flow.canRestart)
        }
        print("PASS 同一节点换址、重复扫码复用身份、暂停及换节点保护、指纹和授权失败保留原址")
        print("PASS 在线与授权分离，重启前和生物认证期间撤权均不下发")
    }
}

extension Runner {
    static func deviceListTests() async {
        var first = mac
        first.mode = .gateway
        first.receiverKey = Data(repeating: 3, count: 32).base64EncodedString()
        var second = first
        second.id = UUID()
        second.host = "192.168.1.21"
        second.name = "other"
        var third = first
        third.id = UUID()
        third.host = "192.168.1.22"
        third.name = "offline"
        let sim = Sim()
        sim.listResults = [second.id: .verified, third.id: .unavailable]
        let flow = sim.flow(first)
        let devices = LibraryState(devices: [first, second, third], selected: first.id)
        precondition(flow.replace(devices))
        sim.suspendAt = "list-other"
        let checking = Task { await flow.refreshDevices() }
        await until { sim.pending != nil }
        await flow.refreshDevices(force: true)
        sim.resume()
        await checking.value
        precondition(sim.calls.sorted() == ["list-offline", "list-other"])
        precondition(flow.library.current == first && !flow.canRestart)
        let result = flow.lastCheck(second)!
        precondition(result.evidence == .system && result.permission == .allowed)
        precondition(!result.fresh(at: result.date.addingTimeInterval(30)))
        precondition(flow.lastCheck(third)?.evidence == .down)
        await flow.refreshDevices(force: true)
        precondition(sim.calls.count == 2)
        precondition(flow.selectDevice(second) && flow.library.current == second)
        precondition(!flow.canRestart && flow.checkedAt == nil)
        flow.refreshPresence(automatic: true)
        await until { sim.pending != nil }
        precondition(flow.selectDevice(first))
        sim.resume()
        await Task.yield()
        precondition(!flow.canRestart && flow.checkedAt == nil && flow.library.current == first)
        let stale = Task { await flow.refreshDevices(force: true) }
        await until { sim.pending != nil }
        var edited = devices
        edited.devices[1].host = "192.168.1.23"
        precondition(flow.replace(edited))
        sim.resume()
        await stale.value
        precondition(flow.lastCheck(edited.devices[1]) == nil && flow.checkingDevices.isEmpty)
        precondition(!flow.selectDevice(second))
        precondition(!sim.calls.contains("restart") && !sim.calls.contains("auth"))
        print("PASS 多设备独立状态、并发刷新去重、切换不继承权限、地址编辑后忽略旧回执")
    }
}

extension Runner {
    static func restartFeedbackTests() async {
        var d = mac
        d.mode = .gateway
        d.receiverKey = Data(repeating: 5, count: 32).base64EncodedString()
        for reason in [AccessFailure.missing, .unavailable, .denied, .invalid, .cancelled] {
            let sim = Sim()
            sim.boots = [.system]
            sim.restartFailure = reason
            let flow = sim.flow(d)
            await sim.confirmOnline(flow)
            flow.requestRestart(expected: d)
            await until { !flow.busy }
            precondition(flow.pending == nil && !sim.calls.contains("restart"))
            precondition(flow.note.contains("未发送") && flow.note.contains(reason.restartReason))
            flow.report("新的状态")
            precondition(flow.restartError?.contains(reason.restartReason) == true)
            flow.dismissRestartError()
            precondition(flow.restartError == nil)
        }
        print("PASS 生物识别、钥匙串与配对异常分别提示，均明确未发送")
    }
}
