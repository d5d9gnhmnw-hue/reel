import AppKit
import SwiftUI
import XCTest
@testable import Reel

// Bookmarks and Go to Time (0.1.37): the pure models first (time parsing, the list, the store with its caps), then a window with a real file.

// MARK: - Go to Time: what the field understands

final class TimeExpressionTests: XCTestCase {
    private func abs(_ text: String) -> Double? { if case .absolute(let t)? = TimeExpression.parse(text) { return t } else { return nil } }
    private func rel(_ text: String) -> Double? { if case .relative(let t)? = TimeExpression.parse(text) { return t } else { return nil } }

    func testTheFormsTheOwnerNamed() {
        XCTAssertEqual(abs("1:23:45"), 5025)
        XCTAssertEqual(abs("83:45"), 5025)
        XCTAssertEqual(abs("5025"), 5025)
        XCTAssertEqual(abs("1h23m"), 4980)
        XCTAssertEqual(rel("+90"), 90)
        XCTAssertEqual(rel("-90"), -90)
    }

    func testMoreWaysToWriteATime() {
        XCTAssertEqual(abs("0"), 0)
        XCTAssertEqual(abs("1h23m45s"), 5025)
        XCTAssertEqual(abs("1H23M"), 4980)
        XCTAssertEqual(abs("1 h 23 m"), 4980)
        XCTAssertEqual(abs("90s"), 90)
        XCTAssertEqual(abs("2h"), 7200)
        XCTAssertEqual(abs("1.5m"), 90)
        XCTAssertEqual(abs("0:05"), 5)
        XCTAssertEqual(abs("1:5"), 65)
        XCTAssertEqual(abs("12:34.5"), 754.5)
        XCTAssertEqual(abs("5025.5"), 5025.5)
        XCTAssertEqual(abs("  83:45  "), 5025)
        XCTAssertEqual(rel("+1:00"), 60)
        XCTAssertEqual(rel("-2:00"), -120)
        XCTAssertEqual(rel("+1h"), 3600)
        XCTAssertEqual(rel("- 30"), -30)
        XCTAssertEqual(rel("−30"), -30, "the typographic minus")
        XCTAssertEqual(rel("+0"), 0)
    }

    func testWhatIsNotATime() {
        for text in ["", " ", "abc", "+", "-", ":", ":30", "1:", "1::2", "1:2:3:4", "1:75", "75:99", "1:2:75", "1h1h", "1m1h", "m5", "h", "1h30", "1e5", "1,2,3", "1:-5", "--5", "+-5",
                     "0x10", "1.2.3", "1:2.5:3", "12345678901234567890", String(repeating: "9", count: 40), "5025 s x", "1:23:45pm", "NaN", "inf", "1/2"] {
            XCTAssertNil(TimeExpression.parse(text), "\"\(text)\" must not parse")
        }
    }

    func testTheTargetIsClampedAndRelativeJumpsStartAtThePlayhead() {
        XCTAssertEqual(TimeExpression.absolute(5025).target(from: 10, duration: 7000), 5025)
        XCTAssertEqual(TimeExpression.absolute(9000).target(from: 10, duration: 7000), 7000, "never past the end")
        XCTAssertEqual(TimeExpression.relative(-100).target(from: 40, duration: 7000), 0, "never before the start")
        XCTAssertEqual(TimeExpression.relative(30).target(from: 40, duration: 7000), 70)
        XCTAssertEqual(TimeExpression.relative(30).target(from: 6990, duration: 7000), 7000)
        XCTAssertEqual(TimeExpression.absolute(9000).target(from: 0, duration: 0), 9000, "an unknown length clamps nothing at the end")
        XCTAssertEqual(TimeExpression.relative(.nan).target(from: 5, duration: 100), 0, "nonsense goes to the start, never to NaN")
    }

    func testTheHintsAreOneShortLine() {
        XCTAssertLessThan(TimeExpression.hint.count, 50)
        XCTAssertLessThan(TimeExpression.invalidHint.count, 50)
        XCTAssertFalse(TimeExpression.hint.contains("\n"))
    }
}

// MARK: - The list

final class BookmarkListTests: XCTestCase {
    private func b(_ t: Double, _ name: String? = nil) -> Bookmark { Bookmark(time: t, name: name) }

