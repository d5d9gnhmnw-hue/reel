import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// Round 34 (0.1.38 work).
@MainActor
final class BugHunt34ShutdownTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// The cause of the once-in-five failure of BugHunt12Tests.testHandlersAfterShutdownStartNoRun: when the main thread
    /// is held up, the prebuffer poll and the test's frame check both come due in one turn, so the engine is already
    /// playing when shutdown() runs, and shutdown() left isPlaying true.
    func testShutdownLeavesNothingPlaying() throws {
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        engine.play()
        spin(5) { engine.isPlaying }
        XCTAssertTrue(engine.isPlaying, "fixture never started playing")
        engine.shutdown()
        XCTAssertFalse(engine.isPlaying, "a shut-down engine still says it is playing")
    }

    /// A queued callback (a late play press, a seek from a scrub) must not start a run on a closed engine.
    func testPlayAndSeekAfterShutdownStartNoRun() throws {
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        spin(2) { engine.diagnostics.videoFrames > 0 }
        engine.shutdown()
        engine.play()
        engine.seek(to: 1)
        spin(0.3)
        XCTAssertEqual(engine.traceLine, "no session", "play or seek started a run on a closed engine")
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.lateStartAttempts, 2, "the late requests should be counted, last from \(engine.lastLateStart ?? "-")")
    }
}

// MARK: - Sync table findings

final class BugHunt34SyncLimitTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 900)

    /// A real run found a ten-minute shift at 600.019 s (the real fixture is shifted by exactly 600) and refused it as too large: the
    /// recognizer's noise decides which side of the limit it lands on. The limit has to allow the width of the final refinement.
    func testAShiftOfTenMinutesPlusNoiseIsStillApplied() {
        for offset in [600.2, -600.2, 600.6] {
            let cues = Self.film.cues.map { SyncCue(start: $0.start - offset, end: $0.end - offset, text: $0.text) }
            let windows = Self.film.heard(in: SubtitleSync.plan(duration: Self.film.duration, through: 0))
            let r = SubtitleSync.analyze(cues: cues, windows: windows)
            XCTAssertEqual(r.verdict, .apply, "offset \(offset): \(r)")
        }
    }

    /// Subtitles that begin 200 s into the film (a recap or logo was cut from them) leave the first stretches of sound with nothing to match.
    /// Those stretches are not "part of the file fits elsewhere": the verdict must be as sure as for the opposite shift.
    func testStretchesBeforeTheFirstSubtitleDoNotMakeItPiecewise() {
        let windows = Self.film.heard(in: SubtitleSync.plan(duration: Self.film.duration, through: 2))
        for offset in [200.0, -200] {
            let cues = Self.film.cues.compactMap { c -> SyncCue? in
                let start = c.start - offset, end = c.end - offset
                return start >= 0 ? SyncCue(start: start, end: end, text: c.text) : nil
            }
            let r = SubtitleSync.analyze(cues: cues, windows: windows)
            XCTAssertEqual(r.verdict, .apply, "offset \(offset): \(r)")
            XCTAssertFalse(r.piecewise, "offset \(offset): \(r)")
            XCTAssertEqual(r.confidence, .high, "offset \(offset): \(r)")
        }
    }
}

// MARK: - Go to Time: other keyboards

final class BugHunt34TimeTextTests: XCTestCase {
    private func abs(_ text: String) -> Double? { if case .absolute(let t)? = TimeExpression.parse(text) { return t } else { return nil } }
    private func rel(_ text: String) -> Double? { if case .relative(let t)? = TimeExpression.parse(text) { return t } else { return nil } }

    /// A Japanese or Arabic keyboard types full-width and native digits; a German or French one types a decimal comma.
    func testDigitsAndPunctuationFromOtherKeyboards() {
        XCTAssertEqual(abs("１２：３０"), 750, "full-width digits and colon")
        XCTAssertEqual(abs("１２３"), 123)
        XCTAssertEqual(abs("١٢٣"), 123, "Arabic-Indic digits")
        XCTAssertEqual(abs("१:३०"), 90, "Devanagari digits")
        XCTAssertEqual(rel("＋１：００"), 60, "full-width plus")
        XCTAssertEqual(abs("1,5m"), 90, "decimal comma")
        XCTAssertEqual(abs("1:23,5"), 83.5)
        XCTAssertEqual(abs("1٫5m"), 90, "Arabic decimal separator")
        XCTAssertNil(TimeExpression.parse("1,2,3"))
        XCTAssertNil(TimeExpression.parse("1.234,5"), "a point and a comma together are not a time")
        XCTAssertNil(TimeExpression.parse("𝟏𝟐x"), "letters are still not a time")
    }

