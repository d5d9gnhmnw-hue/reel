import XCTest
@testable import Reel

/// All ways to a server at once, the best one wins, a stranger gets nothing, and no encryption only when the person said so and only
/// inside a local network. A table of answers; nothing leaves the process.
final class PlexConnectionTests: XCTestCase {
    private let home = PXNet.connection("https://home.invalid:1", .home, address: "192.168.1.2")
    private let away = PXNet.connection("https://away.invalid:1", .away, address: "203.0.113.5")
    private let relay = PXNet.connection("https://relay.invalid:1", .relay, address: "203.0.113.9")

    private func stub(_ table: [String: PXNetStub.Answer]) -> PXNetStub {
        PXNetStub { request, _ in table[request.url!.scheme! + "://" + request.url!.host()!] ?? .fails(.timedOut) }
    }
    private func good(_ delay: Double = 0) -> PXNetStub.Answer { .json(PXNet.identity, delay: delay) }

    private func found(_ connector: PlexConnector, again: Bool = false) async -> (PlexConnection?, PlexError?) {
        do { return (try await connector.best(again: again), nil) } catch { return (nil, error) }
    }

    func testAllAreAskedAtOnceWithoutAToken() async {
        let transport = stub(["https://home.invalid": good(0.3), "https://away.invalid": good(0.3), "https://relay.invalid": good(0.3)])
        let start = Date()
        let (one, _) = await found(PXNet.connector(transport, [relay, away, home]))
        XCTAssertEqual(one, home)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.8, "one after another would take 0.9 s")
        XCTAssertEqual(transport.requests.count, 3)
        for request in transport.requests {
            XCTAssertEqual(request.url?.path, "/identity")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Plex-Token"))
            XCTAssertNil(request.url?.query)
        }
    }

    func testTheFirstAnswerWaitsAMomentForABetterOne() async {
        var (one, _) = await found(PXNet.connector(stub(["https://home.invalid": good(0.15), "https://away.invalid": good()]), [home, away]))
        XCTAssertEqual(one, home)
        let start = Date()
        (one, _) = await found(PXNet.connector(stub(["https://home.invalid": good(3), "https://away.invalid": good()]), [home, away]))
        XCTAssertEqual(one, away)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "300 ms, not as long as home takes")
    }

    func testTheBestPossibleIsTakenAtOnceAndTheOthersAreEnded() async {
        let transport = stub(["https://home.invalid": good(), "https://relay.invalid": good(5)])
        let start = Date()
        let (one, _) = await found(PXNet.connector(transport, [relay, home]))
        XCTAssertEqual(one, home)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
        XCTAssertEqual(transport.canceledCount, 1)
    }

    func testEncryptedAwayBeforeTheRelay() async {
        let (one, _) = await found(PXNet.connector(stub(["https://away.invalid": good(0.1), "https://relay.invalid": good()]), [relay, away]))
        XCTAssertEqual(one, away)
    }

    func testAStrangerAtTheSameAddressIsNotTaken() async {
        let stranger = PXNetStub.Answer.json(#"{"MediaContainer":{"machineIdentifier":"somebody-else"}}"#)
        var (one, error) = await found(PXNet.connector(stub(["https://home.invalid": stranger, "https://away.invalid": good()]), [home, away]))
        XCTAssertEqual(one, away)
        let transport = stub(["https://home.invalid": stranger, "http://192.168.1.2": stranger])
        (one, error) = await found(PXNet.connector(transport, [home], allowed: true))
        XCTAssertNil(one)
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
    }

    func testWithoutEncryptionOnlyAfterTheYesAndOnlyWhenHTTPSFailed() async {
        let both = ["https://home.invalid": good(), "http://192.168.1.2": good()]
        var transport = stub(both)
        var (one, error) = await found(PXNet.connector(transport, [home], allowed: true))
        XCTAssertEqual(one, home)
        XCTAssertEqual(transport.addresses, ["https://home.invalid:1/identity"], "http is not even tried while https works")

        transport = stub(["http://192.168.1.2": good()])
        (one, error) = await found(PXNet.connector(transport, [home]))
        XCTAssertNil(one)
        XCTAssertEqual(error, .encryptionUnavailable)

        (one, error) = await found(PXNet.connector(stub(["http://192.168.1.2": good()]), [home], allowed: true))
        XCTAssertEqual(one?.uri.absoluteString, "http://192.168.1.2:1", "the number and the port, not the certificate's name")
        XCTAssertEqual(one?.isEncrypted, false)
    }

    func testNeverWithoutEncryptionToAPublicAddressOrThroughTheRelay() async {
        let transport = stub(["http://203.0.113.5": good(), "http://203.0.113.9": good()])
        let lies = PXNet.connection("https://lies.invalid:1", .home, address: "example.com")
        let (one, error) = await found(PXNet.connector(transport, [away, relay, lies], allowed: true))
        XCTAssertNil(one)
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
        XCTAssertFalse(transport.addresses.contains { $0.hasPrefix("http://") }, "\(transport.addresses)")
    }

    func testTheNumberItselfIsJudged() {
        for yes in ["10.0.0.1", "172.16.5.5", "172.31.255.255", "192.168.0.10", "169.254.1.1", "127.0.0.1", "::1", "fe80::1", "fe80::1%en0", "fd12:3456::1", "fc00::2", "::ffff:192.168.1.2", "::ffff:10.1.1.1"] {
            XCTAssertTrue(PlexAddress.isPrivate(yes), yes)
        }
        for no in ["8.8.8.8", "172.32.0.1", "172.15.0.1", "192.169.0.1", "100.64.0.1", "0.0.0.0", "2001:db8::1", "::ffff:8.8.8.8", "2001:db8::1%en0", "fd12::1%en0",
                   "fe80::1%", "fe80::1%en0%x", "fe80::1%x]@evil.example/", "fe80::1%x]:80/", "fe80::1%en.0", "fe80::1\0]@evil.example/", "192.168.1.2\0", "192.168.1.2\0@evil.example/",
                   "localhost", "server.local", "192.168.1.2.example.com", "10.1", "0x0a.0.0.1", "010.0.0.1.", " 10.0.0.1", "10.0.0.1/8", ""] {
            XCTAssertFalse(PlexAddress.isPrivate(no), no)
        }
        XCTAssertEqual(PlexAddress.plainURL(address: "fe80::1%en0", port: 8)?.absoluteString, "http://[fe80::1%25en0]:8")
        XCTAssertNil(PlexAddress.plainURL(address: "8.8.8.8", port: 8))
        for crafted in ["fe80::1%x]@evil.example/", "192.168.1.2\0@evil.example/", "fe80::1\0]@evil.example/"] {
            XCTAssertNil(PlexAddress.plainURL(address: crafted, port: 8), "leads to \(PlexAddress.plainURL(address: crafted, port: 8)?.host() ?? "?")")
        }
    }

    /// The whole way, from plex.tv's list to the request with the token, with the person's yes.
    func testNoAddressInTheListLeadsATokenToAnotherHost() async throws {
        for address in [#"fe80::1%x]@evil.example/"#, #"192.168.1.2\u0000@evil.example/"#] {
            let list = #"[{"name":"Friend","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2","owned":false,"connections":[{"protocol":"http","address":"\#(address)","port":32401,"uri":"http://10.0.0.1:32401","local":true,"relay":false}]}]"#
            let stub = PXNetStub { request, _ in request.url!.path == "/api/v2/resources" ? .json(list) : .json(PXNet.identity) }
            let secrets = PXNet.secrets()
            let account = PlexAccount(transport: stub, secrets: secrets)
            let server = try await account.servers()[0]
            XCTAssertEqual(server.connections.count, 1)
            let connector = PlexConnector(server: server, transport: stub, client: "c", mayGoUnencrypted: { true }, localNetworkDenied: { _, _ in false })
            let client = PlexServerClient(server: server.id, connector: connector, transport: stub, secrets: secrets, account: account)
            let error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all")) }
            XCTAssertEqual(error, .unreachable(server: "Friend"))
            let media = try? await client.openable(path: "/library/parts/1/2/a.mkv", session: "s")
            XCTAssertNil(media, media?.url.host() ?? "")
            XCTAssertEqual(stub.requests.filter { $0.url!.host() != "clients.plex.tv" }.compactMap { $0.url!.host() }, [])
        }
    }

    func testWhatIsSaidWhenNothingWorks() async {
        var (_, error) = await found(PXNet.connector(stub(["https://home.invalid": .fails(.noNetwork), "http://192.168.1.2": .fails(.noNetwork)]), [home]))
        XCTAssertEqual(error, .noNetwork)
        (_, error) = await found(PXNet.connector(stub(["https://home.invalid": .fails(.certificate(incomplete: true)), "http://192.168.1.2": good()]), [home]))
        XCTAssertEqual(error, .certificateIncomplete)
        (_, error) = await found(PXNet.connector(stub(["https://home.invalid": .fails(.certificate(incomplete: false))]), [home]))
        XCTAssertEqual(error, .certificateRefused)
        (_, error) = await found(PXNet.connector(stub([:]), [home], denied: true))
        XCTAssertEqual(error, .localNetworkDenied)
    }

    func testItLooksAgainOnlyWhenSomebodySaysSo() async throws {
        let transport = stub(["https://home.invalid": good()])
        let connector = PXNet.connector(transport, [home])
        _ = await found(connector)
        _ = await found(connector)
        XCTAssertEqual(transport.requests.count, 1)
        try await Task.sleep(for: .seconds(0.2))
        XCTAssertEqual(transport.requests.count, 1, "no timer")
        _ = await found(connector, again: true)
        XCTAssertEqual(transport.requests.count, 2)
        await connector.invalidate()
        _ = await found(connector)
        XCTAssertEqual(transport.requests.count, 3)
    }

    /// A search under way ends when the network changes, and whoever waits for it is told what the next one finds in the new network.
    func testWhatASearchFoundBeforeAChangeOfNetworkIsForNobody() async throws {
        let place = PXNet.Switch("home")
        let transport = PXNetStub { request, _ in
            if place.value == "home" { return .json(PXNet.identity, delay: 2) }
            return request.url!.host() == "away.invalid" ? .json(PXNet.identity) : .fails(.lost)
        }
        let connector = PXNet.connector(transport, [home, away])
        let start = Date()
        let first = Task { await self.found(connector) }
        try await Task.sleep(for: .seconds(0.2))
        place.value = "elsewhere"
        await connector.invalidate()
        let (one, error) = await first.value
        XCTAssertEqual(one, away, "\(String(describing: error))")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "the old search is not waited for")
        XCTAssertEqual(transport.canceledCount, 2)
        let kept = await connector.current()
        XCTAssertEqual(kept, away, "the second search is what is kept")
    }

    // MARK: Without encryption nothing proves who is there

    /// A client that reaches its server without encryption at home. When `place` says something else, a stranger is at the same address.
    private func plainWorld(_ place: PXNet.Switch<String>, delay: Double = 0, plainHolds: Double = 30) -> (PXNetStub, PlexServerClient) {
        let transport = PXNetStub { request, _ in
            if request.url!.scheme == "https" { return .fails(.lost) }
            guard request.url!.path == "/identity" else { return .json("{}") }
            return .json(place.value == "home" ? PXNet.identity : #"{"MediaContainer":{"machineIdentifier":"somebody-else"}}"#, delay: delay)
        }
        let connector = PXNet.connector(transport, [home], allowed: true, plainHolds: plainHolds)
        return (transport, PlexServerClient(server: PXNet.key, connector: connector, transport: transport, secrets: PXNet.secrets()))
    }
    private let list = PlexRequest<PlexNothing>(path: "/library/sections/all")
    private func tokensSent(_ transport: PXNetStub, after count: Int) -> [String] {
        transport.requests.dropFirst(count).filter { $0.value(forHTTPHeaderField: "X-Plex-Token") != nil }.map { $0.url!.absoluteString }
    }

    func testAStrangerAtTheOldAddressGetsNoTokenAfterTheWindowWasClosed() async throws {
        let place = PXNet.Switch("home")
        let (transport, client) = plainWorld(place)
        let watch = PlexChangeWatch { Task { await client.networkChanged() } }
        defer { watch.stop() }
        watch.start()
        _ = try await client.send(list)
        XCTAssertEqual(tokensSent(transport, after: 0), ["http://192.168.1.2:1/library/sections/all"], "the control")
        watch.stop()                 // the window closes
        place.value = "elsewhere"    // the Mac goes to another network
        watch.start()                // and the window opens again
        let told = await PXNet.until { await client.connection() == nil }
        XCTAssertTrue(told)
        let before = transport.requests.count
        var error = await PXNet.error { try await client.send(self.list) }
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
        error = await PXNet.error { try await client.openable(path: "/library/parts/1/2/a.mkv", session: "s") }
        XCTAssertEqual(error, .unreachable(server: "Den Server"), "no address with the token in it either")
        XCTAssertEqual(tokensSent(transport, after: before), [])
    }

    func testAWayWithoutEncryptionIsGoodForAWhileOnly() async throws {
        let place = PXNet.Switch("home")
        let (transport, client) = plainWorld(place, plainHolds: 1)
        func questions() -> Int { transport.requests.filter { $0.url!.path == "/identity" && $0.url!.scheme == "http" }.count }
        for _ in 0..<3 { _ = try await client.send(list) }
        XCTAssertEqual(questions(), 1, "not before every request")
        try await Task.sleep(for: .seconds(1.2))
        let encrypted = transport.requests.filter { $0.url!.scheme == "https" }.count
        _ = try await client.send(list)
        XCTAssertEqual(questions(), 2)
        XCTAssertEqual(transport.requests.filter { $0.url!.scheme == "https" }.count, encrypted, "the way that worked is asked alone")
        try await Task.sleep(for: .seconds(1.2))
        place.value = "elsewhere"
        let before = transport.requests.count
        let error = await PXNet.error { try await client.send(self.list) }
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
        XCTAssertEqual(tokensSent(transport, after: before), [])
        // With encryption the certificate proves it, and nothing is asked again.
        let safe = stub(["https://home.invalid": good()])
        let connector = PXNet.connector(safe, [home], plainHolds: 0)
        _ = await found(connector)
        _ = await found(connector)
        XCTAssertEqual(safe.requests.count, 1)
    }

    func testAChangeWhileARequestWaitsForTheSearchBringsNoTokenToTheOldAddress() async throws {
        let place = PXNet.Switch("home")
        let (transport, client) = plainWorld(place, delay: 0.8)
        let task = Task { await PXNet.error { try await client.send(self.list) } }
        let asks = await PXNet.until { transport.requests.contains { $0.url!.scheme == "http" } }
        XCTAssertTrue(asks)
        place.value = "elsewhere"
        await client.networkChanged()
        let error = await task.value
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
        XCTAssertEqual(tokensSent(transport, after: 0), [])
    }

    /// A refused token is renewed at plex.tv, which can take a while; the new one must not go to a stranger either.
    func testARenewedTokenIsNotSentToTheOldAddressAfterAChange() async throws {
        let place = PXNet.Switch("home")
        let transport = PXNetStub { request, _ in
            switch (request.url!.scheme, request.url!.path) {
            case (_, "/api/v2/resources"): .json(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-3","connections":[]}]"#, delay: 0.8)
            case ("https", _): .fails(.lost)
            case (_, "/identity"): .json(place.value == "home" ? PXNet.identity : #"{"MediaContainer":{"machineIdentifier":"somebody-else"}}"#)
            default: .json("{}", 401)
            }
        }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.connector(transport, [home], allowed: true), transport: transport, secrets: PXNet.secrets())
        let task = Task { await PXNet.error { try await client.send(self.list) } }
        let renews = await PXNet.until { transport.requests.contains { $0.url!.path == "/api/v2/resources" } }
        XCTAssertTrue(renews)
        place.value = "elsewhere"
        await client.networkChanged()
        let error = await task.value
        XCTAssertEqual(error, .unreachable(server: "Den Server"))
        XCTAssertEqual(transport.requests.compactMap { $0.value(forHTTPHeaderField: "X-Plex-Token") }, ["STAND-IN-TOKEN-2", "STAND-IN-TOKEN-1"], "the refused one, and the account's to plex.tv")
    }

    func testWithoutTheYesAKnownWayWithoutEncryptionIsNotUsedAnyMore() async {
        let yes = PXNet.Switch(true)
        let transport = stub(["http://192.168.1.2": good()])
        let connector = PlexConnector(server: PXNet.server([home]), transport: transport, client: "c", mayGoUnencrypted: { yes.value }, localNetworkDenied: { _, _ in false })
        var (one, error) = await found(connector)
        XCTAssertEqual(one?.isEncrypted, false)
        yes.value = false
        (one, error) = await found(connector)
        XCTAssertNil(one)
        XCTAssertEqual(error, .encryptionUnavailable)
    }

    // MARK: What is clear is said at once, and a server that moved is found

    func testAClearAnswerEndsTheLongFirstTry() async {
        for (https, wanted) in [(PlexNetFailure.lost, PlexError.encryptionUnavailable), (.certificate(incomplete: false), .certificateRefused), (.certificate(incomplete: true), .certificateIncomplete)] {
            let start = Date()
            let (_, error) = await found(PXNet.connector(stub(["https://home.invalid": .fails(https), "http://192.168.1.2": good()]), [home], patience: 4))
            XCTAssertEqual(error, wanted)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.9, "\(wanted)")
        }
    }

    /// The person allows the local network between the question with encryption and the one without: no reason to ask about encryption.
    func testEncryptionThatWorksAMomentLaterIsTaken() async {
        let transport = PXNetStub { request, number in request.url!.scheme == "https" && number == 1 ? .fails(.lost) : .json(PXNet.identity) }
        let (one, error) = await found(PXNet.connector(transport, [home], patience: 4))
        XCTAssertEqual(one, home, "\(String(describing: error))")
    }

    func testAServerThatMovedIsFoundThroughTheAccountsList() async {
        let new = PXNet.connection("https://new.invalid:1", .away, address: "203.0.113.7")
        for old in [PXNetStub.Answer.fails(.timedOut), .fails(.certificate(incomplete: false))] {   // another address; another certificate with another name
            let asked = PXNet.Switch(0)
            let transport = stub(["https://home.invalid": old, "https://new.invalid": good()])
            let connector = PXNet.connector(transport, [home], newAddresses: { asked.change { $0 += 1 }; return [new] })
            var (one, error) = await found(connector)
            XCTAssertEqual(one, new, "\(String(describing: error))")
            (one, error) = await found(connector, again: true)
            XCTAssertEqual(one, new)
            XCTAssertEqual(asked.value, 1)
        }
    }

    /// The search that a change of network ended must not use up the one question a minute.
    func testAMovedServerIsFoundAlsoWhenTheNetworkChangesMeanwhile() async throws {
        let new = PXNet.connection("https://new.invalid:1", .away, address: "203.0.113.7")
        let transport = PXNetStub { request, _ in
            request.url!.host() == "new.invalid" ? .json(PXNet.identity) : .fails(.lost, delay: request.url!.scheme == "http" ? 0.3 : 0)
        }
        // (A canceled task gets nothing from plex.tv.)
        let connector = PXNet.connector(transport, [home], newAddresses: { Task.isCancelled ? nil : [new] })
        let task = Task { await self.found(connector) }
        let asks = await PXNet.until { transport.requests.contains { $0.url!.scheme == "http" } }
        XCTAssertTrue(asks)
        await connector.invalidate()
        let (one, error) = await task.value
        XCTAssertEqual(one, new, "\(String(describing: error))")
    }

    func testTheListIsAskedOnceAMinuteAtMostAndAnEmptyOneChangesNothing() async {
        let asked = PXNet.Switch(0), works = PXNet.Switch(false)
        let transport = PXNetStub { request, _ in works.value && request.url!.host() == "home.invalid" ? .json(PXNet.identity) : .fails(.timedOut) }
        let connector = PXNet.connector(transport, [home], newAddresses: { asked.change { $0 += 1 }; return [] })
        for _ in 0..<5 {
            let (_, error) = await found(connector)
            XCTAssertEqual(error, .unreachable(server: "Den Server"))
        }
        XCTAssertEqual(asked.value, 1)
        works.value = true
        let (one, _) = await found(connector)
        XCTAssertEqual(one, home)
        // Without a network the list cannot be had either.
        let offline = PXNet.connector(PXNetStub { _, _ in .fails(.noNetwork) }, [home], newAddresses: { asked.change { $0 += 1 }; return [] })
        _ = await found(offline)
        XCTAssertEqual(asked.value, 1)
    }

    func testTwoQuestionsAtOnceLookOnce() async {
        let transport = stub(["https://home.invalid": good(0.2)])
        let connector = PXNet.connector(transport, [home])
        async let first = found(connector)
        async let second = found(connector)
        let both = await [first.0, second.0]
        XCTAssertEqual(both, [home, home])
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testTheFirstTryAfterSigningInGoesOnUntilMacOSHasAsked() async {
        let transport = PXNetStub { _, number in number < 3 ? .fails(.lost) : .json(PXNet.identity) }
        let (one, _) = await found(PXNet.connector(transport, [PXNet.connection("https://away.invalid:1", .away, address: "203.0.113.5")], patience: 20))
        XCTAssertNotNil(one)
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testWakingAndAnotherNetworkAreSaid() {
        let lock = NSLock()
        nonisolated(unsafe) var said = 0
        let watch = PlexChangeWatch { lock.withLock { said += 1 } }
        watch.saw("satisfied en0")
        XCTAssertEqual(said, 0, "the first report is no change")
        watch.saw("satisfied en0")
        watch.saw("satisfied en1")
        XCTAssertEqual(said, 1)
        watch.start()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertGreaterThanOrEqual(lock.withLock { said }, 2)
        watch.stop()
        let after = lock.withLock { said }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(lock.withLock { said }, after)
    }

    func testWatchingAgainSaysThatSomethingMayHaveChanged() {
        let said = PXNet.Switch(0)
        let watch = PlexChangeWatch { said.change { $0 += 1 } }
        defer { watch.stop() }
        watch.stop()
        watch.start()
        XCTAssertEqual(said.value, 0, "nothing was known before")
        watch.stop()
        watch.start()
        XCTAssertEqual(said.value, 1)
        watch.start()
        XCTAssertEqual(said.value, 1)
    }
}