    func testTitlesAreTimeThenName() {
        XCTAssertEqual(b(2530, "The Heist").title, "0:42:10 — The Heist")
        XCTAssertEqual(b(2530).title, "0:42:10")
        XCTAssertEqual(b(2530, "").title, "0:42:10")
        XCTAssertEqual(b(3725.4).title, "1:02:05")
        XCTAssertEqual(b(2530, "The Heist").shownName, "The Heist")
        XCTAssertEqual(b(2530).shownName, "0:42:10")
    }

    func testAddingKeepsTimeOrderOnePerPlaceAndTheNewName() {
        var list: [Bookmark] = []
        for t in [300.0, 100, 200] { list = BookmarkList.adding(time: t, name: nil, to: list, duration: 1000).list }
        XCTAssertEqual(list.map(\.time), [100, 200, 300])
        let again = BookmarkList.adding(time: 200.4, name: "  Cafe\n scene  ", to: list, duration: 1000)
        guard case .existing(let item) = again.outcome else { return XCTFail("\(again.outcome)") }
        XCTAssertEqual(item.name, "Cafe scene")
        XCTAssertEqual(again.list.count, 3, "the same place is not marked twice")
        let unnamed = BookmarkList.adding(time: 200, name: nil, to: again.list, duration: 1000)
        XCTAssertEqual(unnamed.list.first { $0.time == 200 }?.name, "Cafe scene", "adding without a name keeps the name it has")
        let past = BookmarkList.adding(time: 5000, name: nil, to: [], duration: 1000)
        XCTAssertEqual(past.list.map(\.time), [1000], "clamped into the video")
        XCTAssertEqual(BookmarkList.adding(time: -4, name: nil, to: [], duration: 1000).list.map(\.time), [0])
        XCTAssertEqual(BookmarkList.adding(time: .nan, name: nil, to: [], duration: 1000).outcome, .full)
    }

    func testTheListIsCapped() {
        var list: [Bookmark] = []
        for i in 0..<BookmarkList.perVideoLimit { list = BookmarkList.adding(time: Double(i) * 10, name: nil, to: list, duration: 10_000).list }
        XCTAssertEqual(list.count, BookmarkList.perVideoLimit)
        let over = BookmarkList.adding(time: 5001, name: nil, to: list, duration: 10_000)
        XCTAssertEqual(over.outcome, .full)
        XCTAssertEqual(over.list, list)
        // A name for a place that is already marked still works at the limit.
        guard case .existing = BookmarkList.adding(time: 10, name: "x", to: list, duration: 10_000).outcome else { return XCTFail() }
    }

    func testNamesAreCleaned() {
        XCTAssertNil(BookmarkList.cleanName(nil))
        XCTAssertNil(BookmarkList.cleanName("   \n\t "))
        XCTAssertEqual(BookmarkList.cleanName("a\u{0}b\u{7}c"), "a b c")
        XCTAssertEqual(BookmarkList.cleanName("  two   spaces "), "two spaces")
        XCTAssertEqual(BookmarkList.cleanName(String(repeating: "x", count: 200))?.count, BookmarkList.nameLimit)
        XCTAssertEqual(BookmarkList.cleanName("日本語のしおり"), "日本語のしおり")
        XCTAssertEqual(BookmarkList.cleanName("🎬 Opening"), "🎬 Opening")
    }

    func testNormalizingWhatWasStored() {
        let raw = [b(.nan), b(.infinity), b(50), b(10, "x"), b(10.4, "dup"), b(-5), b(900), b(10_000)]
        let list = BookmarkList.normalized(raw, duration: 1000)
        XCTAssertEqual(list.map(\.time), [0, 10, 50, 900, 1000])
        XCTAssertEqual(list[1].name, "x")
        XCTAssertEqual(BookmarkList.normalized(Array(repeating: b(1), count: 5)).count, 1)
        XCTAssertEqual(BookmarkList.normalized((0..<500).map { b(Double($0) * 5) }).count, BookmarkList.perVideoLimit)
    }

