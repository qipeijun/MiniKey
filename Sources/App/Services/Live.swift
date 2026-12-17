import CryptoKit
import Foundation
import LocalAuthentication
import Network
import Observation

extension Device {
    var account: String {
        let identity = [id.uuidString, user, pin].joined(separator: "|")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

}

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor @Observable final class TargetVerifier {
    private let monitor = NWPathMonitor()
    private let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private var path: NWPath?
    private var wifiPath: NWPath?
    init() {
        monitor.pathUpdateHandler = { [weak self] value in
            Task { @MainActor in self?.path = value }
        }
        monitor.start(queue: DispatchQueue(label: "MiniKey.path"))
        wifi.pathUpdateHandler = { [weak self] value in
            Task { @MainActor in self?.wifiPath = value }
        }
        wifi.start(queue: DispatchQueue(label: "MiniKey.wifi"))
    }
    deinit { monitor.cancel(); wifi.cancel() }

    /// 优先绑定同子网的物理网卡以绕过 VPN 重叠路由；若本机已连局域网但与目标跨 VLAN，回退系统路由（0）。
    /// 不强依赖异步 wifiPath 首帧回调，避免冷启动时误报未连 Wi-Fi。
    func wifiIndex(_ host: String) -> Int32? {
        guard Route.home.accepts(host) else { return nil }
        if let path = wifiPath, path.status == .unsatisfied { return nil }
        let wifiNames = wifiPath.map { Set($0.availableInterfaces.filter { $0.type == .wifi }.map(\.name)) }
        var remote = in_addr()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard inet_pton(AF_INET, host, &remote) == 1, getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var hasActiveLAN = false
        var cursor = list
        while let node = cursor {
            let entry = node.pointee
            cursor = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            let flags = Int32(entry.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                name.hasPrefix("en") || (wifiNames?.contains(name) == true),
                let addr = entry.ifa_addr, let mask = entry.ifa_netmask,
                addr.pointee.sa_family == AF_INET, mask.pointee.sa_family == AF_INET else { continue }
            hasActiveLAN = true
            let ip = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let bits = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            if bits != 0, remote.s_addr != ip, (ip & bits) == (remote.s_addr & bits),
                let index = Int32(exactly: if_nametoindex(entry.ifa_name)), index > 0 { return index }
        }
        return hasActiveLAN ? 0 : nil
    }
    /// 临时地址失去 Wi-Fi 绑定时停止。只有原线路可由系统选择路由。
    func interfaceIndex(for d: Device) -> Int32? {
        if d.route == .home, d.wifiRecovery?.host == d.host { return wifiIndex(d.host) }
        return 0
    }
    func verify(_ d: Device) async -> Verification {
        if let p = path, p.status == .unsatisfied {
            if p.unsatisfiedReason == .localNetworkDenied { return .denied }
            if p.unsatisfiedReason == .notAvailable { return .offline }
        }
        guard let index = interfaceIndex(for: d) else { return .offline }
        let handle = MKNewCheck()
        let raw = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                MKCheck(handle, d.endpoint, d.pin, index)
            }.value
        } onCancel: {
            MKCancelCheck(handle)
        }
        return Verification(rawValue: raw) ?? .invalid
    }
}