    func testTheOddEdges() {
        XCTAssertEqual(abs("1:2:3"), 3723)
        XCTAssertEqual(abs("90:00"), 5400)
        XCTAssertEqual(TimeExpression.absolute(5400).target(from: 0, duration: 3600), 3600, "90:00 on a 60 minute file clamps to the end")
        XCTAssertNil(TimeExpression.parse("::5"))
        XCTAssertNil(TimeExpression.parse("1:75"))
        XCTAssertNil(TimeExpression.parse("+"))
        XCTAssertNil(TimeExpression.parse("1e3"))
        XCTAssertEqual(TimeExpression.parse("-0").map { $0.target(from: 42, duration: 100) }, 42, "minus zero stays where it is")
        XCTAssertEqual(TimeExpression.parse("+1:00").map { $0.target(from: 3590, duration: 3600) }, 3600, "past the end clamps to the end")
        XCTAssertEqual(TimeExpression.parse("-1h").map { $0.target(from: 30, duration: 3600) }, 0)
    }
}

// MARK: - Bookmarks: values that must never crash or show wrong

@MainActor
final class BugHunt34ModelTests: XCTestCase {
    /// A bookmark read from a damaged store with a huge time: its id (an Int of milliseconds) trapped, and a menu or the timeline asks for it.
    func testHugeStoredTimesAreBoundedAndHaveAnId() {
        let raw = [Bookmark(time: 1e300, name: "far"), Bookmark(time: 3e7, name: nil), Bookmark(time: 10, name: nil)]
        let list = BookmarkList.normalized(raw)
        XCTAssertEqual(list.count, 3)
        for item in list {
            XCTAssertLessThanOrEqual(item.time, TimeFormatting.maximumSeconds)
            _ = item.id
            XCTAssertFalse(item.title.isEmpty)
        }
        XCTAssertEqual(Bookmark(time: 1e300, name: nil).id, Int(TimeFormatting.maximumSeconds * 1000))
        XCTAssertEqual(Bookmark(time: .nan, name: nil).id, 0)
    }

    /// The name box is offered the time when there is no chapter, and Add stores whatever it holds.
    func testANameThatIsJustTheTimeIsNoName() {
        let r = BookmarkList.adding(time: 42.4, name: "0:00:42", to: [], duration: 100)
        XCTAssertNil(r.list.first?.name)
        XCTAssertEqual(r.list.first?.title, "0:00:42")
        let again = BookmarkList.adding(time: 42.9, name: "Real name", to: r.list, duration: 100)
        XCTAssertEqual(again.list.first?.name, "Real name")
        let kept = BookmarkList.adding(time: 42.4, name: "0:00:42", to: again.list, duration: 100)
        XCTAssertEqual(kept.list.first?.name, "Real name", "the offered time does not wipe a name")
    }

    /// Signed addresses change at every visit; the bookmarks of the video must not.
    func testANetworkAddressIgnoresItsSigningParameters() throws {
        func key(_ s: String) throws -> String { BookmarkStore.key(forAddress: try XCTUnwrap(URL(string: s))) }
        let a = try key("https://cdn.example.com/v/movie.mp4?id=7&token=abc&expires=100&t=60")
        XCTAssertEqual(a, try key("https://CDN.example.com/v/movie.mp4?expires=999&t=60&id=7&token=zzz#start"))
        XCTAssertEqual(a, try key("https://cdn.example.com/v/movie.mp4?id=7&X-Amz-Signature=q&X-Amz-Date=d&t=60&Signature=1"))
        XCTAssertNotEqual(a, try key("https://cdn.example.com/v/movie.mp4?id=8&token=abc&expires=100&t=60"), "another video")
        XCTAssertNotEqual(a, try key("https://cdn.example.com/v/movie.mp4?id=7&token=abc&expires=100&t=61"), "a parameter that names the video's part stays")
        XCTAssertEqual(try key("https://example.com/a.mp4"), try key("https://example.com/a.mp4"))
    }

    func testRemoveBookmarkHasAShortcutTheSystemDoesNotTake() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        let at = try XCTUnwrap(source.range(of: "Button(\"Remove Bookmark\")"))
        let line = String(source[at.lowerBound...].prefix(260))
        XCTAssertFalse(line.contains("\"d\", modifiers: [.command, .option]"), "Option-Command-D shows and hides the Dock for the whole system and never reaches the app")
        XCTAssertTrue(line.contains(".keyboardShortcut(\""), line)
    }
}