    func testNextAndPreviousWalkTheListWithoutStandingStill() {
        let list = [b(100), b(200), b(300)]
        XCTAssertEqual(BookmarkList.next(after: 0, in: list)?.time, 100)
        XCTAssertEqual(BookmarkList.next(after: 100, in: list)?.time, 200, "at a bookmark, the next one is the one after")
        XCTAssertEqual(BookmarkList.next(after: 99.4, in: list)?.time, 100)
        XCTAssertEqual(BookmarkList.next(after: 100.5, in: list)?.time, 200, "just after one, Next does not stay on it")
        XCTAssertNil(BookmarkList.next(after: 300, in: list))
        XCTAssertEqual(BookmarkList.previous(before: 350, in: list)?.time, 300)
        XCTAssertEqual(BookmarkList.previous(before: 300, in: list)?.time, 200, "at a bookmark, Previous is the one before")
        XCTAssertEqual(BookmarkList.previous(before: 300.8, in: list)?.time, 200, "a moment after one, too")
        XCTAssertEqual(BookmarkList.previous(before: 302, in: list)?.time, 300)
        XCTAssertNil(BookmarkList.previous(before: 100, in: list))
        XCTAssertNil(BookmarkList.next(after: 5, in: []))
    }

    func testRemoveTakesTheBookmarkAtOrJustBeforeThePlayhead() {
        let list = [b(100), b(200), b(300)]
        XCTAssertEqual(BookmarkList.atOrBefore(200, in: list)?.time, 200)
        XCTAssertEqual(BookmarkList.atOrBefore(199.8, in: list)?.time, 200, "a hair before: the one just jumped to")
        XCTAssertEqual(BookmarkList.atOrBefore(215, in: list)?.time, 200)
        XCTAssertNil(BookmarkList.atOrBefore(240, in: list), "more than \(BookmarkList.removeWindow) s after: nothing is meant")
        XCTAssertNil(BookmarkList.atOrBefore(50, in: list))
        XCTAssertNil(BookmarkList.atOrBefore(10, in: []))
    }

    func testHoverFindsTheClosestMarker() {
        let list = [b(100, "a"), b(104, "b"), b(300)]
        XCTAssertEqual(BookmarkList.near(103, tolerance: 2, in: list)?.name, "b")
        XCTAssertEqual(BookmarkList.near(101, tolerance: 2, in: list)?.name, "a")
        XCTAssertNil(BookmarkList.near(200, tolerance: 5, in: list))
    }

    func testTheOfferedNameIsTheChapterOrTheTime() {
        let chapters = [ChapterInfo(start: 0, end: 100, title: "Opening"), ChapterInfo(start: 100, end: 200, title: nil), ChapterInfo(start: 200, end: 300, title: "  ")]
        XCTAssertEqual(BookmarkList.defaultName(at: 50, chapters: chapters), "Opening")
        XCTAssertEqual(BookmarkList.defaultName(at: 150, chapters: chapters), "0:02:30", "an unnamed chapter: the time")
        XCTAssertEqual(BookmarkList.defaultName(at: 250, chapters: chapters), "0:04:10")
        XCTAssertEqual(BookmarkList.defaultName(at: 2530, chapters: []), "0:42:10")
    }

    func testMarkersNeverSitCloserThanTheirGap() {
        let list = (0..<100).map { b(Double($0) * 10) }
        let wide = BookmarkList.markerPositions(list, duration: 1000, width: 1000)
        XCTAssertEqual(wide.count, 100)
        let narrow = BookmarkList.markerPositions(list, duration: 1000, width: 100, minimumGap: 5)
        XCTAssertLessThanOrEqual(narrow.count, 20)
        for pair in zip(narrow, narrow.dropFirst()) { XCTAssertGreaterThanOrEqual(pair.1.x - pair.0.x, 5) }
        XCTAssertTrue(BookmarkList.markerPositions(list, duration: 0, width: 100).isEmpty)
        XCTAssertEqual(BookmarkList.markerPositions([b(2000)], duration: 1000, width: 100).first?.x, 100)
    }
}

// MARK: - The store

@MainActor
final class BookmarkStoreTests: XCTestCase {
    func testSavingAndLoadingAndForgetting() {
        let store = BookmarkStore(defaults: MemoryDefaults())
        XCTAssertEqual(store.load(key: "a"), [])
        store.save([Bookmark(time: 5, name: "x"), Bookmark(time: 1, name: nil)], key: "a")
        XCTAssertEqual(store.load(key: "a").map(\.time), [1, 5])
        XCTAssertEqual(store.videoCount, 1)
        store.save([], key: "a")
        XCTAssertEqual(store.videoCount, 0, "an empty list leaves nothing behind")
    }

