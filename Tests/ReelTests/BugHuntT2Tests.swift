import XCTest
@testable import Reel

/// Bug hunt T, attempts 2 to 5: the new recorder limits and the address list, each against the awkward input.
final class BugHuntT2Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-hunt-t2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func record(_ source: URL, _ edit: (LiveRecorder) -> Void) throws -> LiveRecorder.Summary {
        let recorder = LiveRecorder(source: source, folder: scratch, baseName: "Rec")
        edit(recorder)
        recorder.start()
        return try XCTUnwrap(recorder.waitUntilFinished(timeout: 60)).get()
    }

    private func startTime(_ url: URL) throws -> Double {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg.replacingOccurrences(of: "ffmpeg", with: "ffprobe"))
        p.arguments = ["-v", "error", "-show_entries", "format=start_time", "-of", "csv=p=0", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// Attempt 2: every part after the first starts near zero, not at its place in the whole recording.
    func testEveryPartStartsNearZero() throws {
        let s = try record(root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")) { $0.segmentSeconds = 1 }
        for part in s.parts {
            let start = try startTime(part)
            XCTAssertLessThan(start, 0.6, "\(part.lastPathComponent) starts at \(start) s")
        }
    }

    /// Attempt 3: a sound-only source is cut into parts too (there is no picture to wait for).
    func testASoundOnlySourceIsCutIntoParts() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let mp3 = try Fixtures.make("hunt-t2-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 6)
        let s = try record(mp3) { $0.segmentSeconds = 2 }
        XCTAssertGreaterThanOrEqual(s.parts.count, 2, "6 s of sound in parts of 2 s")
        for part in s.parts { XCTAssertGreaterThan(try MediaProbe.probe(part).duration, 0.5, part.lastPathComponent) }
    }

    /// Attempt 4: the size limit counts every part, not just the one being written.
    func testTheSizeLimitCountsAllParts() throws {
        let source = root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")
        let full = try record(source) { _ in }
        let limit = full.bytes / 2
        let s = try record(source) { $0.segmentSeconds = 1; $0.stopAfterBytes = limit }
        XCTAssertGreaterThanOrEqual(s.bytes, limit)
        XCTAssertLessThan(s.bytes, limit + full.bytes / 3, "stopped near the limit over all parts (\(s.bytes) of \(limit))")
        XCTAssertTrue(s.stoppedBecause?.contains("size limit") == true, s.stoppedBecause ?? "nil")
    }

    /// Attempt 5: a secret with a plus sign, a percent escape or a space comes back exactly as it was typed.
    func testASecretWithSpecialCharactersComesBackExactly() {
        let store = MemoryTokenStore()
        let history = StreamHistory(defaults: MemoryDefaults(), secrets: store)
        let original = "https://cdn.test/a.m3u8?token=ab%2Bcd%3D%3D&x=1"
        history.note(URL(string: original)!)
        XCTAssertEqual(history.resolved(history.entries[0]), original)
        let plus = "https://cdn.test/b.m3u8?sig=a+b/c=="
        history.note(URL(string: plus)!)
        XCTAssertEqual(history.resolved(history.entries[0]), plus)
    }
}
