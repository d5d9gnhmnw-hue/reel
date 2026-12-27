import Foundation
import Observation

/// How far Reel got, and what ended it: the one line of detail under a page that says that something did not work (trial copy only), for the person to copy.
/// Only words of Reel's own and numbers can get in. No name, no address, no token, and nothing a server wrote.
final class PlexTrace: @unchecked Sendable {
    static let shared = PlexTrace()

    enum Step: String, Sendable {
        case code = "asking for a sign-in code"
        case waiting = "waiting for the sign-in"
        case servers = "the list of servers"
        case reaching = "reaching the server"
        case libraries = "the list of libraries"
        case titles = "the titles of a library"

        /// The step a request belongs to; nil: one that no page waits for.
        init?(path: String) {
            switch path {
            case "/api/v2/pins": self = .code
            case "/api/v2/resources": self = .servers
            case "/library/sections/all": self = .libraries
            case _ where path.hasPrefix("/api/v2/pins/"): self = .waiting
            case _ where path.hasPrefix("/library/sections/") && path.hasSuffix("/all"): self = .titles
            default: return nil
            }
        }
    }

    private let lock = NSLock()
    private var last: (step: Step, outcome: String)?
    /// The numbers macOS gave for requests that failed, since the server was looked for.
    private var codes: [Int: Int] = [:]

    func note(_ step: Step?, _ outcome: String) {
        guard let step else { return }
        lock.withLock { last = (step, outcome) }
        show()
    }

    /// The page that is open hears of it too, also when a second try ends as the first one did.
    private func show() { Task { @MainActor in PlexTraceSeen.shared.look() } }

    func note(_ step: Step?, _ failure: PlexNetFailure) {
        note(step, failure.words + codeWords())
    }

    /// From the transport: the system's number for a request that brought nothing.
    func heard(_ code: Int) { lock.withLock { if codes.count < 20 { codes[code, default: 0] += 1 } } }
    func forgetCodes() { lock.withLock { codes = [:] } }
    func forget() { lock.withLock { last = nil; codes = [:] }; show() }

    /// " (-1004, twice -1003)"
    func codeWords() -> String {
        let found = lock.withLock { codes }
        return found.isEmpty ? "" : " (" + found.sorted { $0.key > $1.key }.map { $0.value == 1 ? "\($0.key)" : "\($0.value) times \($0.key)" }.joined(separator: ", ") + ")"
    }

    /// What was tried last: "Detail: the list of servers · status 403".
    var line: String? { lock.withLock { last.map { "Detail: \($0.step.rawValue) · \($0.outcome)" } } }

    /// So many addresses, and what became of each kind: "4 addresses with encryption: 3 no answer in time, 1 connection failed".
    static func addresses(_ count: Int, _ kind: String, _ failures: [PlexNetFailure]) -> String? {
        guard count > 0 else { return nil }
        var tally: [(words: String, count: Int)] = []
        for failure in failures {
            if let at = tally.firstIndex(where: { $0.words == failure.words }) { tally[at].count += 1 } else { tally.append((failure.words, 1)) }
        }
        let others = count - failures.count
        if others > 0 { tally.append(("answered as another machine", others)) }
        return "\(count) \(count == 1 ? "address" : "addresses") \(kind): " + tally.map { "\($0.count) \($0.words)" }.joined(separator: ", ")
    }
}

/// The line as the pages see it.
@MainActor
@Observable
final class PlexTraceSeen {
    static let shared = PlexTraceSeen()
    private(set) var line: String?
    fileprivate func look() { let now = PlexTrace.shared.line; if now != line { line = now } }
}

extension PlexNetFailure {
    var words: String {
        switch self {
        case .tooLarge: "answer too large"
        case .timedOut: "no answer in time"
        case .lost: "connection failed"
        case .noNetwork: "no network"
        case .canceled: "canceled"
        case .certificate(let incomplete): incomplete ? "certificate incomplete" : "certificate not trusted"
        case .leavesThisMac: "not asked"
        }
    }
}
