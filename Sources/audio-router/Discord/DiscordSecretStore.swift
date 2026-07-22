import Foundation
import Security
import os.log

/// Keychain storage for the Discord OAuth credentials — the `client_secret` (entered
/// once in Settings) and the resulting `access_token` / `refresh_token`.
///
/// These are credentials, so they must NOT sit in plain `routes.json` / `UserDefaults`
/// (world-readable to anything running as the user, trivially exfiltrated). They live
/// behind `SecItem` in a generic-password item, `kSecAttrAccessibleAfterFirstUnlock` so
/// a menu-bar/login-item app can read them without an interactive unlock.
///
/// Caveat (same as the TCC story for the bundle command): an **ad-hoc**-signed build
/// gets a fresh keychain ACL each rebuild, so the item may become inaccessible. Use the
/// **Developer ID** identity `BundleBuilder.resolveSigningIdentity()` auto-selects for
/// stable access across rebuilds. The non-secret `client_id` lives in `UserDefaults`.
enum DiscordSecretStore {
    private static let service = "audio-router.discord"
    private static let logger = Logger(subsystem: "audio-router", category: "DiscordSecret")

    // Account keys.
    static let clientSecret = "client_secret"
    static let accessToken = "access_token"
    static let refreshToken = "refresh_token"

    /// Upserts a value (delete-then-add — simpler than branching on `SecItemUpdate`).
    /// Returns whether the write actually succeeded, so callers that surface save
    /// feedback to the user (e.g. Settings' "Saved to Keychain" label) don't lie.
    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess {
            let err = NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            logger.error("Keychain set(\(account, privacy: .public)) failed: \(err)")
            return false
        }
        return true
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}
