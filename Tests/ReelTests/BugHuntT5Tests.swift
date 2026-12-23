import XCTest
@testable import Reel

/// Hunt over Convert batch, pause, sound language and pre-roll: guard tests for the edges.
@MainActor
final class BugHuntT5Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-hunt-t5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    func testPreRollTogetherWithPartsGivesPlayableParts() throws {
        let recorder = LiveRecorder(source: root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts"), folder: scratch, baseName: "Rp")
        recorder.preRollSeconds = 3
        recorder.beginAfterSourceSeconds = 3
        recorder.segmentSeconds = 1
        recorder.start()
        let s = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60)).get()
        XCTAssertGreaterThanOrEqual(s.parts.count, 3)
        for part in s.parts {
            let info = try MediaProbe.probe(part)
            XCTAssertGreaterThan(info.duration, 0.3)
            XCTAssertNotNil(info.primaryVideo)
        }
    }

    func testPreRollWithASoundOnlySourceWorksAndStartsFromTheKeptSound() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let tone = scratch.appendingPathComponent("tone.mka")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=500:sample_rate=48000", "-t", "6", "-c:a", "libopus", tone.path]
        try p.run(); p.waitUntilExit()
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let recorder = LiveRecorder(source: tone, folder: out, baseName: "Snd")
        recorder.preRollSeconds = 2
        recorder.beginAfterSourceSeconds = 4
        recorder.start()
        let s = try XCTUnwrap(recorder.waitUntilFinished(timeout: 60)).get()
        let d = try MediaProbe.probe(s.url).duration
        XCTAssertGreaterThan(d, 2.0)
        XCTAssertLessThan(d, 4.2)
    }

    func testABatchIntoTheSourcesOwnFolderNeverOverwritesTheOriginal() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let src = scratch.appendingPathComponent("clip.mp4")
        try FileManager.default.copyItem(at: root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4"), to: src)
        let template = ConvertRequest(source: src, destination: scratch.appendingPathComponent("x"), preset: .keepQuality)
        let planned = ConvertBatchPlanner.requests(template: template, sources: [src], folder: scratch)
        let destination = try XCTUnwrap(planned.items.first?.request.destination)
        XCTAssertNotEqual(destination.standardizedFileURL, src.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAnUnreadableFileInABatchIsReportedNotFatal() throws {
        let junk = scratch.appendingPathComponent("junk.mp4")
        try Data(repeating: 7, count: 2000).write(to: junk)
        let good = root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        let template = ConvertRequest(source: good, destination: scratch.appendingPathComponent("x"), preset: .keepQuality)
        let planned = ConvertBatchPlanner.requests(template: template, sources: [junk, good], folder: scratch.appendingPathComponent("o", isDirectory: true))
        XCTAssertEqual(planned.items.count, 1)
        XCTAssertEqual(planned.skipped.map(\.name), ["junk"])
        let batch = ConversionBatch(jobs: [], skipped: planned.skipped)
        XCTAssertEqual(batch.summaryText, "0 of 1 converted · 1 not started (junk: Reel cannot read this file)")
    }

    func testPausingAFinishedOrCancelledJobDoesNothing() {
        let queue = ConversionQueue()
        queue.runner = { _, _ in throw ConvertError.failed("x") }
        let job = queue.enqueue(ConvertRequest(source: root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4"), destination: scratch.appendingPathComponent("p.mp4"), preset: .keepQuality))
        queue.cancel(job)
        queue.pause(job)
        XCTAssertFalse(job.isPaused)
        XCTAssertFalse(job.pauseGate.isPaused)
        queue.resume(job)
    }
}
