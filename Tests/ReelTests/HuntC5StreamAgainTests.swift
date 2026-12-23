import XCTest
@testable import Reel

/// A live stream that is opened again: nothing twice from a broadcast in pieces, everything from a station that counts from zero.
final class HuntC5StreamAgainTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!
    private var server: StubServer!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("c5again")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// One-second HLS pieces of a `count` second broadcast.
    private func serve(count: Int, _ list: @escaping @Sendable () -> String?) throws {
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(count)", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
                       "-f", "segment", "-segment_time", "1", "-segment_format", "mpegts", "-y", scratch.appendingPathComponent("s%02d.ts").path])
        let server = server!
        for n in 0..<count {
            let piece = try Data(contentsOf: scratch.appendingPathComponent(String(format: "s%02d.ts", n)))
            server.route("/s\(n).ts") { _, conn in server.respond(conn, type: "video/mp2t", body: piece); conn.close() }
        }
        server.route("/live.m3u8") { _, conn in
            if let text = list() { server.respond(conn, type: "application/vnd.apple.mpegurl", text: text) } else { server.respond(conn, status: "404 Not Found", type: "text/plain", text: "") }
            conn.close()
        }
    }

    private static func playlist(_ range: Range<Int>) -> String {
        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(range.lowerBound)\n" + range.map { "#EXTINF:1.0,\ns\($0).ts\n" }.joined()
    }

    private func record(endRetry: TimeInterval, wait: TimeInterval) throws -> (summary: LiveRecorder.Summary, ended: Bool, seconds: Double) {
        let r = LiveRecorder(source: server.base("/live.m3u8"), folder: folder, baseName: "hls")
        r.endRetrySeconds = endRetry
        r.holdReloads = 6
        r.start()
        let own = r.waitUntilFinished(timeout: wait)
        let summary = try XCTUnwrap(own ?? r.stop(timeout: 10), "hang").get()
        return (summary, own != nil, try MediaProbe.probe(summary.url).duration)
    }

    func testABroadcastLeftStandingWithoutAnEndMarkIsRecordedOnceAndEnds() throws {
        try serve(count: 6) { Self.playlist(0..<6) }
        let (summary, ended, seconds) = try record(endRetry: 8, wait: 60)
        XCTAssertTrue(ended, "it went on recording")
        XCTAssertLessThan(seconds, 5, "the last pieces were recorded more than once")
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage)
    }

    func testAHiccupOfAnHLSBroadcastRecordsNothingTwice() throws {
        let zero = Date(), missed = StubServer.Counter()
        try serve(count: 18) {
            let t = Date().timeIntervalSince(zero)
            if t > 6, missed.next() <= 2 { return nil }
            let newest = min(18, 5 + Int(t))
            return Self.playlist(max(0, newest - 6)..<newest) + (newest >= 18 ? "#EXT-X-ENDLIST\n" : "")
        }
        let (_, _, seconds) = try record(endRetry: 20, wait: 60)
        // Joined at piece 2 or later: at most 16 s of broadcast existed.
        XCTAssertLessThanOrEqual(seconds, 16.6, "stretches were recorded twice")
        XCTAssertGreaterThan(seconds, 8, "the rest of the broadcast is missing")
    }

    /// Internet radio whose clock starts at zero on each connection, away while FFmpeg's own retry is refused.
    func testAStationThatCountsFromZeroGoesOnAfterAnOutage() throws {
        let song = scratch.appendingPathComponent("r.mp3")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=duration=8", "-c:a", "libmp3lame", "-b:a", "64k", "-y", song.path])
        let data = try Data(contentsOf: song)
        let counter = StubServer.Counter()
        server.route("/radio") { _, conn in
            let n = counter.next()
            guard n == 1 || n == 3 else { _ = conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
            if conn.send("HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nicy-name: Test\r\nicy-br: 64\r\nConnection: close\r\n\r\n") { _ = conn.send(data) }
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/radio"), folder: folder, baseName: "radio")
        r.endRetrySeconds = 6
        r.start()
        let summary = try XCTUnwrap(r.waitUntilFinished(timeout: 60) ?? r.stop(timeout: 10), "hang").get()
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 14, "what the station sent after the outage is missing")
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage)
    }
}
