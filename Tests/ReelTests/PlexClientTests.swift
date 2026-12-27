import XCTest
@testable import Reel

/// What goes to a server is what the documentation names; six at once; canceled ones end; a refused token is renewed once. The stand-in
/// and tables of answers only.
final class PlexClientTests: XCTestCase {
    private var standIn: PlexStandIn?
    private let transport = PlexURLTransport()

    override func tearDown() { transport.close(); standIn?.stop(); standIn = nil }

    private struct Page: Decodable, Sendable {
        struct Container: Decodable, Sendable { struct One: Decodable, Sendable { let ratingKey: String }; let size: Int; let Metadata: [One]? }
        let MediaContainer: Container
    }

    private func world() async throws -> (PlexStandIn, PlexServerClient, PlexAccount, PlexMemorySecrets) {
        let standIn = try PlexStandIn()
        self.standIn = standIn
        let (client, account, secrets) = try await PXNet.client(standIn, transport: transport)
        return (standIn, client, account, secrets)
    }

    private func libraryPage(_ size: Int = 5) -> PlexRequest<Page> { PlexRequest<Page>(path: "/library/sections/1/all").page(start: 10, size: size) }

    func testARequestIsExactlyAsDocumented() async throws {
        let (standIn, client, _, secrets) = try await world()
        var request = libraryPage()
        request.query = [("sort", "titleSort"), ("title", "a, b & c+d"), ("genre", "1,2")]
        request.headers.append(("X-Plex-Token", "STAND-IN-TOKEN-9"))
        _ = try? await client.send(request)
        let seen = try XCTUnwrap(try standIn.requests().last { $0.role == "server" && $0.path == "/library/sections/1/all" })
        let headers = Dictionary(seen.headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(seen.method, "GET")
        XCTAssertEqual(seen.query, ["sort": "titleSort", "title": "a, b & c+d", "genre": "1,2"])
        XCTAssertEqual(headers["x-plex-token"], standIn.serverToken, "the server's own, in a header, and no request can put another one there")
        XCTAssertNil(seen.query["X-Plex-Token"])
        XCTAssertEqual(headers["accept"], "application/json")
        XCTAssertEqual(headers["x-plex-container-start"], "10")
        XCTAssertEqual(headers["x-plex-container-size"], "5")
        XCTAssertEqual(headers["x-plex-product"], "Reel")
        XCTAssertEqual(headers["x-plex-pms-api-version"], "1.0.0")
        XCTAssertEqual(headers["x-plex-client-identifier"], secrets.read()?.clientIdentifier)
        XCTAssertNil(headers["cookie"])
        XCTAssertEqual(try standIn.counts().accountTokenAtServer, 0)
    }

    func testOnePagingHeaderAloneGetsItsPartner() async throws {
        let stub = PXNetStub { _, _ in .json("{}") }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home)), transport: stub, secrets: PXNet.secrets())
        var request = PlexRequest<PlexNothing>(path: "/library/sections/all")
        request.headers = [("X-Plex-Container-Size", "0")]
        _ = try await client.send(request)
        XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "X-Plex-Container-Start"), "0")
    }

    /// (A table of answers: a real session holds back by itself, six connections to a host, and would hide a client that does not.)
    func testNeverMoreThanSixAtOnce() async throws {
        let stub = PXNetStub { _, _ in .json("{}", delay: 0.15) }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home)), transport: stub, secrets: PXNet.secrets())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { _ = try await client.send(PlexRequest<PlexNothing>(path: "/identity")) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(stub.peak, 6)
        XCTAssertEqual(stub.requests.count, 20)
    }

    func testCanceledOnesEndAlsoThoseThatWaitForTheirTurn() async throws {
        let (standIn, client, _, _) = try await world()
        _ = try await client.send(libraryPage())
        try standIn.fault("slow", ["delay": "5000"])
        let start = Date()
        let tasks = (0..<9).map { _ in Task { await PXNet.error { try await client.send(self.libraryPage()) } } }
        try await Task.sleep(for: .seconds(0.4))
        tasks.forEach { $0.cancel() }
        for task in tasks {
            let error = await task.value
            XCTAssertEqual(error, .canceled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        try standIn.faultsOff()
        _ = try await client.send(libraryPage())   // the turns were all given back
    }

    func testARefusedTokenIsRenewedOnceForAll() async throws {
        let (standIn, client, _, _) = try await world()
        _ = try await client.send(libraryPage())
        try standIn.reset()
        try standIn.fault("revoke")
        try standIn.fault("slow", ["delay": "100"])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { _ = try await client.send(self.libraryPage()) } }
            try await group.waitForAll()
        }
        XCTAssertEqual(try standIn.requests(last: 100).filter { $0.path == "/api/v2/resources" }.count, 1)
    }

    private func refusing(account: Int) -> (PlexServerClient, PXNetStub, PlexMemorySecrets) {
        let secrets = PXNet.secrets()
        let stub = PXNetStub { request, _ in
            switch request.url!.path {
            case "/api/v2/resources":
                .json(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-3","connections":[]}]"#)
            case "/api/v2/user": .json("{}", account)
            default: .json("{}", 401)
            }
        }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home)), transport: stub, secrets: secrets)
        return (client, stub, secrets)
    }

    func testOnlyAfterARealRefusalOfTheAccountIsSomebodySignedOut() async {
        var (client, stub, secrets) = refusing(account: 200)
        var error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/identity")) }
        XCTAssertEqual(error, .refused(code: 401, serverSays: nil))
        XCTAssertEqual(secrets.read()?.accountToken, "STAND-IN-TOKEN-1")
        XCTAssertEqual(stub.requests.filter { $0.url?.path == "/identity" }.count, 2, "one new try, no more")
        (client, stub, secrets) = refusing(account: 401)
        error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/identity")) }
        XCTAssertEqual(error, .signInExpired)
        XCTAssertEqual(secrets.read()?.accountToken, "")
    }

    func testALostConnectionLooksForTheServerOnceAndOnlyAQuestionIsAskedTwice() async {
        let connector = PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home))
        let stub = PXNetStub { _, number in number == 1 ? .fails(.lost) : .json("{}") }
        let client = PlexServerClient(server: PXNet.key, connector: connector, transport: stub, secrets: PXNet.secrets())
        var error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/identity")) }
        XCTAssertNil(error)
        XCTAssertEqual(connector.questions, [false, true])
        let lost = PXNetStub { _, _ in .fails(.lost) }
        let second = PlexServerClient(server: PXNet.key, connector: connector, transport: lost, secrets: PXNet.secrets())
        error = await PXNet.error { try await second.send(PlexRequest<PlexNothing>(method: "PUT", path: "/:/scrobble")) }
        XCTAssertEqual(error, .unreachable(server: ""))
        XCTAssertEqual(lost.requests.count, 1)
    }

    func testWhatTheStatusOfAnAnswerMeans() async {
        func error(_ answer: PXNetStub.Answer) async -> PlexError? {
            let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home)),
                                          transport: PXNetStub { _, _ in answer }, secrets: PXNet.secrets())
            return await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/identity")) }
        }
        var found = await error(.json("{}", 404))
        XCTAssertEqual(found, .gone)
        found = await error(.json(#"{"Response":{"state":"databaseMigration","progress":40}}"#, 503))
        XCTAssertEqual(found, .starting(progress: 40))
        found = await error(.json("{}", 503))
        XCTAssertEqual(found, .refused(code: 503, serverSays: nil))
        found = await error(.json(#"{"errors":[{"message":"Not enough\nbandwidth"}]}"#, 509))
        XCTAssertEqual(found, .refused(code: 509, serverSays: "Not enough bandwidth"))
        found = await error(.json("{}", 429, headers: ["Retry-After": "3"]))
        XCTAssertEqual(found, .busy(retryAfter: 3))
    }

    // MARK: Signing out in the middle

    private func client(_ stub: any PlexTransport, _ secrets: PlexMemorySecrets, _ connector: any PlexConnecting = PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home))) -> (PlexServerClient, PlexAccount) {
        let account = PlexAccount(transport: PXNetStub { _, _ in .json("{}") }, secrets: secrets)
        return (PlexServerClient(server: PXNet.key, connector: connector, transport: stub, secrets: secrets, account: account), account)
    }

    func testNoTokenGoesOutAfterSigningOutWhileTheServerIsLookedFor() async throws {
        let stub = PXNetStub { request, _ in
            switch request.url!.path {
            case "/identity": .json(PXNet.identity, delay: 0.6)
            case "/lost": .fails(.lost)
            default: .json("{}")
            }
        }
        let (client, account) = client(stub, PXNet.secrets(), PXNet.connector(stub, [PXNet.connection("https://home.invalid:1", .home)]))
        _ = try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/1"))
        let task = Task { await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/lost")) } }
        let looks = await PXNet.until { stub.requests.filter { $0.url!.path == "/identity" }.count == 2 }
        XCTAssertTrue(looks)
        await account.signOut()
        let before = stub.requests.count
        let error = await task.value
        XCTAssertEqual(error, .notSignedIn)
        XCTAssertEqual(stub.requests.dropFirst(before).map { $0.url!.path }, [])
    }

    func testSignedOutNothingIsAskedAtAll() async {
        let stub = PXNetStub { _, _ in .json(PXNet.identity) }
        let (client, _) = client(stub, PlexMemorySecrets(), PXNet.connector(stub, [PXNet.connection("https://home.invalid:1", .home)]))
        var error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all")) }
        XCTAssertEqual(error, .notSignedIn)
        error = await PXNet.error { try await client.openable(path: "/library/parts/1/2/a.mkv", session: "s") }
        XCTAssertEqual(error, .notSignedIn)
        XCTAssertEqual(stub.addresses, [])
    }

    /// A transport that judges as a test wants it, and writes the file as the real one does.
    private final class Judge: PlexChainJudging, @unchecked Sendable {
        let verdict: PlexTrust.Verdict, delay: Double
        init(_ verdict: PlexTrust.Verdict, delay: Double = 0) { self.verdict = verdict; self.delay = delay }
        func data(for request: URLRequest, maxBytes: Int, seconds: Double) async throws -> (Data, HTTPURLResponse) {
            (Data(PXNet.identity.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        func judgment(for request: URLRequest, seconds: Double) async throws -> PlexJudgment? {
            try await Task.sleep(for: .seconds(delay))
            return PlexJudgment(verdict: verdict, certificateFile: try PlexTrust.remember(chain: [Data([1, 2, 3])], host: request.url!.host()!))
        }
    }

    func testSigningOutWhileATitleOpensLeavesNoFile() async throws {
        PlexTrust.forget()
        let (client, account) = client(Judge(.good, delay: 0.6), PXNet.secrets())
        let task = Task { await PXNet.error { try await client.openable(path: "/library/parts/1/2/a.mkv", session: "s") } }
        try await Task.sleep(for: .seconds(0.1))
        await account.signOut()
        let error = await task.value
        XCTAssertEqual(error, .notSignedIn)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: PlexTrust.folder.path)) ?? [], [])
    }

    /// The system player makes its own judgment and may not find the link: then the title goes through Reel's own.
    func testATitleWhoseServerNeededHelpGoesThroughReelsOwnPlayer() async throws {
        defer { PlexTrust.forget() }
        for (verdict, own) in [(PlexTrust.Verdict.good, false), (.incomplete, true)] {
            let (client, _) = client(Judge(verdict), PXNet.secrets())
            let media = try await client.openable(path: "/library/parts/1/2/a.mp4", session: "s")
            XCTAssertEqual(media.needsExtendedEngine, own, "\(verdict)")
            XCTAssertNotNil(media.certificateFile)
        }
    }

    // MARK: plex.tv is left alone

    func testAServerThatRefusesEverythingBringsPlexTVNoQuestionForEachPicture() async {
        let secrets = PXNet.secrets()
        let stub = PXNetStub { request, _ in
            switch request.url!.path {
            case "/api/v2/resources": .json(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2","connections":[]}]"#)
            case "/api/v2/user": .json("{}")
            default: request.value(forHTTPHeaderField: "X-Plex-Token") == "STAND-IN-TOKEN-4" ? .json("{}") : .json("{}", 401)
            }
        }
        let client = PlexServerClient(server: PXNet.key, connector: PXNet.Fixed(PXNet.connection("https://home.invalid:1", .home)), transport: stub, secrets: secrets)
        for _ in 0..<30 {
            let error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/photo")) }
            XCTAssertEqual(error, .refused(code: 401, serverSays: nil))
        }
        XCTAssertEqual(stub.requests.filter { $0.url!.host()!.hasSuffix("plex.tv") }.map { $0.url!.path }, ["/api/v2/resources", "/api/v2/user"])
        // Another token is another matter, at once.
        secrets.change { $0.serverTokens[PXNet.key.raw] = "STAND-IN-TOKEN-4" }
        let error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/photo")) }
        XCTAssertNil(error)
    }

    /// An order (mark as watched) is never sent twice, but the next request looks for the server again.
    func testAfterALostOrderTheServerIsLookedForAgain() async throws {
        let stub = PXNetStub { request, _ in
            request.url!.path == "/identity" ? .json(PXNet.identity) : request.httpMethod == "PUT" ? .fails(.lost) : .json("{}")
        }
        let (client, _) = client(stub, PXNet.secrets(), PXNet.connector(stub, [PXNet.connection("https://home.invalid:1", .home)]))
        let error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(method: "PUT", path: "/:/scrobble")) }
        XCTAssertEqual(error, .unreachable(server: ""))
        let known = await client.connection()
        XCTAssertNil(known)
        _ = try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all"))
        XCTAssertEqual(stub.requests.map { $0.url!.path }, ["/identity", "/:/scrobble", "/identity", "/library/sections/all"])
    }

    // MARK: The app's own client

    private static let athome = PXNet.server([PXNet.connection("https://home.invalid:1", .home, address: "192.168.1.2")])

    func testOnlyThePersonsYesLetsTheAppGoWithoutEncryption() async throws {
        let stub = PXNetStub { request, _ in
            switch (request.url!.scheme, request.url!.path) {
            case ("https", _): .fails(.lost)
            case (_, "/identity"): .json(PXNet.identity)
            default: .json("{}")
            }
        }
        let secrets = PXNet.secrets()
        let account = PlexAccount(transport: stub, secrets: secrets)
        let client = await PlexNet.client(for: Self.athome, transport: stub, secrets: secrets, account: account)
        let request = PlexRequest<PlexNothing>(path: "/library/sections/all")
        var error = await PXNet.error { try await client.send(request) }
        XCTAssertEqual(error, .encryptionUnavailable)
        await account.allowUnencrypted(PlexServerKey(machineIdentifier: "another-machine"))
        error = await PXNet.error { try await client.send(request) }
        XCTAssertEqual(error, .encryptionUnavailable, "a yes is for one server")
        XCTAssertFalse(stub.requests.contains { $0.url!.scheme == "http" && $0.value(forHTTPHeaderField: "X-Plex-Token") != nil })
        await account.allowUnencrypted(PXNet.key)
        _ = try await client.send(request)
        XCTAssertEqual(stub.addresses.last, "http://192.168.1.2:1/library/sections/all")
    }

    func testTheAppsClientFindsAServerThatMoved() async throws {
        let stub = PXNetStub { request, _ in
            switch request.url!.host()! {
            case "clients.plex.tv": .json(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-3","connections":[{"protocol":"https","address":"203.0.113.7","port":1,"uri":"https://new.invalid:1","local":false,"relay":false}]}]"#)
            case "new.invalid": .json(PXNet.identity)
            default: .fails(.timedOut)
            }
        }
        let secrets = PXNet.secrets()
        let client = await PlexNet.client(for: Self.athome, transport: stub, secrets: secrets, account: PlexAccount(transport: stub, secrets: secrets))
        _ = try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all"))
        XCTAssertEqual(stub.addresses.last, "https://new.invalid:1/library/sections/all")
        XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "X-Plex-Token"), "STAND-IN-TOKEN-3")
    }

    /// The Keychain may wait for the person's answer: the window must not wait with it.
    @MainActor func testAClientIsMadeAwayFromTheMainThread() async {
        final class Slow: PlexSecretStore, @unchecked Sendable {
            let onMain = PXNet.Switch<[Bool]>([])
            func read() -> PlexSecrets? { let main = Thread.isMainThread; onMain.change { $0.append(main) }; return nil }
            func write(_ secrets: PlexSecrets) {}
            func removeAll() {}
        }
        let store = Slow()
        _ = await PlexNet.client(for: Self.athome, transport: PXNetStub { _, _ in .json("{}") }, secrets: store)
        XCTAssertEqual(store.onMain.value, [false])
    }

    func testWhatIsOpenedCarriesTheTokenInTheAddressAndPrintsNothing() async throws {
        let (standIn, client, _, secrets) = try await world()
        let media = try await client.openable(path: "/library/parts/10000000/1700000000/file.mkv", session: "stand-in-session")
        let items = try XCTUnwrap(URLComponents(url: media.url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a }),
                       ["X-Plex-Token": standIn.serverToken, "X-Plex-Client-Identifier": secrets.read()!.clientIdentifier, "X-Plex-Session-Identifier": "stand-in-session"])
        XCTAssertNil(media.certificateFile)
        XCTAssertFalse(media.needsExtendedEngine)
        XCTAssertEqual("\(media)", "openable media")
    }

    /// (Without the limit this ends the process.)
    func testANumberThatIsTooLargeDoesNotEndTheTrialsCheck() async {
        for duration in ["1e300", "-1e300", "9223372036854775808"] {
            let stub = PXNetStub { request, _ in
                switch request.url!.path {
                case "/identity": .json(PXNet.identity)
                case "/library/metadata/1": .json(#"{"MediaContainer":{"Metadata":[{"title":"A","duration":\#(duration),"Media":[{"container":"mkv","Part":[{"id":1,"key":"/library/parts/1/2/a.mkv"}]}]}]}}"#)
                default: .json(#"{"MediaContainer":{"generalDecisionCode":1000}}"#)
                }
            }
            let text = await PlexSelfCheck.run(client(stub, PXNet.secrets()).0, item: PlexItemID("1")!, probe: { _ in PlexSelfCheck.Probe() })
            XCTAssertTrue(text.contains("Preview pictures: none"), text)
            XCTAssertTrue(stub.requests.contains { $0.url!.path.hasPrefix("/library/parts/1/indexes/sd/") }, "it was asked for")
        }
    }

    func testTheTrialsCheckSaysWhatItFoundAndNamesNothing() async throws {
        let (standIn, client, _, secrets) = try await world()
        struct Named: Decodable, Sendable { struct C: Decodable, Sendable { struct M: Decodable, Sendable { let title: String }; let Metadata: [M] }; let MediaContainer: C }
        let title = try await client.send(PlexRequest<Named>(path: "/library/metadata/100000")).MediaContainer.Metadata[0].title
        try standIn.reset()
        let text = await PlexSelfCheck.run(client, item: PlexItemID("100000")!, secretNames: ["Den Server"])
        for wanted in ["Server version: ", "Reached: at home, not encrypted", "Server's decision: 1000 Direct play OK", "Ranges: yes", "Opened in ", "jump in the first third ", "Codec: ", "Markers: ", "Preview pictures: 320x180"] {
            XCTAssertTrue(text.contains(wanted), "\(wanted)\n\(text)")
        }
        XCTAssertFalse(text.contains("failed"), text)
        for secret in [title, "Den Server", standIn.serverToken, standIn.accountToken, standIn.machineIdentifier, secrets.read()!.clientIdentifier, "127.0.0.1", "/library/", "X-Plex"] {
            XCTAssertFalse(text.contains(secret), "\(secret)\n\(text)")
        }
        XCTAssertEqual(try standIn.counts().conversions, 0)
        XCTAssertEqual(try standIn.requests(last: 100).filter { $0.method != "GET" }.map(\.path), [], "it reads and never writes")
    }
}