// MARK: - Two windows on one video

@MainActor
final class BugHunt34TwoWindowTests: XCTestCase {
    private func open(_ url: URL, defaults: MemoryDefaults) async throws -> PlayerModel {
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.open(url, autoplay: false)
        let end = Date().addingTimeInterval(30)
        while Date() < end, !(m.status == .ready && m.bookmarksReady) { try await Task.sleep(for: .milliseconds(50)) }
        if !(m.status == .ready && m.bookmarksReady) { m.shutdown() }
        try reelSkipUnless(m.status == .ready && m.bookmarksReady, "fixture did not load")
        return m
    }

    /// Each window held its own copy of the list and saved it whole, so the window that saved last erased the other's bookmarks.
    func testTwoWindowsAddingToTheSameVideoLoseNothing() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh34-two.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20)
        let defaults = MemoryDefaults()
        let a = try await open(url, defaults: defaults)
        defer { a.shutdown() }
        let b = try await open(url, defaults: defaults)
        defer { b.shutdown() }
        a.seek(to: 4); a.addBookmark()
        b.seek(to: 12); b.addBookmark()
        a.seek(to: 16); a.addBookmark(named: "Last")
        XCTAssertEqual(a.bookmarks.map(\.time), [4, 12, 16], "window A")
        let stored = a.preferences.bookmarkStore.load(key: try XCTUnwrap(a.bookmarkKey))
        XCTAssertEqual(stored.map(\.time), [4, 12, 16], "what is stored")
        b.seek(to: 12)
        b.removeBookmarkAtPlayhead()
        XCTAssertEqual(b.bookmarks.map(\.time), [4, 16], "B removed its own, kept the others")
        a.nextBookmark()
        XCTAssertEqual(a.bookmarks.map(\.time), [4, 16], "A sees B's removal at its next action")
        b.removeAllBookmarks()
        a.seek(to: 2); a.addBookmark()
        XCTAssertEqual(a.bookmarks.map(\.time), [2], "remove all in one window is not undone by the other's stale copy")
    }

    /// A damaged or hostile store: a million entries load as at most a hundred, quickly, and wrong types or other videos' data never matter.
    func testAHugeOrWrongStoreLoadsBounded() throws {
        let defaults = MemoryDefaults()
        let store = BookmarkStore(defaults: defaults)
        let big = try JSONEncoder().encode((0..<1_000_000).map { Bookmark(time: Double($0), name: "n") })
        defaults.set(["vbig": big, "vjunk": Data("not json".utf8)], forKey: "bookmarks")
        let started = Date()
        XCTAssertEqual(store.load(key: "vbig", duration: 0).count, 0, "an impossible size is not a list")
        XCTAssertTrue(store.load(key: "vjunk").isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "a huge value must not hold up the window")
        defaults.set("not a dictionary", forKey: "bookmarks")
        XCTAssertTrue(store.load(key: "vbig").isEmpty)
        store.save([Bookmark(time: 5, name: nil)], key: "vnew")
        XCTAssertEqual(store.load(key: "vnew").map(\.time), [5], "saving over a wrong type starts clean")
    }

    /// A held Command-D or Option-Command-arrow repeats ~30 times a second; each press used to queue its own announcement for VoiceOver.
    func testAHeldBookmarkKeyDoesNotQueueAnnouncements() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh34-held.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20)
        let m = try await open(url, defaults: MemoryDefaults())
        defer { m.shutdown() }
        let wasRecording = Announcer.recordsOnly
        Announcer.recordsOnly = true
        defer { Announcer.recordsOnly = wasRecording; Announcer.resetLog() }
        m.seek(to: 5)
        Announcer.resetLog()
        for _ in 0..<25 { m.addBookmark() }
        XCTAssertLessThanOrEqual(Announcer.log.count, 2, "held Add Bookmark: \(Announcer.log.count) announcements")
        Announcer.resetLog()
        for _ in 0..<25 { m.nextBookmark() }
        XCTAssertLessThanOrEqual(Announcer.log.count, 2, "held Next Bookmark: \(Announcer.log.count) announcements")
        Announcer.resetLog()
        for _ in 0..<25 { m.previousBookmark() }
        XCTAssertLessThanOrEqual(Announcer.log.count, 3, "held Previous Bookmark: \(Announcer.log.count) announcements")
    }
}
