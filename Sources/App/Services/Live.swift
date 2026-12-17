import CryptoKit
import Foundation
import LocalAuthentication
import Network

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

@MainActor final class TargetVerifier {
    private let monitor = NWPathMonitor()
    private var path: NWPath?
    init() {
        monitor.pathUpdateHandler = { [weak self] value in
            Task { @MainActor in self?.path = value }
        }
        monitor.start(queue: DispatchQueue(label: "MiniKey.path"))
    }
    deinit { monitor.cancel() }
    func verify(_ d: Device) async -> Verification {
        if let p = path, p.status == .unsatisfied {
            if p.unsatisfiedReason == .localNetworkDenied { return .denied }
            if p.unsatisfiedReason == .notAvailable { return .offline }
        }
        let handle = MKNewCheck()
        let raw = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                MKCheck(handle, d.endpoint, d.pin)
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
                let raw = await Task.detached(priority: .userInitiated) {
                    MKUnlock(d.endpoint, d.user, d.pin, password)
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
                await Task.detached { MKScreenReady(host) == 1 }.value
            },
            evidence: { d in
                await Task.detached(priority: .userInitiated) {
                    if d.hasReceiver, let peer = d.receiverKey {
                        let reply = MKReceiverCheck(d.endpoint, peer)
                        if reply == 1 { return BootEvidence.system }
                        if reply == 2 { return BootEvidence.receiverChanged }
                    }
                    return BootEvidence(rawValue: MKBootStage(d.endpoint, d.user, d.pin)) ?? .down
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
                    return .denied
                }
                let result = await Task.detached(priority: .userInitiated) {
                    key.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
                        MKTestConnection(d.recovery == .managed ? 1 : 0, marker.base64EncodedString(),
                            d.endpoint, peer, ptr.bindMemory(to: UInt8.self).baseAddress, 32)
                    }
                }.value
                return RestartResult(rawValue: result) ?? .uncertain
            },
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
