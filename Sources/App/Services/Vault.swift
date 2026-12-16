import Foundation
import LocalAuthentication
import Security

enum Vault {
    static var label: String {
        let c = LAContext()
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        #if os(iOS)
            if c.biometryType == .faceID { return "Face ID" }
        #endif
        if c.biometryType == .touchID { return "Touch ID" }
        return "生物识别"
    }
    static var supported: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }
    @MainActor static func authorize(_ d: Device, strict: Bool, context c: LAContext) async throws {
        let policy: LAPolicy = strict ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        if strict { c.localizedFallbackTitle = "" }
        guard c.canEvaluatePolicy(policy, error: nil) else { throw AccessFailure.unavailable }
        do {
            guard
                try await c.evaluatePolicy(
                    policy, localizedReason: "确认连接 \(d.name)（\(d.endpoint)）并提交一次 Mac 登录密码")
            else { throw AccessFailure.denied }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback: throw AccessFailure.cancelled
            case .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                throw AccessFailure.unavailable
            default: throw AccessFailure.denied
            }
        }
    }
    private static func query(_ d: Device) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: d.account,
            kSecAttrService as String: "MiniKey.personal.v2",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }
    static func save(_ password: String, for d: Device) -> Bool {
        var err: Unmanaged<CFError>?
        guard
            let acl = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                .biometryCurrentSet, &err)
        else { return false }
        var q = query(d)
        q[kSecAttrAccessControl as String] = acl
        q[kSecValueData as String] = Data(password.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    static func read(_ d: Device, _ context: LAContext) throws -> String {
        var q = query(d)
        q[kSecUseAuthenticationContext as String] = context
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecUserCanceled { throw AccessFailure.cancelled }
        if status == errSecItemNotFound { throw AccessFailure.missing }
        if status == errSecInteractionNotAllowed { throw AccessFailure.unavailable }
        guard status == errSecSuccess, let data = value as? Data,
            let password = String(data: data, encoding: .utf8), !password.isEmpty
        else { throw AccessFailure.denied }
        return password
    }
    static func forget(_ d: Device) -> Bool {
        let status = SecItemDelete(query(d) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
