import Foundation

/// The way to the server of a window of last time. Its pages come from disk before anybody knows where the server is (no address is kept), so this stands in for the client
/// until the account has said it. From then on everything goes through the window's own client, which knows the addresses.
final class PlexLaterClient: PlexServing, @unchecked Sendable {
    let server: PlexServerKey
    private let name: String
    private let lock = NSLock()
    private var real: (any PlexServing)?
    private var asking: Task<PlexError?, Never>?
    private var failed: (error: PlexError, at: ContinuousClock.Instant)?
    private var find: @Sendable () async -> PlexError? = { .canceled }
    /// A picture does not have the account asked again so soon after it could not be: a wall has eighty of them.
    static let pause = 30.0

    init(server: PlexServerKey, name: String) {
        self.server = server
        self.name = name
    }

    /// `find` sees to it that `take` is called, or says why it cannot be. Only one runs at a time.
    func use(_ find: @escaping @Sendable () async -> PlexError?) { lock.withLock { self.find = find } }

    var isReady: Bool { lock.withLock { real != nil } }

    func take(_ client: any PlexServing) { lock.withLock { real = client } }

    private func way(forPicture: Bool = false) async throws(PlexError) -> any PlexServing {
        let (known, task, lately): ((any PlexServing)?, Task<PlexError?, Never>?, PlexError?) = lock.withLock {
            if let real { return (real, nil, nil) }
            if let asking { return (nil, asking, nil) }
            if forPicture, let failed, ContinuousClock.now - failed.at < .seconds(Self.pause) { return (nil, nil, failed.error) }
            let find = find
            let made = Task { [weak self] in
                let error = await find()
                self?.lock.withLock {
                    self?.asking = nil
                    self?.failed = error.map { ($0, .now) }
                }
                return error
            }
            asking = made
            return (nil, made, nil)
        }
        if let known { return known }
        if let lately { throw lately }
        let error = await task?.value
        if let real = lock.withLock({ real }) { return real }
        throw error ?? .unreachable(server: name)
    }

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer { try await way().send(request) }

    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data {
        try await way(forPicture: true).data(path: path, query: query, maxBytes: maxBytes, seconds: seconds)
    }

    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { try await way().openable(path: path, session: session) }

    func connection() async -> PlexConnection? { await lock.withLock { real }?.connection() }
}