@MainActor final class CredentialProvider {
    private var active: LAContext?
    func invalidate() {
        active?.invalidate()
        active = nil
    }
    func obtain(_ d: Device, _ quick: Bool, _ save: Bool, _ input: () -> String) async throws
        -> String
    {
        let context = LAContext()
        active = context
        try await Vault.authorize(d, strict: quick || save, context: context)
        try Task.checkCancellation()
        // A biometric sheet can briefly make the scene inactive. Never continue
        // if another app owns the foreground after the system prompt closes.
        for _ in 0..<15 {
            if inForeground { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard inForeground, active === context else { throw AccessFailure.cancelled }
        if !quick { return input() }
        // 认证、读取和取消共用同一个 LAContext，留在主执行器内访问。
        let value = try Vault.read(d, context)
        guard inForeground, active === context else { throw AccessFailure.cancelled }
        return value
    }
    func receiverKey(_ d: Device, operation: ReceiverOperation) async throws -> Data {
        let context = LAContext()
        active = context
        try await Pairing.approve(d, operation: operation, context: context)
        // Face ID 完成回调可能早于应用恢复前台。沿用同一认证上下文，后台或已取消时禁止读密钥。
        for _ in 0..<40 {
            guard active === context else { throw AccessFailure.cancelled }
            if inForeground { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard inForeground, active === context else { throw AccessFailure.cancelled }
        let data = try Pairing.restartKey(d, context: context)
        guard inForeground, active === context else { throw AccessFailure.cancelled }
        return data
    }
    private var inForeground: Bool {
        #if os(macOS)
            return NSApplication.shared.isActive
        #else
            return UIApplication.shared.applicationState == .active
        #endif
    }
}

extension ConnectionServices {
    static func live() -> Self {
        let verifier = TargetVerifier()
        let credentials = CredentialProvider()
        return Self(
            verify: verifier.verify, authorize: credentials.obtain,
            invalidate: credentials.invalidate,
            submit: { d, password in
                guard let index = verifier.interfaceIndex(for: d) else { return .offline }
                let raw = await Task.detached(priority: .userInitiated) {
                    MKUnlock(d.endpoint, d.user, d.pin, password, index)
                }.value
                return Outcome(rawValue: raw) ?? .uncertain
            },
            enroll: { d, password in
                await Task.detached { Vault.save(password, for: d) }.value
            }, persist: { $0.persist() },
            openShortcut: { route in
                guard route == .tail, let url = URL(string: "shortcuts://run-shortcut?name=MiniKey%20Connect") else {
                    return false
                }
                #if os(macOS)
                    return NSWorkspace.shared.open(url)
                #else
                    return await UIApplication.shared.open(url, options: [:])
                #endif
            },
            screen: { host in
                await Task.detached { MKScreenReady(host, 0) == 1 }.value
            },
            wifiScreen: { host in
                guard let index = verifier.wifiIndex(host) else { return false }
                return await Task.detached { MKScreenReady(host, index) == 1 }.value
            },
            evidence: { d in
                guard let index = verifier.interfaceIndex(for: d) else { return .down }
                return await Task.detached(priority: .userInitiated) {
                    if d.hasReceiver, let peer = d.receiverKey {
                        let reply = MKReceiverCheck(d.endpoint, peer)
                        if reply == 1 { return BootEvidence.system }
                        if reply == 2 { return BootEvidence.receiverChanged }
                    }
                    return BootEvidence(rawValue: MKBootStage(d.endpoint, d.user, d.pin, index)) ?? .down
                }.value
            },
            bootMarker: { d in
                guard let peer = d.receiverKey, d.hasReceiver else { return nil }
                return await Task.detached(priority: .userInitiated) { () -> Data? in
                    var output = [UInt8](repeating: 0, count: 32)
                    let status = output.withUnsafeMutableBufferPointer {
                        MKReceiverMarker(d.recovery == .managed ? 1 : 0, d.endpoint, peer, $0.baseAddress, 32)
                    }
                    return status == 1 ? Data(output) : nil
                }.value
            },
            permission: { await $0.pairingState() },
            resolve: { name in
                await Task.detached { resolveTailAddress(name) }.value
            }, receiverApproval: credentials.receiverKey,
            testConnection: { d, key, marker in
                guard let peer = d.receiverKey, d.hasReceiver, marker.count == 32, key.count == 32 else {
                    return (.denied, [])
                }
                return await Task.detached(priority: .userInitiated) { () -> (RestartResult, [String]) in
                    var bytes = [UInt8](repeating: 0, count: 128)
                    let result = key.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
                        MKTestConnection(d.recovery == .managed ? 1 : 0, marker.base64EncodedString(),
                            d.endpoint, peer, ptr.bindMemory(to: UInt8.self).baseAddress, 32, &bytes, 128)
                    }
                    let hosts = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                        .split(separator: ",").prefix(8).map(String.init)
                    return (RestartResult(rawValue: result) ?? .uncertain, hosts)
                }.value
            },
            onWiFi: { verifier.wifiIndex($0) != nil },
            restart: { d, key, marker in
                guard let peer = d.receiverKey, d.hasReceiver, marker.count == 32, key.count == 32 else {
                    return .denied
                }
                let result = await Task.detached(priority: .userInitiated) {
                    key.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
                        MKRequestRestart(
                            d.recovery == .managed ? 1 : 0, marker.base64EncodedString(), d.endpoint, peer,
                            ptr.bindMemory(to: UInt8.self).baseAddress, 32)
                    }
                }.value
                return RestartResult(rawValue: result) ?? .uncertain
            })
    }
}

// 使用系统解析器，遵循 Tailscale 的分流 DNS。只接受唯一私网 IPv4，不尝试其他主机。
private func resolveTailAddress(_ name: String) -> String? {
    guard PairingInvite.validDNS(name) else { return nil }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(name + ".", nil, &hints, &result) == 0, let first = result else { return nil }
    defer { freeaddrinfo(first) }
    var addresses = Set<String>()
    while let entry = result {
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let item = entry.pointee
        guard getnameinfo(item.ai_addr, item.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0
        else { return nil }
        let ip = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard Route.isDirectIP(ip) else { return nil }
        addresses.insert(ip)
        result = item.ai_next
    }
    return addresses.count == 1 ? addresses.first : nil
}
