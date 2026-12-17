import Foundation

enum RecoveryMode: String, Codable, CaseIterable, Sendable {
    /// 仅检查连接与解锁，不允许请求重启。
    case untested
    /// 通过局域网或独立的 Tailscale 子网路由恢复。
    case gateway
    /// 目标端已部署外部认证重启和登录前联网。
    case managed
    var title: String {
        switch self {
        case .untested: return "仅检查与解锁"
        case .gateway: return "局域网或子网路由"
        case .managed: return "单机恢复"
        }
    }
    var guidance: String {
        switch self {
        case .untested: return "默认不发起重启。先在现场验证重启后还能从外网进入桌面。"
        case .gateway: return "外网访问需要另一台常在线的 Tailscale 子网路由，能在磁盘解锁前到达 Mac。"
        case .managed: return "首次演练请留在 Mac 旁。Wi-Fi 恢复和外网恢复分别验证，均需开启远程登录与屏幕共享。"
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

enum ReceiverOperation: Sendable {
    /// 仅请求已配对的 Mac 回执，不触发重启倒计时。
    case test
    /// 用户在目标旁明确确认的首次真实重启，需单独验证恢复。
    case rehearsal
    /// 单独确认后，请求正常重启。
    case restart
}

enum RestartResult: Int32, Sendable {
    case offline = 0
    case accepted, changed, uncertain, denied
}

/// 从面板可见时开始计时。进度环连续消退，数字向上取整，唤醒延迟不累加。
struct RestartCountdown: Sendable {
    static let seconds = 10
    let deadline: ContinuousClock.Instant

    init(start: ContinuousClock.Instant) {
        deadline = start.advanced(by: .seconds(Self.seconds))
    }

    func reading(at now: ContinuousClock.Instant) -> (seconds: Int, fraction: Double) {
        let total = Double(Self.seconds)
        let remaining = min(total, max(0, now.duration(to: deadline) / .seconds(1)))
        return (Int(remaining.rounded(.up)), remaining / total)
    }

    func nextTick(after seconds: Int) -> ContinuousClock.Instant {
        deadline.advanced(by: .seconds(1 - seconds))
    }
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
    /// 旧版记录缺省为普通任务。演练须保留至用户确认恢复或明确结束。
    var rehearsal: Bool?
    /// 已明确无法验证登录前恢复时，重开应用也不能补记成功。
    var rehearsalFailure: String?
    /// 用户报告曾在现场输入密码。即使稍后连回，也只能完成现场恢复。
    var assisted: Bool?
    /// 仅记录原配对接收端已进入新启动的核验时间，不代表现在在线或登录前可达。
    var restartVerifiedAt: Date?
    /// 非空时通过本次固定的局域网地址观察恢复，主控制地址和重启回执保持不变。
    var wifiHost: String?
    /// 发出解锁前写入。中断或结果不明时只能复查，不能再次提交。
    var unlockRequestedAt: Date?
    /// 解锁已确认但可选的本机快捷记录保存失败，后续进度不能掩盖此提示。
    var saveFailed: Bool?
    var isWiFi: Bool { action == .restart && wifiHost != nil }
    var isRehearsal: Bool { action == .restart && rehearsal == true }
    var headline: String {
        switch action {
        case .restart:
            if restartVerifiedAt != nil { return "已核实 Mac 重启" }
            if isRehearsal && acknowledged { return "Mac 已接收重启请求" }
            return acknowledged ? "已接收重启请求，执行结果待确认" : "重启请求待核实，不会再发"
        case .unlock: return receipt.flatMap(Outcome.init(rawValue:))?.text.0 ?? "上次解锁结果待核实，不会再发"
        }
    }
}

// 提交前按设备 UUID 原子写入操作记录。仅同一 Wi-Fi 恢复固定本次局域网地址，不保存账户或凭据。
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
    var directTailscale: Bool { RoutePlanner.select(self) == .tail && Route.isDirectIP(host) }
    var needsConnectionTest: Bool { directTailscale && connectionTestedAt == nil }

    var wifiReady: Bool {
        guard directTailscale, recovery == .managed, watch, !needsConnectionTest, hasReceiver,
            identityBlocked != true, let wifiRecovery, Route.home.accepts(wifiRecovery.host),
            let date = wifiRecovery.completedAt, date <= Date() else { return false }
        return true
    }

    /// 仅临时用于本地 SSH 和桌面，不能替代原设备写回设备库或查找接收服务。
    func localTarget(_ ip: String) -> Device? {
        guard Route.home.accepts(ip) else { return nil }
        var target = self
        target.host = ip
        target.route = .home
        target.automaticRoute = false
        target.receiverKey = nil
        target.magicDNS = nil
        target.wifiRecovery = WiFiRecovery(host: ip)
        return target.valid ? target : nil
    }

    /// 直连时，当前可达无法证明磁盘解锁后能重新连接。
    var readyForRestart: Bool {
        guard recovery != .untested else { return false }
        guard directTailscale else { return true }
        return recovery == .managed && !needsConnectionTest && rehearsed
    }
    var hasReceiver: Bool {
        guard let receiverKey, let data = Data(base64Encoded: receiverKey) else { return false }
        return data.count == 32 && data.base64EncodedString() == receiverKey
    }
    func samePlan(_ other: Device) -> Bool {
        id == other.id && pin == other.pin && user == other.user && host == other.host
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
    let name, host, user: String
    let route: Route
    init(_ d: Device) {
        version = 1
        name = d.name
        host = d.host
        user = d.user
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
            name: value.name, host: value.host, user: value.user,
            pin: "SHA256:" + String(repeating: "A", count: 43), route: value.route
        ).trimmed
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
    var managed: Bool
    var paused: Bool
    var peers: [TrustedController]
    var tailNodeID: String?
    var preferredRoute: Route?

    var checkOnly: Bool { Route.isDirectIP(ip) && !managed }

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

    var mode: RecoveryMode {
        if managed { return .managed }
        return Route.isDirectIP(host) ? .untested : .gateway
    }

    func failureMessage(_ reason: Verification) -> String {
        switch reason {
        case .mismatch: return "SSH 指纹不符，已停止配对。请在 Mac 核对主机身份。"
        case .offline: return "手机没有可用网络。联网后点「重新连接」。"
        case .denied: return "请在 iPhone「设置 → 隐私与安全性 → 本地网络」允许归航访问后重新连接。"
        case .invalid: return "地址或主机指纹无效，请在 Mac 刷新配对码后再扫。"
        case .incompatible: return "无法验证远程登录服务，请在 Mac 核对 ED25519 主机密钥。"
        case .cancelled: return "检查已取消，请重新连接。"
        case .verified: return ""
        case .unavailable: break
        }
        if route == .tail && !Route.isDirectIP(host) {
            return "无法通过子网路由访问 Mac。若要直连，请在 Mac 更新地址，选择 Tailscale 直连并重新扫码。"
        }
        let network = route == .tail ? "两端已连接同一 Tailscale 网络" : "两端在同一局域网，且已允许本地网络访问"
        return "尚未连到 Mac 的远程登录服务。请确认" + network + "，再点「重新连接」。"
    }

    var connectionTitle: String {
        guard route == .tail else { return route.title }
        return Route.isDirectIP(host) ? "Tailscale 直连" : "Tailscale 子网路由"
    }

    func encode() throws -> String {
        Self.prefix + String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func decode(_ payload: String) -> Self? {
        guard payload.utf8.count <= 2048, payload.hasPrefix(prefix),
            let value = try? JSONDecoder().decode(Self.self, from: Data(payload.dropFirst(prefix.count).utf8)),
            (1...38).contains(value.name.count), value.name.rangeOfCharacter(from: .controlCharacters) == nil,
            value.route.accepts(value.host),
            ReceiverTrust.validKey(value.receiver),
            value.token.map(ReceiverTrust.validKey) ?? true,
            value.magicDNS.map({ value.route == .tail && Route.isDirectIP(value.host) && Self.validDNS($0) }) ?? true,
            !value.user.utf8.contains(0), value.fingerprint?.utf8.contains(0) != true,
            MKValid(value.host, value.user, value.fingerprint ?? "SHA256:" + String(repeating: "A", count: 43)) == 1
        else { return nil }
        return value
    }

    /// 仅对现场邀请自动申请。旧版码缺少令牌时保留人工入口。
    func canConnectAfterScan(_ device: Device) -> Bool {
        guard let token, ReceiverTrust.validKey(token), let fingerprint,
            device.receiverKey == receiver, device.pin == fingerprint, device.user == user,
            device.host == host, device.recovery == mode, RoutePlanner.select(device) == route,
            device.identityBlocked != true, device.valid else { return false }
        return true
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
            d.identityBlocked != true else { return nil }
        // 模式变更必须通过现场申请，随后还要由目标端按新模式回执。旧演练不沿用。
        if d.recovery != mode {
            guard let token, ReceiverTrust.validKey(token) else { return nil }
            d.drillAt = nil
            d.drillRoute = nil
            d.registeredBoot = nil
            d.observedReturn = nil
            d.lastAssistedRestart = nil
            d.wifiRecovery = nil
            d.connectionTestedAt = nil
        }
        d.mode = mode
        d.host = host
        d.magicDNS = magicDNS
        if RoutePlanner.select(d) != route || d.route != route {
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
        guard recovery != .gateway, Route.isDirectIP(host), RoutePlanner.select(self) == .tail, hasReceiver,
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
        let ips = status.Self.TailscaleIPs.filter(Route.isDirectIP)
        guard ips.count == 1 else { return nil }
        var name = status.Self.DNSName?.lowercased() ?? ""
        if name.last == "." { name.removeLast() }
        let useName = status.CurrentTailnet?.MagicDNSEnabled == true && PairingInvite.validDNS(name)
        return Self(id: status.Self.ID, ip: ips[0], dns: useName ? name : nil)
    }
}

extension ReceiverTrust {
    func following(_ node: TailNode) -> Self? {
        guard !paused, preferredRoute == .tail, tailNodeID == node.id, Route.isDirectIP(ip), Route.isDirectIP(node.ip),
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
            if !device.readyForRestart && permission == .allowed { return "在线 · 已配对" }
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

struct LocalInterfaceAddress: Identifiable, Hashable {
    let iface: String
    let ip: String
    let network: String?
    var isLAN: Bool { iface.hasPrefix("en") }
    var title: String { network ?? (isLAN ? "局域网" : "其他网络 · 请核对来源") }
    var id: String { "\(iface)-\(ip)" }
}

/// 同一条 Tailscale 线路只有显式选择子网路由时才使用物理网卡。
enum ReceiverPath: String, CaseIterable {
    /// 同一局域网，绑定本机物理网卡。
    case lan = "局域网"
    /// 直连本机 Tailscale 节点。
    case direct = "Tailscale 直连"
    /// 由另一台 Tailscale 设备路由至本机局域网地址。
    case subnet = "Tailscale 子网路由"

    var route: Route { self == .lan ? .home : .tail }

    static func saved(_ trust: ReceiverTrust) -> Self? {
        guard trust.preferredRoute != .retired else { return nil }
        if Route.isDirectIP(trust.ip) { return trust.preferredRoute == .home ? nil : .direct }
        return trust.preferredRoute == .tail ? .subnet : .lan
    }

    func choices(_ interfaces: [LocalInterfaceAddress], node: TailNode?) -> [LocalInterfaceAddress] {
        interfaces.filter { entry in
            if self == .direct {
                guard Route.isDirectIP(entry.ip) else { return false }
                if let node { return entry.ip == node.ip }
                return entry.network == "Tailscale"
            }
            return entry.isLAN && entry.network != "Tailscale" && Route.home.accepts(entry.ip)
        }
    }

    func matches(_ ip: String, interfaces: [LocalInterfaceAddress], node: TailNode?) -> Bool {
        choices(interfaces, node: node).contains { $0.ip == ip }
    }
}
