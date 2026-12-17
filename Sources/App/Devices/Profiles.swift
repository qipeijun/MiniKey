import Foundation

enum Route: String, CaseIterable, Identifiable, Codable, Sendable {
    /// 在同一局域网使用 Mac 的物理网卡地址。
    case home
    /// Tailscale 直连或经明确选择的子网路由连接。
    case tail
    /// 旧版已下线的线路，仅读取原有记录，禁止建立连接。
    case retired

    static let allCases: [Route] = [.home, .tail]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if raw == "relay" || raw == "netbird" { self = .retired }
        else if let value = Route(rawValue: raw) { self = value }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "无法识别连接方式") }
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "局域网"
        case .tail: return "Tailscale"
        case .retired: return "请重新选择网络"
        }
    }
    var help: String {
        switch self {
        case .home: return "使用同一局域网内的 Mac 地址。"
        case .tail: return "直连请填 Mac 的 Tailscale 地址。仅在已配置子网路由时填写局域网地址。"
        case .retired: return "原线路已停用，请在 Mac 更新地址后重新扫码。"
        }
    }

    static func isDirectIP(_ host: String) -> Bool {
        !host.utf8.contains(0) && MKAddress(host, 1) == 1 && MKAddress(host, 0) != 1
    }

    func accepts(_ host: String) -> Bool {
        self != .retired && !host.utf8.contains(0) && MKAddress(host, self == .tail ? 1 : 0) == 1
    }
}
struct Device: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var host = ""
    var user = ""
    var pin = ""
    var route: Route = .home
    var watch = true
    var saved = false
    var lastVerifiedRoute: Route?
    var verifiedAt: Date?
    var automaticRoute: Bool?
    var useShortcut: Bool?
    var identityBlocked: Bool?
    var receiverKey: String?
    // 仅缓存控制端公钥供只读核验，私钥仍保留在生物识别钥匙串。
    var controllerKey: String?
    var magicDNS: String?
    // 只记录已验证的控制端收到 Mac 测试回执的时间，不能用于判断实时在线。
    var connectionTestedAt: Date?
    /// 已核实新启动，且用户确认曾现场解锁。仅作引导，不能代替外网演练。
    var lastAssistedRestart: Date?
    /// 只对本机验证过的局域网地址有效。与外网演练记录分开保存。
    var wifiRecovery: WiFiRecovery?
    var mode: RecoveryMode?
    var registeredBoot: Data?
    var observedReturn: Date?
    var drillAt: Date?
    var drillRoute: Route?
    var endpoint: String { host }
    var automaticPreparation: Bool { RoutePlanner.select(self) == .tail && useShortcut == true }
    var valid: Bool {
        guard !name.isEmpty, name.count <= 38,
            ![name, user, pin].contains(where: { $0.utf8.contains(0) }),
            RoutePlanner.select(self).accepts(host),
            !(recovery == .gateway && Route.isDirectIP(host))
        else { return false }
        return MKValid(endpoint, user, pin) == 1
    }
    var trimmed: Device {
        var d = self
        for path in [\Device.host, \Device.user, \Device.pin, \Device.name] {
            d[keyPath: path] = self[keyPath: path].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return d
    }
}
struct WiFiRecovery: Codable, Equatable, Sendable {
    /// 由原接收端在已认证的测试回执中提供，再由手机核实 SSH 指纹。
    let host: String
    /// 用户确认在该局域网从手机恢复桌面的时间。
    var completedAt: Date?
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
        if d.route == .retired { return .retired }
        if d.automaticRoute == true, let last = d.lastVerifiedRoute, d.verifiedAt != nil {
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
