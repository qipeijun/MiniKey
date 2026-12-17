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

    func flow(_ d: Device) -> ConnectionCoordinator {
        let services = ConnectionServices(
            verify: { target in
                if let result = self.listResults[target.id] {
                    await self.step("list-" + target.name)
                    return result
                }
                precondition(
                    target.endpoint == d.endpoint || target.endpoint == self.resolved
                        || self.localAddresses.contains(target.endpoint))
                await self.step("verify")
                if self.checks.isEmpty { return .verified }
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
            },
            invalidate: {},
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
            screen: { _ in
                self.calls.append("screen")
                return self.screens.isEmpty ? true : self.screens.removeFirst()
            },
            wifiScreen: { host in
                precondition(self.localAddresses.contains(host) && self.wifiAvailable)
                self.desktopHosts.append(host)
                self.calls.append("wifiScreen")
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
            },
            rest: {
                if self.suspendAt == "wait" { await self.step("wait") }
                else { await Task.yield() }
            }
        )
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
        restartCountdown()
        await restartFlowTests()
        await connectionTestFlow()
        await relocationTests()
        await deviceListTests()
        await safetyTests()
        print("ALL CORE TESTS PASSED")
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
        for removed in ["relay", "netbird"] {
            var original = mac
            original.id = UUID()
            let library = LibraryState(devices: [original, mac], selected: original.id)
            var object = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as! [String: Any]
            var devices = object["devices"] as! [[String: Any]]
            devices[0]["route"] = removed
            object["devices"] = devices
            defaults.set(try! JSONSerialization.data(withJSONObject: object), forKey: "devices.v2")
            let migrated = LibraryState.load(defaults: defaults)
            precondition(migrated.current?.id == original.id && migrated.current?.valid == false)
            precondition(migrated.devices.last == mac && migrated.persist(defaults: defaults))
        }
        print("PASS v1/v2 迁移与废弃线路保护")
    }

    static func pairingInvites() throws {
        let key = Data(repeating: 13, count: 32).base64EncodedString()
        let defaultPin = pin
        func code(
            _ host: String, _ route: Route, managed: Bool = false, fingerprint: String? = defaultPin,
            receiver: String = key
        ) throws -> String {
            try PairingInvite(
                name: "Mac", host: host, user: "mini", route: route, managed: managed,
                receiver: receiver, fingerprint: fingerprint
            ).encode()
        }
        let lan = "192.168.1.4"
        let overlay = "100.70.1.2"

        // Tailscale 直连扫码后直接可用，不再锁死为仅检查与解锁
        let direct = PairingInvite.decode(try code(overlay, .tail))!.draft
        precondition(direct.valid && direct.recovery == .managed && direct.readyForRestart)
        precondition(direct.desktopURL(isPhone: true)?.absoluteString == "jump://?host=\(overlay)&protocol=vnc&port=5900")
        precondition(direct.desktopURL(isPhone: false)?.absoluteString == "vnc://\(overlay)")

        let lanDevice = PairingInvite.decode(try code(lan, .home))!.draft
        precondition(lanDevice.valid && lanDevice.hasReceiver && lanDevice.readyForRestart)

        // 兼容 Homebrew tailscaled（utun 接口无 SystemConfiguration 服务名）
        let daemonInterfaces = [
            LocalInterfaceAddress(iface: "en0", ip: lan, network: "Wi-Fi"),
            LocalInterfaceAddress(iface: "utun6", ip: overlay, network: nil),
        ]
        precondition(ReceiverPath.direct.choices(daemonInterfaces, node: nil).map(\.ip) == [overlay])
        for path in [ReceiverPath.lan, .subnet] {
            precondition(path.choices(daemonInterfaces, node: nil).map(\.ip) == [lan])
        }

        // 拒绝公网与非法配对码
        for invalid in try [
            code(overlay, .home), code("8.8.8.8", .home), code(lan, .home, receiver: "bad"),
            code(lan, .home, fingerprint: "bad"),
        ] {
            precondition(PairingInvite.decode(invalid) == nil)
        }
        print("PASS 扫码直连即用、Homebrew tailscaled 网卡识别与非法配对码拦截")
    }

    static func restartCountdown() {
        let start = ContinuousClock.now
        let timer = RestartCountdown(start: start)
        for tick in -1...101 {
            let now = start.advanced(by: .milliseconds(tick * 100))
            let reading = timer.reading(at: now)
            let remaining = min(100, max(0, 100 - tick))
            precondition(reading.seconds == (remaining + 9) / 10)
            precondition(abs(reading.fraction - Double(remaining) / 100) < 0.000001)
        }
        precondition(timer.reading(at: timer.deadline.advanced(by: .seconds(50))).seconds == 0)
        print("PASS Mac 10 秒倒计时单调时钟与进度精度")
    }

    static func restartFlowTests() async {
        let origin = Data(repeating: 5, count: 32)
        let newBoot = Data(repeating: 9, count: 32)
        let lan = "192.168.1.37"
        var d = mac
        d.route = .tail
        d.host = "100.72.1.10"
        d.mode = .managed
        d.receiverKey = Data(repeating: 4, count: 32).base64EncodedString()
        d.controllerKey = Data(repeating: 7, count: 32).base64EncodedString()

        // 1. 最简傻瓜场景：配对后无需先点测试连接或演练，直接点「重启 Mac」，自动登录直接上线完成
        do {
            let sim = Sim()
            sim.journal = RecoveryJournal()
            sim.checks = [.verified, .unavailable, .verified]
            sim.markers = [origin, origin, newBoot]
            let flow = sim.flow(d)
            precondition(flow.canRestart, "配对设备打开首页应直接可点重启")
            flow.requestRestart(expected: d)
            flow.requestRestart(expected: d) // 连点防重发
            await until { !flow.busy }
            precondition(sim.calls.filter { $0 == "restart" }.count == 1)
            precondition(flow.pending == nil && flow.evidence == .system && flow.lastRestartCompletedAt != nil)
            precondition(flow.note.contains("上线"))
        }

        // 2. 重启后停在 FileVault 锁盘（Tailscale 未起），同一 Wi-Fi 自动接管 → 密码输错允许重试 → 解锁成功自动续跑直至上线
        do {
            var withWiFi = d
            withWiFi.wifiRecovery = WiFiRecovery(host: lan, completedAt: Date())
            withWiFi.saved = false
            let sim = Sim()
            sim.localAddresses = [lan]
            sim.journal = RecoveryJournal()
            // 1) 重启前核验 Tailscale 2) 轮询主地址 unavailable 3) 轮询局域网 verified -> locked
            sim.checks = [.verified, .unavailable, .verified]
            sim.markers = [origin, origin]
            sim.boots = [.locked]
            let flow = sim.flow(withWiFi)
            flow.requestRestart(expected: withWiFi)
            await until { !flow.busy }
            precondition(flow.pending != nil && flow.evidence == .locked && flow.canUnlock)

            // 第一次密码输错：允许重试，不锁死
            sim.checks = [.unavailable, .verified]
            sim.boots = [.locked]
            sim.response = .refused
            flow.begin(quick: false, save: false) { "fixture" }
            await until { !flow.busy }
            precondition(flow.outcome == .refused && flow.canUnlock && sim.submittedHosts == [lan])

            // 等待 1 秒防抖冷却结束后，第二次解锁成功：自动续跑跟踪直到新 bootMarker 上线！
            try? await Task.sleep(for: .milliseconds(1100))
            sim.checks = [.unavailable, .verified, .verified]
            sim.boots = [.locked]
            sim.markers = [newBoot]
            sim.response = .unlocked
            flow.begin(quick: false, save: true) { "fixture" }
            await until { !flow.busy }
            precondition(flow.library.current?.saved == true)
            precondition(flow.pending == nil && flow.evidence == .system && flow.lastRestartCompletedAt != nil)
            precondition(sim.calls.filter { $0 == "restart" }.count == 1)
        }

        // 3. 重启停在登录窗口（22+5900 通但 42462 未起）→ 标记可打开远程桌面并持续轮询 → 登桌面后归航上线自动结束
        do {
            let sim = Sim()
            sim.journal = RecoveryJournal()
            sim.checks = [.verified, .unavailable, .verified, .verified]
            // 1-2: 重启前和确认后 marker; 3: 登录窗口时无 42462 (Data()); 4: 登进桌面后新 boot
            sim.markers = [origin, origin, Data(), newBoot]
            sim.boots = [.unknown]
            sim.screens = [true]
            let flow = sim.flow(d)
            flow.requestRestart(expected: d)
            await until { !flow.busy }
            precondition(sim.calls.contains("screen"))
            precondition(flow.pending == nil && flow.evidence == .system && flow.lastRestartCompletedAt != nil)
        }

        // 4. 重启后 Tailscale IP 变化，MagicDNS 在跟踪循环内自动找回新 IP 并保存
        do {
            var dnsDevice = d
            dnsDevice.magicDNS = "mini.example.ts.net"
            let sim = Sim()
            sim.journal = RecoveryJournal()
            sim.resolved = "100.72.1.88"
            // 前 2 轮 unavailable，第 3 轮主地址 unavailable -> 解析新 IP -> verified -> newBoot
            sim.checks = [.verified, .unavailable, .unavailable, .unavailable, .verified]
            sim.markers = [origin, origin, newBoot]
            let flow = sim.flow(dnsDevice)
            flow.requestRestart(expected: dnsDevice)
            await until { !flow.busy }
            precondition(flow.pending == nil && flow.library.current?.host == "100.72.1.88")
        }

        print("PASS 一键重启全链路：自动登录上线、Wi-Fi 自动接管锁盘解锁与重试、登录窗口自动续跑、MagicDNS 换址")
    }

    static func connectionTestFlow() async {
        let lan = "192.168.1.37"
        var d = mac
        d.route = .tail
        d.host = "100.72.1.10"
        d.mode = .managed
        d.receiverKey = Data(repeating: 4, count: 32).base64EncodedString()
        d.controllerKey = Data(repeating: 7, count: 32).base64EncodedString()

        let sim = Sim()
        sim.localAddresses = [lan]
        sim.checks = [.verified, .verified]
        let flow = sim.flow(d)
        precondition(flow.canTestConnection)
        flow.testConnection(expected: d)
        await until { !flow.busy }
        precondition(flow.testFailure == nil && flow.library.current?.connectionTestedAt != nil)
        precondition(flow.library.current?.wifiRecovery?.host == lan)
        precondition(!sim.calls.contains("restart"))
        print("PASS 连接测试不重启且静默缓存局域网恢复地址")
    }

    static func relocationTests() async {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let controller = Data(repeating: 2, count: 32).base64EncodedString()
        let json = #"{"BackendState":"Running","Self":{"ID":"node","TailscaleIPs":["100.90.0.2","fd00::1"],"DNSName":"Mini.example.ts.net."},"CurrentTailnet":{"MagicDNSEnabled":true}}"#
        let node = TailNode.decode(Data(json.utf8))!
        precondition(node.dns == "mini.example.ts.net" && node.ip == "100.90.0.2")

        let trust = ReceiverTrust(
            version: 1, ip: "100.90.0.1", receiver: key, managed: true,
            paused: false, peers: [TrustedController(name: "phone", key: controller)],
            tailNodeID: "node", preferredRoute: .tail)
        let changed = trust.following(node)!
        precondition(changed.ip == node.ip && changed.peers == trust.peers)

        // 扫码更新地址或模式时保留原设备 ID 和钥匙串
        let invite = PairingInvite(
            name: "mini", host: node.ip, user: mac.user, route: .tail, managed: true,
            receiver: key, fingerprint: mac.pin, token: controller, magicDNS: node.dns)
        var existing = invite.draft
        existing.host = trust.ip
        existing.saved = true
        existing.controllerKey = controller
        let merged = invite.merging([existing])!
        precondition(merged.id == existing.id && merged.saved && merged.host == node.ip)
        print("PASS Tailscale 节点跟随与重复扫码无缝合并")
    }

    static func deviceListTests() async {
        var first = mac
        first.mode = .gateway
        first.receiverKey = Data(repeating: 3, count: 32).base64EncodedString()
        var second = first
        second.id = UUID()
        second.host = "192.168.1.21"
        second.name = "other"
        let sim = Sim()
        sim.listResults = [second.id: .verified]
        let flow = sim.flow(first)
        precondition(flow.replace(LibraryState(devices: [first, second], selected: first.id)))
        await flow.refreshDevices(force: true)
        precondition(flow.lastCheck(second)?.evidence == .system)
        precondition(flow.selectDevice(second) && flow.library.current == second)
        print("PASS 多设备列表状态检查与切换")
    }

    static func safetyTests() async {
        var d = mac
        d.mode = .gateway
        d.receiverKey = Data(repeating: 5, count: 32).base64EncodedString()

        // 1. 指纹不符立即阻断，换线路无法绕过，必须显式 review
        do {
            let sim = Sim()
            sim.checks = [.mismatch]
            let flow = sim.flow(d)
            flow.begin(quick: true)
            await until { !flow.busy }
            precondition(flow.library.current?.identityBlocked == true && !flow.canRestart)
            var changed = flow.library.current!
            changed.route = .tail
            precondition(flow.replace(LibraryState(devices: [changed])))
            precondition(!flow.canRestart)
            sim.checks = [.verified]
            flow.begin(quick: false, review: true)
            await until { !flow.busy }
            precondition(flow.library.current?.identityBlocked == false && flow.canRestart)
        }

        // 2. 取消 Face ID / 撤权 / 发送前断网均不下发重启
        for cause in ["cancel", "revoked", "offline", "changedBoot"] {
            let sim = Sim()
            if cause == "cancel" { sim.restartFailure = .cancelled }
            if cause == "revoked" { sim.grants = [.allowed, .denied] }
            if cause == "offline" { sim.checks = [.unavailable] }
            if cause == "changedBoot" { sim.markers = [Data(repeating: 5, count: 32), Data(repeating: 6, count: 32)] }
            let flow = sim.flow(d)
            flow.requestRestart(expected: d)
            await until { !flow.busy }
            precondition(!sim.calls.contains("restart") && flow.pending == nil && flow.restartError != nil, cause)
        }

        // 3. 发送后切后台再回来，自动续跑核实，绝不重发重启
        do {
            let sim = Sim()
            sim.journal = RecoveryJournal()
            sim.suspendAt = "restart"
            sim.markers = [Data(repeating: 5, count: 32), Data(repeating: 5, count: 32), Data(repeating: 8, count: 32)]
            let flow = sim.flow(d)
            flow.requestRestart(expected: d)
            await until { sim.pending != nil }
            flow.leftApp()
            sim.resume()
            await until { !flow.busy }
            precondition(flow.pending != nil)
            flow.returned()
            await until { !flow.busy }
            precondition(flow.pending == nil && sim.calls.filter { $0 == "restart" }.count == 1)
        }

        // 4. 损坏的恢复记录禁止发起新操作
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try! Data("bad".utf8).write(to: file)
            let sim = Sim()
            sim.journal = RecoveryJournal(url: file)
            let flow = sim.flow(d)
            precondition(!flow.canRestart && !flow.canUnlock)
            flow.requestRestart(expected: d)
            flow.begin(quick: true)
            precondition(sim.calls.isEmpty)
        }

        print("PASS 指纹阻断与复核、授权取消/撤权拦截、后台切回不重发与损坏记录保护")
    }
}
