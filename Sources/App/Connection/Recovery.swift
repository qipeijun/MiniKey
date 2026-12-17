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
    var ip: String
    let receiver: String
    let managed: Bool
    var paused: Bool
    var peers: [TrustedController]
    var tailNodeID: String?
    var preferredRoute: Route?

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

/// 现场配对码只提供待核对的资料，不携带私钥、密码、既有授权或演练记录。
struct PairingInvite: Codable {
    private static let prefix = "MiniKeyPair:1:"
    let name: String
    let host: String
    let user: String
    let route: Route
    let managed: Bool
    let receiver: String
    let fingerprint: String?
    var token: String?
    var magicDNS: String?

    var mode: RecoveryMode { managed ? .managed : .gateway }

    static func validHost(_ host: String, route: Route, managed: Bool) -> Bool {
        let mapped = route == .netbird || (route == .tail && managed)
        return !host.utf8.contains(0) && MKAddress(host, mapped ? 1 : 0) == 1
    }

    func encode() throws -> String {
        Self.prefix + String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func decode(_ payload: String) -> Self? {
        guard payload.utf8.count <= 2048, payload.hasPrefix(prefix),
            let value = try? JSONDecoder().decode(Self.self, from: Data(payload.dropFirst(prefix.count).utf8)),
            (1...38).contains(value.name.count), value.name.rangeOfCharacter(from: .controlCharacters) == nil,
            validHost(value.host, route: value.route, managed: value.managed),
            ReceiverTrust.validKey(value.receiver),
            value.token.map(ReceiverTrust.validKey) ?? true,
            value.magicDNS.map({ value.managed && value.route == .tail && Self.validDNS($0) }) ?? true,
            !value.user.utf8.contains(0), value.fingerprint?.utf8.contains(0) != true,
            MKValid(value.host, value.user, value.fingerprint ?? "SHA256:" + String(repeating: "A", count: 43)) == 1
        else { return nil }
        return value
    }

    /// 仅对现场邀请自动申请。节点小宝缺少映射或旧版码缺少令牌时保留人工入口。
    func canConnectAfterScan(_ device: Device) -> Bool {
        guard let token, ReceiverTrust.validKey(token), let fingerprint,
            device.receiverKey == receiver, device.pin == fingerprint, device.user == user,
            device.host == host, device.recovery == mode, RoutePlanner.select(device) == route,
            device.identityBlocked != true, device.valid else { return false }
        return route != .relay || !device.relay.isEmpty
    }

    static func validDNS(_ name: String) -> Bool {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count == 4 && name.hasSuffix(".ts.net") && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    // 只有同一账户、同一接收身份和 SSH 指纹才能沿用设备及其钥匙串引用。
    func merging(_ devices: [Device]) -> Device? {
        let matches = devices.filter { $0.receiverKey == receiver }
        guard !matches.isEmpty else { return draft }
        guard matches.count == 1, var d = matches.first, d.pin == fingerprint, d.user == user,
            d.recovery == mode, d.identityBlocked != true else { return nil }
        d.host = host
        d.magicDNS = magicDNS
        if RoutePlanner.select(d) != route {
            d.route = route
            d.automaticRoute = false
        }
        return d
    }

    var draft: Device {
        Device(name: name, host: host, user: user, pin: fingerprint ?? "", route: route,
            receiverKey: receiver, magicDNS: magicDNS, mode: mode)
    }
}

/// 与 MKPairingStatus 的只读回执对应，不代表控制端已通过生物识别。
enum PairingState: Int32, Sendable {
    /// 0 未收到可验证的回执，包括旧版接收端。
    case unknown = 0
    /// 1 当前模式的可信列表包含本机公钥。
    case allowed = 1
    /// 2 本机公钥不在可信列表中。
    case denied = 2
    /// 3 已收到申请，等待 Mac 本机确认。
    case waiting = 3
    /// 4 接收端身份变化，禁止继续。
    case changed = 4
}

extension Device {
    var recoveryName: String? {
        guard recovery == .managed, RoutePlanner.select(self) == .tail, hasReceiver,
            let magicDNS, PairingInvite.validDNS(magicDNS) else { return nil }
        return magicDNS
    }

    func pairingState(token: String = "") async -> PairingState {
        guard valid, let receiverKey, hasReceiver, let controllerKey,
            ReceiverTrust.validKey(controllerKey), token.isEmpty || ReceiverTrust.validKey(token)
        else { return .unknown }
        return await Task.detached {
            PairingState(rawValue: MKPairingStatus(self.recovery == .managed ? 1 : 0,
                self.endpoint, receiverKey, controllerKey, token)) ?? .unknown
        }.value
    }
}

/// 仅解码本机状态。节点 ID 可区分同一隧道换址和切换到其他账户。
struct TailNode: Equatable, Sendable {
    let id: String
    let ip: String
    let dns: String?

    static func decode(_ data: Data) -> Self? {
        struct Status: Decodable {
            struct Peer: Decodable {
                let ID: String
                let TailscaleIPs: [String]
                let DNSName: String?
            }
            struct Network: Decodable { let MagicDNSEnabled: Bool }
            let BackendState: String
            let `Self`: Peer
            let CurrentTailnet: Network?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data),
            status.BackendState == "Running", !status.Self.ID.isEmpty else { return nil }
        let ips = status.Self.TailscaleIPs.filter { !$0.utf8.contains(0) && MKAddress($0, 1) == 1 }
        guard ips.count == 1 else { return nil }
        var name = status.Self.DNSName?.lowercased() ?? ""
        if name.last == "." { name.removeLast() }
        let useName = status.CurrentTailnet?.MagicDNSEnabled == true && PairingInvite.validDNS(name)
        return Self(id: status.Self.ID, ip: ips[0], dns: useName ? name : nil)
    }
}

extension ReceiverTrust {
    func following(_ node: TailNode) -> Self? {
        guard managed, !paused, preferredRoute == .tail, tailNodeID == node.id,
            node.ip != ip else { return nil }
        var updated = self
        updated.ip = node.ip
        return updated.valid ? updated : nil
    }
}

/// 设备列表的最近一次只读结果。不可用于允许重启。
struct DeviceCheck: Sendable {
    let device: Device
    let evidence: BootEvidence
    let permission: PairingState
    let date: Date

    func fresh(at now: Date) -> Bool {
        (0..<30).contains(now.timeIntervalSince(date))
    }

    var title: String {
        switch evidence {
        case .system:
            switch permission {
            case .allowed: return "在线 · 已授权"
            case .denied: return "在线 · 未授权"
            default: return "在线 · 授权待核实"
            }
        case .locked: return "等待解锁"
        case .unknown: return device.hasReceiver ? "主机可达 · 接收未确认" : "主机可达"
        case .changed, .receiverChanged: return "身份异常"
        case .down: return "离线或不可达"
        }
    }
}
