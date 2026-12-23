import Foundation
import XCTest
@testable import Reel

/// Hunt H2: Stop Casting lets go of the connection to the Chromecast even though the caller drops the client at once.
final class HuntH2CastCloseTests: XCTestCase {
    private final class SpyTransport: CastTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var closes = 0
        var closeCount: Int { lock.withLock { closes } }
        func open(timeout: TimeInterval) async throws {}
        func send(_ data: Data) {}
        func setHandlers(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {}
        func close() { lock.withLock { closes += 1 } }
    }

    private func waitForClose(_ spy: SpyTransport) async {
        let end = Date().addingTimeInterval(3)
        while spy.closeCount == 0, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testStopAndCloseClosesTheConnectionWhenTheCallerLetsGoAtOnce() async throws {
        let spy = SpyTransport()
        var client: CastClient? = CastClient(transport: spy)
        try await client?.connect()
        client?.stopAndClose()
        client = nil
        await waitForClose(spy)
        XCTAssertEqual(spy.closeCount, 1, "the connection to the Chromecast was never closed")
    }

    func testCloseClosesTheConnectionWhenTheCallerLetsGoAtOnce() async {
        // Several tries: the drop races the client's own queue.
        for round in 0..<50 {
            let spy = SpyTransport()
            var client: CastClient? = CastClient(transport: spy)
            client?.close()
            client = nil
            await waitForClose(spy)
            XCTAssertEqual(spy.closeCount, 1, "round \(round): the connection was never closed")
            if spy.closeCount != 1 { break }
        }
    }
}
