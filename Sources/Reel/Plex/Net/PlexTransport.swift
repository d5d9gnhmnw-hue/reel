import Foundation
import Security

/// Why a request brought no answer. Holds no address.
enum PlexNetFailure: Error, Equatable, Sendable {
    case tooLarge, timedOut, lost, noNetwork, canceled
    /// macOS refuses the certificate; `incomplete` when only a link of the chain is missing.
    case certificate(incomplete: Bool)
    /// A test or debug run asked for something outside this Mac.
    case leavesThisMac

    /// What a person is told. `server`: its name, for "does not answer".
    func error(server: String) -> PlexError {
        switch self {
        case .tooLarge: .tooLarge
        case .noNetwork: .noNetwork
        case .canceled: .canceled
        case .certificate(let incomplete): incomplete ? .certificateIncomplete : .certificateRefused
        case .timedOut, .lost, .leavesThisMac: .unreachable(server: server)
        }
    }

    static func from(_ error: any Error) -> PlexNetFailure {
        if let failure = error as? PlexNetFailure { return failure }
        if error is CancellationError { return .canceled }
        switch (error as? URLError)?.code {
        case .cancelled: return .canceled
        case .timedOut: return .timedOut
        case .notConnectedToInternet: return .noNetwork
        case .dataLengthExceedsMaximum: return .tooLarge
        // (Not `.secureConnectionFailed`: macOS says that of every greeting that fails, also of a server that knows no encryption at all.)
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return .certificate(incomplete: false)
        default: return .lost
        }
    }
}

/// What macOS found about a server's certificate.
struct PlexJudgment: Sendable, Equatable {
    let verdict: PlexTrust.Verdict
    /// The chain it trusted, for FFmpeg.
    let certificateFile: String?
}

/// A transport that can say which chain a server showed.
protocol PlexChainJudging: PlexTransport {
    /// Makes a new connection for `request`, so that the chain is the one the server shows now. nil: not encrypted.
    func judgment(for request: URLRequest, seconds: Double) async throws -> PlexJudgment?
}

/// The app's transport: ephemeral, no cache, no cookies, no stored logins, no redirect followed, limits in bytes and time.
/// Certificates are judged by macOS alone; this class only looks on and keeps the chain.
final class PlexURLTransport: NSObject, PlexChainJudging, URLSessionDataDelegate, @unchecked Sendable {
    private struct Running {
        var data = Data()
        let limit: Int
        var failure: PlexNetFailure?
        let done: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    }

    private let lock = NSLock()
    private var running: [Int: Running] = [:]
    /// By "host:port".
    private var seen: [String: (verdict: PlexTrust.Verdict, chain: [Data])] = [:]
    private var made: URLSession?

    #if DEBUG
    /// Tests only: may hand back a trust that has a throwaway root (in memory; nothing of the Mac's trust settings changes).
    private let adjust: (@Sendable (SecTrust) -> SecTrust)?
    init(adjust: (@Sendable (SecTrust) -> SecTrust)? = nil) {
        self.adjust = adjust
        super.init()
    }
    private func fresh() -> PlexURLTransport { PlexURLTransport(adjust: adjust) }
    #else
    private func fresh() -> PlexURLTransport { PlexURLTransport() }
    #endif

    private var session: URLSession {
        lock.withLock {
            if let made { return made }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if StateIsolation.isActive { configuration.connectionProxyDictionary = [:] }
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            made = session
            return session
        }
    }

    /// Lets the session go (it holds its delegate until then).
    func close() {
        let session = lock.withLock { let session = made; made = nil; return session }
        session?.finishTasksAndInvalidate()
    }

    /// Tests and debug runs talk to this Mac and to nothing else, and never to the ports of a real server that may run here.
    static func mayBeAsked(_ url: URL, isolated: Bool = StateIsolation.isActive) -> Bool {
        guard isolated else { return true }
        let ports = [PlexLoopback.realServer, 32410, 32412, 32413, 32414, 32469]
        guard let host = url.host()?.lowercased(), ["127.0.0.1", "::1", "localhost"].contains(host), let port = url.port else { return false }
        return !ports.contains(port)
    }

