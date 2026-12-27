import Foundation
import Network

/// Tries all addresses of one server at once and keeps the best that answers: at home before away before the relay, encrypted always.
/// No token goes out here (`/identity` needs none), and a machine that says it is another one is a stranger. No timer: it looks again
/// when somebody says that what is known is not good any more, and asks who is there before a way without encryption is used once more.
actor PlexConnector: PlexConnecting {
    private var known: PlexServerInfo
    private let transport: any PlexTransport
    private let client: String
    private let mayGoUnencrypted: @Sendable () -> Bool
    private let localNetworkDenied: @Sendable (String, Int) async -> Bool
    private let newAddresses: (@Sendable () async -> [PlexConnection]?)?
    private let plainHolds: Double
    private var patience: Double
    private var chosen: PlexConnection?
    private var chosenAt = ContinuousClock.now
    private var askedForAddresses: ContinuousClock.Instant?
    private var looking: Task<Result<PlexConnection, PlexError>, Never>?
    private var generation = 0
    /// After the first try: for so long, and at most so often, the better ways are asked again (`lookForBetter`).
    private let laterTries: (seconds: Double, every: Double)
    private var looksUntil: ContinuousClock.Instant?
    private var lookedAt = ContinuousClock.now
    private var lookingForBetter: Task<Void, Never>?

    static let headStart = 0.3
    static let patienceForOne = 8.0

    /// `newAddresses`: the account's list, for a server that has moved. `plainHolds`: so many seconds a way without encryption is good for;
    /// nothing proves there that the machine is still the same one.
    init(server: PlexServerInfo, transport: any PlexTransport, client: String = PlexIdentity.clientIdentifier(PlexMemorySecrets()),
         mayGoUnencrypted: @escaping @Sendable () -> Bool = { false }, firstPatience: Double = 0,
         localNetworkDenied: @escaping @Sendable (String, Int) async -> Bool = PlexConnector.macOSForbids,
         newAddresses: (@Sendable () async -> [PlexConnection]?)? = nil, plainHolds: Double = 30,
         laterTries: (seconds: Double, every: Double) = (120, 2)) {
        self.laterTries = laterTries
        known = server
        self.transport = transport
        self.client = client
        self.mayGoUnencrypted = mayGoUnencrypted
        self.localNetworkDenied = localNetworkDenied
        self.newAddresses = newAddresses
        self.plainHolds = plainHolds
        patience = firstPatience
    }

    /// After waking and after a change of network: the next question looks again. A search under way ends, and what it found is for nobody.
    func invalidate() {
        generation += 1
        chosen = nil
        looking?.cancel()
        looking = nil
        lookingForBetter?.cancel()
        lookingForBetter = nil
    }

    func current() -> PlexConnection? { chosen }

    func best(again: Bool) async throws(PlexError) -> PlexConnection {
        var again = again
        while true {
            if !again, let chosen, stillGood(chosen) {
                lookForBetter(than: chosen)
                return chosen
            }
            let mine = generation
            let task: Task<Result<PlexConnection, PlexError>, Never>
            if let looking {
                task = looking
            } else {
                let before = again ? nil : chosen
                chosen = nil
                task = Task { await self.search(before, mine) }
                looking = task
            }
            let result = await task.value
            if Task.isCancelled { throw .canceled }
            if mine == generation { return try result.get() }
            // The network changed meanwhile: what was found belongs to the one before. (Whoever looks now is already in the new one.)
            again = false
        }
    }

    /// The certificate proves who is there. Without encryption only `/identity` says so, and only for a while; and the person's yes must still stand.
    private func stillGood(_ one: PlexConnection) -> Bool {
        one.isEncrypted || (ContinuousClock.now - chosenAt < .seconds(plainHolds) && mayGoUnencrypted())
    }

    /// `before`: a way without encryption that was good a while ago. It is asked first, and alone: at home the others may take seconds to say nothing.
    private func search(_ before: PlexConnection?, _ mine: Int) async -> Result<PlexConnection, PlexError> {
        let end = ContinuousClock.now + .seconds(patience)
        var result: Result<PlexConnection, PlexError>
        if let before, mayGoUnencrypted(), let same = await race([before]).found { result = .success(same) } else { result = await once() }
        while case .failure(let why) = result, why.mayPass, ContinuousClock.now < end {
            try? await Task.sleep(for: .seconds(1))
            result = await once()
        }
        // A server moves, and its name changes with its certificate: the account's list knows. Once a minute at most.
        if case .failure(let why) = result, why.mayBeAMove, let newAddresses, askedForAddresses.map({ ContinuousClock.now - $0 > .seconds(60) }) ?? true {
            askedForAddresses = .now
            if let found = await newAddresses(), !found.isEmpty, Set(found) != Set(known.connections) {
                known = PlexServerInfo(id: known.id, name: known.name, isOwned: known.isOwned, connections: found)
                result = await once()
            }
        }
        if mine == generation {
            if patience > 0 { looksUntil = .now + .seconds(laterTries.seconds) }
            patience = 0
            chosenAt = .now
            lookedAt = .now
            chosen = try? result.get()
            looking = nil
        }
        return result
    }

    /// The first try after signing in is the moment macOS asks the person about the local network. Until they answer, the way at home fails while one from
    /// outside or the relay answers, and that one would be kept until the Mac sleeps or changes its network: "away from home" at home, with the limits a server
    /// sets for that. So for a while after such a first try whoever asks for the way gets the known one at once, and beside that the better ones are asked again,
    /// without a token; the first that answers is taken. Nobody asks (no window, no title, signed out): nothing is sent. On every other day what a search finds stands.
    private func lookForBetter(than got: PlexConnection) {
        guard let until = looksUntil else { return }
        guard ContinuousClock.now < until else { looksUntil = nil; return }
        guard lookingForBetter == nil, got.isEncrypted, ContinuousClock.now - lookedAt >= .seconds(laterTries.every) else { return }
        let better = known.connections.filter { $0.isEncrypted && $0.uri.scheme?.lowercased() == "https" && Self.rank($0) < Self.rank(got) }
        guard !better.isEmpty else { return }
        let mine = generation
        lookingForBetter = Task {
            let found = await self.race(better).found
            guard mine == self.generation else { return }   // another network: what was found belongs to the one before
            self.lookingForBetter = nil
            self.lookedAt = .now
            guard let found, self.chosen == got else { return }
            self.chosen = found
            self.chosenAt = .now
        }
    }

    private func once() async -> Result<PlexConnection, PlexError> {
        PlexTrace.shared.forgetCodes()
        let encrypted = known.connections.filter { $0.isEncrypted && $0.uri.scheme?.lowercased() == "https" }
        let first = await race(encrypted)
        if let found = first.found { PlexTrace.shared.note(.reaching, "answered"); return .success(found) }
        if first.failures.contains(.canceled) { return .failure(.canceled) }
        // Without encryption only to a number of a local network, and only when the person said so. Whether it would answer is asked
        // without a token, so that "cannot be reached with encryption" is only said when that is what is wrong.
        let plain = Set(known.connections.filter { $0.reach != .relay }.compactMap { one -> PlexConnection? in
            guard let url = PlexAddress.plainURL(address: one.address, port: one.port) else { return nil }
            return PlexConnection(uri: url, address: one.address, port: one.port, reach: one.reach, isEncrypted: false)
        })
        let allowed = mayGoUnencrypted()
        let second = await race(Array(plain))
        if Task.isCancelled { return .failure(.canceled) }
        if let found = second.found, allowed { PlexTrace.shared.note(.reaching, "answered, without encryption"); return .success(found) }
        let failures = first.failures + second.failures
        let asked = [PlexTrace.addresses(encrypted.count, "with encryption", first.failures),
                     second.found == nil ? PlexTrace.addresses(plain.count, "without", second.failures) : "answers without encryption"].compactMap { $0 }
        PlexTrace.shared.note(.reaching, (asked.isEmpty ? "the list names no address" : asked.joined(separator: "; ")) + PlexTrace.shared.codeWords())
        if failures.contains(.certificate(incomplete: true)) { return .failure(.certificateIncomplete) }
        if failures.contains(.certificate(incomplete: false)) { return .failure(.certificateRefused) }
        if second.found != nil {
            // The person may have answered macOS's question about the local network between the two: then encryption works by now.
            if let found = await race(encrypted.filter { $0.reach == .home }).found { return .success(found) }
            return .failure(.encryptionUnavailable)
        }
        if !failures.isEmpty, failures.allSatisfy({ $0 == .noNetwork }) { return .failure(.noNetwork) }
        if let home = plain.first(where: { $0.reach == .home }), await localNetworkDenied(home.address, home.port) { return .failure(.localNetworkDenied) }
        return .failure(.unreachable(server: known.name))
    }

    private enum Probe: Sendable {
        case answer(PlexConnection, Bool, PlexNetFailure?)
        case headStartOver
    }

    /// (Read with care: a word more or less in this answer is no reason not to find the server.)
    private struct Identity: Decodable {
        let machineIdentifier: String?
        private enum Key: String, CodingKey { case MediaContainer, machineIdentifier }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            machineIdentifier = ((try? box.nestedContainer(keyedBy: Key.self, forKey: .MediaContainer)) ?? box).words(.machineIdentifier)
        }
    }

    private static func rank(_ connection: PlexConnection) -> Int { connection.reach.rawValue }

    /// All at once. The first answer waits 300 ms for a better one, unless none better is still on its way.
    private func race(_ candidates: [PlexConnection]) async -> (found: PlexConnection?, failures: [PlexNetFailure]) {
        guard !candidates.isEmpty else { return (nil, []) }
        let transport = transport, client = client, key = known.id
        return await withTaskGroup(of: Probe.self) { group in
            for one in candidates {
                group.addTask {
                    let request = PlexIdentity.request(one.uri.appendingPathComponent("identity"), client: client)
                    do {
                        let (data, response) = try await transport.data(for: request, maxBytes: 64 << 10, seconds: Self.patienceForOne)
                        guard response.statusCode == 200, let said = try? PlexJSON.decode(Identity.self, from: data) else { return .answer(one, false, nil) }
                        // One that does not say who it is: with encryption its certificate has said so. Without, nothing has.
                        return .answer(one, said.machineIdentifier.map { PlexServerKey(machineIdentifier: $0) == key } ?? one.isEncrypted, nil)
                    } catch {
                        return .answer(one, false, PlexNetFailure.from(error))
                    }
                }
            }
            var waiting = candidates
            var found: PlexConnection?
            var failures: [PlexNetFailure] = []
            var timing = false
            while let probe = await group.next() {
                switch probe {
                case .headStartOver:
                    if found != nil { group.cancelAll(); return (found, failures) }
                case .answer(let one, let isIt, let failure):
                    if let at = waiting.firstIndex(of: one) { waiting.remove(at: at) }
                    if let failure { failures.append(failure) }
                    if isIt, found.map({ Self.rank(one) < Self.rank($0) }) ?? true { found = one }
                    if let best = found, !waiting.contains(where: { Self.rank($0) < Self.rank(best) }) { group.cancelAll(); return (best, failures) }
                    if found != nil, !timing {
                        timing = true
                        group.addTask { try? await Task.sleep(for: .seconds(Self.headStart)); return .headStartOver }
                    }
                    if waiting.isEmpty { group.cancelAll(); return (found, failures) }
                }
            }
            return (found, failures)
        }
    }

    /// Only macOS can say that the person refused the local network: a connection that waits with that reason (api.md 2.3).
    @Sendable static func macOSForbids(_ address: String, _ port: Int) async -> Bool {
        guard !StateIsolation.isActive, let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: .tcp)
        defer { connection.cancel() }
        connection.start(queue: DispatchQueue(label: "reel.plex.localnetwork"))
        for _ in 0..<10 {
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { return true }
            if connection.state == .ready { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}

private extension PlexError {
    /// Whether the first try after signing in goes on: macOS may be asking about the local network. A certificate or missing encryption stays as it is.
    var mayPass: Bool {
        switch self {
        case .unreachable, .localNetworkDenied, .noNetwork: true
        default: false
        }
    }

    /// Whether new addresses could help. (A new certificate has a new name, and under the old one macOS refuses it.)
    var mayBeAMove: Bool {
        switch self {
        case .unreachable, .localNetworkDenied, .certificateRefused, .certificateIncomplete, .encryptionUnavailable: true
        default: false
        }
    }
}
