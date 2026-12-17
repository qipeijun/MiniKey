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
    var localAddresses: [String] = []
    var wifiAvailable = true
    var submittedHosts: [String] = []
    var desktopHosts: [String] = []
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
                precondition(target.endpoint == d.endpoint || target.endpoint == self.resolved ||
                    self.localAddresses.contains(target.endpoint))
                await self.step("verify")
                precondition(!self.checks.isEmpty, "未预期的复查 \(self.calls.suffix(14))")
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
            submit: { target, value in
                precondition(value == "fixture")
                self.submittedHosts.append(target.host)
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
            screen: { host in
                precondition(!self.localAddresses.contains(host))
                self.calls.append("screen")
                return self.screens.isEmpty ? true : self.screens.removeFirst()
            },
            wifiScreen: { host in
                precondition(self.localAddresses.contains(host) && self.wifiAvailable)
                self.desktopHosts.append(host)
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
            receiverApproval: { _, operation in
                switch operation {
                case .test: await self.step("approveTest")
                case .rehearsal: await self.step("approveRehearsal")
                case .restart: await self.step("approveRestart")
                }
                if self.abortApproval { throw AccessFailure.cancelled }
                if let reason = self.restartFailure { throw reason }
                return Data(repeating: 7, count: 32)
            },
            testConnection: { _, key, marker in
                precondition(marker.count == 32 && key.count == 32)
                await self.step("test")
                return (self.restartResult, self.localAddresses)
            },
            onWiFi: { self.wifiAvailable && self.localAddresses.contains($0) },
            restart: { d, key, marker in
                precondition(marker.count == 32)
                precondition(key.count == 32)
                if let journal = self.journal {
                    precondition(journal.get(d.id)?.action == .restart && journal.get(d.id)?.origin == marker)
                }
                await self.step("restart")
                return self.restartResult
            }, rest: {
                if self.suspendAt == "wait" { await self.step("wait") }
                else { await Task.yield() }
            })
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
        precondition(MKCheck(handle, mac.host, pin, 0) == Verification.cancelled.rawValue)
        precondition(mac.valid && MKAddress("8.8.8.8", 0) == 0)
        try! pairingInvites()
        migration()
        await presenceTests()
        await relocationTests()
        await deviceListTests()
        await connectionTestFlow()
        await onSiteRehearsal()
        await lateRehearsalRecovery()
        await wifiRecoveryTests()
        restartCountdown()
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
        for blocked in [false, true] {
            var d = mac
            d.route = .tail
            d.useShortcut = true
            let sim = Sim()
            sim.checks = [.unavailable, blocked ? .mismatch : .verified]
            let flow = sim.flow(d)
            flow.begin(quick: true)
            await until { sim.calls.contains("tail") }
            flow.prepare(automatic: true)
            flow.leftApp()
            flow.returned()
            flow.returned()
            await until { flow.stage == .idle }
            precondition(sim.calls == ["verify", "tail", "verify"])
            precondition((flow.library.current?.identityBlocked == true) == blocked)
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
        d.lastVerifiedRoute = .tail
        d.verifiedAt = Date()
        precondition(RoutePlanner.select(d) == .home)
        d.automaticRoute = true
        precondition(RoutePlanner.select(d) == .tail)
        for removed in ["relay", "netbird"] {
            var original = mac
            original.id = UUID()
            let library = LibraryState(devices: [original, mac], selected: original.id)
            var object = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as! [String: Any]
            var devices = object["devices"] as! [[String: Any]]
            devices[0]["route"] = removed
            devices[0]["relay"] = "100.66.1.9"
            devices[0]["automaticRoute"] = true
            devices[0]["lastVerifiedRoute"] = "home"
            devices[0]["verifiedAt"] = 10
            object["devices"] = devices
            defaults.set(try! JSONSerialization.data(withJSONObject: object), forKey: "devices.v2")
            let migrated = LibraryState.load(defaults: defaults)
            precondition(migrated.current?.id == original.id && migrated.current?.valid == false)
            precondition(migrated.devices.last == mac && migrated.persist(defaults: defaults))
            precondition(LibraryState.load(defaults: defaults).devices == migrated.devices)
            let legacy = try! DeviceTransfer(mac).encode().replacingOccurrences(of: "home", with: removed)
            precondition(DeviceTransfer.draft(from: legacy) == nil)
        }
        print("PASS 旧线路停止连接，设备库可读写，其他设备不受影响")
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
        managed.connectionTestedAt = Date()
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
        mapped.route = .tail
        mapped.drillRoute = .tail
        mapped.useShortcut = true
        let reconnect = Sim()
        reconnect.checks = [.unavailable, .verified]
        reconnect.boots = [.system]
        let retry = reconnect.flow(mapped)
        await reconnect.confirmOnline(retry)
        retry.requestRestart(expected: mapped)
        await until { reconnect.calls.contains("tail") }
        retry.leftApp()
        retry.returned()
        await until { !retry.busy }
        precondition(reconnect.calls == ["verify", "tail", "verify"] && retry.pending == nil)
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
            "PASS managed reusable pairing, automatic Tailscale return without reboot, foreground check-only resume"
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
        d.route = .tail
        d.drillRoute = nil
        d.observedReturn = nil
        d.drillAt = nil
        precondition(d.valid && !d.rehearsed)
        let observing = Sim()
        observing.boots = [.system]
        observing.suspendAt = "wait"
        let observation = observing.flow(d)
        observation.rehearse()
        await until { observing.pending != nil }
        precondition(!observation.transitionSeen && observation.stage != .recovering,
            "Mac 还在线，等待现场操作时不能显示等待重新上线")
        precondition(observation.pending == nil && !observing.calls.contains("restart"))
        observation.cancel()
        observing.resume()
        let imported = DeviceTransfer.draft(from: try! DeviceTransfer(d).encode())!
        precondition(
            imported.route == .tail && imported.recovery == .untested && !imported.hasReceiver)
        let sim = Sim()
        sim.checks = [.verified, .verified, .unavailable, .verified, .verified, .verified, .verified]
        sim.boots = [.system, .unknown, .unknown, .system]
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
        verified.drillRoute = .tail
        precondition(f.replace(LibraryState(devices: [verified])) && !f.canRestart)
        precondition(
            !sim.calls.contains("send") && !sim.calls.contains("restart") && !sim.calls.contains("auth"))
        print(
            "PASS Tailscale rehearsal, delayed screen, explicit registration, no secrets or reboot, expiry and import"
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
        let directCode = try code(overlay, .tail)
        let direct = PairingInvite.decode(directCode)?.draft
        precondition(direct?.valid == true && direct?.recovery == .untested, "Tailscale 直连应允许配对但不授予重启")
        precondition(Route.allCases == [.home, .tail])
        let payload = try code(lan, .home)
        let device = PairingInvite.decode(payload)!.draft
        precondition(device.valid && device.hasReceiver && device.recovery == .gateway)
        precondition(!device.saved && !device.rehearsed && device.drillAt == nil)
        precondition(DeviceTransfer.draft(from: payload) == nil)
        precondition(PairingInvite.decode(try! DeviceTransfer(device).encode()) == nil)
        for oldRoute in ["relay", "netbird"] {
            precondition(PairingInvite.decode(payload.replacingOccurrences(of: "home", with: oldRoute)) == nil)
        }
        let interfaces = [
            LocalInterfaceAddress(iface: "utun0", ip: "10.1.1.1", network: nil),
            LocalInterfaceAddress(iface: "en0", ip: lan, network: "Wi-Fi"),
            LocalInterfaceAddress(iface: "utun5", ip: overlay, network: "Tailscale")]
        precondition(ReceiverPath.direct.choices(interfaces, node: nil).map(\.ip) == [overlay])
        for path in [ReceiverPath.lan, .subnet] {
            precondition(path.choices(interfaces, node: nil).map(\.ip) == [lan])
        }
        let other = TailNode(id: "other", ip: "100.70.1.3", dns: nil)
        precondition(ReceiverPath.direct.choices(interfaces, node: other).isEmpty)
        let subnet = PairingInvite.decode(try code(lan, .tail))!
        precondition(subnet.mode == .gateway && subnet.failureMessage(.unavailable).contains("子网路由"))
        precondition(subnet.failureMessage(.denied).contains("本地网络"))
        precondition(subnet.failureMessage(.offline).contains("联网"))
        precondition(subnet.failureMessage(.mismatch).contains("指纹"))
        var gateway = direct!
        gateway.mode = .gateway
        precondition(!gateway.valid)
        print("PASS 未知隧道排除、局域网与 Tailscale 直连和子网选择、旧码拒绝")
        let tail = PairingInvite.decode(try code(overlay, .tail, managed: true))!.draft
        precondition(tail.valid && tail.recovery == .managed && !tail.rehearsed)
        let missing = PairingInvite.decode(try code(lan, .home, fingerprint: nil))!.draft
        precondition(!missing.valid && missing.pin.isEmpty)
        for invalid in try [code(overlay, .home), code("8.8.8.8", .home), code(lan, .home, receiver: "bad"),
            code(lan, .home, fingerprint: "bad"), code(lan, .home, fingerprint: pin + "\0"),
            payload.replacingOccurrences(of: "MiniKeyPair:1:", with: "MiniKeyPair:2:"), String(repeating: "A", count: 2050)] {
            precondition(PairingInvite.decode(invalid) == nil)
        }
        print("PASS 配对码预填、线路限制、缺失指纹和非法输入")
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
        let unguided = Sim()
        let beforeTest = unguided.flow(d)
        beforeTest.refreshPresence(automatic: true)
        await until { !beforeTest.busy }
        precondition(beforeTest.online() && !beforeTest.canRestart,
            "仅在线和已配对不能证明 Tailscale 直连可以恢复重启")
        d.host = trust.ip
        d.drillAt = Date()
        d.observedReturn = d.drillAt
        d.registeredBoot = Data(repeating: 5, count: 32)
        d.drillRoute = .tail
        d.connectionTestedAt = Date()
        d.saved = true
        d.controllerKey = controller
        let merged = invite.merging([d])!
        precondition(invite.canConnectAfterScan(merged))
        var oldCode = invite
        oldCode.token = nil
        precondition(!oldCode.canConnectAfterScan(merged))
        let directCode = PairingInvite(name: "test", host: node.ip, user: mac.user,
            route: .tail, managed: false, receiver: key, fingerprint: mac.pin, token: controller, magicDNS: node.dns)
        var prior = directCode.draft
        prior.host = mac.host
        prior.mode = .gateway
        let checkOnly = directCode.merging([prior])!
        precondition(checkOnly.id == prior.id && directCode.canConnectAfterScan(checkOnly))
        precondition(checkOnly.recovery == .untested && checkOnly.recoveryName == node.dns)
        let sim = Sim()
        let flow = sim.flow(checkOnly)
        sim.markers = [Data(repeating: 5, count: 32)]
        flow.refreshPresence()
        await until { !flow.busy }
        flow.requestRestart(expected: checkOnly)
        precondition(flow.online() && !flow.canRestart && sim.calls == ["verify"])
        prior.identityBlocked = true
        precondition(directCode.merging([prior]) == nil)
        precondition(merged.id == d.id && merged.saved && merged.host == node.ip && merged.controllerKey == controller)
        var other = d
        other.pin = "SHA256:" + String(repeating: "B", count: 43)
        precondition(invite.merging([other]) == nil && invite.merging([d, d]) == nil)
        for scenario in ["ok", "ssh", "marker", "revoked", "storage", "oldMismatch", "public", "lan", "wrongReceiver"] {
            let sim = Sim()
            sim.checks = [scenario == "oldMismatch" ? .mismatch : .unavailable,
                scenario == "ssh" ? .mismatch : .verified]
            sim.resolved = scenario == "public" ? "8.8.8.8" : (scenario == "lan" ? mac.host : node.ip)
            if scenario == "marker" { sim.markers = [Data()] }
            if scenario == "revoked" { sim.grants = [.denied] }
            if scenario == "wrongReceiver" { sim.grants = [.changed] }
            sim.persistOK = scenario != "storage"
            let flow = sim.flow(d)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(flow.library.current?.host == (scenario == "ok" ? node.ip : d.host))
            precondition(flow.library.current?.id == d.id && flow.library.current?.saved == true)
            precondition(!flow.canRestart)
            if scenario == "ok" { precondition(flow.canTestConnection && flow.library.current?.connectionTestedAt == nil) }
            precondition(sim.calls == (["oldMismatch", "public", "lan"].contains(scenario) ? ["verify"] : ["verify", "verify"]))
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
    static func restartCountdown() {
        let start = ContinuousClock.now
        let timer = RestartCountdown(start: start)
        for tick in -1...101 {
            let now = start.advanced(by: .milliseconds(tick * 100))
            let reading = timer.reading(at: now)
            let remaining = min(100, max(0, 100 - tick))
            precondition(reading.seconds == (remaining + 9) / 10)
            precondition(abs(reading.fraction - Double(remaining) / 100) < 0.000001)
            if reading.seconds > 0 {
                let next = timer.nextTick(after: reading.seconds)
                precondition(next > now && next <= timer.deadline)
                precondition(timer.reading(at: next).seconds == reading.seconds - 1)
            }
        }
        precondition(timer.reading(at: timer.deadline.advanced(by: .seconds(50))).seconds == 0)
        print("PASS 倒计时首帧 10、整秒边界、最后一秒和延迟唤醒，数字与进度共用截止时间")
    }

    static func lateRehearsalRecovery() async {
        var d = mac
        d.route = .tail
        d.host = "100.72.1.10"
        d.watch = true
        d.mode = .managed
        d.receiverKey = Data(repeating: 4, count: 32).base64EncodedString()
        d.controllerKey = Data(repeating: 7, count: 32).base64EncodedString()
        d.connectionTestedAt = Date().addingTimeInterval(-400)
        let origin = Data(repeating: 5, count: 32)
        let newBoot = Data(repeating: 6, count: 32)
        let ticket = RecoveryRecord(action: .restart, started: Date().addingTimeInterval(-280), route: .tail,
            acknowledged: true, origin: origin, interrupted: Date().addingTimeInterval(-260),
            rehearsal: true, rehearsalFailure: "Mac 尚未返回。")
        let sim = Sim()
        sim.journal = RecoveryJournal()
        precondition(sim.journal!.put(d.id, ticket))
        sim.markers = [newBoot]
        let flow = sim.flow(d)
        flow.reconcile()
        flow.reconcile()
        await until { !flow.busy }
        precondition(flow.online() && sim.calls == ["verify"], "旧演练超时后回到前台，必须只读复查恢复状态")
        precondition(flow.pending?.restartVerifiedAt != nil && !flow.canRestart && !flow.mayRegister(d))
        flow.reportLocalUnlock()
        flow.reportLocalUnlock()
        precondition(flow.online() && flow.pending == nil && sim.journal!.get(d.id) == nil)
        precondition(flow.library.current!.lastAssistedRestart != nil && !flow.library.current!.readyForRestart)
        precondition(flow.trialReturn == nil && flow.confirmedBoot == nil && !flow.mayRegister(flow.library.current!))
        precondition(sim.calls == ["verify"])
        print("PASS 旧版超时记录重开只读复查一次，已重启和需现场解锁分开记录，保留在线状态")

        for reason in ["same", "invalid", "denied", "offline", "changed", "wrongKey", "unknown", "persist"] {
            let test = Sim()
            test.journal = RecoveryJournal()
            precondition(test.journal!.put(d.id, ticket))
            test.markers = [reason == "same" ? origin : (reason == "invalid" ? Data([0]) : newBoot)]
            if reason == "denied" { test.grants = [.denied] }
            if reason == "unknown" { test.grants = [.unknown] }
            if reason == "changed" { test.grants = [.changed] }
            if reason == "offline" { test.checks = [.unavailable] }
            if reason == "wrongKey" { test.checks = [.mismatch] }
            test.persistOK = reason != "persist"
            let state = test.flow(d)
            state.reportLocalUnlock()
            await until { !state.busy }
            precondition(state.pending?.assisted == true && state.library.current!.lastAssistedRestart == nil)
            precondition((state.pending?.restartVerifiedAt != nil) == (reason == "persist"))
            precondition(!state.canRestart && !state.mayRegister(state.library.current!) && test.calls == ["verify"])
        }
        print("PASS 原启动、无效标识、未授权、失联、身份变化及存储失败均不误报现场恢复完成")

        let late = Sim()
        late.journal = RecoveryJournal()
        var active = ticket
        active.rehearsalFailure = nil
        precondition(late.journal!.put(d.id, active))
        late.checks = [.unavailable, .verified]
        late.markers = [newBoot]
        let first = late.flow(d)
        first.reconcile()
        await until { !first.busy }
        precondition(first.pending?.rehearsalFailure != nil && first.evidence == .down)
        let reopened = late.flow(d)
        reopened.reportLocalUnlock()
        await until { !reopened.busy }
        precondition(reopened.pending == nil && reopened.library.current!.lastAssistedRestart != nil)
        precondition(!reopened.canRestart && reopened.online() && late.calls == ["verify", "verify"])
        print("PASS 观察期结束后先离线再上线，冷启动复查恢复，不补登、不发凭据或重启")

        let waiting = Sim()
        waiting.journal = RecoveryJournal()
        let interrupted = RecoveryRecord(action: .restart, started: Date().addingTimeInterval(-90), route: .tail,
            acknowledged: true, origin: origin, interrupted: Date().addingTimeInterval(-60), rehearsal: true)
        precondition(waiting.journal!.put(d.id, interrupted))
        waiting.suspendAt = "wait"
        waiting.markers = [newBoot]
        let observing = waiting.flow(d)
        observing.reconcile()
        await until { waiting.pending != nil }
        precondition(observing.stage == .recovering)
        observing.reportLocalUnlock()
        waiting.resume()
        await until { !observing.busy }
        precondition(observing.pending == nil && !observing.canRestart && observing.online())
        precondition(waiting.calls == ["wait", "verify"] && observing.library.current!.lastAssistedRestart != nil)
        print("PASS 仍在等待上线时报告现场解锁，停止原观察任务，迟到的旧回调不能覆盖新结果")

        let prelogin = Sim()
        prelogin.journal = RecoveryJournal()
        var shared = interrupted
        shared.returned = Date().addingTimeInterval(-15)
        precondition(prelogin.journal!.put(d.id, shared))
        prelogin.markers = [Data(), newBoot]
        prelogin.grants = [.unknown, .allowed]
        prelogin.checks = [.verified, .verified]
        let desktop = prelogin.flow(d)
        desktop.reconcile()
        await until { !desktop.busy }
        precondition(desktop.mayOpen(d) && !desktop.mayRegister(d) && !desktop.canRestart)
        let next = prelogin.flow(d)
        next.reconcile()
        await until { !next.busy }
        precondition(next.mayRegister(d))
        next.reportLocalUnlock()
        precondition(!next.canRestart && !next.mayRegister(next.library.current!) && next.pending == nil)
        precondition(next.library.current!.lastAssistedRestart != nil && prelogin.calls == ["verify", "screen", "verify", "screen"])
        print("PASS 登录前重开仍能进入已核验的屏幕共享，现场登录后不登记无人值守")
    }

    static func onSiteRehearsal() async {
        var d = mac
        d.route = .tail
        d.host = "100.72.1.10"
        d.watch = true
        d.mode = .managed
        d.receiverKey = Data(repeating: 4, count: 32).base64EncodedString()
        d.controllerKey = Data(repeating: 7, count: 32).base64EncodedString()
        d.connectionTestedAt = Date()
        let origin = Data(repeating: 5, count: 32)
        let newBoot = Data(repeating: 6, count: 32)
        for issue in ["untested", "noScreen", "offline", "revoked", "cancel", "changed", "oldMode", "stale"] {
            var profile = d
            let sim = Sim()
            if issue == "untested" { profile.connectionTestedAt = nil }
            if issue == "oldMode" { profile.mode = .untested }
            if issue == "noScreen" { sim.screens = [false] }
            if issue == "revoked" { sim.grants = [.allowed, .allowed, .denied] }
            if issue == "cancel" { sim.restartFailure = .cancelled }
            if issue == "changed" { sim.markers = [origin, origin, newBoot] }
            sim.checks = [issue == "offline" ? .unavailable : .verified, .verified]
            sim.boots = [.system]
            let f = sim.flow(profile)
            f.refreshPresence(automatic: true)
            await until { !f.busy }
            if issue == "stale" { profile.id = UUID() }
            f.requestRehearsal(confirmedOnSite: profile)
            await until { !f.busy }
            precondition(!sim.calls.contains("restart") && f.pending == nil && !f.canRestart && f.restartError != nil)
        }
        print("PASS 未测试、非单机、共享未开、离线、撤权、取消认证、启动变化、过期设备均不发演练请求")

        for scenario in ["ok", "locked", "signedIn", "noBreak", "noReply", "sameBoot", "refused", "background", "cold", "revoked"] {
            let sim = Sim()
            sim.journal = RecoveryJournal()
            sim.checks = [.verified, .verified, .unavailable, .verified, .verified, .verified]
            sim.boots = [.system, .unknown]
            sim.markers = [origin, origin, origin, scenario == "sameBoot" ? origin : newBoot]
            switch scenario {
            case "ok": sim.suspendAt = "wait"
            case "locked": sim.boots = [.system, .locked]
            case "signedIn": sim.boots = [.system, .system]
            case "noBreak": sim.checks = Array(repeating: .verified, count: 52)
            case "noReply": sim.restartResult = .uncertain
            case "refused": sim.restartResult = .denied
            case "background": sim.suspendAt = "restart"
            case "revoked": sim.grants = [.allowed, .allowed, .allowed, .denied]
            default: break
            }
            var flow = sim.flow(d)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(!flow.canRestart && flow.canStartRehearsal)
            flow.requestRestart(expected: d)
            precondition(!flow.busy)
            flow.requestRehearsal(confirmedOnSite: d)
            flow.requestRehearsal(confirmedOnSite: d)
            if scenario == "ok" {
                await until { sim.pending != nil }
                precondition(flow.stage == .awaitingRestart && !flow.transitionSeen && flow.pending?.acknowledged == true)
                sim.resume()
                await until { sim.pending != nil }
                precondition(flow.stage == .recovering && flow.transitionSeen && flow.pending?.interrupted != nil)
                sim.suspendAt = ""
                sim.resume()
            } else if scenario == "background" {
                await until { sim.pending != nil }
                flow.leftApp()
                sim.resume()
                await until { !flow.busy }
                flow.returned()
            }
            await until { !flow.busy }
            precondition(sim.calls.filter { $0 == "approveRehearsal" }.count == 1)
            precondition(sim.calls.filter { $0 == "restart" }.count == 1 && !sim.calls.contains("send"))
            precondition(!flow.canRestart && !flow.mayRegister(flow.library.current!))
            if scenario == "refused" {
                precondition(flow.pending == nil && flow.restartError != nil)
                continue
            }
            precondition(flow.pending?.isRehearsal == true && !flow.canStartRehearsal && !flow.canUnlock)
            if scenario == "cold" { flow = sim.flow(flow.library.current!) }
            flow.reconcile()
            await until { !flow.busy }
            let current = flow.library.current!
            let success = ["ok", "background", "cold"].contains(scenario)
            precondition(flow.mayRegister(current) == success && !flow.canRestart)
            if success {
                precondition(!flow.mayRegister(current, now: Date().addingTimeInterval(1201)))
                flow.registerDrill(current)
                precondition(flow.pending == nil && flow.library.current!.readyForRestart)
                precondition(!flow.canStartRehearsal && flow.library.current?.registeredBoot == newBoot)
            } else {
                flow.registerDrill(current)
                precondition(flow.pending != nil && !flow.library.current!.rehearsed)
                flow.finishTask()
                precondition(!flow.canRestart && !flow.library.current!.readyForRestart)
            }
            precondition(sim.calls.filter { $0 == "restart" }.count == 1)
        }
        print("PASS 现场演练仅发送一次，收到回执后等断开再等上线，前后台和冷启动不重发，核实新启动并确认桌面后才开放日常重启")
        print("PASS FileVault、提前登录、未断开、回执缺失、原启动未变、拒绝和撤权均不登记")
    }

    static func connectionTestFlow() async {
        let key = Data(repeating: 4, count: 32).base64EncodedString()
        let controller = Data(repeating: 7, count: 32).base64EncodedString()
        let invite = PairingInvite(name: mac.name, host: "100.72.1.10", user: mac.user, route: .tail,
            managed: false, receiver: key, fingerprint: pin, token: controller)
        var d = invite.draft
        d.controllerKey = controller
        for scenario in ["ok", "cancel", "background", "revoked", "boot", "offline", "wrong", "noReply", "old", "rejected"] {
            let sim = Sim()
            sim.checks = [.verified, scenario == "offline" ? .unavailable : .verified]
            sim.grants = [.allowed, .allowed, scenario == "revoked" ? .denied : .allowed]
            if scenario == "cancel" { sim.restartFailure = .cancelled }
            if scenario == "background" { sim.suspendAt = "approveTest" }
            if scenario == "boot" {
                sim.markers = [5, 5, 8].map { Data(repeating: $0, count: 32) }
            }
            switch scenario {
            case "old": sim.restartResult = .denied
            case "noReply": sim.restartResult = .uncertain
            case "wrong": sim.restartResult = .changed
            case "rejected": sim.restartResult = .offline
            case "ok": sim.suspendAt = "test"
            default: break
            }
            let flow = sim.flow(d)
            flow.testConnection(expected: d)
            precondition(!flow.canTestConnection && sim.calls.isEmpty)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(flow.canTestConnection && !flow.canRestart)
            flow.testConnection(expected: d)
            flow.testConnection(expected: d)
            if !sim.suspendAt.isEmpty {
                await until { sim.pending != nil }
                precondition(flow.testingConnection && !flow.canRestart && flow.pending == nil)
                if scenario == "background" { flow.leftApp() }
                sim.resume()
            }
            await until { !flow.busy }
            flow.requestRestart(expected: flow.library.current!)
            precondition(flow.pending == nil && !flow.canRestart && !flow.testingConnection)
            precondition(!sim.calls.contains("restart") && !sim.calls.contains("approveRestart") && !sim.calls.contains("send"))
            let transmitted = ["ok", "noReply", "old", "wrong", "rejected"].contains(scenario)
            precondition(sim.calls.filter { $0 == "test" }.count == (transmitted ? 1 : 0))
            precondition((flow.testFailure == nil) == (scenario == "ok"))
            precondition((flow.library.current?.connectionTestedAt != nil) == (scenario == "ok"))
        }
        print("PASS 无重启测试成功、取消、进后台、撤权、换启动、掉线、旧版拒绝、回执丢失和连点不重发")
        let managed = PairingInvite(name: mac.name, host: d.host, user: mac.user, route: .tail,
            managed: true, receiver: key, fingerprint: pin, token: controller)
        d.connectionTestedAt = Date()
        var upgraded = managed.merging([d])!
        precondition(upgraded.id == d.id && upgraded.controllerKey == controller && upgraded.connectionTestedAt == nil)
        precondition(!upgraded.readyForRestart && managed.canConnectAfterScan(upgraded))
        upgraded.connectionTestedAt = Date()
        precondition(!upgraded.readyForRestart)
        upgraded.drillAt = Date()
        upgraded.observedReturn = upgraded.drillAt
        upgraded.drillRoute = .tail
        upgraded.registeredBoot = Data(repeating: 1, count: 32)
        precondition(upgraded.readyForRestart)
        for scenario in ["rejected", "cancelled", "background", "storage"] {
            let sim = Sim()
            sim.checks = [.verified, .verified]
            sim.restartResult = scenario == "storage" ? .accepted : .denied
            sim.persistOK = scenario != "storage"
            if scenario == "cancelled" { sim.restartFailure = .cancelled }
            if scenario == "background" { sim.suspendAt = "approveTest" }
            let flow = sim.flow(upgraded)
            flow.refreshPresence(automatic: true)
            await until { !flow.busy }
            precondition(flow.canRestart)
            flow.testConnection(expected: upgraded)
            if scenario == "background" {
                await until { sim.pending != nil }
                flow.leftApp()
                sim.resume()
            }
            await until { !flow.busy }
            if scenario == "storage" {
                precondition(flow.testFailure == nil && flow.note.contains("存储"))
            } else {
                precondition(flow.testFailure != nil && flow.library.current?.readyForRestart == false)
                precondition(flow.library.current?.rehearsed == true)
            }
            precondition(!sim.calls.contains("restart") && flow.pending == nil)
        }
        print("PASS 直连复测失败或中断后旧回执失效，保留演练，未保存时提示用户")
        upgraded.connectionTestedAt = nil
        precondition(!upgraded.readyForRestart)
        let noTest = Sim()
        let unverified = noTest.flow(upgraded)
        unverified.rehearse()
        precondition(!unverified.busy && noTest.calls.isEmpty)
        var old = managed
        old.token = nil
        precondition(old.merging([d]) == nil)
        print("PASS Tailscale 直连需单机恢复、测试回执和演练，扫码同步模式时复用身份并重新验证")
    }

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
        for scenario in ["route", "marker", "grant", "screen"] {
            let sim = Sim()
            var target = d
            if scenario == "screen" { target.mode = .managed; sim.screens = [false] }
            if scenario == "marker" { sim.markers = [Data()] }
            if scenario == "grant" { sim.grants = [.allowed, .denied] }
            if scenario == "route" { sim.checks = [.unavailable] }
            sim.boots = [.system]
            let flow = sim.flow(target)
            await sim.confirmOnline(flow)
            flow.requestRestart(expected: target)
            await until { !flow.busy }
            precondition(flow.restartError?.contains("未发送") == true && flow.pending == nil)
            precondition(sim.calls.contains("approveRestart") == false && !sim.calls.contains("restart"))
        }
        print("PASS 断网、接收端启动标识缺失、撤权、共享不可用，均在身份验证前明确告知未发送")
        print("PASS 生物识别、钥匙串与配对异常分别提示，均明确未发送")
    }
}

extension Runner {
    static func wifiRecoveryTests() async {
        let lan = "192.168.1.37"
        let origin = Data(repeating: 5, count: 32)
        let boot = Data(repeating: 8, count: 32)
        var d = mac
        d.route = .tail
        d.host = "100.72.1.10"
        d.watch = true
        d.saved = false
        d.mode = .managed
        d.receiverKey = Data(repeating: 4, count: 32).base64EncodedString()
        d.controllerKey = Data(repeating: 7, count: 32).base64EncodedString()

        for issue in ["legacy", "wrong", "cellular", "tunnel", "ok"] {
            let s = Sim()
            s.localAddresses = issue == "legacy" ? [] : (issue == "tunnel" ? [d.host] : [lan])
            s.wifiAvailable = issue != "cellular"
            s.checks = [.verified, .verified, issue == "wrong" ? .mismatch : .verified]
            let f = s.flow(d)
            f.refreshPresence(automatic: true)
            await until { !f.busy }
            f.testConnection(expected: d)
            await until { !f.busy }
            let updated = f.library.current!
            precondition(updated.host == d.host && updated.controllerKey == d.controllerKey)
            precondition((updated.wifiRecovery?.host == lan) == (issue == "ok"), issue)
            precondition(!updated.readyForRestart && !updated.wifiReady && !s.calls.contains("restart"))
            if issue == "ok" { d = updated }
        }
        print("PASS 仅采纳通过局域网和主机核验的测试回执，兼容旧版，不改变 Tailscale 配对")

        let sim = Sim()
        sim.localAddresses = [lan]
        sim.journal = RecoveryJournal()
        sim.checks = [.verified, .verified, .verified, .verified, .unavailable, .verified]
        sim.boots = [.system, .locked]
        let f = sim.flow(d)
        f.refreshPresence(automatic: true)
        await until { !f.busy }
        precondition(f.canStartRehearsal && !f.canRestart)
        f.requestRehearsal(confirmedOnSite: d)
        f.requestRehearsal(confirmedOnSite: d)
        await until { !f.busy }
        precondition(f.pending?.isWiFi == true && f.pending?.acknowledged == true && f.canUnlock)
        precondition(sim.calls.filter { $0 == "restart" }.count == 1 && !sim.calls.contains("auth"))
        sim.checks = [.verified, .verified, .verified]
        sim.boots = [.locked, .locked, .unknown]
        sim.markers = [Data()]
        f.begin(quick: false, save: true) { "fixture" }
        f.begin(quick: false, save: true) { "fixture" }
        await until { !f.busy }
        let current = f.library.current!
        precondition(current.saved && current.host == d.host && sim.submittedHosts == [lan])
        precondition(f.pending?.action == .restart && f.pending?.origin == origin && f.pending?.isRehearsal == true)
        precondition(f.pending?.receipt == Outcome.unlocked.rawValue && f.pending?.unlockRequestedAt != nil)
        precondition(f.mayOpen(current) && f.desktopEndpoint == lan && !f.canUnlock && !f.mayRegister(current))
        sim.checks = [.verified]
        sim.markers = [boot]
        let reopened = sim.flow(current)
        reopened.reconcile()
        await until { !reopened.busy }
        precondition(reopened.mayRegister(current) && !reopened.canRestart)
        reopened.registerDrill(current)
        let passed = reopened.library.current!
        precondition(passed.wifiReady && !passed.rehearsed && !passed.readyForRestart && reopened.canRestart)
        precondition(reopened.pending == nil && sim.desktopHosts.allSatisfy { $0 == lan })
        sim.wifiAvailable = false
        reopened.requestRestart(expected: passed)
        precondition(!reopened.canRestart && !reopened.busy && sim.calls.filter { $0 == "restart" }.count == 1)
        print("PASS 手机演练、锁盘、单次手动解锁和可选保存、Jump 登录、冷启动核实，确认后仅开放 Wi-Fi")

        let locked = RecoveryRecord(action: .restart, started: Date(), route: .tail, acknowledged: true,
            origin: origin, interrupted: Date(), rehearsal: true, wifiHost: lan)
        for issue in ["uncertain", "mismatch", "unknown", "changed", "refused", "background", "cellular", "cancel"] {
            let s = Sim()
            s.localAddresses = [lan]
            s.journal = RecoveryJournal()
            precondition(s.journal!.put(passed.id, locked))
            s.checks = [.verified, issue == "mismatch" ? .mismatch : .verified, .verified, .verified]
            s.boots = [.locked, issue == "unknown" ? .unknown : .locked, issue == "changed" ? .unknown : .locked, .locked]
            s.response = issue == "refused" ? .refused : .uncertain
            if issue == "cancel" { s.authError = .cancelled }
            let state = s.flow(passed)
            state.reconcile()
            await until { !state.busy }
            if issue == "background" || issue == "cellular" { s.suspendAt = "auth" }
            state.begin(quick: true)
            if !s.suspendAt.isEmpty {
                await until { s.pending != nil }
                if issue == "background" { state.leftApp() } else { s.wifiAvailable = false }
                s.resume()
            }
            await until { !state.busy }
            precondition(s.submittedHosts == (["uncertain", "refused"].contains(issue) ? [lan] : []))
            precondition(!s.calls.contains("restart") && !state.mayRegister(passed))
            if issue == "uncertain" {
                precondition(state.pending?.unlockRequestedAt != nil && !state.canUnlock)
                let again = s.flow(passed)
                s.checks = [.verified]
                s.boots = [.locked]
                again.reconcile()
                await until { !again.busy }
                again.begin(quick: true)
                precondition(!again.busy && s.submittedHosts == [lan] && !again.canUnlock)
            }
            if issue == "refused" { precondition(state.manualOnly && state.pending?.unlockRequestedAt == nil) }
        }
        print("PASS Face ID 取消、换网、指纹异常、未知阶段及后台不提交，拒绝转手动，结果不明重开不重发")

        for issue in ["network", "sharing", "revoked", "same", "daily"] {
            let s = Sim()
            s.localAddresses = [lan]
            s.journal = RecoveryJournal()
            s.checks = [.verified, .verified, .verified, .verified, .verified, .verified, .verified]
            s.screens = [true, issue != "sharing"]
            s.boots = [.system, .locked, .locked, .locked, .unknown]
            s.markers = [origin, origin, issue == "same" ? origin : boot]
            s.grants = [.allowed, issue == "revoked" ? .denied : .allowed]
            let daily = s.flow(passed)
            await s.confirmOnline(daily)
            if issue == "network" { s.suspendAt = "approveRestart" }
            daily.requestRestart(expected: passed)
            daily.requestRestart(expected: passed)
            if issue == "network" {
                await until { s.pending != nil }
                s.wifiAvailable = false
                s.resume()
            }
            await until { !daily.busy }
            if ["network", "sharing", "revoked"].contains(issue) {
                precondition(!s.calls.contains("restart") && daily.pending == nil && daily.restartError != nil, issue)
                if issue == "revoked" { precondition(daily.library.current?.wifiRecovery == nil) }
                continue
            }
            precondition(daily.canUnlock && daily.pending?.isRehearsal == false && daily.pending?.isWiFi == true)
            daily.begin(quick: true)
            await until { !daily.busy }
            let updated = daily.library.current!
            precondition(s.calls.filter { $0 == "restart" }.count == 1 && s.submittedHosts == [lan])
            precondition(daily.mayRegister(updated) == (issue == "daily"))
            if issue == "daily" {
                daily.registerDrill(updated)
                precondition(daily.pending == nil && daily.library.current?.wifiReady == true && !updated.readyForRestart)
            }
        }
        print("PASS 日常 Wi-Fi 重启与快捷解锁只发一次，确认期间换网、屏幕共享关闭和撤权均阻断，原启动不能登记")

        for issue in ["assisted", "uncertain", "interrupted", "revoked", "unacknowledged", "expired", "changed"] {
            let s = Sim()
            s.localAddresses = [lan]
            s.journal = RecoveryJournal()
            var ticket = locked
            ticket.rehearsal = issue == "assisted" ? nil : true
            ticket.acknowledged = issue != "unacknowledged"
            ticket.unlockRequestedAt = Date()
            ticket.receipt = issue == "interrupted" ? nil : (issue == "uncertain" ? Outcome.uncertain : .unlocked).rawValue
            ticket.returned = Date().addingTimeInterval(issue == "expired" ? -1201 : -1)
            precondition(s.journal!.put(d.id, ticket))
            s.markers = [boot]
            s.grants = [issue == "revoked" ? .denied : .allowed]
            let state = s.flow(issue == "assisted" ? passed : d)
            state.reconcile()
            await until { !state.busy }
            if issue == "assisted" {
                precondition(state.canReportLocalUnlock)
                state.reportLocalUnlock()
                await until { !state.busy }
                precondition(state.pending == nil && state.library.current?.lastAssistedRestart != nil)
            } else if issue == "changed" {
                precondition(state.mayRegister(d))
                s.wifiAvailable = false
                state.registerDrill(d)
                precondition(state.pending != nil)
            }
            let updated = state.library.current!
            precondition(!state.mayRegister(updated) && !updated.wifiReady && !updated.readyForRestart, issue)
            precondition(!s.calls.contains("restart") && s.submittedHosts.isEmpty)
        }
        print("PASS 现场协助、回执丢失、解锁时中断、过期、撤权和确认时离开 Wi-Fi 均不能登记")

        for issue in ["cellular", "same", "new", "wrong"] {
            let s = Sim()
            let address = issue == "new" ? "192.168.1.38" : lan
            s.localAddresses = [address]
            s.wifiAvailable = issue != "cellular"
            s.checks = [.verified, .verified, issue == "wrong" ? .mismatch : .verified]
            let state = s.flow(passed)
            state.refreshPresence(automatic: true)
            await until { !state.busy }
            state.testConnection(expected: passed)
            await until { !state.busy }
            let updated = state.library.current!
            precondition(updated.wifiReady == (issue == "cellular" || issue == "same"))
            precondition(updated.wifiRecovery?.host == (issue == "wrong" ? nil : address))
            precondition(updated.host == passed.host && !updated.readyForRestart && !s.calls.contains("restart"))
            if issue == "cellular" { precondition(!state.wifiReachable(updated)) }
            var replacement = updated
            replacement.controllerKey = Data(repeating: 12, count: 32).base64EncodedString()
            precondition(state.replace(LibraryState(devices: [replacement], selected: replacement.id)))
            precondition(state.library.current?.wifiRecovery == nil)
        }
        print("PASS 蜂窝复测保留原 Wi-Fi 记录但不可用，换址、错误主机和控制密钥更换不继承通过结果")

        let notSaved = Sim()
        notSaved.localAddresses = [lan]
        notSaved.journal = RecoveryJournal()
        precondition(notSaved.journal!.put(d.id, locked))
        notSaved.saveOK = false
        notSaved.checks = [.verified, .verified, .verified, .verified]
        notSaved.boots = [.locked, .locked, .locked, .unknown]
        notSaved.markers = [Data()]
        let state = notSaved.flow(d)
        state.reconcile()
        await until { !state.busy }
        state.begin(quick: false, save: true) { "fixture" }
        await until { !state.busy }
        precondition(!state.library.current!.saved && state.pending?.saveFailed == true)
        precondition(state.mayOpen(d) && d.localTarget(lan)?.desktopURL(isPhone: true)?.absoluteString
            == "jump://?host=" + lan + "&protocol=vnc&port=5900")
        let data = try! JSONEncoder().encode(state.pending)
        precondition(!String(decoding: data, as: UTF8.self).contains("fixture"))
        precondition((try! JSONDecoder().decode(RecoveryRecord.self, from: data)) == state.pending)
        print("PASS 保存失败仍可继续登录桌面，Jump 地址和恢复记录均不携带密码")
    }
}
