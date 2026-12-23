import XCTest
@testable import Reel

/// Lane O3, audit finding 6: a second reconnect, or a new part after one reconnect, must not use the first (closed and freed) connection.
@MainActor
final class HuntO3RecorderTests: XCTestCase {
    private var scratch: URL!
    private var folder: URL!
    private var server: StubServer!
    private var stream: Data!

    override func setUpWithError() throws {
        scratch = try X5.scratch("o3recorder")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = scratch.appendingPathComponent("a.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=16", "-f", "lavfi", "-i", "sine=d=16:sample_rate=48000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-b:v", "3000k", "-c:a", "aac", "-f", "mpegts", "-y", url.path])
        stream = try Data(contentsOf: url)
        server = try StubServer()
    }

    override func tearDownWithError() throws {
        server?.stop()
        try? FileManager.default.removeItem(at: scratch)
    }

    /// The whole broadcast to every connection.
    private func serve(_ path: String) {
        let data = stream!
        server.route(path) { _, conn in
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var offset = 0
            while offset < data.count {
                let end = min(data.count, offset + 9400)
                if !conn.send(data[offset..<end]) { break }
                offset = end
            }
            conn.close()
        }
    }

    private func record(_ path: String, failingAfter: [Int], segment: Double?) throws -> LiveRecorder.Summary {
        let r = LiveRecorder(source: server.base(path), folder: folder, baseName: "rec")
        r.segmentSeconds = segment
        r.simulatedReadFailuresAfter = failingAfter
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 60) ?? r.stop(timeout: 12), "hang")
        print("O3 recorder: \(result), requests \(server.requests.count)")
        return try result.get()
    }

    private func assertPartsOpen(_ summary: LiveRecorder.Summary) throws {
        for file in summary.parts {
            let info = try MediaProbe.probe(file)
            XCTAssertEqual(info.streams.map(\.codecName), ["h264", "aac"], file.lastPathComponent)
        }
    }

    func testASecondReconnectDoesNotUseTheFirstConnection() throws {
        serve("/two.ts")
        let summary = try record("/two.ts", failingAfter: [100, 200], segment: nil)
        XCTAssertEqual(summary.reconnects, 2)
        XCTAssertNil(summary.stoppedBecause)
        try assertPartsOpen(summary)
    }

    func testANewPartAfterAReconnectDoesNotUseTheFirstConnection() throws {
        serve("/parts.ts")
        let summary = try record("/parts.ts", failingAfter: [100], segment: 6)
        XCTAssertEqual(summary.reconnects, 1)
        XCTAssertGreaterThanOrEqual(summary.parts.count, 2, "a new part must start after the reconnect")
        try assertPartsOpen(summary)
    }
}
