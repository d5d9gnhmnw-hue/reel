import Foundation

/// Signing in through the person's own browser, and the list of servers. The only place that talks to plex.tv. Reel never sees a password.
///
/// The older PIN sign-in (PLAN.md 2.4; api.md 1.4): a code is asked for, the browser opens a page with it, and Reel asks once a second
/// whether the person is done.
actor PlexAccount: PlexAccounting {
    static let plexTV = URL(string: "https://plex.tv")!
    static let clientsPlexTV = URL(string: "https://clients.plex.tv")!
    static let browserPage = "https://app.plex.tv/auth"
    static let longestWait = 15.0 * 60

    private let transport: any PlexTransport
    private let secrets: any PlexSecretStore
    private let tv: URL
    private let clients: URL
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Double) async throws -> Void
    /// The sign-in under way (the last one begun), and as whom Reel asked for its code: the same to the end, whatever the Keychain answers meanwhile.
    private var begun: (pin: Int, at: Date, client: String)?
    private var expired = false
    /// Goes up at sign-out and when somebody has signed in: what was asked before keeps nothing afterward.
    private var generation = 0

    init(transport: any PlexTransport, secrets: any PlexSecretStore, tv: URL = PlexAccount.plexTV, clients: URL = PlexAccount.clientsPlexTV,
         now: @escaping @Sendable () -> Date = { Date() }, sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.transport = transport
        self.secrets = secrets
        self.tv = tv
        self.clients = clients
        self.now = now
        self.sleep = sleep
    }

    func state() async -> PlexSignInState {
        guard let kept = secrets.read() else { return .signedOut }
        return expired || kept.accountToken.isEmpty ? .expired : .signedIn
    }

    // MARK: Signing in

    private struct Pin: Decodable {
        let id: Int
        let code: String?
        let authToken: String?
        private enum Key: String, CodingKey { case id, code, authToken }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            guard let number = box.whole(.id) else { throw PlexError.notUnderstood(what: "sign-in code") }
            id = number
            code = box.words(.code)
            authToken = box.words(.authToken)
        }
    }

    func beginSignIn() async throws(PlexError) -> PlexPin {
        let client = PlexIdentity.clientIdentifier(secrets)
        let pin: Pin = try await ask(tv, "/api/v2/pins", [("strong", "true")], method: "POST", client: client, token: nil)
        guard let code = pin.code, !code.isEmpty, code.count <= 200 else { throw .notUnderstood(what: "sign-in code") }
        begun = (pin.id, now(), client)
        return PlexPin(id: pin.id, code: code, page: Self.page(client: client, code: code))
    }

    /// api.md 1.3: the same page for the older flow. No return address, no port.
    static func page(client: String, code: String) -> URL {
        let pairs = [("clientID", client), ("code", code), ("context[device][product]", PlexIdentity.product)]
        return URL(string: browserPage + "#?" + PlexIdentity.query(pairs))!
    }

    func check(_ pin: PlexPin) async throws(PlexError) -> Bool {
        // Another sign-in began, or ended this one: it is over, and must not replace the other later.
        guard let mine = begun, mine.pin == pin.id else { throw .canceled }
        guard now().timeIntervalSince(mine.at) < Self.longestWait else {
            begun = nil
            throw .signInExpired
        }
        let asked = generation
        let answer: Pin
        do {
            // not in the specification: Plex's guide sends the code along when asking (PLAN.md 2.4, W 6).
            answer = try await ask(tv, "/api/v2/pins/\(pin.id)", [("code", pin.code)], client: mine.client, token: nil)
        } catch .gone {
            throw .signInExpired
        }
        guard let token = answer.authToken, !token.isEmpty else { return false }
        guard asked == generation, begun?.pin == pin.id else { throw .canceled }
        let allowed = secrets.read()?.serverTokens.filter { $0.key.hasPrefix("plain-") } ?? [:]
        secrets.write(PlexSecrets(clientIdentifier: mine.client, accountToken: token, serverTokens: allowed))
        expired = false
        begun = nil
        generation += 1
        return true
    }

    /// The whole way: asks for a code, has the page opened (the closure is the page's; no test opens a browser) and asks once a second until
    /// the person is done, for 15 minutes at most. Canceling the task ends it.
    func signIn(open: @Sendable (URL) async -> Void) async throws(PlexError) {
        let pin = try await beginSignIn()
        let asked = generation
        await open(pin.page)
        let start = now()
        var wait = 1.0
        while now().timeIntervalSince(start) < Self.longestWait {
            do { try await sleep(wait) } catch { throw .canceled }
            guard asked == generation, !Task.isCancelled else { throw .canceled }
            wait = 1
            do {
                if try await check(pin) { return }
            } catch .busy(let after) {
                wait = max(1, min(60, after ?? 5))
            } catch .noNetwork {
                continue   // the person may still be signing in; the next second may have a network again
            }
        }
        throw .signInExpired
    }

    // MARK: Servers

    /// not documented: the list and its names are python-plexapi's (api.md 2.1); the fields of a connection are the specification's. No answer of plex.tv
    /// has been seen in this form, so only what Reel cannot do without is asked for: who it is, its token, and each connection's whole address.
    private struct Resource: Decodable {
        struct Connection: Decodable {
            let made: PlexConnection
            private enum Key: String, CodingKey { case address, port, uri, local, relay }
            init(from decoder: any Decoder) throws {
                let box = try decoder.container(keyedBy: Key.self)
                guard let made = PlexAccount.connection(box.words(.uri), address: box.words(.address), port: box.whole(.port), isHome: box.yes(.local), isRelay: box.yes(.relay)) else {
                    throw PlexError.notUnderstood(what: "connection")
                }
                self.made = made
            }
        }
        let name: String?
        let clientIdentifier: String
        let provides: String?
        let accessToken: String?
        let owned: Bool?
        let connections: PlexList<Connection>?

        private enum Key: String, CodingKey { case name, clientIdentifier, provides, accessToken, owned, connections }
        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            guard let id = box.words(.clientIdentifier), !id.isEmpty else { throw PlexError.notUnderstood(what: "server") }
            clientIdentifier = id
            name = box.words(.name)
            provides = box.words(.provides)
            accessToken = box.words(.accessToken)
            owned = box.yes(.owned)
            connections = try? box.decodeIfPresent(PlexList<Connection>.self, forKey: .connections)
        }

        /// One that does not say what it is, and has a token of its own, may be a server: it is asked who it is before anything else.
        var isServer: Bool { provides.map { $0.lowercased().split { ", ".contains($0) }.contains("server") } ?? !(accessToken ?? "").isEmpty }
    }

    func servers() async throws(PlexError) -> [PlexServerInfo] {
        try await resources().map(\.server)
    }

    /// A server's own token anew, after it refused the one Reel had.
    func freshServerToken(for server: PlexServerKey) async throws(PlexError) -> String {
        guard let found = try await resources().first(where: { $0.server.id == server }) else { throw .refused(code: 401, serverSays: nil) }
        return found.token
    }

    private func resources() async throws(PlexError) -> [(server: PlexServerInfo, token: String)] {
        guard let token = secrets.read()?.accountToken, !token.isEmpty else { throw expired || secrets.read() != nil ? .signInExpired : .notSignedIn }
        let asked = generation
        let list: PlexList<Resource>
        do {
            list = try await ask(clients, "/api/v2/resources", [("includeHttps", "1"), ("includeRelay", "1"), ("includeIPv6", "1")], token: token)
        } catch .refused(let code, let says) where code == 401 {
            if await verify() == .expired { throw .signInExpired }
            throw .refused(code: code, serverSays: says)
        }
        guard asked == generation else { throw .canceled }
        var found: [(server: PlexServerInfo, token: String)] = []
        var places: [PlexServerKey: Int] = [:]
        var withoutToken = 0
        for one in list.items where one.isServer {
            guard let token = one.accessToken, !token.isEmpty else { withoutToken += 1; continue }
            let connections = (one.connections?.items ?? []).prefix(32).map(\.made)
            let server = PlexServerInfo(id: PlexServerKey(machineIdentifier: one.clientIdentifier), name: PlexError.plain(one.name.map { String($0.prefix(100)) }) ?? "Server",
                                        isOwned: one.owned ?? false, connections: Array(connections))
            // Tokens are kept by identifier: two entries with the same one would share a token, and one machine would get the other's.
            // The person's own is the one that counts, else the first.
            if let place = places[server.id] {
                if server.isOwned, !found[place].server.isOwned { found[place] = (server, token) }
            } else {
                places[server.id] = found.count
                found.append((server, token))
            }
        }
        secrets.change { kept in
            let allowed = kept.serverTokens.filter { $0.key.hasPrefix("plain-") }
            kept.serverTokens = allowed
            for one in found { kept.serverTokens[one.server.id.raw] = one.token }
        }
        PlexTrace.shared.note(.servers, "\(list.items.count + list.leftOut) entries, \(found.count) servers"
                              + (list.leftOut > 0 ? ", \(list.leftOut) not readable" : "") + (withoutToken > 0 ? ", \(withoutToken) without a token" : ""))
        return found
    }

    /// The whole address is enough. What is not said beside it, or not in a way Reel can read, follows from it: the number and the port that stand in it,
    /// "at home" for a private number, and "no relay". (What is said and cannot be, a port 0 for example, makes it a bad one.)
    fileprivate static func connection(_ text: String?, address: String?, port: Int?, isHome: Bool?, isRelay: Bool?) -> PlexConnection? {
        guard let text, let uri = URL(string: text.trimmingCharacters(in: .whitespaces)), let scheme = uri.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = uri.host(), !host.isEmpty, uri.user() == nil, uri.password() == nil else { return nil }
        let port = port ?? uri.port ?? (scheme == "https" ? 443 : 80)
        let address = address.flatMap { $0.isEmpty ? nil : $0 } ?? PlexAddress.number(in: host) ?? host
        guard (1...65_535).contains(port), address.count <= 100 else { return nil }
        let reach: PlexConnection.Reach = isRelay ?? false ? .relay : isHome ?? PlexAddress.isPrivate(address) ? .home : .away
        return PlexConnection(uri: uri, address: address, port: port, reach: reach, isEncrypted: scheme == "https")
    }

    /// The person allowed this server to be reached without encryption (asked once for each server).
    func allowUnencrypted(_ server: PlexServerKey) async {
        secrets.change { $0.serverTokens[PlexSecrets.unencryptedEntry(server)] = "yes" }
    }

    // MARK: Whether the sign-in still holds, and signing out

    private struct Nobody: Decodable { init(from decoder: any Decoder) {} }

    /// Only a real 401 from the account signs somebody out; anything else proves nothing (api.md 1.4).
    @discardableResult
    func verify() async -> PlexSignInState {
        guard let token = secrets.read()?.accountToken, !token.isEmpty else { return await state() }
        let asked = generation
        do {
            let _: Nobody = try await ask(tv, "/api/v2/user", [], token: token)
            if asked == generation { expired = false }
        } catch .refused(401, _) {
            if asked == generation {
                expired = true
                // The settings and the identifier are kept; the tokens are of no use any more.
                secrets.change { kept in
                    kept.accountToken = ""
                    kept.serverTokens = kept.serverTokens.filter { $0.key.hasPrefix("plain-") }
                }
            }
        } catch {}
        return await state()
    }

    func signOut() async {
        let kept = secrets.read()
        generation += 1
        begun = nil
        expired = false
        secrets.removeAll()
        PlexTrust.forget()
        guard let kept, !kept.accountToken.isEmpty else { return }
        // not documented: only python-plexapi shows it (api.md 1.5). What it answers changes nothing.
        var request = PlexIdentity.request(tv.appendingPathComponent("api/v2/users/signout"), method: "DELETE", client: kept.clientIdentifier, token: kept.accountToken)
        request.timeoutInterval = 10
        _ = try? await transport.data(for: request, maxBytes: 64 << 10, seconds: 10)
    }

    // MARK: Asking

    /// `client`: only while somebody signs in; what is kept otherwise.
    private func ask<Answer: Decodable>(_ base: URL, _ path: String, _ query: [(String, String)], method: String = "GET", client: String? = nil, token: String?) async throws(PlexError) -> Answer {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.path = path
        if !query.isEmpty { parts.percentEncodedQuery = PlexIdentity.query(query) }
        let request = PlexIdentity.request(parts.url!, method: method, client: client ?? PlexIdentity.clientIdentifier(secrets), token: token)
        let step = PlexTrace.Step(path: path)
        PlexTrace.shared.forgetCodes()
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request, maxBytes: 4 << 20, seconds: 15)
        } catch {
            let failure = PlexNetFailure.from(error)
            PlexTrace.shared.note(step, failure)
            switch failure {
            case .noNetwork: throw .noNetwork
            case .canceled: throw .canceled
            case .tooLarge: throw .tooLarge
            case .certificate: throw .certificateRefused
            default: throw .busy(retryAfter: nil)
            }
        }
        PlexTrace.shared.note(step, "status \(response.statusCode)")
        switch response.statusCode {
        case 200...299:
            do {
                return try PlexJSON.decode(Answer.self, from: data)
            } catch {
                PlexTrace.shared.note(step, "status \(response.statusCode), an answer Reel cannot read (\(data.count) bytes)")
                throw error
            }
        case 404: throw .gone
        case 429, 500...599: throw .busy(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        // 498 and 422 belong to the newer sign-in: told to wait, and nobody is signed out.
        case 422, 498: throw .busy(retryAfter: nil)
        default: throw .refused(code: response.statusCode, serverSays: nil)
        }
    }
}
