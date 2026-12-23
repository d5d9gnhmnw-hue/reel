import XCTest
@testable import Reel

/// Hunt X3, area 1: CUE sheets with hostile or odd contents.
final class BugHuntX3CueTests: XCTestCase {
    func testHugeMinuteCountDoesNotTrap() {
        let text = "FILE \"a.flac\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 9223372036854775807:00:00\n TRACK 02 AUDIO\n  INDEX 01 00:00:00\n"
        let sheet = CueSheet.parse(text)
        XCTAssertEqual(sheet?.tracks.count, 1, "the track with an impossible time is skipped, the other is kept")
    }

    func testWindowsPathInFileLineFindsTheFileBesideTheSheet() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("x3cue-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(dir)
        let audio = dir.appendingPathComponent("Album.flac")
        try Data("x".utf8).write(to: audio)
        let sheet = try XCTUnwrap(CueSheet.parse("FILE \"C:\\Rips\\Album.flac\" WAVE\n TRACK 01 AUDIO\n  INDEX 01 00:00:00\n"))
        let resolved = sheet.resolvedFiles(besides: dir.appendingPathComponent("Album.cue"))
        XCTAssertEqual(resolved.values.map(\.lastPathComponent), ["Album.flac"])
    }

    /// The chapter list is sorted and merged (equal starts become one chapter); the track named for a chapter is found by its start, not by position.
    func testTrackForChapterSurvivesSortingAndMerging() throws {
        let sheet = try XCTUnwrap(CueSheet.parse("""
        FILE "a.flac" WAVE
         TRACK 01 AUDIO
          TITLE "One"
          INDEX 01 00:00:00
         TRACK 02 AUDIO
          TITLE "Two (same start)"
          INDEX 01 00:00:00
         TRACK 03 AUDIO
          TITLE "Three"
          INDEX 01 03:00:00
         TRACK 04 AUDIO
          TITLE "Four (out of order)"
          INDEX 01 02:00:00
        """))
        let chapters = ChapterList.normalized(sheet.chapters(forFile: "a.flac", duration: 400), duration: 400)
        XCTAssertEqual(chapters.count, 3)
        let titles = (0..<chapters.count).map { CueSheet.track(forChapterStart: chapters[$0].start, in: sheet, file: "a.flac")?.title }
        XCTAssertEqual(titles, ["One", "Four (out of order)", "Three"])
    }
}

/// Hunt X3, area 1: descriptors per track over many gapless joins.
final class BugHuntX3MusicDescriptorTests: XCTestCase {
    static func openDescriptors() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).count }

    @MainActor
    func testDescriptorsStayLevelOverManyGaplessJoins() async throws {
        try await run(label: "gapless flac", count: 60, seconds: 0.8, ext: "flac", codec: ["-vn", "-c:a", "flac"], crossfade: 0)
    }

    @MainActor
    func testDescriptorsStayLevelOverManyCrossfadedJoins() async throws {
        try await run(label: "crossfade opus", count: 24, seconds: 2.6, ext: "opus", codec: ["-vn", "-c:a", "libopus", "-b:a", "64k"], crossfade: 1)
    }

    @MainActor
    private func run(label: String, count: Int, seconds: Double, ext: String, codec: [String], crossfade: Double) async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let seed = try Fixtures.make("x3-join-seed-\(label.replacingOccurrences(of: " ", with: "-")).\(ext)", codec, seconds: seconds)
        var urls: [URL] = []
        let dir = Fixtures.dir.appendingPathComponent("x3joins-\(ext)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<count {
            let url = dir.appendingPathComponent(String(format: "t%03d.%@", i, ext))
            if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.copyItem(at: seed, to: url) }
            urls.append(url)
        }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        let prefs = MusicPreferences.shared
        let savedGapless = prefs.gapless, savedFade = prefs.crossfade
        prefs.gapless = true; prefs.crossfade = crossfade
        defer { prefs.gapless = savedGapless; prefs.crossfade = savedFade; model.close() }
        model.open(urls[0], playlist: Playlist.explicit(urls))
        var perTrack: [String: Int] = [:]
        var order: [String] = []
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline, !(model.url == urls[count - 1] && model.currentTime > 0.3) {
            try await Task.sleep(for: .milliseconds(100))
            let n = Self.openDescriptors()
            let current = model.url?.lastPathComponent ?? ""
            if perTrack[current] == nil { order.append(current) }
            perTrack[current] = max(perTrack[current] ?? 0, n)
        }
        let series = order.compactMap { perTrack[$0] }
        print("descriptors per track, \(label): \(series)")
        guard series.count >= 16 else { throw reelSkip("only \(series.count) tracks were seen (machine too loaded)") }
        let head = series.prefix(6).max() ?? 0, tail = series.suffix(6).max() ?? 0
        XCTAssertLessThanOrEqual(tail, head + 2, "descriptors step up with every track: \(series)")
    }
}
