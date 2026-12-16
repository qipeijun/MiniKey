import Foundation

enum Route: String, CaseIterable, Identifiable, Codable, Sendable {
    case home, tail, relay, netbird
    var id: String { rawValue }
    var title: String {
        switch self {
        case .netbird: return "NetBird"
        case .home: return "内网 / VPN"
        case .tail: return "Tailscale"
        case .relay: return "节点小宝"
        }
    }
    var help: String {
        switch self {
        case .netbird: return "填写目标 Mac 的 NetBird 私网 IPv4。两端需先加入同一获批网络。目标端通过系统服务启动，仍需先解锁磁盘。"
        case .home: return "使用本地网络或获得授权的企业 VPN 到达目标内网地址。"
        case .tail: return "可在 Tailscale 开启按需连接。通过独立子网路由访问内网 IP，不用 Mac mini 自己的 100 地址。"
        case .relay: return "先连接节点小宝。使用另一台在线设备通过「自定义组网」映射出的地址。"
        }
    }
}
struct Device: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var host = ""
    var relay = ""
    var user = ""
    var pin = ""
    var route: Route = .home
    var watch = true
    var saved = false
    var lastVerifiedRoute: Route?
    var verifiedAt: Date?
    var automaticRoute: Bool?
    var useShortcut: Bool?
    var openRelayShortcut: Bool?
    var promptRelayOnFailure: Bool?
    var identityBlocked: Bool?
    var receiverKey: String?
    // 仅缓存控制端公钥供只读核验，私钥仍保留在生物识别钥匙串。
    var controllerKey: String?
    var magicDNS: String?
    var mode: RecoveryMode?
    var registeredBoot: Data?
    var observedReturn: Date?
    var drillAt: Date?
    var drillRoute: Route?
    var endpoint: String { RoutePlanner.select(self) == .relay ? relay : host }
    var automaticPreparation: Bool {
        switch RoutePlanner.select(self) {
        case .home, .netbird: return false
        case .tail: return useShortcut == true
        case .relay: return openRelayShortcut == true && promptRelayOnFailure == true
        }
    }
    var valid: Bool {
        guard !name.isEmpty, name.count <= 38,
            ![name, host, relay, user, pin].contains(where: { $0.utf8.contains(0) }),
            MKAddress(
                host,
                (RoutePlanner.select(self) == .netbird
                    || (recovery == .managed && RoutePlanner.select(self) == .tail)) ? 1 : 0) == 1,
            relay.isEmpty || MKAddress(relay, 1) == 1
        else { return false }
        return MKValid(endpoint, user, pin) == 1
    }
    var trimmed: Device {
        var d = self
        for path in [\Device.host, \Device.user, \Device.pin, \Device.name, \Device.relay] {
            d[keyPath: path] = self[keyPath: path].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return d
    }
}
struct LibraryState: Codable {
    var devices = [Device]()
    var selected: UUID?
    var current: Device? { devices.first { $0.id == selected } ?? devices.first }
    static func load(defaults: UserDefaults = .standard) -> Self {

        if let data = defaults.data(forKey: "devices.v2"),
            let state = try? JSONDecoder().decode(Self.self, from: data)
        {
            return state
        }
        if defaults.object(forKey: "devices.v2") != nil { return Self() }
        struct Legacy: Decodable { let host, user, pin: String }
        if let data = defaults.data(forKey: "personalMac.v1"),
            let old = try? JSONDecoder().decode(Legacy.self, from: data)
        {
            let d = Device(name: "Mac mini", host: old.host, user: old.user, pin: old.pin)
            if d.valid { return Self(devices: [d], selected: d.id) }
        }
        return Self()
    }
    @discardableResult
    func persist(defaults: UserDefaults = .standard) -> Bool {
        if let existing = defaults.object(forKey: "devices.v2") {
            guard let raw = existing as? Data,
                (try? JSONDecoder().decode(Self.self, from: raw)) != nil
            else { return false }
        } else if defaults.object(forKey: "personalMac.v1") != nil,
            Self.load(defaults: defaults).current == nil
        {
            return false
        }
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: "devices.v2")
        guard defaults.data(forKey: "devices.v2") == data else { return false }
        defaults.removeObject(forKey: "personalMac.v1")
        return true
    }
    mutating func put(_ device: Device) {
        if let i = devices.firstIndex(where: { $0.id == device.id }) {
            devices[i] = device
        } else {
            devices.append(device)
        }
        selected = device.id
    }
}

enum RoutePlanner {
    static func select(_ d: Device) -> Route {
        if d.automaticRoute == true, let last = d.lastVerifiedRoute,
            d.verifiedAt != nil, last != .relay || !d.relay.isEmpty
        {
            return last
        }
        return d.route
    }
}

enum Outcome: Int32 {
    case invalid = 1
    case offline, wrongKey, challenge, uncertain, normal, unlocked, refused
    var text: (String, String) {
        switch self {
        case .unlocked: return ("磁盘已解锁", "Mac 正在继续启动。稍后使用屏幕共享登录桌面，再检查 UU 是否在线。")
        case .normal: return ("已通过普通 SSH 认证", "没有收到磁盘解锁回执。系统可能已经启动，请使用屏幕共享确认。")
        case .uncertain: return ("解锁结果待确认", "提交后连接中断，未收到明确回执。先检查桌面或 UU 状态，避免重复输入。")
        case .refused: return ("认证未通过", "请核对本地账户、密码和解锁权限。为避免锁定账户，应用已停止尝试。")
        case .wrongKey: return ("主机指纹不符", "没有发送密码。请在 Mac mini 本机重新核对地址和指纹。")
        case .challenge: return ("认证方式不匹配", "没有提交密码。请核对系统版本及远程登录设置，或用系统终端确认登录提示。")
        case .offline: return ("未能建立安全连接", "请检查本地网络权限、网线、内网地址、远程登录和主机密钥类型。")
        case .invalid: return ("请核对输入", "检查设备配置与密码格式。")
        }
    }
}
