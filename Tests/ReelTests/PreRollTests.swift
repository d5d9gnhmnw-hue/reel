import CFFmpeg
import XCTest
@testable import Reel

/// Record from 30 seconds ago: the kept stretch is bounded in time and bytes, comes out first in the file, and the file plays.
final class PreRollTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-preroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func packet(_ size: Int) -> UnsafeMutablePointer<AVPacket> {
        let p = av_packet_alloc()!
        av_new_packet(p, Int32(size))
        return p
    }

    func testTheKeptStretchStaysNearTheSpanAndStartsOnAPicture() {
        let pre = PreRoll(seconds: 3, maxBytes: 1 << 30)
        for i in 0..<200 {      // 25 pictures a second for 8 s, a key picture every second
            pre.add(packet(1000), micro: Int64(i) * 40_000, keyVideo: i % 25 == 0, hasVideo: true)
        }
        XCTAssertGreaterThanOrEqual(pre.seconds, 3)
        XCTAssertLessThan(pre.seconds, 4.1, "the span is the asked seconds plus at most the gap to the picture that can start a file")
        XCTAssertLessThan(pre.bytes, 110_000)
        let kept = pre.drain(hasVideo: true)
        XCTAssertEqual(kept.first.map { $0.pointee.size }, 1000)
        XCTAssertTrue(pre.isEmpty)
        for p in kept { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
    }

    func testTheByteCapHoldsEvenWhenNoPictureEverStartsAFile() {
        let pre = PreRoll(seconds: 30, maxBytes: 50_000)
        for i in 0..<1000 { pre.add(packet(1000), micro: Int64(i) * 40_000, keyVideo: false, hasVideo: true) }
        XCTAssertLessThanOrEqual(pre.bytes, 50_000)
        XCTAssertTrue(pre.drain(hasVideo: true).isEmpty, "with no picture to start on, nothing is written from it")
    }

    func testRecordingFromAWhileAgoWritesTheKeptStretchThenTheRest() throws {
        // The 6 s fixture is read faster than real time; writing begins once 4 s of the source have gone by, with 2 s kept.
        let recorder = LiveRecorder(source: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts"), folder: scratch, baseName: "Pre")
        recorder.preRollSeconds = 2
        recorder.beginAfterSourceSeconds = 4
        recorder.start()
        let summary = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60)).get()
        let duration = try MediaProbe.probe(summary.url).duration
        XCTAssertEqual(recorder.keptAtCommit, 2, accuracy: 1.1)
        XCTAssertGreaterThan(duration, 2.3, "the kept 2 s are in the file, plus what came after")
        XCTAssertLessThan(duration, 4.1, "and not the first 4 s that were let go")
        XCTAssertGreaterThan(recorder.peakBufferedBytes, 0)
        XCTAssertLessThan(recorder.peakBufferedBytes, recorder.preRollMaxBytes)
    }

    func testStoppingWhileListeningSavesNothing() throws {
        let recorder = LiveRecorder(source: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts"), folder: scratch, baseName: "Never")
        recorder.preRollSeconds = 30          // never begins: the source ends first
        recorder.start()
        let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60))
        if case .success = result { XCTFail("nothing was asked to be recorded") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).count, 0)
    }
}
