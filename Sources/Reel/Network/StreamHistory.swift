import Foundation
import Security

/// Recent network streams for File ▸ Open URL…: the redacted address only (no login, no secret query values), newest
/// first, at most 20. Kept in the app's defaults (in memory while tests and debug flags run). The secret query values (a token, a signature) are
/// never in the list or the defaults: they sit in the Keychain, under the redacted address, and are put back only when the address is opened.
final class StreamHistory: @unchecked Sendable {
    static let shared = StreamHistory(secrets: StateIsolation.isActive ? MemoryTokenStore() : KeychainTokenStore())
    static let limit = 20
    private let defaults: UserDefaults
    private let secrets: TokenStore
    private let lock = NSLock()
    private let key = "recentStreams"
    /// The secrets read or noted in this run, by redacted address: after an update macOS asks before it hands one out, and
    /// it should not have to ask again for the same address.
    private var known: [String: [String: String]] = [:]
    /// How often the list was cleared: a secret that was asked for before that is not remembered.
    private var clears = 0
    /// One reader at a time: a second one finds what the first was given instead of asking again.
    private let reader = DispatchQueue(label: "reel.stream.secrets", qos: .userInitiated)

    init(defaults: UserDefaults = StateIsolation.defaults, secrets: TokenStore = MemoryTokenStore()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    var entries: [String] {
        lock.lock(); defer { lock.unlock() }
        // The stored list can be damaged or hand-edited: an address that is not an address, an enormous one, a login or token left in it, or thousands of entries.
        let stored = (defaults.array(forKey: key) as? [String]) ?? []
        var out: [String] = []
        for text in stored where out.count < Self.limit {
            guard text.count <= 4096, text.contains("://"), URL(string: text) != nil else { continue }
            out.append(NetworkSource.redacted(text))
        }
        return out
    }

    func note(_ url: URL) {
        guard !url.isFileURL, !url.isSourceItem else { return }
        let shown = NetworkSource.redacted(url)
        lock.lock(); defer { lock.unlock() }
        var list = ((defaults.array(forKey: key) as? [String]) ?? []).filter { $0 != shown }
        list.insert(shown, at: 0)
        for dropped in list.dropFirst(Self.limit) { secrets.remove(account: dropped); known[dropped] = nil }
        defaults.set(Array(list.prefix(Self.limit)), forKey: key)
        // The secrets of this address (nothing is stored when it has none, and an old secret is not kept when the new address has none).
        let found = Self.secretValues(in: url)
        let isStored = !found.isEmpty && known[shown] == found   // just read, or written before: macOS may ask before a write, too
        known[shown] = found.isEmpty ? nil : found
        if found.isEmpty { secrets.remove(account: shown) } else if !isStored { secrets.write(found, account: shown) }
    }

    func clear() {
        lock.lock(); defaults.removeObject(forKey: key); known = [:]; clears += 1; lock.unlock()
        secrets.removeAll()
    }

    /// The secret query values of an address (name to value), as typed.
    static func secretValues(in url: URL) -> [String: String] {
        // Raw, as typed: a decoded value would turn %2B into a plus sign, which a server reads as a space.
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems else { return [:] }
        var out: [String: String] = [:]
        for item in items where NetworkSource.isSecretQueryName(item.name) {   // the same rule as the redaction, or a hidden value could never come back
            if let value = item.value, value != "hidden", !value.isEmpty { out[item.name] = value }
        }
        return out
    }

    /// An entry of the list as an address to open: the secret values come back from the Keychain. An entry whose secret is not stored comes back
    /// as it is (still hidden), which `isComplete` says.
    func resolved(_ text: String) -> String {
        guard !Self.isComplete(text) else { return text }
        let account = NetworkSource.redacted(text)
        let (kept, before) = lock.withLock { (known[account], clears) }
        let stored = kept ?? secrets.read(account: account)
        guard !stored.isEmpty else { return text }
        lock.withLock { if clears == before { known[account] = stored } }
        return Self.filled(text, with: stored)
    }

    /// `resolved`, if that takes no question to the Keychain: the address is complete, or its secrets were read or noted in this run. Otherwise nil.
    func remembered(_ text: String) -> String? {
        guard !Self.isComplete(text) else { return text }
        let account = NetworkSource.redacted(text)
        return lock.withLock { known[account] }.map { Self.filled(text, with: $0) }
    }

    /// `resolved`, away from the main thread: after an update macOS asks the person before it hands a secret out, and waits for the answer.
    func reading(_ text: String) async -> String {
        await withCheckedContinuation { done in reader.async { done.resume(returning: self.resolved(text)) } }
    }

    private static func filled(_ text: String, with stored: [String: String]) -> String {
        guard var components = URLComponents(string: text), let items = components.percentEncodedQueryItems else { return text }
        components.percentEncodedQueryItems = items.map { item in
            if item.value == "hidden", let value = stored[item.name] { return URLQueryItem(name: item.name, value: value) }
            return item
        }
        return components.string ?? text
    }

    /// An entry that had a secret blanked cannot be played as it is; the sheet puts it in the field to finish by hand.
    static func isComplete(_ entry: String) -> Bool { !entry.contains("=hidden") }
}

/// Where the secret query values of remembered addresses are kept, by redacted address.
protocol TokenStore: Sendable {
    func read(account: String) -> [String: String]
    func write(_ values: [String: String], account: String)
    func remove(account: String)
    func removeAll()
}

/// For tests and debug runs: nothing leaves the process.
final class MemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: [String: String]] = [:]
    func read(account: String) -> [String: String] { lock.withLock { items[account] ?? [:] } }
    func write(_ values: [String: String], account: String) { lock.withLock { items[account] = values } }
    func remove(account: String) { lock.withLock { items[account] = nil } }
    func removeAll() { lock.withLock { items.removeAll() } }
    var count: Int { lock.withLock { items.count } }
}

/// Generic passwords of service `local.reel.network.tokens` in the login Keychain, one per remembered address.
struct KeychainTokenStore: TokenStore {
    static let service = TrialCopy.identifier("local.reel.network.tokens")
    var items = KeychainItems()

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: account]
    }

    func read(account: String) -> [String: String] {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return values
    }

    func write(_ values: [String: String], account: String) {
        guard let data = try? JSONEncoder().encode(values) else { return }
        if SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = query(account)
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    func remove(account: String) { _ = items.delete(query(account) as CFDictionary) }

    func removeAll() {
        for account in items.accounts(service: Self.service) { remove(account: account) }
    }
}
