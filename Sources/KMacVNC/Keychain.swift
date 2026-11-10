import Foundation
import Security

/// Stores the VNC password in the login keychain rather than in plist/defaults.
enum KeychainPassword {
    private static let service = "com.hkai.kmacvnc"
    /// Keychain service used before the bundle-id change; read once and moved to `service`.
    private static let legacyService = "com.seaovers.kmacvnc"
    private static let account = "vnc-password"

    static func save(_ password: String) {
        delete()
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load() -> String? {
        if let p = load(service: service) { return p }
        // Migrate a password saved under the old bundle id. macOS may ask once to allow access,
        // since the item was created by the previously signed app.
        guard let old = load(service: legacyService) else { return nil }
        save(old)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: legacyService,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        return old
    }

    private static func load(service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