    func data(for request: URLRequest, maxBytes: Int, seconds: Double) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, Self.mayBeAsked(url) else { throw PlexNetFailure.leavesThisMac }
        try Task.checkCancellation()
        var request = request
        request.timeoutInterval = seconds
        let task = session.dataTask(with: request)
        // (Weakly: a limit that is called off stays in the queue until its time, and would keep every finished request with it.)
        let limit = DispatchWorkItem { [weak self, weak task] in if let task { self?.end(task, with: .timedOut) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: limit)
        defer { limit.cancel() }
        // The cancel can come before the request is written down: then it never starts. (Else nobody would ever resume it.)
        let asked = Canceled()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                let starts = lock.withLock {
                    if asked.yes { return false }
                    running[task.taskIdentifier] = Running(limit: maxBytes, done: done)
                    return true
                }
                if starts { task.resume() } else { task.cancel(); done.resume(throwing: PlexNetFailure.canceled) }
            }
        } onCancel: {
            lock.withLock { asked.yes = true }
            end(task, with: .canceled)
        }
    }

    /// Behind `lock`.
    private final class Canceled: @unchecked Sendable { var yes = false }

    private func end(_ task: URLSessionTask, with failure: PlexNetFailure) {
        lock.withLock { if running[task.taskIdentifier]?.failure == nil { running[task.taskIdentifier]?.failure = failure } }
        task.cancel()
    }

    func judgment(for request: URLRequest, seconds: Double) async throws -> PlexJudgment? {
        guard let url = request.url, url.scheme?.lowercased() == "https", let host = url.host() else { return nil }
        let other = fresh()
        defer { other.close() }
        _ = try await other.data(for: request, maxBytes: 64 << 10, seconds: seconds)
        let key = Self.key(host, url.port ?? 443)
        guard let found = other.lock.withLock({ other.seen[key] }) ?? lock.withLock({ seen[key] }) else { return nil }
        let file = try PlexTrust.remember(chain: found.chain, host: host)
        return PlexJudgment(verdict: found.verdict, certificateFile: file)
    }

    private static func key(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }

    // MARK: URLSession

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let shown = space.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        // Away from the session's one queue: macOS may fetch a missing link here, and meanwhile no other request could go on or end.
        nonisolated(unsafe) let trust = shown, answer = completionHandler
        DispatchQueue.global(qos: .userInitiated).async { self.judge(trust, space, task, answer) }
    }

    private func judge(_ shown: SecTrust, _ space: URLProtectionSpace, _ task: URLSessionTask,
                       _ completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        var trust = shown
        #if DEBUG
        if let adjust { trust = adjust(shown) }
        #endif
        let verdict = PlexTrust.evaluate(trust, host: space.host)
        if case .refused = verdict {
            let incomplete = PlexTrust.onlyALinkIsMissing(trust, host: space.host)
            lock.withLock { running[task.taskIdentifier]?.failure = .certificate(incomplete: incomplete) }
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        let chain = PlexTrust.chain(of: trust)
        lock.withLock { seen[Self.key(space.host, space.port)] = (verdict, chain) }
        #if DEBUG
        // (Only with a test's own root: macOS's ordinary handling does not know it.)
        if adjust != nil { return completionHandler(.useCredential, URLCredential(trust: trust)) }
        #endif
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)   // a redirect could carry the token elsewhere: the answer stays the 3xx itself
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let tooLong = lock.withLock {
            guard let limit = running[dataTask.taskIdentifier]?.limit, response.expectedContentLength > Int64(limit) else { return false }
            running[dataTask.taskIdentifier]?.failure = .tooLarge
            return true
        }
        completionHandler(tooLong ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooLong = lock.withLock {
            guard var run = running.removeValue(forKey: dataTask.taskIdentifier) else { return false }
            let over = run.data.count + data.count > run.limit
            if over { run.failure = .tooLarge; run.data = Data() } else { run.data.append(data) }
            running[dataTask.taskIdentifier] = run
            return over
        }
        if tooLong { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let run = lock.withLock({ running.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = run.failure { return run.done.resume(throwing: failure) }
        if let error {
            PlexTrace.shared.heard((error as NSError).code)
            return run.done.resume(throwing: PlexNetFailure.from(error))
        }
        guard let response = task.response as? HTTPURLResponse else { return run.done.resume(throwing: PlexNetFailure.lost) }
        run.done.resume(returning: (run.data, response))
    }
}
