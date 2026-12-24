import XCTest
@testable import Reel

/// The third full run of 1.0.10 ended with a test process that was gone without a word: no failed assertion, no crash report. macOS refuses
/// SO_NOSIGPIPE on an accepted connection that the other side has already reset, and the next write then ends the whole process (SIGPIPE).
/// The option has to be on the listening socket, from which every connection inherits it.
final class HuntW9BrokenPipeTests: XCTestCase {
    /// Sends a request and resets the connection at once, as an open that is called off does.
    private static func askAndReset(_ port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var on: Int32 = 1, now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { return }
        let request = "GET /a HTTP/1.1\r\nHost: x\r\n\r\n"
        _ = request.withCString { send(fd, $0, strlen($0), 0) }
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
    }

    func testAConnectionThatIsResetAtOnceDoesNotEndTheProcess() throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/a") { _, connection in
            for _ in 0..<4 { connection.send(Data(repeating: 65, count: 2000)) }
            connection.close()
        }
        let port = server.port
        DispatchQueue.concurrentPerform(iterations: 8) { _ in for _ in 0..<250 { Self.askAndReset(port) } }
        XCTAssertGreaterThan(server.requests.count, 0, "no request was read, so nothing was tried")
    }
}
