import Foundation
import Security

/// For tests, captures and every run with throwaway settings: nothing is written anywhere.
final class PlexMemorySecrets: PlexSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: PlexSecrets?

    init(_ secrets: PlexSecrets? = nil) { kept = secrets }

    func read() -> PlexSecrets? { lock.withLock { kept } }
    func write(_ secrets: PlexSecrets) { lock.withLock { kept = secrets } }
    func removeAll() { lock.withLock { kept = nil } }
}

/// The sign-in in the login Keychain: one generic password, of this app, not synchronized. Read once and then answered from memory,
/// because macOS may ask the person before it hands a secret out (after an update). One serial queue, never the main thread.
final class PlexKeychainSecrets: PlexSecretStore, @unchecked Sendable {
    static let service = TrialCopy.identifier("local.reel.plex")
    static let account = "sign-in"

    /// The four calls of the Keychain; tests put their own here.
    struct Calls: @unchecked Sendable {
        var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus
        var add: (CFDictionary) -> OSStatus
        var update: (CFDictionary, CFDictionary) -> OSStatus
        var delete: (CFDictionary) -> OSStatus

        /// The real ones. In a test or a debug run they do nothing: no such run may reach the owner's Keychain.
        static var system: Calls {
            if StateIsolation.isActive {
                return Calls(copy: { _, _ in errSecItemNotFound }, add: { _ in errSecNotAvailable }, update: { _, _ in errSecNotAvailable }, delete: { _ in errSecNotAvailable })
            }
            return Calls(copy: { SecItemCopyMatching($0, $1) }, add: { SecItemAdd($0, nil) }, update: { SecItemUpdate($0, $1) }, delete: { SecItemDelete($0) })
        }
    }

    private let calls: Calls
    private let queue = DispatchQueue(label: "reel.plex.keychain")
    private var loaded = false
    private var kept: PlexSecrets?

    init(calls: Calls = .system) { self.calls = calls }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: Self.account]
    }

    func read() -> PlexSecrets? {
        queue.sync {
            if loaded { return kept }
            var wanted = query
            wanted[kSecReturnData as String] = true
            wanted[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            let status = calls.copy(wanted as CFDictionary, &out)
            // A refusal of the person's is no "nothing there": ask again next time.
            guard status == errSecSuccess || status == errSecItemNotFound else { return nil }
            loaded = true
            kept = (out as? Data).flatMap { try? JSONDecoder().decode(PlexSecrets.self, from: $0) }
            return kept
        }
    }

    func write(_ secrets: PlexSecrets) {
        queue.sync {
            loaded = true
            kept = secrets
            guard let data = try? JSONEncoder().encode(secrets) else { return }
            if calls.update(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = data
                _ = calls.add(add as CFDictionary)
            }
        }
    }

    func removeAll() {
        queue.sync {
            loaded = true
            kept = nil
            _ = calls.delete(query as CFDictionary)
        }
    }
}

extension PlexSecretStore {
    /// Reads, changes and writes as one step: the account and the servers' clients share the store. Nothing happens once signed out.
    @discardableResult
    func change(_ body: (inout PlexSecrets) -> Void) -> Bool {
        PlexSecretsLock.lock.withLock {
            guard var secrets = read() else { return false }
            body(&secrets)
            write(secrets)
            return true
        }
    }
}

private enum PlexSecretsLock { static let lock = NSLock() }

extension PlexSecrets {
    /// The person's yes to "without encryption" lies with the sign-in (so it leaves with it), under a name no server's key has.
    static func unencryptedEntry(_ server: PlexServerKey) -> String { "plain-" + server.raw }
}
