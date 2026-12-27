import XCTest
@testable import Reel

/// The check of lane FH1: the same faults by another door, and what its cures must not cost.
final class HuntFH1ReviewTests: XCTestCase {
    private let ways = [PXNet.connection("https://home.invalid", .home), PXNet.connection("https://away.invalid", .away), PXNet.connection("https://relay.invalid", .relay)]

    override func setUp() { SourceItems.forgetServers() }
    override func tearDown() { SourceItems.forgetServers() }

    private func connector(_ stub: PXNetStub, every: Double = 0.1) -> PlexConnector {
        PlexConnector(server: PXNet.server(ways), transport: stub, client: "stand-in-client", firstPatience: 20, localNetworkDenied: { _, _ in false }, laterTries: (4, every))
    }

    /// The way at home fails until `allowed` is true, the others answer.
    private func transport(_ allowed: PXNet.Switch<Bool>, failsAfter delay: Double = 0) -> PXNetStub {
        PXNetStub { request, _ in request.url!.host() == "home.invalid" && !allowed.value ? .fails(.lost, delay: delay) : .json(PXNet.identity) }
    }

    // MARK: Looking for the way at home

    /// PLAN 6.1: no window and no title = no connection. The list of servers makes a client for each one only to say how it is reached, and a friend's server names
    /// addresses that are other machines in this network: once nobody asks a server for anything, none of its addresses is asked either.
    func testNothingIsAskedOnceNobodyAsks() async throws {
        let stub = transport(PXNet.Switch(false))
        let kept = connector(stub)
        let first = try await kept.best(again: false)
        XCTAssertEqual(first.reach, .away)
        do {
            let dropped = connector(stub)
            _ = try await dropped.best(again: false)
        }
        try await Task.sleep(for: .milliseconds(400))
        let asked = stub.requests.count
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(stub.requests.count, asked, "asked although nobody wanted anything")
        let still = await kept.current()
        XCTAssertEqual(still, first)
    }

    /// One request that broke, or another network, while macOS's question was still up: the way at home is taken all the same once the person has said yes.
    func testALostConnectionDoesNotEndTheLooking() async throws {
        let allowed = PXNet.Switch(false), stub = transport(allowed, failsAfter: 0.15)
        for another in [false, true] {
            allowed.value = false
            let connector = connector(stub)
            _ = try await connector.best(again: false)
            if another { await connector.invalidate() }
            let second = try await connector.best(again: !another)
            XCTAssertEqual(second.reach, .away)
            allowed.value = true
            let home = await PXNet.until { (try? await connector.best(again: false))?.reach == .home }
            XCTAssertTrue(home, another ? "after a change of network" : "after a lost connection")
        }
    }

    /// Pictures ask many times a second: the way at home is asked once at a time, and not at every one of them.
    func testManyRequestsMakeOneLook() async throws {
        let stub = transport(PXNet.Switch(false))
        let connector = connector(stub, every: 0.3)
        let start = ContinuousClock.now
        _ = try await connector.best(again: false)
        let before = stub.requests.count
        for _ in 0..<200 {
            _ = try await connector.best(again: false)
            try await Task.sleep(for: .milliseconds(5))
        }
        let passed = (ContinuousClock.now - start).components
        let most = Int((Double(passed.seconds) + Double(passed.attoseconds) / 1e18) / 0.3) + 1
        let asked = stub.requests.dropFirst(before)
        XCTAssertGreaterThan(asked.count, 0)
        XCTAssertLessThanOrEqual(asked.count, most)
        XCTAssertTrue(asked.allSatisfy { $0.url?.path() == "/identity" })
    }

    // MARK: The log

    /// A server reached under a name, the usual case: with the log at Debug FFmpeg writes the number the name leads to, beside the port.
    @MainActor
    func testTheNumberBehindAServersNameIsNotInTheLogAtDebug() async throws {
        let px = PXSeam()
        defer { px.end() }
        let server = try px.server()
        server.serve("/library/parts/0/1700000000/0", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), StubServer.FileBehavior(chunk: 65_536))
        let named = try XCTUnwrap(URL(string: PXSeam.address(on: server).absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost")))
        px.source.offer(PXSeam.film, PlexSampleProvider.Item(media: OpenableMedia(url: named), name: PXSeam.title, place: nil))
        try await px.source.prepare(PXSeam.film, again: false, interrupt: IOInterruptToken())
        _ = FFmpeg.configure   // (its first use sets the level back to Warnings)
        LogStore.setViewerLevel(.debug)
        defer { LogStore.setViewerLevel(nil) }
        LogStore.shared.clear()
        _ = try Demuxer(url: PXSeam.film)
        let port = try XCTUnwrap(named.port)
        let lines = LogStore.shared.snapshot().map(\.message)
        XCTAssertTrue(lines.contains { $0.localizedCaseInsensitiveContains("connect") }, "FFmpeg said nothing about connecting: this shows nothing")
        XCTAssertEqual(lines.filter { $0.contains("127.0.0.1") || $0.contains("::1") || $0.contains("\(port)") || $0.contains("localhost") }, [])
    }

    func testTheNumberBehindANameIsBlankedOnlyBesideItsPort() {
        SourceItems.noteServer(URL(string: "https://192-168-1-2.0123456789abcdef0123456789abcdef.plex.direct:32400/library/parts/1?X-Plex-Token=STAND-IN-TOKEN-1")!)
        let server = "a \(PlexFeature.shortName) server"
        for (text, wanted) in [
            ("Starting connection attempt to 192.168.1.2 port 32400", "Starting connection attempt to \(server)"),
            ("Connection attempt to fe80::1%en0 port 32400 failed: No route to host", "Connection attempt to \(server) failed: No route to host"),
            ("Address 2001:db8::1 port 32400", "Address \(server)"),
            ("Successfully connected to 192.168.1.2 port 8080", "Successfully connected to 192.168.1.2 port 8080"),
            ("Successfully connected to 192.168.1.2 port 324001", "Successfully connected to 192.168.1.2 port 324001"),
            ("Stream 0 has a port 32400 of its own", "Stream 0 has a port 32400 of its own"),
        ] { XCTAssertEqual(NetworkSource.mayHoldSecrets(text) ? NetworkSource.redactLogLine(text) : text, wanted) }
    }

    /// A damaged film writes thousands of lines on the thread that decodes. After a title was opened they go by as before: only a line that could name a server is looked through.
    func testOtherLogLinesCostNothingMoreAfterATitle() {
        SourceItems.noteServer(URL(string: "http://192.168.1.2:32400/library/parts/1")!)
        SourceItems.noteServer(URL(string: "https://films.example.org/library/parts/1")!)
        XCTAssertFalse(NetworkSource.mayHoldSecrets("error while decoding MB 12 34, bytestream -5"))
        XCTAssertFalse(NetworkSource.mayHoldSecrets("Invalid NAL unit size (0 > 4312)."))
        XCTAssertTrue(NetworkSource.mayHoldSecrets("Host: 192.168.1.2:32400"))
        XCTAssertTrue(NetworkSource.mayHoldSecrets("Unable to verify Films.Example.org"))
    }
}
