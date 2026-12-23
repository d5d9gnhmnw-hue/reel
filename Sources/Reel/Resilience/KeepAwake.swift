import Foundation

/// The one owner of "keep the Mac awake": every job that must not be cut off by idle sleep (a recording, a conversion, a stream or a cast) holds a
/// token while it really runs. The first token asks the system to stay awake, the last one released lets it sleep again. The screen may still sleep.
final class KeepAwake: @unchecked Sendable {
    static let shared = KeepAwake()

    final class Token: @unchecked Sendable {
        private let lock = NSLock()
        private var owner: KeepAwake?
        fileprivate init(_ owner: KeepAwake) { self.owner = owner }
        /// Safe to call more than once, from any thread. Letting the token go does the same.
        func release() {
            lock.lock(); let o = owner; owner = nil; lock.unlock()
            o?.released()
        }
        deinit { release() }
    }

    private let lock = NSLock()
    private var held = 0
    private var activity: AnyObject?
    private let begin: () -> AnyObject?
    private let end: (AnyObject) -> Void

    /// `begin` and `end` are replaceable so the counting can be tested without the system.
    init(begin: @escaping () -> AnyObject? = KeepAwake.beginSystemActivity, end: @escaping (AnyObject) -> Void = KeepAwake.endSystemActivity) {
        self.begin = begin
        self.end = end
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return held }

    func hold() -> Token {
        lock.lock(); defer { lock.unlock() }
        held += 1
        if held == 1 { activity = begin() }
        return Token(self)
    }

    private func released() {
        lock.lock(); defer { lock.unlock() }
        guard held > 0 else { return }
        held -= 1
        if held == 0, let activity { self.activity = nil; end(activity) }
    }

    /// Idle sleep of the system is held off; idle sleep of the display is not (`.userInitiated` does not include it).
    static func beginSystemActivity() -> AnyObject? {
        ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording, converting or streaming") as AnyObject
    }

    static func endSystemActivity(_ activity: AnyObject) {
        if let token = activity as? NSObjectProtocol { ProcessInfo.processInfo.endActivity(token) }
    }
}
