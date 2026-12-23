import XCTest
@testable import Reel

/// Regressions from the second player/interface bug hunt.
@MainActor
final class BugHunt2Tests: XCTestCase {
    private func makePrefs() -> Preferences {
        let name = "ReelBugHunt2-\(UUID().uuidString)"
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

    private func chaptersFixture() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let meta = Fixtures.dir.appendingPathComponent("chapters.ffmeta")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=4000
        title=One
        [CHAPTER]
        TIMEBASE=1/1000
        START=4000
        END=8000
        title=Two
        [CHAPTER]
        TIMEBASE=1/1000
        START=8000
        END=12000
        title=Three
        """.write(to: meta, atomically: true, encoding: .utf8)
        return try Fixtures.make("hunt2-chapters.mkv", ["-i", meta.path, "-map_metadata", "2", "-map", "0:v", "-map", "1:a",
                                                          "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 12)
    }

    /// Pressing Play after the file ended must restart it even when the reported duration is
    /// a little longer than the last frame the engine delivered.
    func testPlayAfterEndRestartsWhenDurationOvershootsLastFrame() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("hunt2-end.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let model = try readyModel(url, prefs: makePrefs())
        defer { model.shutdown() }
        let engine = try XCTUnwrap(model.engine)
        model.engine(engine, timeDidChange: model.duration - 0.3)
        model.engineDidReachEnd(engine)
        model.togglePlayPause()
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01, "Play at the end of the file must start over")
    }

    /// Previous Chapter inside the first chapter must go to the start of the file, not do nothing.
    func testPreviousChapterInFirstChapterGoesToStart() throws {
        let model = try readyModel(try chaptersFixture(), prefs: makePrefs())
        defer { model.shutdown() }
        XCTAssertEqual(model.chapters.count, 3)
        let engine = try XCTUnwrap(model.engine)
        model.engine(engine, timeDidChange: 1.0)
        model.previousChapter()
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01)
    }

    /// The 200-entry cap drops the oldest saved positions, not the alphabetically first ones.
    func testResumeCapEvictsOldestNotAlphabeticallyFirst() {
        let prefs = makePrefs()
        for i in 0..<200 { prefs.savePosition(100, for: URL(fileURLWithPath: "/m/file\(String(format: "%03d", i)).mkv")) }
        let newest = URL(fileURLWithPath: "/a/newest.mkv")
        prefs.savePosition(50, for: newest)
        XCTAssertEqual(prefs.savedPosition(for: newest), 50, "the position just saved must survive the cap")
        XCTAssertNil(prefs.savedPosition(for: URL(fileURLWithPath: "/m/file000.mkv")), "the oldest entry is the one to drop")
        XCTAssertEqual(prefs.savedPosition(for: URL(fileURLWithPath: "/m/file001.mkv")), 100)
    }

    /// Moving to another file before the first one finished loading must not erase its resume position.
    func testLeavingBeforeReadyKeepsSavedPosition() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("hunt2-resume.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 30)
        let prefs = makePrefs()
        prefs.savePosition(12, for: url)
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        waitUntil { model.engine != nil }
        try reelSkipUnless(model.engine != nil && model.status == .loading, "engine was ready too early to test")
        model.close()
        XCTAssertEqual(prefs.savedPosition(for: url), 12)
    }

    /// A drop of a video plus pictures or text files plays the video only.
    func testDropIgnoresUnknownFilesBesideRealMedia() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hunt2-drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let movie = dir.appendingPathComponent("a.mkv"), cover = dir.appendingPathComponent("cover.jpg"), odd = dir.appendingPathComponent("clip.xyz")
        for u in [movie, cover, odd] { try Data([0]).write(to: u) }
        XCTAssertEqual(WindowManager.mediaURLs(in: [movie, cover]), [movie])
        XCTAssertEqual(WindowManager.mediaURLs(in: [odd]), [odd], "a lone unknown file is still tried")
    }
}
