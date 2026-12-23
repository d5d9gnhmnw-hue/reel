import Foundation

/// FFmpeg's http reconnect has no pause between attempts when each new connection delivers a few bytes before it is cut (a server that
/// ignores Range and hangs up again and again), so it hammered the server and filled the log (14,000 lines in 40 s). The governor sees
/// every read's reconnect count and answers: carry on, wait a growing time before the next read, or give up so the player's own retry
/// (with its own growing waits and attempt limit) takes over. A link that drops now and then never reaches the limit.
final class ReconnectGovernor: @unchecked Sendable {
    enum Verdict: Equatable { case proceed, wait(Double), giveUp }

    /// Reconnects older than this no longer count.
    static let window: TimeInterval = 60
    /// This many reconnects inside the window end the read.
    static let limit = 8
    static let firstWait = 0.25
    static let longestWait = 8.0

    private let lock = NSLock()
    private var times: [Date] = []
    private(set) var gaveUp = false

    func note(reconnects count: Int, now: Date = Date()) -> Verdict {
        guard count > 0 else { return .proceed }
        lock.lock(); defer { lock.unlock() }
        for _ in 0..<min(count, Self.limit + 1) { times.append(now) }
        times.removeAll { now.timeIntervalSince($0) > Self.window }
        if times.count >= Self.limit { gaveUp = true; return .giveUp }
        // 0.25 s, 0.5 s, 1 s … after the first reconnect of a burst.
        return .wait(min(Self.longestWait, Self.firstWait * pow(2, Double(max(0, times.count - 1)))))
    }

    var recentCount: Int { lock.lock(); defer { lock.unlock() }; return times.count }
}

extension NetworkSession {
    /// Sleeps in short steps (so a cancel is noticed at once) and tells the caller whether the read must end.
    func govern(reconnects count: Int, cancelled: () -> Bool) -> Bool {
        switch reconnectGovernor.note(reconnects: count) {
        case .proceed: return false
        case .giveUp: return true
        case .wait(let seconds):
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !cancelled() { Thread.sleep(forTimeInterval: 0.02) }
            return false
        }
    }
}
