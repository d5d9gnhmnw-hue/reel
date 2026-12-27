import XCTest
@testable import Reel

/// Lane FH1 (hardening of 2.0): the first connection after signing in, while macOS asks the person about the local network.
final class HuntFH1ConnectionTests: XCTestCase {
    private let ways = [PXNet.connection("https://home.invalid", .home), PXNet.connection("https://away.invalid", .away), PXNet.connection("https://relay.invalid", .relay)]

    /// The way at home fails until `allowed` is true, the others answer.
    private func transport(_ allowed: PXNet.Switch<Bool>) -> PXNetStub {
        PXNetStub { request, _ in request.url!.host() == "home.invalid" && !allowed.value ? .fails(.lost) : .json(PXNet.identity) }
    }

    private func connector(_ stub: PXNetStub, patience: Double, laterTries: (seconds: Double, every: Double) = (3, 0.1)) -> PlexConnector {
        PlexConnector(server: PXNet.server(ways), transport: stub, client: "stand-in-client", firstPatience: patience, localNetworkDenied: { _, _ in false }, laterTries: laterTries)
    }

    /// Without the cure the way from outside was kept until the Mac slept or changed its network: "Away from home" at home, for the whole first evening.
    func testTheWayAtHomeIsTakenOnceThePersonHasAllowedTheLocalNetwork() async throws {
        let allowed = PXNet.Switch(false), stub = transport(allowed)
        let connector = connector(stub, patience: 20)
        let first = try await connector.best(again: false)
        XCTAssertEqual(first.reach, .away, "while macOS's question is up, the best that answers")
        try await Task.sleep(for: .milliseconds(350))
        let still = try await connector.best(again: false)
        XCTAssertEqual(still.reach, .away)
        allowed.value = true
        let taken = await PXNet.until { (try? await connector.best(again: false))?.reach == .home }
        XCTAssertTrue(taken, "the way at home was never looked at again")
        // Found: nothing more is asked.
        let asked = stub.requests.count
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(stub.requests.count, asked)
        XCTAssertTrue(stub.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Plex-Token") == nil }, "who is there is asked without a token")
    }

    /// The relay answered: a way from outside that comes later is better too, and the one at home best.
    func testFromTheRelayTheBestThatComesIsTaken() async throws {
        let open = PXNet.Switch(Set<String>())
        let stub = PXNetStub { request, _ in request.url!.host() == "relay.invalid" || open.value.contains(request.url!.host()!) ? .json(PXNet.identity) : .fails(.lost) }
        let connector = connector(stub, patience: 20)
        let first = try await connector.best(again: false)
        XCTAssertEqual(first.reach, .relay)
        open.value = ["away.invalid"]
        let away = await PXNet.until { (try? await connector.best(again: false))?.reach == .away }
        XCTAssertTrue(away)
    }

    /// It ends by itself: a person who really is away is not asked about for ever.
    func testTheLookingEndsAfterItsTime() async throws {
        let allowed = PXNet.Switch(false), stub = transport(allowed)
        let connector = connector(stub, patience: 20, laterTries: (0.5, 0.1))
        _ = try await connector.best(again: false)
        try await Task.sleep(for: .milliseconds(700))
        let asked = stub.requests.count
        allowed.value = true
        for _ in 0..<12 {
            let kept = try await connector.best(again: false)
            XCTAssertEqual(kept.reach, .away)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(stub.requests.count, asked, "it went on asking")
    }

    /// Every other day (no sign-in just now) what a search found stands, and nothing is asked beside the requests.
    func testOnAnOrdinaryDayNothingIsAskedBesideTheRequests() async throws {
        let allowed = PXNet.Switch(false), stub = transport(allowed)
        let connector = connector(stub, patience: 0)
        let first = try await connector.best(again: false)
        XCTAssertEqual(first.reach, .away)
        let asked = stub.requests.count
        allowed.value = true
        for _ in 0..<12 {
            _ = try await connector.best(again: false)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(stub.requests.count, asked)
    }

    /// At home from the start, there is nothing better to look for.
    func testAtHomeNothingMoreIsAsked() async throws {
        let stub = transport(PXNet.Switch(true))
        let connector = connector(stub, patience: 20)
        let first = try await connector.best(again: false)
        XCTAssertEqual(first.reach, .home)
        try await Task.sleep(for: .milliseconds(300))
        let asked = stub.requests.count
        for _ in 0..<10 {
            _ = try await connector.best(again: false)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(stub.requests.count, asked)
    }

    /// A change of network ends a look that is under way; what it finds belongs to the network before.
    func testAChangeOfNetworkEndsTheLooking() async throws {
        let allowed = PXNet.Switch(false)
        let stub = PXNetStub { request, _ in
            request.url!.host() != "home.invalid" ? .json(PXNet.identity) : allowed.value ? .json(PXNet.identity, delay: 3) : .fails(.lost)
        }
        let connector = connector(stub, patience: 20)
        _ = try await connector.best(again: false)
        try await Task.sleep(for: .milliseconds(150))
        allowed.value = true
        _ = try await connector.best(again: false)   // the look begins
        try await Task.sleep(for: .milliseconds(100))
        await connector.invalidate()
        let asked = stub.requests.count
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(stub.requests.count, asked, "it went on asking in the new network")
        XCTAssertGreaterThan(stub.canceledCount, 0, "no look was under way: this shows nothing")
        let none = await connector.current()
        XCTAssertNil(none)
    }
}
