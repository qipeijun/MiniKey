import Foundation

enum RecoveryMode: String, Codable, CaseIterable, Sendable {
    case untested, gateway, managed
    var title: String {
        switch self {
        case .untested: return "仅检查与解锁"
        case .gateway: return "独立中转或企业 VPN"
        case .managed: return "单机 · 已部署认证重启"
        }
    }
    var guidance: String {
        switch self {
        case .untested: return "默认不发起重启。先在现场验证重启后还能从外网进入桌面。"
        case .gateway: return "需要另一台常在线设备、子网路由或公司批准的 VPN 网关，磁盘解锁前就能到达 Mac。"
        case .managed: return "先在目标端准备认证重启、登录前联网与屏幕共享。演练只检查连接，不会主动重启或输入密码。"
        }
    }
}

enum BootEvidence: Int32, Sendable {
    case unknown = 20
    case locked, system, changed, down, receiverChanged
    var title: String {
        switch self {
        case .unknown: return "指纹匹配，启动阶段未知"
        case .locked: return "正在等待 FileVault 解锁"
        case .system: return "配对接收端在线，macOS 已运行"
        case .changed: return "Mac 指纹不符，已停止"
        case .down: return "尚未连到 Mac"
        case .receiverChanged: return "接收端公钥不符，请在现场重新配对"
        }
    }
}

enum RestartResult: Int32, Sendable {
    case offline = 0
    case accepted, changed, uncertain, denied
}

struct RecoveryRecord: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case restart, unlock }
    let action: Action
    let started: Date
    let route: Route
    var acknowledged: Bool = false
    var origin: Data?
    var interrupted: Date?
    var returned: Date?
    var restartAt: Date?
    var restartRoute: Route?
    var receipt: Int32?
    var desktop: Date?
    var uu: Date?
    var headline: String {
        switch action {
        case .restart: return acknowledged ? "已接收重启请求，执行结果待确认" : "重启请求待核实，不会再发"
        case .unlock: return receipt.flatMap(Outcome.init(rawValue:))?.text.0 ?? "上次解锁结果待核实，不会再发"
        }
    }
}

// Write a separate, atomic receipt BEFORE crossing the side-effect boundary.
// The key is a device UUID. No usernames, routes' addresses or secrets in this file.
@MainActor final class RecoveryJournal {
    private let url: URL?
    private var entries: [String: RecoveryRecord] = [:]
    private(set) var readable = true
    init(url: URL? = nil) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            entries = try JSONDecoder().decode([String: RecoveryRecord].self, from: Data(contentsOf: url))
        } catch { readable = false }
    }
    static func live() -> RecoveryJournal {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return RecoveryJournal(
            url: base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "MiniKey")
                .appendingPathComponent("recovery-v1.json"))
    }
    func get(_ id: UUID) -> RecoveryRecord? { entries[id.uuidString] }
    func put(_ id: UUID, _ item: RecoveryRecord?) -> Bool {
        guard readable else { return false }
        var next = entries
        next[id.uuidString] = item
        do {
            if let url {
                let parent = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(next)
                try data.write(to: url, options: .atomic)
                guard try Data(contentsOf: url) == data else { return false }
            }
            entries = next
            return true
        } catch { return false }
    }
}

extension Device {
    var recovery: RecoveryMode { mode ?? .untested }
    var hasReceiver: Bool {
        guard let receiverKey, let data = Data(base64Encoded: receiverKey) else { return false }
        return data.count == 32 && data.base64EncodedString() == receiverKey
    }
    func samePlan(_ other: Device) -> Bool {
        id == other.id && pin == other.pin && user == other.user && host == other.host
            && relay == other.relay
            && RoutePlanner.select(self) == RoutePlanner.select(other) && receiverKey == other.receiverKey
            && recovery == other.recovery && (recovery != .managed || watch == other.watch)
    }
    var rehearsed: Bool {
        guard let date = drillAt, date <= Date(), recovery != .untested, hasReceiver,
            identityBlocked != true
        else { return false }
        if recovery == .managed {
            guard registeredBoot?.count == 32, let observedReturn, observedReturn <= date,
                date.timeIntervalSince(observedReturn) <= 1200,
                watch
            else { return false }
        }
        return drillRoute == RoutePlanner.select(self)
    }
}

// All imported fields are advisory. No UUID, trust, receipts, routing automation or keychain state.
struct DeviceTransfer: Codable {
    let version: Int
    let name, host, user, relay: String
    let route: Route
    init(_ d: Device) {
        version = 1
        name = d.name
        host = d.host
        user = d.user
        relay = d.relay
        route = RoutePlanner.select(d)
    }
    func encode() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
    static func draft(from text: String) -> Device? {
        guard text.utf8.count <= 4096,
            let value = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
            value.version == 1
        else { return nil }
        var d = Device(
            name: value.name, host: value.host, relay: value.relay, user: value.user,
            pin: "SHA256:" + String(repeating: "A", count: 43), route: value.route
        ).trimmed
        // Validate the address without silently importing an authenticated-restart policy.
        if d.route == .tail && MKAddress(d.host, 0) != 1 { d.mode = .managed }
        guard d.valid else { return nil }
        d.mode = nil
        d.pin = ""
        return d
    }
}

extension Device {
    func desktopURL(isPhone: Bool) -> URL? {
        guard valid, identityBlocked != true, recovery == .managed, watch else { return nil }
        if !isPhone { return URL(string: "vnc://" + endpoint) }
        var parts = URLComponents()
        parts.scheme = "jump"
        parts.host = ""
        parts.queryItems = [
            URLQueryItem(name: "host", value: endpoint),
            URLQueryItem(name: "protocol", value: "vnc"),
            URLQueryItem(name: "port", value: "5900"),
        ]
        return parts.url
    }
}

// One local trust domain per target account. No transferable grants and no
// wall-clock expiry. All enrolled keys share this receiver's IP and mode.
struct TrustedController: Codable, Equatable, Identifiable {
    var name: String
    let key: String
    var id: String { key }
}

struct ReceiverTrust: Codable, Equatable {
    let version: Int
    let ip: String
    let receiver: String
    let managed: Bool
    var paused: Bool
    var peers: [TrustedController]

    static func validKey(_ value: String) -> Bool {
        guard let raw = Data(base64Encoded: value) else { return false }
        return raw.count == 32 && raw.base64EncodedString() == value
    }
    var valid: Bool {
        guard version == 1, !ip.utf8.contains(0), MKAddress(ip, 1) == 1, Self.validKey(receiver),
            (1...8).contains(peers.count), Set(peers.map(\.key)).count == peers.count
        else { return false }
        return peers.allSatisfy {
            Self.validKey($0.key) && $0.key != receiver && (1...48).contains($0.name.count)
                && $0.name.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
    var peerList: String { peers.map(\.key).joined(separator: ",") }
    func permits(_ key: String) -> Bool {
        valid && !paused && peers.contains { $0.key == key }
    }
    func removing(_ key: String) -> ReceiverTrust? {
        var updated = self
        updated.peers.removeAll { $0.key == key }
        return updated.peers.isEmpty ? nil : updated
    }
}
