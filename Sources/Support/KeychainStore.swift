import Foundation
import Security

/// Small secrets in the Keychain, on this device only.
enum KeychainStore {
    enum Item: String {
        /// Pairing code of the Maketto server.
        case serverCode = "server-code"
    }

    private static func query(_ account: String, service: String = "com.matt.maketto.server") -> [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
    ] }

    static func read(_ item: Item) -> String? {
        var q = query(item.rawValue)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ value: String, as item: Item) -> Bool {
        SecItemDelete(query(item.rawValue) as CFDictionary)
        var q = query(item.rawValue)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    /// Earlier builds kept the Gemini key on the phone; it now lives only on the
    /// server, so an old copy must not stay behind.
    static func removeOldGeminiKey() {
        SecItemDelete(query("api-key", service: "com.matt.maketto.gemini") as CFDictionary)
    }
}
