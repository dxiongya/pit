import Foundation
import Security

/// Stores AI provider API keys in the Keychain. The service name is fixed;
/// the account is the provider id (also mirrored into `providers.keychain_key`).
enum KeychainKeys {
    static let service = "local.pit.providers"

    enum KeychainError: LocalizedError {
        case unhandled(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unhandled(let status): return "Keychain 错误（\(status)）"
            }
        }
    }

    /// Inserts or replaces the key for the given account.
    static func setKey(_ key: String, for account: String) throws {
        let data = Data(key.utf8)
        let query = baseQuery(account: account)
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess:
            let status = SecItemUpdate(query as CFDictionary,
                                       [kSecValueData as String: data] as CFDictionary)
            guard status == errSecSuccess else { throw KeychainError.unhandled(status) }
        case errSecItemNotFound:
            var item = query
            item[kSecValueData as String] = data
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError.unhandled(status) }
        case let status:
            throw KeychainError.unhandled(status)
        }
    }

    static func key(for account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteKey(for account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
