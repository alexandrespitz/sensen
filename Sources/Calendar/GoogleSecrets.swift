import Foundation
import Security

/// Where refresh tokens live. The app uses the Keychain; tests use memory.
protocol SecretStore: AnyObject {
    func read(account: String) -> String?
    func write(_ secret: String, account: String) throws
    func delete(account: String)
    func accounts() -> [String]
}

/// A generic password per Google account in the login keychain. Its access
/// list is the default one: only the app that created it (this signed Sensen)
/// reads it without the user being asked. Tokens are never written to files
/// or logs.
final class KeychainSecretStore: SecretStore {
    let service: String

    init(service: String = "com.alexspitz.sensen.google-oauth") {
        self.service = service
    }

    private func query(_ account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    func read(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ secret: String, account: String) throws {
        let data = Data(secret.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Sensen — Google Calendar (\(account))"
            add[kSecAttrDescription as String] = "Read-only Google Calendar sign-in"
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    func accounts() -> [String] {
        var q = query()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]]
        else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    struct KeychainError: LocalizedError {
        var status: OSStatus
        var errorDescription: String? {
            "The Keychain refused to save the sign-in (\(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"))."
        }
    }
}

/// For tests.
final class MemorySecretStore: SecretStore {
    private(set) var items: [String: String] = [:]
    func read(account: String) -> String? { items[account] }
    func write(_ secret: String, account: String) throws { items[account] = secret }
    func delete(account: String) { items[account] = nil }
    func accounts() -> [String] { items.keys.sorted() }
}
