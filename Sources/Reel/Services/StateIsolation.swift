import Foundation

/// Tests and debug flags (`--snapshot`, `--decode-test`, `--menus` …) must never read or change the owner's real
/// settings, recents, playlist, resume points or window frames. While either is running, the shared stores use a
/// scratch defaults suite and an in-memory recent list instead.
enum StateIsolation {
    /// Every command-line flag that runs the app headlessly or for verification.
    static let debugFlags: Set<String> = [
        "--probe", "--hdr-pattern-snapshot", "--hdr-report", "--hdr-ui-report", "--menus", "--shortcuts", "--settings-window", "--accessibility-layout", "--accessibility-dump", "--transcript-storm",
        "--ax-walk", "--video-adjust-report", "--network-report", "--displays", "--frames", "--decode-test", "--thumbnail", "--save-frame", "--hdr-capture",
        "--snapshot", "--subtitle-test", "--encoding-test", "--playlist-test", "--stress", "--chapters", "--transcribe", "--translate-subtitles", "--transcript-bench",
        "--convert", "--convert-report", "--export-gif", "--record", "--disc-info", "--disc-probe", "--disc-dump", "--airplay", "--captions", "--export-captions", "--teletext-report",
        "--sync-subtitles", "--corpus-one", "--corpus-tools-report", "--corpus-tools-one", "--corpus-report", "--hardware-report", "--hardware-one", "--launch-plan", "--diagnostic-report",
        "--log-test", "--log-bench", "--info-report", "--metadata-test", "--library-bench", "--library-snapshot", "--music-energy", "--music-formats", "--music-info",
        "--music-snapshot", "--look", "--projection-bench", "--projection-live", "--projection-test", "--spatial-report", "--projection-stress", "--spatial-stress", "--scale-bench",
        // Found missing by the merged source scan: each of these ran against the real settings.
        "--audio-passthrough-report", "--audio-stage-report", "--stream-test", "--capture-test", "--quit-test",
        "--plex-only", "--plex-bench", "--plex-report",
        "--shift-report", "--follow-report", "--disc-report", "--control-report", "--control-host", "--script-test",
        "--forced-subtitle-report", "--program-report", "--video-track-report", "--clipboard-report",
    ]

    static func isDebugRun(_ arguments: [String]) -> Bool { arguments.contains { debugFlags.contains($0) } }

    static let isActive: Bool = isDebugRun(CommandLine.arguments) || NSClassFromString("XCTestCase") != nil

    /// The defaults the shared `Preferences` use: the real ones normally, an in-memory store while isolated.
    /// (A named `UserDefaults` suite is always written to ~/Library/Preferences by cfprefsd, asynchronously, so no
    /// exit handler can reliably remove it; this store never reaches cfprefsd at all.)
    static let defaults: UserDefaults = isActive ? MemoryDefaults() : .standard
}

/// A `UserDefaults` that keeps everything in a dictionary in this process: nothing is read from or written to
/// ~/Library/Preferences or cfprefsd. Tests and debug flags use it wherever they need a throwaway defaults object.
/// Overrides every accessor `Preferences` and the tests use; the property-list rules of the real class are not
/// enforced (any value is stored as given, copied by value for arrays and dictionaries).
final class MemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var store: [String: Any] = [:]
    /// What `register(defaults:)` added: read when no value is set, kept when a value is removed (like the real class).
    private var registered: [String: Any] = [:]

    init() {
        super.init(suiteName: nil)!
    }

    private func read(_ key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return store[key] ?? registered[key] }

    /// Numbers are kept as `NSNumber`, as the real defaults return them, so `object(forKey:) as? Double` works for a
    /// whole number and `as? Bool` for a flag. Observers (KVO and `UserDefaults.didChangeNotification`) hear every change.
    private func write(_ value: Any?, _ key: String) {
        willChangeValue(forKey: key)
        lock.lock()
        if let value { store[key] = Self.bridged(value) } else { store.removeValue(forKey: key) }
        lock.unlock()
        didChangeValue(forKey: key)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    private static func bridged(_ value: Any) -> Any {
        switch value {
        case let v as Bool: return NSNumber(value: v)
        case let v as Int: return NSNumber(value: v)
        case let v as Double: return NSNumber(value: v)
        case let v as Float: return NSNumber(value: v)
        default: return value
        }
    }

    override func object(forKey defaultName: String) -> Any? { read(defaultName) }
    override func value(forKey key: String) -> Any? { read(key) }
    override func set(_ value: Any?, forKey defaultName: String) { write(value, defaultName) }
    override func removeObject(forKey defaultName: String) { write(nil, defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { write(value, defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { write(value, defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { write(value, defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { write(value, defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { write(url?.absoluteString, defaultName) }

    override func string(forKey defaultName: String) -> String? { read(defaultName) as? String }
    override func array(forKey defaultName: String) -> [Any]? { read(defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { read(defaultName) as? [String: Any] }
    override func data(forKey defaultName: String) -> Data? { read(defaultName) as? Data }
    override func stringArray(forKey defaultName: String) -> [String]? { read(defaultName) as? [String] }
    override func integer(forKey defaultName: String) -> Int { (read(defaultName) as? NSNumber)?.intValue ?? 0 }
    override func float(forKey defaultName: String) -> Float { (read(defaultName) as? NSNumber)?.floatValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { (read(defaultName) as? NSNumber)?.doubleValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { (read(defaultName) as? NSNumber)?.boolValue ?? false }
    override func url(forKey defaultName: String) -> URL? { (read(defaultName) as? String).flatMap(URL.init(string:)) }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return registered.merging(store) { _, set in set }
    }
    override func removePersistentDomain(forName domainName: String) {
        lock.lock(); let keys = Array(store.keys); lock.unlock()
        for key in keys { write(nil, key) }
    }
    override func register(defaults registrationDictionary: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        for (key, value) in registrationDictionary { registered[key] = Self.bridged(value) }
    }
    override func synchronize() -> Bool { true }
}

/// Temporary files and folders a debug flag makes (accessibility fixtures, a white test clip) are removed when the
/// process exits, however it exits (`exit()` runs the handler; a crash leaves them to the system's temp cleanup).
enum ScratchFiles {
    nonisolated(unsafe) private static var paths: [String] = []
    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed = false

    /// Removes everything registered now (for a path that leaves without running the exit handlers).
    static func removeNow() {
        lock.lock()
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
        lock.unlock()
    }

    static func removeAtExit(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        paths.append(url.path)
        guard !installed else { return }
        installed = true
        atexit {
            ScratchFiles.lock.lock()
            for path in ScratchFiles.paths { try? FileManager.default.removeItem(atPath: path) }
            ScratchFiles.lock.unlock()
        }
    }
}
