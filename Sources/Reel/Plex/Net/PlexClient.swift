import Foundation

/// All requests to one server, six at once at most. It alone holds the server's token.
actor PlexServerClient: PlexServing {
    static let atOnce = 6

    nonisolated let server: PlexServerKey
    private let connector: any PlexConnecting
    private let transport: any PlexTransport
    private let secrets: any PlexSecretStore
    private let account: PlexAccount
    private var running = 0
    private var queue: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []
    private var renewing: Task<Result<String, PlexError>, Never>?
    private var using: PlexConnection?
    /// A token the server refuses although plex.tv calls it good: plex.tv is not asked about it again for `refusalHolds` seconds.
    private var refused: (token: String, at: ContinuousClock.Instant)?
    private static let refusalHolds = 300.0

    init(server: PlexServerKey, connector: any PlexConnecting, transport: any PlexTransport, secrets: any PlexSecretStore, account: PlexAccount? = nil) {
        self.server = server
        self.connector = connector
        self.transport = transport
        self.secrets = secrets
        self.account = account ?? PlexAccount(transport: transport, secrets: secrets)
    }

    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer {
        let data = try await answer(request.method, request.path, request.query, request.headers, request.maxBytes, request.seconds)
        let result = await Self.read(Answer.self, data, request.maxBytes)
        if case .failure = result { PlexTrace.shared.note(.init(path: request.path), "an answer Reel cannot read (\(data.count) bytes)") }
        return try result.get()
    }

    /// Away from the actor, so that a long list holds up no other request.
    private nonisolated static func read<Answer: Decodable & Sendable>(_ type: Answer.Type, _ data: Data, _ maxBytes: Int) async -> Result<Answer, PlexError> {
        do { return .success(try PlexJSON.decode(type, from: data, maxBytes: maxBytes)) } catch { return .failure(error) }
    }

    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data {
        try await answer("GET", path, query, [("Accept", "*/*")], maxBytes, seconds)
    }

    func connection() async -> PlexConnection? { using }

    /// For the trial's check.
    var clientIdentifier: String { PlexIdentity.clientIdentifier(secrets) }
    var transportForCheck: any PlexTransport { transport }

    /// After waking or a change of network.
    func networkChanged() async {
        using = nil
        await (connector as? PlexConnector)?.invalidate()
    }

    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia {
        _ = try currentToken()   // signed out: nothing is asked
        var connection = try await best(again: false)
        // Written anew before every open, from a connection made now. A server that has moved is looked for once.
        var judgment: PlexJudgment?
        do {
            judgment = try await judge(connection)
        } catch .unreachable {
            connection = try await best(again: true)
            judgment = try await judge(connection)
        }
        // Signed out meanwhile: the file with the server's certificate was written after the others had been removed.
        if secrets.read() == nil { PlexTrust.forget() }
        let token = try currentToken()
        let pairs = [("X-Plex-Token", token), ("X-Plex-Client-Identifier", PlexIdentity.clientIdentifier(secrets)), ("X-Plex-Session-Identifier", session)]
        let url = try Self.url(connection, path, pairs)
        return OpenableMedia(url: url, certificateFile: judgment?.certificateFile, needsExtendedEngine: judgment?.verdict == .incomplete)
    }

    private func judge(_ connection: PlexConnection) async throws(PlexError) -> PlexJudgment? {
        guard connection.isEncrypted, let judging = transport as? any PlexChainJudging else { return nil }
        let request = PlexIdentity.request(connection.uri.appendingPathComponent("identity"), client: PlexIdentity.clientIdentifier(secrets))
        do {
            return try await judging.judgment(for: request, seconds: PlexConnector.patienceForOne)
        } catch let error as PlexError {
            throw error
        } catch {
            throw PlexNetFailure.from(error).error(server: "")
        }
    }

    // MARK: Asking

    private func best(again: Bool) async throws(PlexError) -> PlexConnection {
        let found = try await connector.best(again: again)
        using = found
        return found
    }

    private func currentToken() throws(PlexError) -> String {
        guard let kept = secrets.read() else { throw .notSignedIn }
        guard !kept.accountToken.isEmpty else { throw .signInExpired }
        guard let token = kept.serverTokens[server.raw] else { throw .notSignedIn }
        return token
    }

    /// A path on the server, never an address: nothing an answer names can lead to another host.
    static func url(_ connection: PlexConnection, _ path: String, _ query: [(String, String)]) throws(PlexError) -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"), path.utf8.count <= 4_096,
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              var parts = URLComponents(url: connection.uri, resolvingAgainstBaseURL: false) else { throw .notUnderstood(what: "path") }
        parts.path = path
        parts.percentEncodedQuery = query.isEmpty ? nil : PlexIdentity.query(query)
        guard let url = parts.url else { throw .notUnderstood(what: "path") }
        return url
    }

    private func answer(_ method: String, _ path: String, _ query: [(String, String)], _ headers: [(String, String)], _ maxBytes: Int, _ seconds: Double) async throws(PlexError) -> Data {
        try await takeTurn()
        defer { giveTurn() }
        _ = try currentToken()   // signed out: nothing is asked
        var connection = try await best(again: false)
        var lookedAgain = false, renewed = false
        while true {
            if Task.isCancelled { throw .canceled }
            let token = try currentToken()   // each time: somebody may have signed out while the server was looked for
            var request = PlexIdentity.request(try Self.url(connection, path, query), method: method, client: PlexIdentity.clientIdentifier(secrets), token: token)
            for (name, value) in headers where name.caseInsensitiveCompare("X-Plex-Token") != .orderedSame { request.setValue(value, forHTTPHeaderField: name) }
            // Both paging headers or neither (api.md 3.5).
            if request.value(forHTTPHeaderField: "X-Plex-Container-Size") != nil, request.value(forHTTPHeaderField: "X-Plex-Container-Start") == nil {
                request.setValue("0", forHTTPHeaderField: "X-Plex-Container-Start")
            }
            let data: Data, response: HTTPURLResponse
            do {
                (data, response) = try await transport.data(for: request, maxBytes: maxBytes, seconds: seconds)
            } catch {
                let failure = PlexNetFailure.from(error)
                // A lost connection: look for the server once more. Only a question is asked twice.
                if method == "GET", !lookedAgain, failure == .lost || failure == .timedOut {
                    lookedAgain = true
                    connection = try await best(again: true)
                    continue
                }
                if failure == .lost || failure == .timedOut { using = nil; await (connector as? PlexConnector)?.invalidate() }
                if failure != .canceled { PlexTrace.shared.note(.init(path: path), failure) }
                throw failure.error(server: "")
            }
            PlexTrace.shared.note(.init(path: path), "status \(response.statusCode)")
            switch response.statusCode {
            case 200...299:
                return data
            case 401:
                if let refused, refused.token == token, ContinuousClock.now - refused.at < .seconds(Self.refusalHolds) { throw .refused(code: 401, serverSays: nil) }
                if renewed {
                    if await account.verify() == .expired { throw .signInExpired }
                    refused = (token, .now)
                    throw .refused(code: 401, serverSays: nil)
                }
                renewed = true
                _ = try await newToken(after: token)
                connection = try await best(again: false)   // plex.tv may have taken its time: is what is known still good?
            default:
                throw Self.error(response, data)
            }
        }
    }

    /// Six requests that were refused together ask plex.tv once.
    private func newToken(after old: String) async throws(PlexError) -> String {
        if let now = secrets.read()?.serverTokens[server.raw], now != old { return now }
        let task: Task<Result<String, PlexError>, Never>
        if let renewing {
            task = renewing
        } else {
            let account = account, server = server
            task = Task {
                do throws(PlexError) { return .success(try await account.freshServerToken(for: server)) } catch { return .failure(error) }
            }
            renewing = task
        }
        let result = await task.value
        renewing = nil
        return try result.get()
    }

    private struct Trouble: Decodable {
        struct One: Decodable {
            let message: String?
            private enum Key: String, CodingKey { case message }
            init(from decoder: any Decoder) throws { message = try decoder.container(keyedBy: Key.self).words(.message) }
        }
        let state: String?, progress: Double?, message: String?

        private enum Key: String, CodingKey { case Response, errors, state, progress }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            let body = try? box.nestedContainer(keyedBy: Key.self, forKey: .Response)
            state = body?.words(.state)
            progress = body?.amount(.progress)
            // not documented: api.md names no such field, it is a guess; without it only the server's own sentence is missing.
            message = (try? box.decodeIfPresent(PlexList<One>.self, forKey: .errors))?.items.first?.message
        }
    }

    static func error(_ response: HTTPURLResponse, _ data: Data) -> PlexError {
        let code = response.statusCode
        let trouble = try? PlexJSON.decode(Trouble.self, from: data, maxBytes: 64 << 10)
        switch code {
        case 404: return .gone
        case 429: return .busy(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        case 503 where ["genericStartup", "databaseMigration"].contains(trouble?.state ?? ""):
            return .starting(progress: trouble?.progress)
        default: return .refused(code: code, serverSays: PlexError.plain(trouble?.message))
        }
    }

    // MARK: Six at once

    private func takeTurn() async throws(PlexError) {
        if Task.isCancelled { throw .canceled }
        if running < Self.atOnce { running += 1; return }
        let id = UUID()
        let got = await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                if Task.isCancelled { turn.resume(returning: false) } else { queue.append((id, turn)) }
            }
        } onCancel: {
            Task { await self.leaveQueue(id) }
        }
        if !got { throw .canceled }
    }

    private func leaveQueue(_ id: UUID) {
        guard let at = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: at).turn.resume(returning: false)
    }

    /// The turn goes straight to the next in line.
    private func giveTurn() {
        if queue.isEmpty { running -= 1 } else { queue.removeFirst().turn.resume(returning: true) }
    }
}

extension PlexRequest {
    /// One page: both paging headers (api.md 3.5). Check what comes back: the server may send another size.
    func page(start: Int, size: Int) -> PlexRequest {
        var page = self
        page.headers.removeAll { $0.0.hasPrefix("X-Plex-Container-") }
        page.headers += [("X-Plex-Container-Start", "\(max(0, start))"), ("X-Plex-Container-Size", "\(max(0, size))")]
        return page
    }
}
