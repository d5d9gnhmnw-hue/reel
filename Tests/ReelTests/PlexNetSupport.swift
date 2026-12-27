import XCTest
@testable import Reel

/// A transport that is a table of answers: nothing leaves the process. (PX-NET)
final class PXNetStub: PlexTransport, @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = ""
        var headers: [String: String] = [:]
        var failure: PlexNetFailure?
        var delay = 0.0
        static func json(_ text: String, _ status: Int = 200, delay: Double = 0, headers: [String: String] = [:]) -> Answer { Answer(status: status, body: text, headers: headers, delay: delay) }
        static func fails(_ failure: PlexNetFailure, delay: Double = 0) -> Answer { Answer(failure: failure, delay: delay) }
    }

    private let lock = NSLock()
    private var asked: [URLRequest] = []
    private var canceled = 0
    private var busy = 0, most = 0
    private let reply: @Sendable (URLRequest, Int) -> Answer

    init(_ reply: @escaping @Sendable (URLRequest, Int) -> Answer) { self.reply = reply }

    var requests: [URLRequest] { lock.withLock { asked } }
    var addresses: [String] { requests.map { $0.url!.absoluteString } }
    var canceledCount: Int { lock.withLock { canceled } }
    /// The most requests under way together.
    var peak: Int { lock.withLock { most } }

    func data(for request: URLRequest, maxBytes: Int, seconds: Double) async throws -> (Data, HTTPURLResponse) {
        let number = lock.withLock { asked.append(request); busy += 1; most = max(most, busy); return asked.count }
        defer { lock.withLock { busy -= 1 } }
        let answer = reply(request, number)
        if answer.delay > 0 {
            do { try await Task.sleep(for: .seconds(answer.delay)) } catch { lock.withLock { canceled += 1 }; throw PlexNetFailure.canceled }
        }
        if let failure = answer.failure { throw failure }
        let body = Data(answer.body.utf8)
        if body.count > maxBytes { throw PlexNetFailure.tooLarge }
        return (body, HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!)
    }
}

/// What the Net tests share: invented secrets, connections, and a signed-in client against the stand-in.
enum PXNet {
    static let machine = "stand-in-machine-1"
    static let key = PlexServerKey(machineIdentifier: machine)
    static let identity = #"{"MediaContainer":{"machineIdentifier":"stand-in-machine-1","version":"1.0.0"}}"#

    static func secrets(account: String = "STAND-IN-TOKEN-1", server: String = "STAND-IN-TOKEN-2") -> PlexMemorySecrets {
        PlexMemorySecrets(PlexSecrets(clientIdentifier: "stand-in-client", accountToken: account, serverTokens: [key.raw: server]))
    }

    static func connection(_ uri: String, _ reach: PlexConnection.Reach, address: String = "192.0.2.1", port: Int = 1, encrypted: Bool = true) -> PlexConnection {
        PlexConnection(uri: URL(string: uri)!, address: address, port: port, reach: reach, isEncrypted: encrypted)
    }

    static func server(_ connections: [PlexConnection]) -> PlexServerInfo { PlexServerInfo(id: key, name: "Den Server", isOwned: true, connections: connections) }

    static func connector(_ stub: any PlexTransport, _ connections: [PlexConnection], allowed: Bool = false, patience: Double = 0,
                          denied: Bool = false, plainHolds: Double = 30, newAddresses: (@Sendable () async -> [PlexConnection]?)? = nil) -> PlexConnector {
        PlexConnector(server: server(connections), transport: stub, client: "stand-in-client", mayGoUnencrypted: { allowed }, firstPatience: patience,
                      localNetworkDenied: { _, _ in denied }, newAddresses: newAddresses, plainHolds: plainHolds)
    }

    /// Something a test changes while others read it.
    final class Switch<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: Value
        init(_ value: Value) { kept = value }
        var value: Value { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
        func change(_ body: (inout Value) -> Void) { lock.withLock { body(&kept) } }
    }

    /// Waits until something is so, 5 s at most.
    static func until(_ yes: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await yes() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }

    /// A connector that always gives the same answer and writes down the questions.
    final class Fixed: PlexConnecting, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [Bool] = []
        let one: PlexConnection
        init(_ one: PlexConnection) { self.one = one }
        var questions: [Bool] { lock.withLock { asked } }
        func best(again: Bool) async throws(PlexError) -> PlexConnection { lock.withLock { asked.append(again) }; return one }
    }

    /// Signed in against the stand-in the way the app does it.
    static func signedIn(_ standIn: PlexStandIn, transport: any PlexTransport) async throws -> (PlexAccount, PlexMemorySecrets, [PlexServerInfo]) {
        let secrets = PlexMemorySecrets()
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        let pin = try await account.beginSignIn()
        try standIn.claim()
        let done = try await account.check(pin)
        XCTAssertTrue(done)
        return (account, secrets, try await account.servers())
    }

    static func client(_ standIn: PlexStandIn, transport: any PlexTransport) async throws -> (PlexServerClient, PlexAccount, PlexMemorySecrets) {
        let (account, secrets, servers) = try await signedIn(standIn, transport: transport)
        let server = try XCTUnwrap(servers.first)
        let connector = PlexConnector(server: server, transport: transport, mayGoUnencrypted: { true }, localNetworkDenied: { _, _ in false })
        return (PlexServerClient(server: server.id, connector: connector, transport: transport, secrets: secrets, account: account), account, secrets)
    }

    /// The error an async throwing call ends with; nil when it works.
    static func error<T>(_ body: () async throws -> T) async -> PlexError? {
        do { _ = try await body(); return nil } catch { return error as? PlexError }
    }
}
