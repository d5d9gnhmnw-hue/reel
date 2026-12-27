import Foundation
import Security

/// Where the owner's OpenSubtitles API key, user name and password live: the Keychain, never the preferences, never a log.
protocol SecretStore: AnyObject {
    /// Whether something is saved, without reading the secret itself: macOS asks the person before it hands a secret to a new build of Reel,
    /// but never for this.
    func has(_ account: String) -> Bool
    func read(_ account: String) -> String?
    @discardableResult func write(_ value: String?, for account: String) -> Bool
}

/// The login Keychain, one generic password per account under one service name.
final class KeychainSecretStore: SecretStore {
    private let service: String
    private let items: KeychainItems
    init(service: String = TrialCopy.identifier("local.reel.app.opensubtitles"), items: KeychainItems = KeychainItems()) { self.service = service; self.items = items }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func has(_ account: String) -> Bool {
        var q = query(account)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        return items.copy(q as CFDictionary, &result) == errSecSuccess
    }

    func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard items.copy(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func write(_ value: String?, for account: String) -> Bool {
        guard let value, !value.isEmpty else {
            let status = items.delete(query(account) as CFDictionary)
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

/// A store in memory, for tests and debug runs.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func has(_ account: String) -> Bool { lock.withLock { values[account] != nil } }
    func read(_ account: String) -> String? { lock.withLock { values[account] } }
    @discardableResult func write(_ value: String?, for account: String) -> Bool {
        lock.withLock { values[account] = value?.isEmpty == false ? value : nil }
        return true
    }
}

/// The three secrets, with the rule that decides whether the feature is on: no API key, no online search.
///
/// After an update macOS asks once for each secret whether the new build may read it, and waits for the answer. So a secret is read only when a
/// search or a download needs it (`reading`, never on the main thread), and what was read is kept for this run.
final class OpenSubtitlesCredentials: @unchecked Sendable {
    /// Tests and debug runs never look into the owner's Keychain.
    static let shared = OpenSubtitlesCredentials(store: StateIsolation.isActive ? MemorySecretStore() : KeychainSecretStore())
    private let store: SecretStore
    private let lock = NSLock()
    private var known: [String: String] = [:]
    private var saves = 0
    /// One reader at a time: a second one finds what the first was given instead of asking again.
    private let queue = DispatchQueue(label: "reel.opensubtitles.secrets", qos: .userInitiated)
    init(store: SecretStore) { self.store = store }

    var apiKey: String? { value("api-key") }
    var username: String? { value("username") }
    var password: String? { value("password") }

    /// Searching is on only after the owner entered their own key.
    var isOn: Bool { store.has("api-key") }
    /// Downloading needs the account too (the service refuses anonymous downloads).
    var canDownload: Bool { store.has("username") && store.has("password") }

    /// Reads away from the main thread. A refusal gives nil and is not remembered: the next search asks again.
    func reading<T: Sendable>(_ what: @escaping @Sendable (OpenSubtitlesCredentials) -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: what(self)) } }
    }

    private func value(_ account: String) -> String? {
        let (kept, round) = lock.withLock { (known[account], saves) }
        if let kept { return kept }
        guard let read = clean(store.read(account)) else { return nil }   // the lock is not held while macOS asks
        lock.withLock { if saves == round { known[account] = read } }
        return read
    }

    @discardableResult
    func save(apiKey: String?, username: String?, password: String?) -> Bool {
        var ok = write(clean(apiKey), for: "api-key")
        ok = write(clean(username), for: "username") && ok
        ok = write(password.flatMap(clean), for: "password") && ok
        return ok
    }

    /// Settings ▸ Save: only what was typed is written. A field left empty keeps what is saved, unread.
    func saveTyped(apiKey: String, username: String, password: String) -> Bool {
        var ok = true
        for (text, account) in [(apiKey, "api-key"), (username, "username"), (password, "password")] where !text.isEmpty {
            guard let value = clean(text) else { ok = false; continue }
            ok = write(value, for: account) && ok
        }
        return ok
    }

    func removeAll() { _ = save(apiKey: nil, username: nil, password: nil) }

    private func write(_ value: String?, for account: String) -> Bool {
        let ok = store.write(value, for: account)
        lock.withLock { known[account] = nil; saves += 1 }
        return ok
    }

    private func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.count > 512 ? nil : trimmed
    }
}
