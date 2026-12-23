import AVFoundation
import XCTest
@testable import Reel

/// Recordings that stop writing, end by a lost connection or by an error.
final class HuntC5LiveFileTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("c5livefile") }
    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    /// Sound only, so no video encoder is involved. The append sits, as it does behind an encoder that does not answer.
    func testARecordingThatTakesNothingAnyMoreIsSaidAndStopReturns() async throws {
        let recorder = LiveFileRecorder(folder: scratch, baseName: "stall", audioOnly: true)
        recorder.stallLimit = 0.5
        recorder.finishLimit = 1
        recorder.appendHook = { try? await Task.sleep(for: .seconds(8)) }
        for i in 0..<10 {
            let sample = try XCTUnwrap(SyntheticMedia.audioSample(time: CMTime(value: CMTimeValue(i * 960), timescale: 48_000)))
            recorder.liveSource(didOutputAudio: sample)
        }
        try await Task.sleep(for: .seconds(1.2))
        recorder.checkStalled()
        XCTAssertEqual(recorder.failure, LiveFileRecorder.stalledMessage)
        let answered = expectation(description: "stop answers")
        let began = Date()
        recorder.stop { _ in answered.fulfill() }
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        try await Task.sleep(for: .seconds(8))   // the held appends end before the test does
    }
}

@MainActor
final class HuntC5StreamRecordTests: XCTestCase {
    private var server: StubServer!
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("c5stream")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func broadcast() throws -> Data {
        let file = scratch.appendingPathComponent("broadcast.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p",
                       "-f", "mpegts", "-y", file.path])
        return try Data(contentsOf: file)
    }

    /// No length: a live feed. What each connection gets is chosen by its number; nil is a refusal.
    private func live(_ plan: @escaping @Sendable (Int) -> Data?) {
        let counter = StubServer.Counter()
        server.route("/live.ts") { _, conn in
            guard let data = plan(counter.next()) else { _ = conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            _ = conn.send(data)
            conn.close()
        }
    }

    func testALostConnectionThatLooksLikeTheEndGoesOnInTheSameRecording() throws {
        let data = try broadcast()
        let half = data.count / 2 / 188 * 188
        // The first half; FFmpeg's own retry in place is refused (an outage); then the second half; refused again; then all of it from the start.
        let answers: [Data?] = [data.subdata(in: 0..<half), nil, data.subdata(in: half..<data.count), nil]
        live { n in n <= answers.count ? answers[n - 1] : data }
        let r = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        r.endRetrySeconds = 20
        r.start()
        let outcome = r.waitUntilFinished(timeout: 60) ?? r.stop(timeout: 10)
        print("C5 requests \(server.requests.count)")
        let summary = try XCTUnwrap(outcome, "hang").get()
        XCTAssertEqual(summary.reconnects, 1, "the recording ended at the lost connection")
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage, "sent again from the start: the recording ended, or the connection was lost")
        XCTAssertEqual(summary.parts.count, 1)
        let seconds = try MediaProbe.probe(summary.url).duration
        XCTAssertGreaterThan(seconds, 6, "the rest of the broadcast is missing")
        XCTAssertLessThan(seconds, 14, "nothing was recorded twice")
    }

    func testAStreamThatStaysGoneIsSaidToBeLost() throws {
        let data = try broadcast()
        live { n in n == 1 ? data : nil }
        let r = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        r.endRetrySeconds = 2
        r.start()
        let summary = try XCTUnwrap(r.waitUntilFinished(timeout: 40) ?? r.stop(timeout: 10), "hang").get()
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage)
        XCTAssertNotNil(try? MediaProbe.probe(summary.url))
    }

    func testARecordingEndedByAnErrorIsStillShownInTheFinder() throws {
        let r = LiveRecorder(source: X5.fixture("pattern-mpeg2-mp2.ts"), folder: folder, baseName: "kept")
        r.maximumReconnects = 0
        r.simulatedReadFailuresAfter = [40]
        r.start()
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 40), "hang")
        guard case .failure = result else { return XCTFail("\(result)") }
        let kept = try XCTUnwrap(r.parts.first)
        let owner = NSObject()
        RecordingRegistry.shared.liveFinished(ObjectIdentifier(owner), result: result, recorder: r)
        XCTAssertEqual(RecordingRegistry.shared.lastRecording, kept)
    }
}
