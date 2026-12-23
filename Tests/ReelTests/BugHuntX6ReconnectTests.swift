import XCTest
@testable import Reel

/// Hunt X6, area 6a: a live stream from a server that ignores Range and hangs up after a few kilobytes made FFmpeg's http reconnect
/// loop with a zero delay (14,000 log lines in 40 s in the earlier hunt). The player must slow down and give up.
@MainActor
final class BugHuntX6ReconnectTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        server = try StubServer()
    }
    override func tearDown() { server?.stop() }

    func testAServerThatIgnoresRangeAndHangsUpIsNotHammered() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 20)
        let data = try Data(contentsOf: file.url)
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 1880
        b.dropAfter = 60_000          // enough for the stream to open, then hang up on every connection
        b.dropConnections = 1_000_000
        server.serve("/live.ts", data: data, b)
        let demuxer = try Demuxer(url: server.base("/live.ts"))
        let started = Date()
        var packets = 0
        var failed: Int32?
        while Date().timeIntervalSince(started) < 12 {
            switch demuxer.readPacket() {
            case .packet: packets += 1
            case .endOfStream: failed = 0
            case .failure(let code): failed = code
            }
            if failed != nil { break }
        }
        let connections = server.requests.count
        let reconnects = demuxer.network?.snapshot().reconnects ?? -1
        print("X6 reconnect storm: \(connections) connections, \(reconnects) counted reconnects, \(packets) packets, failed=\(String(describing: failed)) after \(Date().timeIntervalSince(started)) s")
        XCTAssertLessThanOrEqual(connections, 20, "the reader hammered the server: \(connections) connections in 12 s")
    }

    func testTheGovernorBacksOffThenGivesUpButLeavesAnOccasionalDropAlone() {
        let g = ReconnectGovernor()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var waits: [Double] = []
        var verdict = ReconnectGovernor.Verdict.proceed
        for i in 0..<20 {
            verdict = g.note(reconnects: 1, now: t0.addingTimeInterval(Double(i) * 0.01))
            if case .wait(let s) = verdict { waits.append(s) }
            if verdict == .giveUp { break }
        }
        XCTAssertEqual(verdict, .giveUp, "a burst of reconnects ends the read")
        XCTAssertEqual(waits.count, ReconnectGovernor.limit - 1)
        XCTAssertEqual(waits, waits.sorted(), "the waits only grow")
        XCTAssertLessThanOrEqual(waits.max() ?? 0, ReconnectGovernor.longestWait)
        // One drop every 20 s, for an hour, is a flaky link and not a storm.
        let h = ReconnectGovernor()
        for i in 0..<180 { XCTAssertNotEqual(h.note(reconnects: 1, now: t0.addingTimeInterval(Double(i) * 20)), .giveUp, "drop \(i)") }
        // A huge count in one read does not overflow or hang.
        XCTAssertEqual(ReconnectGovernor().note(reconnects: Int.max, now: t0), .giveUp)
        XCTAssertEqual(ReconnectGovernor().note(reconnects: 0, now: t0), .proceed)
        XCTAssertEqual(ReconnectGovernor().note(reconnects: -3, now: t0), .proceed)
    }
}
