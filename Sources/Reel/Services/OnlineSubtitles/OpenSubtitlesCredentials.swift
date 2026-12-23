import Foundation
import Security

/// Where the owner's OpenSubtitles API key, user name and password live: the Keychain, never the preferences, never a log.
protocol SecretStore: AnyObject {
    func read(_ account: String) -> String?
    @discardableResult func write(_ value: String?, for account: String) -> Bool
}

/// The login Keychain, one generic password per account under one service name.
final class KeychainSecretStore: SecretStore {
    private let service: String
    init(service: String = "local.reel.app.opensubtitles") { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func write(_ value: String?, for account: String) -> Bool {
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query(account) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// A store in memory, for tests.
final class MemorySecretStore: SecretStore {
    private var values: [String: String] = [:]
    func read(_ account: String) -> String? { values[account] }
    @discardableResult func write(_ value: String?, for account: String) -> Bool {
        if let value, !value.isEmpty { values[account] = value } else { values[account] = nil }
        return true
    }
}

/// The three secrets, with the rule that decides whether the feature is on: no API key, no online search.
final class OpenSubtitlesCredentials {
    nonisolated(unsafe) static let shared = OpenSubtitlesCredentials(store: KeychainSecretStore())
    private let store: SecretStore
    init(store: SecretStore) { self.store = store }

    var apiKey: String? { clean(store.read("api-key")) }
    var username: String? { clean(store.read("username")) }
    var password: String? { clean(store.read("password")) }

    /// Searching is on only after the owner entered their own key.
    var isOn: Bool { apiKey != nil }
    /// Downloading needs the account too (the service refuses anonymous downloads).
    var canDownload: Bool { username != nil && password != nil }

    @discardableResult
    func save(apiKey: String?, username: String?, password: String?) -> Bool {
        var ok = store.write(clean(apiKey), for: "api-key")
        ok = store.write(clean(username), for: "username") && ok
        ok = store.write(password.flatMap(clean), for: "password") && ok
        return ok
    }

    func removeAll() { _ = save(apiKey: nil, username: nil, password: nil) }

    private func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.count > 512 ? nil : trimmed
    }
}