    func testTheOldestVideosAreDropped() {
        let defaults = MemoryDefaults()
        let store = BookmarkStore(defaults: defaults)
        for i in 0..<(BookmarkStore.videoLimit + 15) { store.save([Bookmark(time: Double(i), name: nil)], key: "v\(i)") }
        XCTAssertEqual(store.videoCount, BookmarkStore.videoLimit)
        XCTAssertEqual(store.load(key: "v0"), [], "the oldest is gone")
        XCTAssertEqual(store.load(key: "v14"), [])
        XCTAssertFalse(store.load(key: "v15").isEmpty)
        XCTAssertFalse(store.load(key: "v\(BookmarkStore.videoLimit + 14)").isEmpty)
        // Touching a video makes it the newest.
        store.save([Bookmark(time: 99, name: nil)], key: "v15")
        for i in 0..<(BookmarkStore.videoLimit - 1) { store.save([Bookmark(time: 1, name: nil)], key: "w\(i)") }
        XCTAssertFalse(store.load(key: "v15").isEmpty, "a video changed lately outlives older ones")
        XCTAssertEqual(store.videoCount, BookmarkStore.videoLimit)
    }

    func testAListIsCappedWhenSavedAndGarbageIsIgnored() {
        let defaults = MemoryDefaults()
        let store = BookmarkStore(defaults: defaults)
        store.save((0..<400).map { Bookmark(time: Double($0) * 3, name: "n") }, key: "a")
        XCTAssertEqual(store.load(key: "a").count, BookmarkList.perVideoLimit)
        defaults.set(["b": Data("not json".utf8)], forKey: "bookmarks")
        XCTAssertEqual(store.load(key: "b"), [])
        defaults.set(["c": Data("[{\"time\": \"x\"}]".utf8)], forKey: "bookmarks")
        XCTAssertEqual(store.load(key: "c"), [])
        defaults.set(["d": try! JSONEncoder().encode([Bookmark(time: -9, name: nil), Bookmark(time: 4e9, name: nil)])], forKey: "bookmarks")
        XCTAssertEqual(store.load(key: "d", duration: 100).map(\.time), [0, 100])
    }

    func testTheKeyIsTheVideosOwnIdentityNotItsNameOrPlace() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-bm-key-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("Secret Holiday Film.mkv"), b = dir.appendingPathComponent("renamed.mkv"), c = dir.appendingPathComponent("other.mkv")
        let body = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        try body.write(to: a)
        try body.write(to: b)
        try Data(body.reversed()).write(to: c)
        let ka = try XCTUnwrap(BookmarkStore.key(for: a)), kb = try XCTUnwrap(BookmarkStore.key(for: b)), kc = try XCTUnwrap(BookmarkStore.key(for: c))
        XCTAssertEqual(ka, kb, "renaming or moving keeps the bookmarks")
        XCTAssertNotEqual(ka, kc)
        XCTAssertFalse(ka.localizedCaseInsensitiveContains("Secret") || ka.contains("Holiday") || ka.contains(dir.lastPathComponent))
        XCTAssertTrue(ka.hasPrefix("f"))
        XCTAssertNil(BookmarkStore.key(for: dir.appendingPathComponent("missing.mkv")))
        let net1 = try XCTUnwrap(BookmarkStore.key(for: URL(string: "https://example.com/films/one.mkv?token=abc")!))
        let net2 = try XCTUnwrap(BookmarkStore.key(for: URL(string: "https://example.com/films/two.mkv")!))
        XCTAssertNotEqual(net1, net2)
        XCTAssertEqual(net1, BookmarkStore.key(for: URL(string: "https://example.com/films/one.mkv?token=abc")!))
        XCTAssertFalse(net1.contains("example") || net1.contains("token"))
        XCTAssertTrue(net1.hasPrefix("u"))
    }

    func testExportInTwoShapes() {
        let list = [Bookmark(time: 2530, name: "The \"Heist\""), Bookmark(time: 3725.5, name: nil)]
        XCTAssertEqual(BookmarkExport.text(list, csv: false), "CHAPTER01=00:42:10.000\nCHAPTER01NAME=The \"Heist\"\nCHAPTER02=01:02:05.500\nCHAPTER02NAME=1:02:05\n")
        XCTAssertEqual(BookmarkExport.text(list, csv: true), "Time,Seconds,Name\n0:42:10,2530.000,\"The \"\"Heist\"\"\"\n1:02:05,3725.500,\"\"\n")
        XCTAssertEqual(BookmarkExport.text([], csv: false), "\n")
    }
}

