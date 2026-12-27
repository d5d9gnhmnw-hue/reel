import XCTest
@testable import Reel

/// Signing in, the list of servers, what signs somebody out and what does not, and where the secrets lie. The stand-in and stubs only.
final class PlexSignInTests: XCTestCase {
    private var standIn: PlexStandIn?

    override func tearDown() { standIn?.stop(); standIn = nil }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Double] = []
        private var pages: [URL] = []
        private var time = Date(timeIntervalSince1970: 1_000_000)
        var waits: [Double] { lock.withLock { kept } }
        var opened: [URL] { lock.withLock { pages } }
        var now: Date { lock.withLock { time } }
        func open(_ url: URL) { lock.withLock { pages.append(url) } }
        func pass(_ seconds: Double) { lock.withLock { kept.append(seconds); time.addTimeInterval(seconds) } }
    }

    private static let pinAnswer = #"{"id":7,"code":"standincode","authToken":null}"#
    private static let claimed = #"{"id":7,"code":"standincode","authToken":"STAND-IN-TOKEN-1"}"#

    private func account(_ stub: PXNetStub, _ secrets: PlexMemorySecrets = PlexMemorySecrets(), _ box: Box = Box()) -> PlexAccount {
        PlexAccount(transport: stub, secrets: secrets, now: { box.now }, sleep: { box.pass($0); try Task.checkCancellation() })
    }

    func testTheWholeWayAgainstTheStandIn() async throws {
        let standIn = try PlexStandIn()
        self.standIn = standIn
        let transport = PlexURLTransport()
        defer { transport.close() }
        let secrets = PlexMemorySecrets()
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        var state = await account.state()
        XCTAssertEqual(state, .signedOut)
        let pin = try await account.beginSignIn()
        XCTAssertTrue(pin.page.absoluteString.hasPrefix("https://app.plex.tv/auth#?clientID="), pin.page.absoluteString)
        XCTAssertTrue(pin.page.absoluteString.hasSuffix("&code=\(pin.code)&context%5Bdevice%5D%5Bproduct%5D=Reel"), pin.page.absoluteString)
        var done = try await account.check(pin)
        XCTAssertFalse(done)
        XCTAssertNil(secrets.read(), "nothing is kept before the person is done")
        try standIn.claim()
        done = try await account.check(pin)
        XCTAssertTrue(done)
        XCTAssertEqual(secrets.read()?.accountToken, standIn.accountToken)
        state = await account.state()
        XCTAssertEqual(state, .signedIn)

        let servers = try await account.servers()
        XCTAssertEqual(servers.map(\.id), [PlexServerKey(machineIdentifier: standIn.machineIdentifier)])
        XCTAssertEqual(servers.first?.connections.first?.reach, .home)
        XCTAssertEqual(secrets.read()?.serverTokens[servers[0].id.raw], standIn.serverToken)
        XCTAssertNotEqual(standIn.serverToken, standIn.accountToken)

        let seen = try standIn.requests()
        let asked = seen.filter { $0.path == "/api/v2/pins" }
        XCTAssertEqual(asked.first?.method, "POST")
        XCTAssertEqual(asked.first?.query, ["strong": "true"])
        for request in seen where request.role == "tv" && request.path.hasPrefix("/api/") {
            let headers = Dictionary(request.headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
            XCTAssertEqual(headers["x-plex-product"], "Reel")
            XCTAssertEqual(headers["x-plex-device-name"], "Reel on a Mac")
            XCTAssertEqual(headers["x-plex-client-identifier"], secrets.read()?.clientIdentifier)
            let computer = ProcessInfo.processInfo.hostName.components(separatedBy: ".")[0]
            XCTAssertFalse(request.headers.values.contains { $0.localizedCaseInsensitiveContains(computer) }, "the computer's name")
        }
        let resources = try XCTUnwrap(seen.first { $0.path == "/api/v2/resources" })
        XCTAssertEqual(resources.query, ["includeHttps": "1", "includeRelay": "1", "includeIPv6": "1"])
        XCTAssertNil(resources.query["X-Plex-Token"])

        await account.signOut()
        XCTAssertNil(secrets.read())
        XCTAssertEqual(try standIn.requests().last?.path, "/api/v2/users/signout")
        XCTAssertEqual(try standIn.requests().last?.method, "DELETE")
    }

    func testItAsksOnceASecondAndOpensThePageOnce() async throws {
        let stub = PXNetStub { request, number in .json(request.httpMethod == "POST" || number < 4 ? Self.pinAnswer : Self.claimed, request.httpMethod == "POST" ? 201 : 200) }
        let box = Box(), secrets = PlexMemorySecrets()
        try await account(stub, secrets, box).signIn { box.open($0) }
        XCTAssertEqual(box.opened.count, 1)
        XCTAssertEqual(box.waits, [1, 1, 1])
        XCTAssertEqual(stub.addresses.last, "https://plex.tv/api/v2/pins/7?code=standincode")
        XCTAssertEqual(secrets.read()?.accountToken, "STAND-IN-TOKEN-1")
    }

    func testItGivesUpAfterFifteenMinutes() async {
        let stub = PXNetStub { _, _ in .json(Self.pinAnswer) }
        let box = Box()
        let error = await PXNet.error { try await self.account(stub, PlexMemorySecrets(), box).signIn { _ in } }
        XCTAssertEqual(error, .signInExpired)
        XCTAssertEqual(box.waits.count, 900)
    }

    func testCancelEndsIt() async {
        let stub = PXNetStub { _, _ in .json(Self.pinAnswer) }
        let account = PlexAccount(transport: stub, secrets: PlexMemorySecrets())
        let task = Task { await PXNet.error { try await account.signIn { _ in } } }
        try? await Task.sleep(for: .seconds(0.2))
        task.cancel()
        let error = await task.value
        XCTAssertEqual(error, .canceled)
    }

    func testTooManyRequestsAreWaitedOutAndALostNetworkDoesNotEndIt() async throws {
        let stub = PXNetStub { request, number in
            switch number {
            case 1: .json(Self.pinAnswer, 201)
            case 2: .json("{}", 429, headers: ["Retry-After": "7"])
            case 3: .fails(.noNetwork)
            default: .json(Self.claimed)
            }
        }
        let box = Box(), secrets = PlexMemorySecrets()
        try await account(stub, secrets, box).signIn { _ in }
        XCTAssertEqual(box.waits, [1, 7, 1])
        XCTAssertNotNil(secrets.read())
    }

    func testACodeThatIsGoneAndAnOfflineStartSaySo() async {
        let gone = PXNetStub { request, _ in request.httpMethod == "POST" ? .json(Self.pinAnswer, 201) : .json("{}", 404) }
        var error = await PXNet.error { try await self.account(gone).signIn { _ in } }
        XCTAssertEqual(error, .signInExpired)
        error = await PXNet.error { try await self.account(PXNetStub { _, _ in .fails(.noNetwork) }).beginSignIn() }
        XCTAssertEqual(error, .noNetwork)
    }

    func testOnlyARealRefusalOfTheAccountSignsSomebodyOut() async {
        for answer: PXNetStub.Answer in [.json("{}", 500), .json("{}", 503), .json("{}", 429), .json("{}", 498), .json("{}", 422), .json("{}", 403), .fails(.noNetwork), .fails(.timedOut), .json("{}")] {
            let secrets = PXNet.secrets()
            let state = await account(PXNetStub { _, _ in answer }, secrets).verify()
            XCTAssertEqual(state, .signedIn, "\(answer.status) \(String(describing: answer.failure))")
            XCTAssertEqual(secrets.read()?.accountToken, "STAND-IN-TOKEN-1")
        }
        let secrets = PXNet.secrets()
        let stub = PXNetStub { _, _ in .json("{}", 401) }
        let account = account(stub, secrets)
        let state = await account.verify()
        XCTAssertEqual(state, .expired)
        XCTAssertEqual(stub.addresses, ["https://plex.tv/api/v2/user"])
        XCTAssertEqual(secrets.read()?.accountToken, "", "the token is of no use any more")
        XCTAssertEqual(secrets.read()?.clientIdentifier, "stand-in-client", "settings are kept")
        let error = await PXNet.error { try await account.servers() }
        XCTAssertEqual(error, .signInExpired)
    }

    private static let list = #"""
    [{"name":"Den Server","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-2","owned":true,"connections":[
       {"protocol":"https","address":"192.168.1.2","port":32401,"uri":"https://192-168-1-2.0123456789abcdef0123456789abcdef.plex.direct:32401","local":true,"relay":false},
       {"protocol":"https","address":"203.0.113.5","port":32401,"uri":"https://203-0-113-5.0123456789abcdef0123456789abcdef.plex.direct:32401","local":false,"relay":false},
       {"protocol":"https","address":"203.0.113.9","port":8443,"uri":"https://relay.invalid:8443","local":false,"relay":true},
       {"protocol":"https","address":"192.168.1.2","port":32401,"uri":"ftp://elsewhere.invalid","local":true,"relay":false},
       {"protocol":"https","address":"192.168.1.2","port":32401,"uri":"https://someone:pass@elsewhere.invalid","local":true,"relay":false},
       {"protocol":"https","address":"192.168.1.2","port":0,"uri":"https://elsewhere.invalid","local":true,"relay":false}]},
     {"name":"A Phone","clientIdentifier":"stand-in-phone","provides":"player,controller","accessToken":"STAND-IN-TOKEN-3","connections":[]},
     {"name":5,"clientIdentifier":"broken"},
     {"name":"No Token","clientIdentifier":"stand-in-other","provides":"server"}]
    """#

    func testTheListHoldsServersOnlyAndEveryOneHasItsOwnToken() async throws {
        let secrets = PXNet.secrets()
        let account = account(PXNetStub { _, _ in .json(Self.list) }, secrets)
        await account.allowUnencrypted(PXNet.key)
        let servers = try await account.servers()
        XCTAssertEqual(servers.map(\.name), ["Den Server"])
        XCTAssertEqual(servers[0].connections.map(\.reach), [.home, .away, .relay])
        XCTAssertEqual(secrets.read()?.serverTokens, [PXNet.key.raw: "STAND-IN-TOKEN-2", "plain-" + PXNet.key.raw: "yes"], "the person's yes stays")
    }

    func testSigningOutLeavesNothingAlsoWhenPlexDoesNotAnswer() async throws {
        let secrets = PXNet.secrets()
        let file = try PlexTrust.remember(chain: [Data([1, 2, 3])], host: "den.invalid")
        let stub = PXNetStub { _, _ in .fails(.lost) }
        await account(stub, secrets).signOut()
        XCTAssertNil(secrets.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        XCTAssertEqual(stub.addresses, ["https://plex.tv/api/v2/users/signout"])
    }

    func testAnAnswerThatArrivesAfterSigningOutKeepsNothing() async throws {
        let stub = PXNetStub { request, _ in request.httpMethod == "POST" ? .json(Self.pinAnswer, 201) : .json(Self.claimed, delay: 0.4) }
        let secrets = PlexMemorySecrets()
        let account = account(stub, secrets)
        let pin = try await account.beginSignIn()
        let task = Task { await PXNet.error { try await account.check(pin) } }
        try await Task.sleep(for: .seconds(0.15))
        await account.signOut()
        let error = await task.value
        XCTAssertEqual(error, .canceled)
        XCTAssertNil(secrets.read())
    }

    /// The old sign-in is asked about, somebody signs in anew, and only then the answer about the old one arrives.
    func testALateAnswerAboutTheSignInBeforeChangesNothing() async throws {
        let stub = PXNetStub { request, _ in
            switch request.url!.path {
            case "/api/v2/user": .json("{}", 401, delay: 0.5)
            case "/api/v2/resources": .json(#"[{"name":"Den","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-3","connections":[]}]"#, delay: 0.5)
            case "/api/v2/pins": .json(Self.pinAnswer, 201)
            default: .json(#"{"id":7,"code":"standincode","authToken":"STAND-IN-TOKEN-9"}"#)
            }
        }
        var secrets = PXNet.secrets()
        var account = account(stub, secrets)
        var pin = try await account.beginSignIn()
        let late = Task { [account] in await account.verify() }
        try await Task.sleep(for: .seconds(0.1))
        _ = try await account.check(pin)
        _ = await late.value
        let state = await account.state()
        XCTAssertEqual(state, .signedIn)
        XCTAssertEqual(secrets.read()?.accountToken, "STAND-IN-TOKEN-9")

        secrets = PXNet.secrets()
        account = self.account(stub, secrets)
        pin = try await account.beginSignIn()
        let list = Task { [account] in await PXNet.error { try await account.servers() } }
        try await Task.sleep(for: .seconds(0.1))
        _ = try await account.check(pin)
        let error = await list.value
        XCTAssertEqual(error, .canceled)
        XCTAssertEqual(secrets.read()?.accountToken, "STAND-IN-TOKEN-9")
        XCTAssertEqual(secrets.read()?.serverTokens, [:], "no token of the old account's beside the new account")
    }

    func testTheFirstOfTwoSignInsEndsWhenTheSecondBegins() async throws {
        let approved = PXNet.Switch(false)
        let stub = PXNetStub { request, number in
            if request.httpMethod == "POST" { return .json(#"{"id":\#(number),"code":"code\#(number)","authToken":null}"#, 201) }
            let token = approved.value ? #""STAND-IN-TOKEN-1""# : "null"
            return .json(#"{"id":1,"code":"code1","authToken":\#(token)}"#)
        }
        let secrets = PlexMemorySecrets()
        let account = PlexAccount(transport: stub, secrets: secrets, sleep: { _ in try await Task.sleep(for: .milliseconds(20)) })
        let page = PXNet.Switch<PlexError?>(nil), ended = PXNet.Switch(false)
        let first = Task { page.value = await PXNet.error { try await account.signIn { _ in } }; ended.value = true }
        defer { first.cancel() }
        let asks = await PXNet.until { stub.requests.count >= 3 }
        XCTAssertTrue(asks)
        let second = try await account.beginSignIn()
        let over = await PXNet.until { ended.value }
        XCTAssertTrue(over, "it still asks")
        XCTAssertEqual(page.value, .canceled)
        approved.value = true   // in the first one's page, which is still open in the browser
        let error = await PXNet.error { try await account.check(PlexPin(id: 1, code: "code1", page: second.page)) }
        XCTAssertEqual(error, .canceled)
        XCTAssertNil(secrets.read())
    }

    /// The first one's answer is on its way when the second begins.
    func testAnAnswerForTheFirstOfTwoSignInsKeepsNothing() async throws {
        let stub = PXNetStub { request, number in
            request.httpMethod == "POST" ? .json(#"{"id":\#(number),"code":"code\#(number)","authToken":null}"#, 201) : .json(Self.claimed, delay: 0.4)
        }
        let secrets = PlexMemorySecrets()
        let account = account(stub, secrets)
        let pin = try await account.beginSignIn()
        let task = Task { await PXNet.error { try await account.check(pin) } }
        try await Task.sleep(for: .seconds(0.15))
        _ = try await account.beginSignIn()
        let error = await task.value
        XCTAssertEqual(error, .canceled)
        XCTAssertNil(secrets.read())
    }

    /// A copy of a server has its identifier. Whether plex.tv ever lists both is not known; tokens are kept by it.
    func testOfTwoServersWithOneIdentifierThePersonsOwnIsTaken() async throws {
        for order in [["Mine", "Copy"], ["Copy", "Mine"], ["Copy", "Other"]] {
            let entries = order.map { name in
                #"{"name":"\#(name)","clientIdentifier":"stand-in-machine-1","provides":"server","accessToken":"STAND-IN-TOKEN-\#(name)","owned":\#(name == "Mine"),"connections":[{"protocol":"https","address":"10.0.0.1","port":1,"uri":"https://\#(name.lowercased()).invalid:1","local":false,"relay":false}]}"#
            } + [#"{"name":"Last","clientIdentifier":"stand-in-machine-2","provides":"server","accessToken":"STAND-IN-TOKEN-5","owned":true,"connections":[]}"#]
            let stub = PXNetStub { request, _ in request.url!.path == "/api/v2/resources" ? .json("[" + entries.joined(separator: ",") + "]") : .json(PXNet.identity) }
            let secrets = PXNet.secrets()
            let account = account(stub, secrets)
            let servers = try await account.servers()
            let wanted = order.contains("Mine") ? "Mine" : order[0]
            XCTAssertEqual(servers.map(\.name), [wanted, "Last"])
            for server in servers.prefix(1) {
                let client = PlexServerClient(server: server.id, connector: PlexConnector(server: server, transport: stub, client: "c"), transport: stub, secrets: secrets, account: account)
                _ = try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all"))
                XCTAssertEqual(stub.requests.last?.url?.host(), wanted.lowercased() + ".invalid")
                XCTAssertEqual(stub.requests.last?.value(forHTTPHeaderField: "X-Plex-Token"), "STAND-IN-TOKEN-" + wanted)
            }
        }
    }

    // MARK: The Keychain, without the Keychain

    /// Every question is a window of macOS's. A yes in the middle must not change who Reel says it is: the code belongs to the one who asked for it.
    func testARefusedKeychainIsNotAskedEverySecondAndTheIdentifierStays() async throws {
        let item = try JSONEncoder().encode(PlexSecrets(clientIdentifier: "from-the-keychain", accountToken: "", serverTokens: [:]))
        for yesAfter in [Int.max, 2] {
            let asked = PXNet.Switch(0)
            let store = PlexKeychainSecrets(calls: .init(
                copy: { _, out in
                    asked.change { $0 += 1 }
                    guard asked.value > yesAfter else { return errSecUserCanceled }
                    out.pointee = item as CFData
                    return errSecSuccess
                },
                add: { _ in errSecSuccess }, update: { _, _ in errSecAuthFailed }, delete: { _ in errSecSuccess }))
            let stub = PXNetStub { request, number in .json(request.httpMethod == "POST" || number < 12 ? Self.pinAnswer : Self.claimed, request.httpMethod == "POST" ? 201 : 200) }
            let account = PlexAccount(transport: stub, secrets: store, sleep: { _ in })
            _ = await account.state()
            try await account.signIn { _ in }
            XCTAssertEqual(stub.requests.count, 12)
            XCTAssertLessThanOrEqual(asked.value, 3)
            let names = Set(stub.requests.compactMap { $0.value(forHTTPHeaderField: "X-Plex-Client-Identifier") })
            XCTAssertEqual(names.count, 1, "\(names)")
            XCTAssertEqual(store.read()?.clientIdentifier, names.first, "and that is the one that is kept")
        }
    }

    func testTheKeychainStoreAsksForThisAppsOneItemAndReadsItOnce() {
        let lock = NSLock()
        nonisolated(unsafe) var queries: [[String: Any]] = []
        nonisolated(unsafe) var item: Data?
        nonisolated(unsafe) var refuse = true
        func note(_ query: CFDictionary) { lock.withLock { queries.append(query as! [String: Any]) } }
        let calls = PlexKeychainSecrets.Calls(
            copy: { query, out in
                note(query)
                if refuse { return errSecUserCanceled }
                guard let item else { return errSecItemNotFound }
                out.pointee = item as CFData
                return errSecSuccess
            },
            add: { note($0); item = ($0 as! [String: Any])[kSecValueData as String] as? Data; return errSecSuccess },
            update: { query, values in note(query); guard item != nil else { return errSecItemNotFound }; item = (values as! [String: Any])[kSecValueData as String] as? Data; return errSecSuccess },
            delete: { note($0); item = nil; return errSecSuccess })
        let store = PlexKeychainSecrets(calls: calls)
        XCTAssertNil(store.read())
        refuse = false
        XCTAssertNil(store.read(), "a refusal is not remembered, an empty Keychain is")
        XCTAssertEqual(queries.count, 2)
        let secrets = PlexSecrets(clientIdentifier: "c", accountToken: "STAND-IN-TOKEN-1", serverTokens: [:])
        store.write(secrets)
        XCTAssertEqual(store.read(), secrets)
        XCTAssertEqual(PlexKeychainSecrets(calls: calls).read(), secrets, "what was written is what another run reads")
        for query in queries {
            XCTAssertEqual(query[kSecAttrService as String] as? String, "local.reel.plex")
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, "sign-in")
            XCTAssertNil(query[kSecAttrSynchronizable as String], "never in iCloud")
        }
        store.removeAll()
        XCTAssertNil(item)
        XCTAssertNil(store.read())
        XCTAssertEqual(TrialCopy.identifier("local.reel.plex", trial: true), "local.reel.plex.trial")
    }

    func testNoTestReachesTheRealKeychain() {
        XCTAssertTrue(PlexNet.secrets is PlexMemorySecrets)
        let system = PlexKeychainSecrets.Calls.system
        var out: CFTypeRef?
        XCTAssertEqual(system.copy([:] as CFDictionary, &out), errSecItemNotFound)
        XCTAssertEqual(system.add([:] as CFDictionary), errSecNotAvailable)
    }
}
