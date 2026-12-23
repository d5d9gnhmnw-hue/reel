import CFFmpeg
import XCTest
@testable import Reel

/// Lane I2: the log after a network address was opened (audit-INPUT finding 13). Loopback only.
final class HuntI2LogTests: XCTestCase {
    private func logged(_ marker: String) -> [String] { LogStore.shared.snapshot().map(\.message).filter { $0.contains(marker) } }

    /// Opening any network address, here one that answers 404 on this Mac.
    private func openANetworkAddress() throws {
        let server = try StubServer()
        defer { server.stop() }
        _ = try? MediaProbe.open(server.base("/nothing.ts"), interrupt: IOInterruptToken())
    }

    func testMessagesStillReachTheLogAfterANetworkAddress() throws {
        _ = FFmpeg.configure
        try openANetworkAddress()
        let marker = "i2-marker-\(UUID().uuidString.prefix(8))"
        reel_log_emit(AV_LOG_ERROR, marker)
        XCTAssertEqual(logged(marker).count, 1)
    }

    func testReconnectsAreStillCounted() throws {
        _ = FFmpeg.configure
        try openANetworkAddress()
        _ = ReconnectLog.take()
        reel_log_emit(AV_LOG_WARNING, "Will reconnect at 5 in 0 second(s), error=End of file.")
        XCTAssertEqual(ReconnectLog.take(), 1)
    }

    func testPasswordsAndRequestHeadersAreBlankedBeforeTheyAreKept() throws {
        _ = FFmpeg.configure
        try openANetworkAddress()
        let marker = "i2-secret-\(UUID().uuidString.prefix(8))"
        reel_log_emit(AV_LOG_ERROR, "\(marker) Opening 'http://owner:SECRETPW@127.0.0.1/x?token=SECRETTOK' failed")
        reel_log_emit(AV_LOG_ERROR, "\(marker) Authorization: Basic U0VDUkVUUFc=")
        reel_log_emit(AV_LOG_ERROR, "\(marker) header: Set-Cookie: id=SECRETCOOKIE; Path=/")
        let lines = logged(marker)
        XCTAssertEqual(lines.count, 3)
        for line in lines {
            XCTAssertFalse(line.contains("SECRET") || line.contains("U0VDUkVUUFc") || line.contains("owner"), line)
        }
    }
}
