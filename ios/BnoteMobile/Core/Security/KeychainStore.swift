import Foundation
import Security

/// The only place private material is stored on the phone.
///
/// Every item is `WhenUnlockedThisDeviceOnly`: it never leaves this device, is
/// unreadable while the phone is locked, and is excluded from backups. The
/// b-todo key and the device's X25519 secret both live here; nothing secret is
/// written to UserDefaults or a file.
enum KeychainStore {
    static let service = "com.baike.bnotemobile"

    enum Account {
        static let deviceId = "device-id"
        static let deviceSecret = "device-x25519-secret"
        static let devicePublic = "device-x25519-public"
        static let macEd = "mac-ed25519-public"
        static let macX = "mac-x25519-public"
        static let room = "relay-room"
        static let relayURL = "relay-url"
        static let hostName = "host-name"
        static let todoKey = "todo-key"
        static let todoServer = "todo-server"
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
