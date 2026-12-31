import CFFmpeg
import CFNetwork
import Foundation
import Security

/// Settings ▸ Network ▸ Network cache. Chooses how much Reel waits for before and while playing a stream.
enum NetworkCacheMode: String, CaseIterable, Identifiable {
    case lowLatency, normal, long
    var id: String { rawValue }

    var label: String {
        switch self {
        case .lowLatency: "Low Latency"
        case .normal: "Normal"
        case .long: "Long"
        }
    }

    var explanation: String {
        switch self {
        case .lowLatency: "Starts fast and keeps about 2 seconds ahead. Gives up on a silent server after 8 seconds. Good for live radio and cameras on a good network."
        case .normal: "Starts at an ordinary pace and reads about 12 seconds ahead. Gives up on a silent server after 20 seconds."
        case .long: "Reads about 30 seconds ahead, so short network drops go unnoticed. Starts a little slower and uses more memory."
        }
    }

    /// Seconds of media the reader may run ahead of what is playing (the engine's packet queues), on top of its normal depth.
    var extraReadAheadSeconds: Double { switch self { case .lowLatency: 0; case .normal: 10; case .long: 30 } }

    /// How much of a film from a server stays in memory, from what the film needs a second: what is read ahead of the clock (the usual 2 s and the
    /// cache's own) and 15 s behind it, for a jump back or another sound track. At least 32 MB, at most 192 MB, on a Mac with 8 GB or less 96 MB.
    func keptBytes(size: Int64, duration: Double, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int64 {
        let most: Int64 = memory <= 8 << 30 ? 96 << 20 : 192 << 20
        guard size > 0, duration > 0 else { return 32 << 20 }
        let wanted = Double(size) / duration * (extraReadAheadSeconds + 2 + 15)
        return min(most, max(32 << 20, wanted.isFinite ? Int64(min(wanted, Double(most))) : most))
    }
    var timeoutSeconds: Int { switch self { case .lowLatency: 8; case .normal: 20; case .long: 30 } }
    var probeSize: Int? { switch self { case .lowLatency: 256_000; case .normal: nil; case .long: 10_000_000 } }
    var analyzeMicroseconds: Int? { switch self { case .lowLatency: 1_000_000; case .normal: nil; case .long: 10_000_000 } }
    var reconnectDelayMax: Int { switch self { case .lowLatency: 2; case .normal: 8; case .long: 20 } }
    var ffmpegReconnectRetries: Int { switch self { case .lowLatency: 3; case .normal: 6; case .long: 8 } }
    var ffmpegTotalDelay: Int { switch self { case .lowLatency: 6; case .normal: 40; case .long: 90 } }
    /// UDP receive buffer in bytes and FIFO length in 188-byte packets.
    var udpSocketBuffer: Int { switch self { case .lowLatency: 1_048_576; case .normal: 4_194_304; case .long: 8_388_608 } }
    var udpFifoPackets: Int { switch self { case .lowLatency: 8_192; case .normal: 50_000; case .long: 120_000 } }
}

/// The three network switches. Stored in the app's defaults (in-memory while tests and debug flags run). Safe to read
/// from any thread; the Settings pane keeps its own copy of the values for display.
final class NetworkSettings: @unchecked Sendable {
    static let shared = NetworkSettings()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = StateIsolation.defaults) { self.defaults = defaults }

    var cacheMode: NetworkCacheMode {
        get { NetworkCacheMode(rawValue: defaults.string(forKey: "networkCacheMode") ?? "") ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: "networkCacheMode") }
    }
    /// Retry a dropped stream by itself.
    var reconnectAutomatically: Bool {
        get { defaults.object(forKey: "networkReconnect") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "networkReconnect") }
    }
    /// Use the proxy from System Settings ▸ Network for web streams.
    var useSystemProxy: Bool {
        get { defaults.object(forKey: "networkSystemProxy") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "networkSystemProxy") }
    }
}