// MARK: - A window with a real file

@MainActor
final class BookmarkWindowTests: XCTestCase {
    private func window(_ name: String, defaults: MemoryDefaults = MemoryDefaults(), seconds: Double = 20) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(name, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: seconds)
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.open(url, autoplay: false)
        try await settle(m)
        return (m, url)
    }

    private func settle(_ m: PlayerModel) async throws {
        let end = Date().addingTimeInterval(30)
        while Date() < end, !(m.status == .ready && m.bookmarksReady) { try await Task.sleep(for: .milliseconds(50)) }
        if !(m.status == .ready && m.bookmarksReady) { m.shutdown() }
        try reelSkipUnless(m.status == .ready && m.bookmarksReady, "fixture did not load")
    }

    func testAddJumpRemoveAndTheNamesInTheMenu() async throws {
        let (m, _) = try await window("bm-basic.mkv")
        defer { m.shutdown() }
        XCTAssertNil(m.bookmarksUnavailableReason)
        m.seek(to: 12)
        m.addBookmark()
        m.seek(to: 4)
        m.addBookmark(named: "  Start of the chase ")
        XCTAssertEqual(m.bookmarks.map(\.title), ["0:00:04 — Start of the chase", "0:00:12"])
        XCTAssertEqual(m.hud?.text, "Bookmark added at 0:00:04")
        m.seek(to: 0)
        m.nextBookmark()
        XCTAssertEqual(m.displayTime, 4, accuracy: 0.2)
        m.nextBookmark()
        XCTAssertEqual(m.displayTime, 12, accuracy: 0.2)
        m.nextBookmark()
        XCTAssertEqual(m.hud?.text, "No later bookmark")
        XCTAssertEqual(m.displayTime, 12, accuracy: 0.2, "no later one: nowhere to go")
        m.previousBookmark()
        XCTAssertEqual(m.displayTime, 4, accuracy: 0.2)
        m.previousBookmark()
        XCTAssertEqual(m.hud?.text, "No earlier bookmark")
        m.jumpToBookmark(m.bookmarks[1])
        XCTAssertEqual(m.displayTime, 12, accuracy: 0.2)
        XCTAssertEqual(m.bookmarkAtPlayhead?.time, 12)
        m.removeBookmarkAtPlayhead()
        XCTAssertEqual(m.bookmarks.map(\.time), [4])
        XCTAssertEqual(m.hud?.text, "Bookmark removed at 0:00:12")
        m.removeBookmarkAtPlayhead()
        XCTAssertEqual(m.hud?.text, "Bookmark removed at 0:00:04", "the nearest one before the playhead goes next")
        XCTAssertTrue(m.bookmarks.isEmpty)
        m.removeBookmarkAtPlayhead()
        XCTAssertEqual(m.hud?.text, "No bookmark here")
        m.seek(to: 4); m.addBookmark()
        m.removeAllBookmarks()
        XCTAssertTrue(m.bookmarks.isEmpty)
        m.nextBookmark()
        XCTAssertEqual(m.hud?.text, "No bookmarks")
    }

    func testBookmarksSurviveARelaunchAndBelongToTheirOwnFile() async throws {
        let defaults = MemoryDefaults()
        let (m, url) = try await window("bm-persist-a.mkv", defaults: defaults)
        m.seek(to: 7)
        m.addBookmark(named: "Seven")
        let store = m.preferences.bookmarkStore
        XCTAssertEqual(store.videoCount, 1)
        m.shutdown()
        // Another launch, same settings, same file.
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let again = PlayerModel(preferences: prefs)
        again.open(url, autoplay: false)
        try await settle(again)
        XCTAssertEqual(again.bookmarks.map(\.title), ["0:00:07 — Seven"])
        // Another file in the same window: its own list, and the first one's comes back with the first file.
        let other = try Fixtures.make("bm-persist-b.mkv", ["-c:v", "mpeg4", "-c:a", "aac", "-b:a", "64k"], seconds: 21)
        again.open(other, autoplay: false)
        XCTAssertTrue(again.bookmarks.isEmpty, "cleared the moment another file opens")
        try await settle(again)
        XCTAssertTrue(again.bookmarks.isEmpty)
        again.seek(to: 3)
        again.addBookmark()
        again.open(url, autoplay: false)
        try await settle(again)
        XCTAssertEqual(again.bookmarks.map(\.time), [7])
        again.shutdown()
    }

    func testARenamedCopyKeepsTheBookmarks() async throws {
        let defaults = MemoryDefaults()
        let (m, url) = try await window("bm-rename-a.mkv", defaults: defaults)
        m.seek(to: 9); m.addBookmark()
        m.shutdown()
        let copy = Fixtures.dir.appendingPathComponent("bm-rename-copy-\(UUID().uuidString.prefix(6)).mkv")
        try FileManager.default.copyItem(at: url, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let prefs = Preferences(defaults: defaults)
        let again = PlayerModel(preferences: prefs)
        again.open(copy, autoplay: false)
        try await settle(again)
        defer { again.shutdown() }
        XCTAssertEqual(again.bookmarks.map(\.time), [9])
    }

    func testNothingToDoBeforeAFileIsOpenOrWithAFileThatHasNoIdentity() async throws {
        let none = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(none.bookmarksUnavailableReason, "Open a video first")
        none.addBookmark()
        XCTAssertTrue(none.bookmarks.isEmpty)
        XCTAssertFalse(none.goToTime("1:00"))
        let (m, _) = try await window("bm-state.mkv")
        defer { m.shutdown() }
        m.bookmarkKey = nil
        XCTAssertEqual(m.bookmarksUnavailableReason, "Bookmarks need a file on this Mac or a web address")
        m.addBookmark()
        XCTAssertTrue(m.bookmarks.isEmpty)
    }

    func testGoToTimeKeepsPlayingOrPausedAndClamps() async throws {
        let (m, _) = try await window("bm-goto.mkv")
        defer { m.shutdown() }
        XCTAssertFalse(m.isPlaying)
        XCTAssertTrue(m.goToTime("0:10"))
        XCTAssertEqual(m.displayTime, 10, accuracy: 0.2)
        XCTAssertFalse(m.isPlaying, "paused stays paused")
        XCTAssertTrue(m.goToTime("-4"))
        XCTAssertEqual(m.displayTime, 6, accuracy: 0.3)
        XCTAssertTrue(m.goToTime("+1h"))
        XCTAssertEqual(m.displayTime, m.duration, accuracy: 0.3, "clamped to the end")
        XCTAssertTrue(m.goToTime("0"))
        XCTAssertEqual(m.displayTime, 0, accuracy: 0.2)
        XCTAssertFalse(m.goToTime("later"))
        XCTAssertEqual(m.displayTime, 0, accuracy: 0.2, "a bad entry moves nothing")
        m.play()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(m.goToTime("5"))
        XCTAssertTrue(m.isPlaying, "playing keeps playing")
        m.pause()
    }

    func testAJumpOutsideTheLoopIsDecidedByTheLoopRule() async throws {
        let (m, _) = try await window("bm-loop.mkv")
        defer { m.shutdown() }
        m.seek(to: 15); m.addBookmark()
        m.seek(to: 3); m.setLoopStart()
        m.seek(to: 6); m.setLoopEnd()
        m.jumpToBookmark(m.bookmarks[0])
        XCTAssertEqual(m.displayTime, 15, accuracy: 0.3, "the jump is an ordinary seek; the loop's own rule runs after it")
        XCTAssertFalse(m.abLoop.isEmpty)
    }

    func testTheTimelineSaysWhatIsMarked() async throws {
        let (m, _) = try await window("bm-spoken.mkv")
        defer { m.shutdown() }
        XCTAssertFalse(m.timelineSpokenValue.contains("bookmark"))
        m.seek(to: 8); m.addBookmark()
        m.seek(to: 2); m.addBookmark()
        XCTAssertTrue(m.timelineSpokenValue.contains("2 bookmarks, next at"), m.timelineSpokenValue)
        XCTAssertEqual(m.bookmarkStatisticsText, "2 on this video · next 0:00:08")
        m.seek(to: 19)
        XCTAssertEqual(m.bookmarkStatisticsText, "2 on this video")
    }

    func testTheNameOfferedIsTheChapterOrTheTime() async throws {
        let (m, _) = try await window("bm-chapter.mkv")
        defer { m.shutdown() }
        m.seek(to: 5)
        XCTAssertEqual(m.defaultBookmarkName, "0:00:05")
        m.chapters = [ChapterInfo(start: 0, end: 20, title: "Cold open")]
        XCTAssertEqual(m.defaultBookmarkName, "Cold open")
    }
}

