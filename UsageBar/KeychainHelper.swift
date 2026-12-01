import Foundation
import Security

/// Minimal Keychain helper for the OpenAI Admin key only.
/// Nothing else is stored. The key never goes in UserDefaults or a file.
enum KeychainHelper {
    private static let service = "UsageBar"
    private static let account = "openai-admin"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func isAdminKey(_ value: String) -> Bool {
        value.hasPrefix("sk-admin-") && value.count > "sk-admin-".count
            && !value.contains(where: { $0.isWhitespace })
    }

    static func save(_ value: String) -> Bool {
        guard isAdminKey(value), let data = value.data(using: .utf8) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func load() -> String? {
        var query = self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              isAdminKey(value) else { return nil }
        return value
    }

    @discardableResult
    static func delete() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
