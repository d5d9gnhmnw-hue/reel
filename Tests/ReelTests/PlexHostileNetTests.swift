import XCTest
@testable import Reel

/// A server that is broken or means harm, and the limits in bytes, depth, count and time. Also the guard that keeps tests on this Mac.
final class PlexHostileNetTests: XCTestCase {
    private var standIn: PlexStandIn?
    private let transport = PlexURLTransport()

    override func tearDown() { transport.close(); standIn?.stop(); standIn = nil }

    func testATestCannotLeaveThisMac() async {
        XCTAssertTrue(StateIsolation.isActive)
        for address in ["https://plex.tv/api/v2/user", "https://clients.plex.tv/api/v2/resources", "https://192-168-1-2.0123456789abcdef0123456789abcdef.plex.direct:32401/identity",
                        "http://192.168.1.2:8000/", "http://127.0.0.1:32400/identity", "http://127.0.0.1:32469/", "http://localhost:32410/", "http://127.0.0.1/", "http://127.0.0.1.invalid:80/"] {
            XCTAssertFalse(PlexURLTransport.mayBeAsked(URL(string: address)!), address)
            do {
                _ = try await transport.data(for: URLRequest(url: URL(string: address)!), maxBytes: 100, seconds: 2)
                XCTFail(address)
            } catch {
                XCTAssertEqual(error as? PlexNetFailure, .leavesThisMac, address)
            }
        }
        XCTAssertTrue(PlexURLTransport.mayBeAsked(URL(string: "http://127.0.0.1:50123/x")!))
        // The app's own account, used by mistake in a test, gets nowhere either.
        let error = await PXNet.error { try await PlexAccount(transport: self.transport, secrets: PlexMemorySecrets()).beginSignIn() }
        XCTAssertNotNil(error)
    }

    private func world() async throws -> (PlexStandIn, PlexServerClient) {
        let standIn = try PlexStandIn()
        self.standIn = standIn
        return (standIn, try await PXNet.client(standIn, transport: transport).0)
    }

    func testARedirectIsNotFollowed() async throws {
        let (standIn, client) = try await world()
        _ = try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all"))
        try standIn.fault("hostile", ["kind": "redirect"])
        let error = await PXNet.error { try await client.send(PlexRequest<PlexNothing>(path: "/library/sections/all")) }
        XCTAssertEqual(error, .refused(code: 302, serverSays: nil))
        XCTAssertEqual(try standIn.counts().trap, 0)
    }

    func testBytesAndTimeAreLimited() async throws {
        let (standIn, client) = try await world()
        var error = await PXNet.error { try await client.data(path: "/library/sections/all", query: [], maxBytes: 16, seconds: 10) }
        XCTAssertEqual(error, .tooLarge)
        try standIn.fault("silent", ["seconds": "30"])
        let start = Date()
        error = await PXNet.error { try await client.data(path: "/library/sections/all", query: [], maxBytes: 1 << 20, seconds: 0.5) }
        // (The server is looked for again, and that says nothing either: then its name is known.)
        XCTAssertEqual(error, .unreachable(server: "Stand-in Server"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testARequestCanceledAsItBeginsEnds() async {
        for _ in 0..<50 {
            let task = Task { [transport] in _ = try await transport.data(for: URLRequest(url: URL(string: "http://127.0.0.1:1/")!), maxBytes: 10, seconds: 5) }
            task.cancel()
            _ = await task.result
        }
    }

    func testAPathCannotLeadElsewhere() {
        let one = PXNet.connection("https://home.invalid:1", .home)
        for path in ["//elsewhere.invalid/x", "https://elsewhere.invalid/x", "x", "/a/../../b", "/a/./b", "/a\\b", "/a\nHost: x", "/" + String(repeating: "a", count: 5_000)] {
            XCTAssertThrowsError(try PlexServerClient.url(one, path, []), path)
        }
        let url = try? PlexServerClient.url(one, "/library/parts/1/2/a film? #1 &x.mkv", [("a", "b&c")])
        XCTAssertEqual(url?.host(), "home.invalid")
        XCTAssertEqual(url?.absoluteString, "https://home.invalid:1/library/parts/1/2/a%20film%3F%20%231%20&x.mkv?a=b%26c")
    }

    private struct Numbers: Decodable, Sendable {
        struct One: Decodable, Sendable { let n: Int }
        let list: PlexList<One>
    }

    func testNestingCountBadItemsAndTime() throws {
        let deep = Data((String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000)).utf8)
        XCTAssertThrowsError(try PlexJSON.decode(PlexNothingList.self, from: deep)) { XCTAssertEqual($0 as? PlexError, .notUnderstood(what: "nesting")) }
        let brackets = Data(#"{"list":[{"n":1,"s":"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[\"{{{"}]}"#.utf8)
        XCTAssertEqual(try PlexJSON.decode(Numbers.self, from: brackets).list.items.count, 1, "brackets in words do not nest")
        let many = Data(("[" + String(repeating: "1,", count: PlexJSON.mostValues) + "1]").utf8)
        XCTAssertThrowsError(try PlexJSON.decode(PlexList<Int>.self, from: many)) { XCTAssertEqual($0 as? PlexError, .tooLarge) }
        XCTAssertThrowsError(try PlexJSON.decode(Numbers.self, from: brackets, maxBytes: 10)) { XCTAssertEqual($0 as? PlexError, .tooLarge) }

        let mixed = try PlexJSON.decode(Numbers.self, from: Data(#"{"list":[{"n":1},{"n":"two"},null,7,{"n":3},{}],"more":true}"#.utf8))
        XCTAssertEqual(mixed.list.items.map(\.n), [1, 3])
        XCTAssertEqual(mixed.list.leftOut, 4)
        let long = Data(("{\"list\":[" + Array(repeating: "{\"n\":1}", count: 2_000).joined(separator: ",") + "]}").utf8)
        let cut = try PlexJSON.decode(Numbers.self, from: long)
        XCTAssertEqual(cut.list.items.count, PlexJSON.mostItems)
        XCTAssertEqual(cut.list.leftOut, 500)
        XCTAssertThrowsError(try PlexJSON.decode(Numbers.self, from: long, seconds: -1)) { XCTAssertEqual($0 as? PlexError, .tooLarge) }
        XCTAssertThrowsError(try PlexJSON.decode(Numbers.self, from: Data("<html>".utf8))) { XCTAssertEqual($0 as? PlexError, .notUnderstood(what: "Numbers")) }
    }
}

private struct PlexNothingList: Decodable {}