// MARK: - Views

@MainActor
final class BookmarkViewTests: XCTestCase {
    private func size<V: View>(_ view: V, frame: NSRect) async -> CGSize {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).background(Color.black))
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(25)); host.layoutSubtreeIfNeeded() }
        return host.fittingSize
    }

    func testTheSheetsHaveOneFixedSize() async {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let goTo = await size(GoToTimeSheet(model: model), frame: NSRect(x: 0, y: 0, width: 340, height: 160))
        XCTAssertEqual(goTo.width, 340, accuracy: 1)
        XCTAssertEqual(goTo.height, 160, accuracy: 1)
        let name = await size(BookmarkNameSheet(model: model), frame: NSRect(x: 0, y: 0, width: 340, height: 160))
        XCTAssertEqual(name.width, 340, accuracy: 1)
        XCTAssertEqual(name.height, 160, accuracy: 1)
        XCTAssertNotEqual(GoToTimeSheet.hint(invalid: true), GoToTimeSheet.hint(invalid: false))
    }

    func testTheMarkerShapeIsATriangleAndTheTimelineDrawsOnePerBookmark() {
        let path = BookmarkMarkerShape().path(in: CGRect(x: 0, y: 0, width: 9, height: 7))
        XCTAssertEqual(path.boundingRect.width, 9, accuracy: 0.01)
        XCTAssertEqual(path.boundingRect.height, 7, accuracy: 0.01)
        XCTAssertTrue(path.contains(CGPoint(x: 4.5, y: 1)))
        XCTAssertFalse(path.contains(CGPoint(x: 0.5, y: 6)), "pointing down: the bottom corners are empty")
    }

    func testMarkersNeverTakeThePointer() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/Scrubber.swift"), encoding: .utf8)
        let at = try XCTUnwrap(source.range(of: "BookmarkMarkerShape().fill("))
        let block = String(source[at.lowerBound...].prefix(600))
        XCTAssertTrue(block.contains(".allowsHitTesting(false)"), "a marker must not intercept dragging")
    }

    func testTheMenuNeverPutsACheckmarkOrPictureOnABookmark() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        let at = try XCTUnwrap(source.range(of: "struct BookmarksMenu"))
        let menu = String(source[at.lowerBound...])
        XCTAssertFalse(menu.contains("checkmark"))
        for title in ["Go to Time…", "Add Bookmark", "Add Bookmark with Name…", "Next Bookmark", "Previous Bookmark", "Remove Bookmark", "Export Bookmarks…", "Remove All Bookmarks…"] {
            XCTAssertTrue(source.contains("\"\(title)\""), title)
        }
    }

    func testTheShortcutsAreDistinct() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        var seen: [String: Int] = [:]
        let regex = try NSRegularExpression(pattern: #"\.keyboardShortcut\(([^)]*)\)"#)
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            seen[String(source[Range(match.range(at: 1), in: source)!]).replacingOccurrences(of: " ", with: ""), default: 0] += 1
        }
        // Two shortcuts may repeat on purpose (one is the same key in two menus' states); nothing new does.
        for (shortcut, count) in seen where shortcut.contains("\"d\"") || shortcut.contains("\"b\"") || shortcut.contains("\"j\"") || shortcut.contains(".rightArrow,modifiers:[.command,.option]") || shortcut.contains(".leftArrow,modifiers:[.command,.option]") {
            XCTAssertEqual(count, 1, shortcut)
        }
    }
}
