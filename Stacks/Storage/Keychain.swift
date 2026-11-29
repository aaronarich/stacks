import Foundation
import Security

/// API keys live in the Keychain.
///
/// Preferred: the data protection keychain, marked synchronizable so iCloud Keychain can carry
/// keys to your other devices. That needs a keychain-access-group entitlement, which a Mac app
/// signed by a free Personal Team doesn't get (errSecMissingEntitlement, -34018). On macOS we then
/// fall back to the classic login keychain, which works for sandboxed apps without it.
nonisolated enum Keychain {
    enum Key: String, CaseIterable {
        case resendAPIKey = "resend-api-key"
        case anthropicAPIKey = "anthropic-api-key"
        case proxyToken = "privacy-proxy-token"
        case proxyAccessToken = "privacy-proxy-access-token"
        case nativeProxyPassword = "native-proxy-password"
        case icloudAppPassword = "icloud-app-password"
        case pushHookID = "push-hook-id"
        case pushManageToken = "push-manage-token"
        case pushResendWebhookID = "push-resend-webhook-id"
    }

    private static let service = "com.aaronrich.Stacks"

    private enum Store: CaseIterable {
        case dataProtection
        #if os(macOS)
        case legacy
        #endif
    }

    static func read(_ key: Key) -> String? {
        for store in Store.allCases {
            var query = baseQuery(key, store)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data, let value = String(data: data, encoding: .utf8) {
                return value
            }
        }
        return nil
    }

    /// Returns `errSecSuccess` or the last failure, for error messages.
    @discardableResult
    static func save(_ value: String, for key: Key) -> OSStatus {
        delete(key)
        var status = add(value, key, .dataProtection, synchronizable: true)
        if status == errSecSuccess { return status }
        status = add(value, key, .dataProtection, synchronizable: false)
        #if os(macOS)
        if status != errSecSuccess {
            status = add(value, key, .legacy, synchronizable: false)
        }
        #endif
        return status
    }

    static func delete(_ key: Key) {
        for store in Store.allCases {
            SecItemDelete(baseQuery(key, store) as CFDictionary)
        }
    }

    static func deleteAll() {
        for key in Key.allCases {
            delete(key)
        }
    }

    private static func baseQuery(_ key: Key, _ store: Store) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
        ]
        if store == .dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        return query
    }

    private static func add(_ value: String, _ key: Key, _ store: Store, synchronizable: Bool) -> OSStatus {
        var query = baseQuery(key, store)
        query[kSecValueData as String] = Data(value.utf8)
        if store == .dataProtection {
            query[kSecAttrSynchronizable as String] = synchronizable
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        }
        return SecItemAdd(query as CFDictionary, nil)
    }
}
