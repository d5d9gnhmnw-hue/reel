import XCTest
@testable import Reel

/// Record: a scheduled stop (time or size) and cutting a long recording into parts, checked by reading the files back.
final class RecordLimitsTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-record-limits-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func record(_ name: String = "pattern-mpeg2-mp2.ts", _ edit: (LiveRecorder) -> Void) throws -> LiveRecorder.Summary {
        let recorder = LiveRecorder(source: root.appendingPathComponent("Fixtures/\(name)"), folder: scratch, baseName: "Rec")
        edit(recorder)
        recorder.start()
        let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60), "the recording did not finish")
        return try result.get()
    }

    func testWithoutLimitsOneFileAndNoReason() throws {
        let s = try record { _ in }
        XCTAssertEqual(s.parts.count, 1)
        XCTAssertNil(s.stoppedBecause)
        XCTAssertEqual(try MediaProbe.probe(s.url).duration, 6, accuracy: 0.6)
    }

    func testATimeLimitEndsTheRecordingAndSaysWhy() throws {
        let s = try record { $0.stopAfterSeconds = 2 }
        XCTAssertNotNil(s.stoppedBecause)
        XCTAssertTrue(s.stoppedBecause?.contains("time limit") == true, s.stoppedBecause ?? "")
        let d = try MediaProbe.probe(s.url).duration
        XCTAssertEqual(d, 2, accuracy: 0.6)
        XCTAssertLessThan(d, 3.5, "it stopped long before the 6 s the source holds")
    }

    func testASizeLimitEndsTheRecordingNearTheLimit() throws {
        let full = try record { _ in }
        let limit = full.bytes / 3
        let s = try record { $0.stopAfterBytes = limit }
        XCTAssertTrue(s.stoppedBecause?.contains("size limit") == true, s.stoppedBecause ?? "")
        XCTAssertGreaterThanOrEqual(s.bytes, limit)
        XCTAssertLessThan(s.bytes, limit + full.bytes / 4, "a few packets over the limit at most")
    }

    func testALongRecordingIsCutIntoPartsThatAllPlayAndStartNearZero() throws {
        let s = try record { $0.segmentSeconds = 1 }
        XCTAssertGreaterThanOrEqual(s.parts.count, 4, "6 s in parts of about 1 s (they start on a picture, so a part runs a little over)")
        XCTAssertTrue(s.parts[0].lastPathComponent.contains("part 01"), s.parts[0].lastPathComponent)
        var total = 0.0
        for part in s.parts {
            let info = try MediaProbe.probe(part)
            XCTAssertNotNil(info.primaryVideo, part.lastPathComponent)
            XCTAssertLessThan(info.duration, 2.2, part.lastPathComponent)
            total += info.duration
        }
        XCTAssertEqual(total, 6, accuracy: 1.2, "nothing lost between the parts")
        let names = Set(s.parts.map(\.lastPathComponent))
        XCTAssertEqual(names.count, s.parts.count, "every part has its own name")
    }

    func testPartsAndALimitTogether() throws {
        let s = try record { $0.segmentSeconds = 1; $0.stopAfterSeconds = 3 }
        XCTAssertGreaterThanOrEqual(s.parts.count, 2)
        XCTAssertLessThanOrEqual(s.parts.count, 4)
        XCTAssertNotNil(s.stoppedBecause)
    }
}