/// The system proxy for web streams (System Settings ▸ Network ▸ Proxies), as FFmpeg's `http_proxy` wants it.
enum SystemProxy {
    /// `http://host:port` for an HTTP or HTTPS address, nil when no proxy applies (none set, localhost, an excluded host).
    static func proxyURL(for url: URL, settings: [String: Any]? = nil) -> String? {
        let scheme = NetworkSource.scheme(of: url)
        guard scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return nil }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") { return nil }
        guard let s = settings ?? (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) else { return nil }
        if (s["ExcludeSimpleHostnames"] as? Int) == 1, !host.contains(".") { return nil }
        for pattern in (s["ExceptionsList"] as? [String]) ?? [] where matches(host: host, pattern: pattern.lowercased()) { return nil }
        let prefix = scheme == "https" ? "HTTPS" : "HTTP"
        guard (s["\(prefix)Enable"] as? Int) == 1, let proxyHost = s["\(prefix)Proxy"] as? String, !proxyHost.isEmpty,
              let port = s["\(prefix)Port"] as? Int, (1...65535).contains(port) else { return nil }
        return "http://\(proxyHost):\(port)"
    }

    static func matches(host: String, pattern: String) -> Bool {
        if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst(1))) || host == String(pattern.dropFirst(2)) }
        return host == pattern
    }

    static func describe(for url: URL) -> String {
        proxyURL(for: url).map { "system proxy \(redactedProxy($0))" } ?? "direct (no system proxy applies)"
    }

    static func redactedProxy(_ proxy: String) -> String { proxy }
}

/// Logins for servers, kept in memory for this run and, when the owner ticks Remember, in the Keychain.
/// Nothing here is ever printed, titled, listed in a menu or stored in the preferences.
final class CredentialVault: @unchecked Sendable {
    static let shared = CredentialVault(persistent: StateIsolation.isActive ? nil : KeychainSecrets())

    protocol Persistent {
        func read(origin: String) -> NetworkSource.Credentials?
        func write(_ credentials: NetworkSource.Credentials, origin: String)
        func remove(origin: String)
        func removeAll()
    }

    private let lock = NSLock()
    private var memory: [String: NetworkSource.Credentials] = [:]
    private let persistent: Persistent?

    init(persistent: Persistent?) { self.persistent = persistent }

    func credentials(for url: URL) -> NetworkSource.Credentials? {
        let origin = NetworkSource.origin(of: url)
        lock.lock()
        if let found = memory[origin] { lock.unlock(); return found }
        lock.unlock()
        guard let stored = persistent?.read(origin: origin) else { return nil }
        lock.lock(); memory[origin] = stored; lock.unlock()
        return stored
    }

    /// This run's memory only, for the main thread: the Keychain may wait for the person.
    func remembered(for url: URL) -> NetworkSource.Credentials? {
        let origin = NetworkSource.origin(of: url)
        lock.lock(); defer { lock.unlock() }
        return memory[origin]
    }

    func store(_ credentials: NetworkSource.Credentials, for url: URL, remember: Bool) {
        let origin = NetworkSource.origin(of: url)
        lock.lock(); memory[origin] = credentials; lock.unlock()
        if remember { persistent?.write(credentials, origin: origin) }
    }

    func forget(_ url: URL) {
        let origin = NetworkSource.origin(of: url)
        lock.lock(); memory[origin] = nil; lock.unlock()
        persistent?.remove(origin: origin)
    }

    /// Everything: this run's memory and the saved Keychain items.
    func forgetEverything() {
        forgetAllInMemory()
        persistent?.removeAll()
    }

    func forgetAllInMemory() { lock.lock(); memory.removeAll(); lock.unlock() }
}

/// The two Keychain calls "forget everything" makes, so that tests can stand in for the Keychain.
struct KeychainItems: @unchecked Sendable {
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus = { SecItemCopyMatching($0, $1) }
    var delete: (CFDictionary) -> OSStatus = { SecItemDelete($0) }

    /// The account of every item of a service.
    func accounts(service: String) -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
        var out: CFTypeRef?
        guard copy(query as CFDictionary, &out) == errSecSuccess, let found = out as? [[String: Any]] else { return [] }
        return found.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}

/// The Keychain side: generic passwords of service `local.reel.network`, one per server.
struct KeychainSecrets: CredentialVault.Persistent {
    static let service = TrialCopy.identifier("local.reel.network")
    var items = KeychainItems()

