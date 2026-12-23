import XCTest
@testable import Reel

/// Round X4: hostile values on the command line.
final class BugHuntX4LaunchTests: XCTestCase {
    private func parse(_ args: [String], stdin: String = "") throws -> LaunchCommand {
        try LaunchParser.parse(args, workingDirectory: "/tmp", exists: { _ in true }, stdin: { stdin })
    }

    /// A start time with twenty digits is a valid number of seconds, and the "stop is not after start" sentence has to print it without trapping.
    func testHugeStartTimeWithEarlierStopIsAnErrorNotACrash() {
        XCTAssertThrowsError(try parse(["--start-time", "100000000000000000000", "--stop-time", "5", "/tmp/a.mkv"])) { error in
            XCTAssertTrue("\(error)".contains("not after"), "\(error)")
        }
    }

    /// `find ~/Movies | reel -` with a few tens of thousands of files makes a request of a few megabytes. The running Reel must still take it:
    /// when it refuses, the sender hears nothing and starts a second copy of the app.
    func testLargeFileListTravelsToTheRunningCopy() throws {
        var options = LaunchOptions()
        options.inputs = (0..<40_000).map { "/Volumes/Archive/Movies/Some Long Folder Name/Movie number \($0).mkv" }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("x4-handoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID().uuidString
        _ = try LaunchHandoff.writeRequest(options, id: id, in: directory)
        let taken = LaunchHandoff.takeRequest(id: id, in: directory)
        XCTAssertEqual(taken?.inputs.count, 40_000, "a 100,000 line list is allowed on the command line, so the hand-over has to carry it")
    }
}

/// Damaged defaults: a huge recording limit must not become a trap when the recorder multiplies it into microseconds or bytes.
@MainActor
final class BugHuntX4RecordLimitTests: XCTestCase {
    func testHugeStoredRecordingLimitsStayInRangeForTheRecorder() throws {
        let suite = "reel-x4-limits-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Int.max / 2, forKey: "export.recordStopMinutes")
        defaults.set(Int.max / 2, forKey: "export.recordStopMegabytes")
        defaults.set(Int.max / 2, forKey: "export.recordPartMinutes")
        let prefs = ExportPreferences(defaults: defaults)
        let recorder = LiveRecorder(source: URL(fileURLWithPath: "/nonexistent.ts"), folder: FileManager.default.temporaryDirectory, baseName: "x")
        prefs.applyRecordingLimits(to: recorder)   // the byte limit is Int64(megabytes) * 1,000,000: overflows when the stored number is huge
        for seconds in [recorder.stopAfterSeconds, recorder.segmentSeconds].compactMap({ $0 }) {
            XCTAssertLessThan(seconds * 1_000_000, 9.0e18, "the recorder turns seconds into Int64 microseconds")
        }
        if let bytes = recorder.stopAfterBytes { XCTAssertGreaterThan(bytes, 0) }
    }
}

/// The address list in the defaults can be anything: damaged, hand-edited, or written by a much older Reel.
final class BugHuntX4AddressListTests: XCTestCase {
    func testAHugeOrUnredactedStoredListIsCappedAndNeverShowsASecret() {
        let defaults = MemoryDefaults()
        var stored = (0..<5000).map { "https://host\($0).example.test/live.m3u8" }
        stored.insert("https://user:hunter2@media.example.test/a.m3u8?token=RAWSECRET&x=1", at: 0)
        stored.insert("https://long.example.test/" + String(repeating: "a", count: 200_000), at: 1)
        defaults.set(stored, forKey: "recentStreams")
        let entries = StreamHistory(defaults: defaults, secrets: MemoryTokenStore()).entries
        XCTAssertLessThanOrEqual(entries.count, StreamHistory.limit, "the sheet lists at most twenty addresses")
        let joined = entries.joined(separator: "\n")
        XCTAssertFalse(joined.contains("RAWSECRET"))
        XCTAssertFalse(joined.contains("hunter2"))
        XCTAssertTrue(entries.allSatisfy { $0.count <= 4096 })
    }
}

final class BugHuntX4RecentDiscsTests: XCTestCase {
    func testAHugeStoredDiscListShowsOnlyTheNewestTen() throws {
        struct Stored: Codable { var path: String; var name: String; var kind: DiscKind; var lastTitle: String? }
        let defaults = MemoryDefaults()
        defaults.set(try JSONEncoder().encode((0..<3000).map { Stored(path: "/Volumes/D\($0)", name: "Disc \($0)", kind: .dvd, lastTitle: nil) }), forKey: "recentDiscs")
        let entries = RecentDiscs(defaults: defaults).entries { _ in true }
        XCTAssertEqual(entries.count, RecentDiscs.limit)
        XCTAssertEqual(entries.first?.path, "/Volumes/D0")
    }
}

/// Chapter times typed into Edit Details.
final class BugHuntX4ChapterTimeTests: XCTestCase {
    func testATimeTypedWithTwentyDigitsDisplaysWithoutTrapping() throws {
        let typed = try XCTUnwrap(ChapterEdit.parseTime("100000000000000000000"))
        XCTAssertFalse(ChapterEdit.timeText(typed).isEmpty)
    }

    func testAFractionThatRoundsUpToTheNextSecondIsWrittenAsThatSecond() throws {
        let text = ChapterEdit.timeText(59.9996)
        XCTAssertEqual(text, "0:01:00")
        XCTAssertEqual(try XCTUnwrap(ChapterEdit.parseTime(text)), 60, accuracy: 0.0005, "the text must read back as the time it shows")
    }
}

/// A clip's caption sidecar has to describe the clip, not the whole source.
@MainActor
final class BugHuntX4ClipSidecarTests: XCTestCase {
    func testTheSidecarOfAClipHoldsOnlyTheClipsCaptionsOnTheClipsClock() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("Fixtures/cc-708.ts")
        try reelSkipUnless(FileManager.default.fileExists(atPath: source.path), "fixture missing")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("x4-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = folder.appendingPathComponent("clip.mp4")
        // The clip is 2.5 s to 5.0 s of the source: "AFTER A GAP" shows at about 2.87 s there, "HELLO 708 POP ON" at 0.4 s.
        let sidecar = try XCTUnwrap(CaptionCarrying.writeSidecar(source: source, beside: clip, from: 2.5, to: 5.0))
        let text = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertTrue(text.contains("AFTER A GAP"), text)
        XCTAssertFalse(text.contains("HELLO 708 POP ON"), "a caption outside the clip does not belong in its sidecar: \(text)")
        XCTAssertTrue(text.contains("00:00:00,3") || text.contains("00:00:00,4"), "the clip's clock starts at its first picture, not at the source's: \(text)")
    }
}

final class BugHuntX4LibraryTextTests: XCTestCase {
    /// A duration read back from a damaged or hand-edited cache file can be any number.
    func testAbsurdDurationsFormatWithoutTrapping() {
        for seconds in [1e30, 9.3e18, Double.greatestFiniteMagnitude] {
            XCTAssertFalse(LibraryText.duration(seconds).isEmpty)
            XCTAssertFalse(LibraryText.durationWords(seconds).isEmpty)
        }
        XCTAssertEqual(LibraryText.durationWords(.nan), "")
    }
}
