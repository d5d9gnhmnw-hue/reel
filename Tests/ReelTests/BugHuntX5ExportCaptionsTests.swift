import Darwin
import XCTest
@testable import Reel

/// Hunt X5, part 2b: Subtitles ▸ Export Captions on its failure paths and at a scale of six hours.
@MainActor
final class BugHuntX5ExportCaptionsTests: CaptionCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("capexport") }
    override func tearDownWithError() throws {
        chmod(scratch.path, 0o755)
        try? FileManager.default.removeItem(at: scratch)
    }

    private func model() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .extended
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.isMuted = true
        m.open(fixture("cc-708.ts"), autoplay: false)
        spin(10) { m.status == .ready }
        return m
    }

    private func timecode(_ seconds: Int, frame: Int) -> String { String(format: "%02d:%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60, frame) }

    /// A SCC file with one two-second caption every `step` seconds for `hours`.
    private func writeLongSCC(hours: Double, step: Int = 2) throws -> (url: URL, captions: Int) {
        let url = scratch.appendingPathComponent("long.scc")
        var text = "Scenarist_SCC V1.0\n\n"
        var count = 0
        var t = 1
        while Double(t) < hours * 3600 {
            text += "\(timecode(t, frame: 0))\t9420 9420 94ae 94ae 94d0 94d0 c845 4c4c 4f20 d04f d020 4fce 942f 942f\n\n"
            text += "\(timecode(t + 1, frame: 15))\t942c 942c\n\n"
            count += 1
            t += step
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return (url, count)
    }

    private func waitForExport(_ m: PlayerModel, limit: Double = 20) {
        spin(limit, until: { !m.captionExportState.isRunning })
    }

    // MARK: Wording

    func testAnUnwritableDestinationGivesAPlainSentence() throws {
        let m = model()
        defer { m.shutdown() }
        for target in [scratch.appendingPathComponent("no such folder/out.srt"), scratch.appendingPathComponent("locked/out.srt")] {
            let locked = scratch.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            chmod(locked.path, 0o555)
            m.runCaptionExport(video: fixture("cc-708.ts"), source: .channel(.service(1)), to: target)
            waitForExport(m)
            let message = try XCTUnwrap(m.captionExportState.lastError, "no message for \(target.path)")
            print("X5-EXPORT unwritable message: \(message)")
            XCTAssertFalse(message.contains("Subtitles could not be generated"), message)
            XCTAssertFalse(message.contains("sound of this file"), message)
            XCTAssertTrue(message.lowercased().contains("captions"), message)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: locked.path), [], "no temporary file is left behind")
            chmod(locked.path, 0o755)
            m.captionExportState = CaptionExportState()
        }
    }

    func testAChannelWithoutTextSaysSoInPlainWords() throws {
        let m = model()
        defer { m.shutdown() }
        let target = scratch.appendingPathComponent("none.srt")
        m.runCaptionExport(video: fixture("cc-708.ts"), source: .channel(.service(5)), to: target)
        waitForExport(m)
        let message = try XCTUnwrap(m.captionExportState.lastError)
        print("X5-EXPORT empty message: \(message)")
        XCTAssertFalse(message.contains("sound of this file"), message)
        XCTAssertFalse(message.contains("Subtitles could not be generated"), message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Cancel

    func testCancelMidExportLeavesNoFileAndNoTemporaryFile() throws {
        let (scc, _) = try writeLongSCC(hours: 6)
        let target = scratch.appendingPathComponent("cancelled.srt")
        var calls = 0
        XCTAssertThrowsError(try CaptionExport.export(url: fixture("cc-708.ts"), source: .channel(.service(1)), to: target, isCancelled: { calls += 1; return calls > 3 })) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        // A caption file source: the parse is the long part, and the cancel must still be honored before anything is written.
        let started = Date()
        var cancelAfter = Date().addingTimeInterval(0.05)
        XCTAssertThrowsError(try CaptionExport.export(url: scc, source: .file(scc), to: target, isCancelled: { Date() > cancelAfter })) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        cancelAfter = .distantFuture
        print(String(format: "X5-EXPORT cancel of a 6-hour caption file took %.2f s", Date().timeIntervalSince(started)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).sorted(), ["long.scc"], "only the source is in the folder")
    }

    func testCancelFromTheModelStopsAndWritesNothing() throws {
        let m = model()
        defer { m.shutdown() }
        let target = scratch.appendingPathComponent("model-cancel.srt")
        m.runCaptionExport(video: fixture("cc-708.ts"), source: .channel(.service(1)), to: target)
        m.cancelCaptionExport()
        waitForExport(m)
        XCTAssertFalse(m.captionExportState.isRunning)
        XCTAssertNil(m.captionExportState.lastError, "a stop is not an error")
        // Either it finished before the stop landed (a whole file) or it stopped (no file): never a partial one.
        if FileManager.default.fileExists(atPath: target.path) {
            let text = try String(contentsOf: target, encoding: .utf8)
            XCTAssertTrue(text.contains("HELLO 708 POP ON"), "a partial file: \(text.prefix(200))")
        }
    }

    // MARK: Scale

    func testSixHoursOfCaptionsExportInBoundedMemory() throws {
        let (scc, count) = try writeLongSCC(hours: 6)
        let target = scratch.appendingPathComponent("long.srt")
        let before = BugHuntX5CaptionEngineTests.residentMegabytes()
        let started = Date()
        let written = try CaptionExport.export(url: scc, source: .file(scc), to: target)
        let seconds = Date().timeIntervalSince(started)
        let after = BugHuntX5CaptionEngineTests.residentMegabytes()
        let size = (try FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int) ?? 0
        print(String(format: "X5-EXPORT 6 hours: %d captions in, %d entries out, %.2f s, resident %.0f → %.0f MB, output %d KB", count, written, seconds, before, after, size / 1024))
        XCTAssertEqual(written, count)
        XCTAssertLessThan(after - before, 400, "memory grew by \(after - before) MB")
        XCTAssertLessThan(seconds, 60)
    }
}
