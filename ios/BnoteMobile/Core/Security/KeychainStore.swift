import Foundation
import Security

/// The only place private material is stored on the phone.
///
/// Every item is `WhenUnlockedThisDeviceOnly`: it never leaves this device, is
/// unreadable while the phone is locked, and is excluded from backups. The
/// b-todo key and the remote key both live here; the non-secret base URL is in
/// UserDefaults.
enum KeychainStore {
    static let service = "com.baike.bnotemobile"

    enum Account {
        /// Display/audit label sent in `hs_start`; not an identity.
        static let deviceId = "device-id"
        /// The only remote credential: 32 random bytes derived room + PSK.
        static let remoteKey = "remote-key"
        static let todoKey = "todo-key"
        static let todoDeviceId = "todo-device-id"
    }

    enum KeychainError: Error, CustomStringConvertible {
        case status(OSStatus)
        var description: String { "keychain status \(String(describing: self))" }
    }

    static func set(_ value: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    static func get(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func string(account: String) -> String? {
        get(account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func setString(_ value: String, account: String) throws {
        try set(Data(value.utf8), account: account)
    }
}
