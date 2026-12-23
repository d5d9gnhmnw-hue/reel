import XCTest
@testable import Reel

/// Hunt X6, area 4: the DLNA sender against a stub TV that answers badly.
final class BugHuntX6DLNATests: XCTestCase {
    private var server: StubServer!
    override func setUpWithError() throws { server = try StubServer() }
    override func tearDown() { server?.stop() }

    /// A TV that sends its answer one byte at a time, each well inside the idle timeout: it never "times out", so only a total limit ends the call.
    func testAnAnswerThatTricklesInIsGivenUpOnAfterABoundedTime() async throws {
        server.route("/ctl") { _, conn in
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nConnection: close\r\n\r\n")
            let body = Array("<s:Envelope xmlns:s=\"x\"><s:Body>".utf8) + Array(repeating: UInt8(ascii: " "), count: 2000)
            for b in body { if !conn.send(Data([b])) { return }; Thread.sleep(forTimeInterval: 0.25) }
            conn.close()
        }
        let c = AVTransportClient(controlURL: server.base("/ctl"), renderer: server.base("/desc.xml"))
        c.requestTimeout = 1
        let start = Date()
        do { try await c.play(); XCTFail("an incomplete answer is not a success") } catch {}
        let took = Date().timeIntervalSince(start)
        print("X6 DLNA trickle: gave up after \(took) s")
        XCTAssertLessThan(took, 4, "a TV that trickles its answer held the call for \(took) s")
        c.close()
    }

    func testWrongLengthsAndRedirectsToOtherHostsEndQuickly() async throws {
        server.route("/short") { _, conn in conn.send("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\nConnection: close\r\n\r\n<x/>"); conn.close() }
        server.route("/long") { _, conn in conn.send("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n<s:Envelope xmlns:s=\"x\"><s:Body/></s:Envelope>"); conn.close() }
        server.route("/away") { _, conn in conn.send("HTTP/1.1 302 Found\r\nLocation: http://203.0.113.7/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close() }
        server.route("/auth") { _, conn in conn.send("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close() }
        for path in ["/short", "/long", "/away", "/auth"] {
            let c = AVTransportClient(controlURL: server.base(path), renderer: server.base("/desc.xml"))
            c.requestTimeout = 2
            let start = Date()
            do { try await c.pause() } catch {}
            XCTAssertLessThan(Date().timeIntervalSince(start), 6, path)
            c.close()
        }
        XCTAssertFalse(server.requests.contains { $0.path == "/steal" })
    }
}