    private func query(_ origin: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: origin]
    }

    func read(origin: String) -> NetworkSource.Credentials? {
        var q = query(origin)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let text = String(data: data, encoding: .utf8), let split = text.firstIndex(of: "\n") else { return nil }
        return NetworkSource.Credentials(user: String(text[..<split]), password: String(text[text.index(after: split)...]))
    }

    func write(_ credentials: NetworkSource.Credentials, origin: String) {
        let data = Data("\(credentials.user)\n\(credentials.password)".utf8)
        if SecItemUpdate(query(origin) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = query(origin)
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    func remove(origin: String) { SecItemDelete(query(origin) as CFDictionary) }

    func removeAll() {
        // One at a time: a delete without an account may take only the first. A private podcast's address is kept here too and is not a login.
        for account in items.accounts(service: Self.service) where !account.hasPrefix("podcast:") { _ = items.delete(query(account) as CFDictionary) }
    }
}

/// The retry schedule for a stream that dropped and could not be resumed in place. Bounded; the wait grows.
struct ReconnectPolicy: Equatable {
    var maxAttempts: Int
    var firstDelay: Double
    var factor: Double
    var maxDelay: Double

    static let standard = ReconnectPolicy(maxAttempts: 5, firstDelay: 1, factor: 2, maxDelay: 15)
    /// A broadcast or a station that has played: about three minutes of waits (a router that starts again takes two).
    static let broadcast = ReconnectPolicy(maxAttempts: 14, firstDelay: 1, factor: 2, maxDelay: 15)

    /// Seconds to wait before attempt number `attempt` (1-based); nil once the attempts are used up.
    func delay(beforeAttempt attempt: Int) -> Double? {
        guard attempt >= 1, attempt <= maxAttempts else { return nil }
        return min(maxDelay, firstDelay * pow(factor, Double(attempt - 1)))
    }

    /// Worth trying again: a lost connection, a timeout, a server that hiccupped. Not a missing file, a refused
    /// login, a protocol that is not supported or a request the owner stopped.
    /// `addressIsGood`: it has played before, or it is the next one of a list. "Not found" and "forbidden" are then mostly a server that is starting again.
    static func isRetryable(code: Int32, addressIsGood: Bool = false) -> Bool {
        if addressIsGood, code == NetworkError.forbidden || code == NetworkError.notFound { return true }
        if code == NetworkError.unauthorized || code == NetworkError.forbidden || code == NetworkError.notFound || code == NetworkError.badRequest || code == NetworkError.otherClient { return false }
        if code == NetworkError.protocolNotFound || code == NetworkError.invalidData || code == NetworkError.demuxerNotFound || code == NetworkError.exit { return false }
        return true
    }
}

/// FFmpeg error codes the network code tells apart (computed from their four-character tags).
enum NetworkError {
    private static func tag(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Int32 {
        -Int32(bitPattern: UInt32(a) | UInt32(b) << 8 | UInt32(c) << 16 | UInt32(d) << 24)
    }
    static let badRequest = tag(0xF8, 0x34, 0x30, 0x30)
    static let unauthorized = tag(0xF8, 0x34, 0x30, 0x31)
    static let forbidden = tag(0xF8, 0x34, 0x30, 0x33)
    static let notFound = tag(0xF8, 0x34, 0x30, 0x34)
    static let tooManyRequests = tag(0xF8, 0x34, 0x32, 0x39)
    static let otherClient = tag(0xF8, 0x34, 0x58, 0x58)
    static let server = tag(0xF8, 0x35, 0x58, 0x58)
    static let protocolNotFound = tag(0xF8, 0x50, 0x52, 0x4F)
    static let invalidData = tag(0x49, 0x4E, 0x44, 0x41)
    static let demuxerNotFound = tag(0xF8, 0x44, 0x45, 0x4D)
    static let exit = tag(0x45, 0x58, 0x49, 0x54)

    /// The server answered, and said no: busy, not allowed, not there. Not the other codes from 400 on: some servers answer so when asked for more of a
    /// program that has ended.
    static func isRefusal(_ code: Int32) -> Bool { [server, tooManyRequests, forbidden, notFound].contains(code) }

    /// Plain words for the failure card.
    static func plain(code: Int32) -> String? {
        switch code {
        case unauthorized: return "The server wants a user name and password"
        case forbidden: return "The server refused access to this stream"
        case notFound: return "The server does not have anything at this address"
        case badRequest, otherClient: return "The server did not accept the request"
        case server: return "The server had a problem and could not send the stream"
        case protocolNotFound: return "This kind of address is not available in Reel"
        default: return nil
        }
    }
}
