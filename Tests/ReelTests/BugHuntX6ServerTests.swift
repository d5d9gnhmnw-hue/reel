import Darwin
import XCTest
@testable import Reel

/// Hunt X6, area 4: the stream server is open only while it runs, only on the chosen address, and only for the right token.
final class BugHuntX6ServerTests: XCTestCase {
    private func connects(_ host: String, _ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; inet_pton(AF_INET, host, &addr.sin_addr)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
    }

    private func localAddresses() -> [String] {
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { var sin = $0.pointee.sin_addr; inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) }
            out.append(String(cString: buf))
        }
        return out
    }

    func testTheServerAnswersOnlyWhileRunningOnlyOnTheChosenAddress() async throws {
        let server = StreamServer(store: StreamStore())
        XCTAssertFalse(connects("127.0.0.1", 9), "nothing before start")
        try await server.start(host: "127.0.0.1")
        let port = UInt16(server.port)
        XCTAssertTrue(connects("127.0.0.1", port))
        for other in localAddresses() where other != "127.0.0.1" {
            XCTAssertFalse(connects(other, port), "listening on \(other) too")
        }
        // A wrong token and a path outside the token get nothing.
        XCTAssertEqual(server.respond(to: StreamRequest(method: "GET", path: "/wrong/playlist.m3u8", headers: [:])).status, 404)
        XCTAssertEqual(server.respond(to: StreamRequest(method: "GET", path: "/", headers: [:])).status, 404)
        XCTAssertEqual(server.respond(to: StreamRequest(method: "GET", path: "/../../etc/passwd", headers: [:])).status, 404)
        server.stop()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(connects("127.0.0.1", port), "the port is still open after stop")
        server.stop()   // twice is safe
    }

    func testStartingTwiceAndStoppingInAStormLeavesNothingOpen() async throws {
        var ports: [UInt16] = []
        for _ in 0..<30 {
            let server = StreamServer(store: StreamStore())
            try await server.start(host: "127.0.0.1")
            ports.append(UInt16(server.port))
            if Bool.random() { _ = try? await server.start(host: "127.0.0.1") }
            server.stop()
        }
        try await Task.sleep(for: .milliseconds(500))
        for p in ports { XCTAssertFalse(connects("127.0.0.1", p), "port \(p) left open") }
    }

    func testAnAddressThatIsNotOurOwnFailsToStartAndLeavesNothingOpen() async throws {
        let server = StreamServer(store: StreamStore())
        do { try await server.start(host: "203.0.113.77"); XCTFail("started on an address this Mac does not have"); server.stop() } catch {}
        XCTAssertEqual(server.port, 0)
    }
}
