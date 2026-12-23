import XCTest
@testable import Reel

/// Regressions from the third player/interface bug hunt.
@MainActor
final class BugHunt3Tests: XCTestCase {
    private func makePrefs() -> Preferences {
        let name = "ReelBugHunt3-\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    private func waitUntil(_ timeout: Double = 10, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func readyModel(_ url: URL, prefs: Preferences) throws -> PlayerModel {
        let model = PlayerModel(preferences: prefs)
        model.open(url, autoplay: false)
        waitUntil { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        return model
    }

    private func clip(_ name: String, seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    /// Mute at volume 0 must not "unmute" into silence while saying 0%.
    func testUnmuteAtZeroVolumeIsAudible() {
        let model = PlayerModel(preferences: makePrefs())
        model.volume = 0
        model.isMuted = true
        model.toggleMute()
        XCTAssertFalse(model.isMuted)
        XCTAssertGreaterThan(model.volume, 0, "unmuting must leave something to hear")
        XCTAssertNotEqual(model.hud?.text, "0%")
    }

    /// A scrub still in progress when playback moves to the next file must not seek that file.
    func testScrubInProgressDoesNotSeekNextFile() throws {
        let first = try clip("hunt3-scrub-a.mp4", seconds: 12)
        let second = try clip("hunt3-scrub-b.mp4", seconds: 6)
        let model = try readyModel(first, prefs: makePrefs())
        defer { model.shutdown() }
        model.beginScrub()
        model.scrub(to: 8)
        model.open(second, autoplay: false)
        waitUntil { model.status == .ready && model.url == second }
        model.endScrub()
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01, "the new file must start at its beginning")
        XCTAssertFalse(model.isScrubbing)
    }

    /// Next Chapter before the first chapter's start goes to the first chapter.
    func testNextChapterBeforeFirstChapter() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let meta = Fixtures.dir.appendingPathComponent("hunt3.ffmeta")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=3000
        END=6000
        title=Late one
        [CHAPTER]
        TIMEBASE=1/1000
        START=6000
        END=9000
        title=Late two
        """.write(to: meta, atomically: true, encoding: .utf8)
        let url = try Fixtures.make("hunt3-chapters.mkv", ["-i", meta.path, "-map_metadata", "2", "-map", "0:v", "-map", "1:a",
                                                         "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 10)
        let model = try readyModel(url, prefs: makePrefs())
        defer { model.shutdown() }
        XCTAssertEqual(model.chapters.count, 2)
        XCTAssertEqual(model.chapters.first?.start ?? -1, 3, accuracy: 0.01)
        model.nextChapter()
        XCTAssertEqual(model.currentTime, 3, accuracy: 0.05)
    }

    /// A long cue is still found after more than 16 shorter cues started after it.
    func testSubtitleLookupFindsLongCueBehindManyShortOnes() {
        let track = SubtitleTrack()
        var cues = [SubtitleCue(start: 0, end: 100, text: "Sign that stays")]
        for i in 0..<40 { cues.append(SubtitleCue(start: Double(i), end: Double(i) + 0.5, text: "line \(i)")) }
        track.add(cues)
        let shown = track.cues(at: 50).compactMap(\.text)
        XCTAssertEqual(shown, ["Sign that stays"])
        // And 20 cues showing at once are all returned.
        let crowd = SubtitleTrack()
        crowd.add((0..<20).map { SubtitleCue(start: Double($0), end: 200, text: "c\($0)") })
        XCTAssertEqual(crowd.cues(at: 100).count, 20)
    }

    /// A bitmap cue left open-ended is still found after many later cues.
    func testSubtitleLookupFindsOpenEndedCue() {
        let track = SubtitleTrack()
        var cues = [SubtitleCue(start: 0, end: .infinity, text: "open")]
        for i in 1..<40 { cues.append(SubtitleCue(start: Double(i), end: Double(i) + 0.5, text: "line \(i)")) }
        track.add(cues)
        XCTAssertTrue(track.cues(at: 60).contains { $0.text == "open" })
    }

    /// A saved resume point past the end of a changed file is forgotten once it is seen to be unusable.
    func testStaleResumePositionIsCleared() throws {
        let url = try clip("hunt3-stale.mp4", seconds: 4)
        let prefs = makePrefs()
        prefs.savePosition(100, for: url)
        let model = try readyModel(url, prefs: prefs)
        defer { model.shutdown() }
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01)
        XCTAssertNil(prefs.savedPosition(for: url))
    }
}

/// The bump script must refuse an odd version or build number before changing anything.
final class BugHunt3BumpTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func bump(version: String, build: String) throws -> (status: Int32, plist: String, log: String, output: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ReelBump3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plist = dir.appendingPathComponent("Info.plist"), log = dir.appendingPathComponent("CHANGELOG.md")
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        <key>CFBundleVersion</key><string>\(build)</string>
        </dict></plist>
        """.write(to: plist, atomically: true, encoding: .utf8)
        try "## Unreleased\n\n- A fix.\n\n## 0.1.0 — 2026-11-11\n\n- First.\n".write(to: log, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = Self.root.appendingPathComponent("tools/bump-version.sh")
        var env = ProcessInfo.processInfo.environment
        env["REEL_PLIST"] = plist.path
        env["REEL_CHANGELOG"] = log.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, try String(contentsOf: plist, encoding: .utf8), try String(contentsOf: log, encoding: .utf8),
                String(decoding: data, as: UTF8.self))
    }

    func testOddBuildNumberChangesNothing() throws {
        let r = try bump(version: "1.0", build: "3.1")
        XCTAssertEqual(r.status, 1, r.output)
        XCTAssertFalse(r.log.contains("## 1.0.1"), "the changelog must not be stamped when the bump fails")
        XCTAssertTrue(r.plist.contains("<string>1.0</string>"))
    }

    func testFourPartVersionChangesNothing() throws {
        let r = try bump(version: "1.2.3.4", build: "3")
        XCTAssertEqual(r.status, 1, r.output)
        XCTAssertFalse(r.log.contains("1.2.3.4 —"))
    }

    func testNormalVersionsStillBump() throws {
        XCTAssertTrue(try bump(version: "0.9.9", build: "9").output.contains("→ 0.9.10 (build 10)"))
        XCTAssertTrue(try bump(version: "1.0", build: "1").output.contains("→ 1.0.1 (build 2)"))
    }
}
