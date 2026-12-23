import XCTest
@testable import Reel

private func ch(_ start: Double, _ end: Double? = nil, _ title: String? = nil) -> ChapterInfo {
    ChapterInfo(start: start, end: end ?? start + 1, title: title)
}

/// Chapter cleaning, navigation rules and tick layout: pure logic, no files.
final class ChapterListTests: XCTestCase {
    func testEmptyStaysEmpty() {
        XCTAssertEqual(ChapterList.normalized([], duration: 100), [])
        XCTAssertNil(ChapterList.index(at: 5, in: []))
        XCTAssertNil(ChapterList.nextTarget(at: 5, in: []))
        XCTAssertNil(ChapterList.previousTarget(at: 5, in: []))
    }

    func testSortsRemovesDuplicatesAndPastTheEnd() {
        let raw = [ch(30, 40, "Third"), ch(0, 10, "First"), ch(10, 30, "Second"), ch(15, 25, "Overlap"), ch(10, 12, "Same start"),
                   ch(500, 600, "Past the end"), ch(.nan), ch(.infinity), ch(-5, 0, "Negative")]
        let list = ChapterList.normalized(raw, duration: 100)
        XCTAssertEqual(list.map(\.start), [0, 10, 15, 30])
        XCTAssertEqual(list.map(\.title), ["First", "Second", "Overlap", "Third"], "negative start clamps to 0 and the first of two equal starts wins")
        XCTAssertEqual(list.map(\.end), [10, 15, 30, 100], "each chapter ends where the next begins; the last at the duration")
    }

    func testDuplicateStartTakesALaterTitleWhenTheFirstHasNone() {
        let list = ChapterList.normalized([ch(0, 5, nil), ch(0, 5, "Named")], duration: 10)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].title, "Named")
    }

    func testBlankTitlesBecomeUntitledAndNonLatinTitlesSurvive() {
        let list = ChapterList.normalized([ch(0, 1, "   "), ch(1, 2, "\u{0}\n"), ch(2, 3, "  第四章 – 逃亡 "), ch(3, 4, "Ünïcode ✓")], duration: 10)
        XCTAssertNil(list[0].title)
        XCTAssertNil(list[1].title)
        XCTAssertEqual(list[2].title, "第四章 – 逃亡")
        XCTAssertEqual(list[3].title, "Ünïcode ✓")
        XCTAssertEqual(list[0].displayTitle(index: 0), "Chapter 1")
        XCTAssertEqual(list[1].displayTitle(index: 1), "Chapter 2")
    }

    func testUnknownDurationKeepsEverything() {
        let list = ChapterList.normalized([ch(0, 10), ch(5000, 6000)], duration: 0)
        XCTAssertEqual(list.map(\.start), [0, 5000])
    }

    func testHundredsOfChaptersAreKeptUpToTheLimit() {
        let many = (0..<500).map { ch(Double($0), nil, "Scene \($0 + 1)") }
        XCTAssertEqual(ChapterList.normalized(many, duration: 1_000).count, 500)
        let runaway = (0..<5_000).map { ch(Double($0)) }
        XCTAssertEqual(ChapterList.normalized(runaway, duration: 10_000).count, ChapterList.limit)
    }

    func testIndexLooksUpTheLastChapterThatStarted() {
        let list = ChapterList.normalized([ch(10), ch(20), ch(30)], duration: 60)
        XCTAssertNil(ChapterList.index(at: 5, in: list), "before the first chapter")
        XCTAssertEqual(ChapterList.index(at: 10, in: list), 0)
        XCTAssertEqual(ChapterList.index(at: 19.98, in: list), 0)
        XCTAssertEqual(ChapterList.index(at: 19.995, in: list), 1, "a hundredth of a second early still counts")
        XCTAssertEqual(ChapterList.index(at: 59, in: list), 2)
    }

    func testNextChapter() {
        let list = ChapterList.normalized([ch(0), ch(20), ch(40)], duration: 60)
        XCTAssertEqual(ChapterList.nextTarget(at: 0, in: list), 1)
        XCTAssertEqual(ChapterList.nextTarget(at: 25, in: list), 2)
        XCTAssertNil(ChapterList.nextTarget(at: 45, in: list), "nothing after the last chapter")
        let late = ChapterList.normalized([ch(10), ch(20)], duration: 60)
        XCTAssertEqual(ChapterList.nextTarget(at: 3, in: late), 0, "before the first chapter, Next goes to it")
    }

    func testPreviousChapterRestartsAfterThreeSeconds() {
        let list = ChapterList.normalized([ch(0), ch(20), ch(40)], duration: 60)
        XCTAssertEqual(ChapterList.previousTarget(at: 23.5, in: list), 1, "more than 3 s in: start of this chapter")
        XCTAssertEqual(ChapterList.previousTarget(at: 22.9, in: list), 0, "under 3 s in: the chapter before")
        XCTAssertEqual(ChapterList.previousTarget(at: 23, in: list), 0, "exactly 3 s still goes back")
        XCTAssertEqual(ChapterList.previousTarget(at: 1, in: list), 0, "the first chapter restarts")
        XCTAssertEqual(ChapterList.previousTarget(at: 50, in: list), 2)
        let late = ChapterList.normalized([ch(10), ch(20)], duration: 60)
        XCTAssertEqual(ChapterList.previousTarget(at: 4, in: late), 0)
    }

    func testSingleChapter() {
        let one = ChapterList.normalized([ch(0, 60, "Everything")], duration: 60)
        XCTAssertEqual(one.count, 1)
        XCTAssertNil(ChapterList.nextTarget(at: 5, in: one))
        XCTAssertEqual(ChapterList.previousTarget(at: 5, in: one), 0)
        XCTAssertTrue(Scrubber.tickPositions(chapters: one, duration: 60, width: 500).isEmpty, "a lone chapter at 0 needs no tick")
    }

    func testSpokenDescription() {
        let list = ChapterList.normalized([ch(0, 1, "Opening"), ch(5), ch(10, 11, "The Heist")], duration: 20)
        XCTAssertEqual(ChapterList.spoken(index: 2, in: list), "Chapter 3 of 3, The Heist")
        XCTAssertEqual(ChapterList.spoken(index: 1, in: list), "Chapter 2 of 3")
        XCTAssertEqual(ChapterList.spoken(index: 9, in: list), "")
    }

    func testTicksSkipTheStartAndAreThinnedWhenCrowded() {
        let few = ChapterList.normalized([ch(0), ch(25), ch(50), ch(75)], duration: 100)
        XCTAssertEqual(Scrubber.tickPositions(chapters: few, duration: 100, width: 400), [100, 200, 300])
        let many = ChapterList.normalized((0..<400).map { ch(Double($0) * 0.1) }, duration: 40)
        let ticks = Scrubber.tickPositions(chapters: many, duration: 40, width: 600)
        XCTAssertLessThanOrEqual(ticks.count, 150)
        XCTAssertGreaterThan(ticks.count, 50)
        for (a, b) in zip(ticks, ticks.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 4) }
        let late = ChapterList.normalized([ch(20), ch(30)], duration: 100)
        XCTAssertEqual(Scrubber.tickPositions(chapters: late, duration: 100, width: 100), [20, 30], "a first chapter that starts late still gets its tick")
        XCTAssertTrue(Scrubber.tickPositions(chapters: few, duration: 0, width: 400).isEmpty)
    }
}

/// Real files through the probe, the model and the commands.
@MainActor
final class ChapterFixtureTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run tools/make-chapter-fixtures.sh")
        return url
    }

    private func prefs() -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.queueNextEpisodes = false
        p.autoAdvance = false
        return p
    }

    private func ready(_ name: String) throws -> PlayerModel {
        let model = PlayerModel(preferences: prefs())
        model.open(try fixture(name), autoplay: false)
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        return model
    }

    func testProbeReadsTitledChaptersFromMKVAndMP4() throws {
        for name in ["chapters-titled.mkv", "chapters-titled.mp4"] {
            let info = try MediaProbe.probe(try fixture(name))
            XCTAssertEqual(info.chapters.map(\.title), ["Opening", "The Heist", "Chapter Without Luck", "第四章 – 逃亡", "Épilogue", "Credits"], name)
            XCTAssertEqual(info.chapters.map(\.start), [0, 6, 12, 18, 26, 33], name)
            XCTAssertEqual(info.chapters.last?.end ?? 0, info.duration, accuracy: 0.1, name)
        }
    }

    func testProbeNoSingleOddAndMany() throws {
        XCTAssertTrue(try MediaProbe.probe(try fixture("chapters-none.mkv")).chapters.isEmpty)
        let single = try MediaProbe.probe(try fixture("chapters-single.mkv")).chapters
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].title, "Everything")
        let odd = try MediaProbe.probe(try fixture("chapters-odd.mkv")).chapters
        XCTAssertEqual(odd.map(\.start), [20, 30, 36, 38], "the chapter at 90 s is past the 40 s file; the second one at 30 s is a duplicate")
        XCTAssertEqual(odd.map(\.title), ["Third", "Same start A", nil, nil])
        XCTAssertEqual(odd.last?.end ?? 0, 40, accuracy: 0.1)
        let many = try MediaProbe.probe(try fixture("chapters-many.mkv")).chapters
        XCTAssertEqual(many.count, 400)
        XCTAssertEqual(many[399].title, "Scene 400")
    }

    func testModelLoadsChaptersAndNavigates() throws {
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        XCTAssertEqual(model.chapters.count, 6)
        XCTAssertTrue(model.hasChapters)
        XCTAssertEqual(model.currentChapterIndex, 0)
        model.nextChapter()
        XCTAssertEqual(model.currentTime, 6, accuracy: 0.01)
        XCTAssertEqual(model.currentChapterIndex, 1)
        XCTAssertEqual(model.hud?.text, "The Heist")
        XCTAssertEqual(model.chapterSpokenDescription, "Chapter 2 of 6, The Heist")
        XCTAssertEqual(model.chapterStatisticsText, "2 of 6 · The Heist")
        XCTAssertTrue(model.timelineSpokenValue.hasSuffix("chapter 2 of 6, The Heist"), model.timelineSpokenValue)
        XCTAssertEqual(model.chapterTitle(at: 19), "第四章 – 逃亡")
        // Previous: 1 s in goes to the chapter before; more than 3 s in restarts this one.
        model.seek(to: 7)
        model.previousChapter()
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.01)
        model.seek(to: 16)
        model.previousChapter()
        XCTAssertEqual(model.currentTime, 12, accuracy: 0.01)
    }

    func testNextAtTheLastChapterDoesNothingAndKeepsThePlaylist() throws {
        let first = try fixture("chapters-titled.mkv"), second = try fixture("chapters-single.mkv")
        let model = PlayerModel(preferences: prefs())
        model.open(first, playlist: .explicit([first, second]), autoplay: false)
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try reelSkipUnless(model.status == .ready)
        defer { model.shutdown() }
        model.jumpToChapter(5)
        let before = model.url
        model.nextChapter()
        XCTAssertEqual(model.url, before, "Next Chapter at the last chapter must not open the next file")
        XCTAssertEqual(model.currentChapterIndex, 5)
        XCTAssertEqual(model.currentTime, 33, accuracy: 0.01)
    }

    func testNoChaptersMeansNothingHappens() throws {
        let model = try ready("chapters-none.mkv")
        defer { model.shutdown() }
        XCTAssertTrue(model.chapters.isEmpty)
        XCTAssertFalse(model.hasChapters)
        XCTAssertNil(model.currentChapterIndex)
        XCTAssertNil(model.chapterStatisticsText)
        model.seek(to: 10)
        model.nextChapter()
        model.previousChapter()
        XCTAssertEqual(model.currentTime, 10, accuracy: 0.01)
        XCTAssertFalse(model.timelineSpokenValue.contains("hapter"))
    }

    func testChapterJumpsLeaveTheABLoopAlone() throws {
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        model.seek(to: 2)
        model.setLoopStart()
        model.seek(to: 20)
        model.setLoopEnd()
        let loop = model.abLoop
        model.nextChapter()
        XCTAssertEqual(model.abLoop, loop)
        XCTAssertNotNil(loop.a); XCTAssertNotNil(loop.b)
    }

    func testChaptersReloadAfterOpeningAnotherFile() throws {
        let model = try ready("chapters-titled.mkv")
        defer { model.shutdown() }
        XCTAssertEqual(model.chapters.count, 6)
        model.open(try fixture("chapters-none.mkv"), autoplay: false)
        XCTAssertTrue(model.chapters.isEmpty, "the old file's chapters are gone the moment a new file opens")
        let end = Date().addingTimeInterval(10)
        while model.status != .ready, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(model.chapters.isEmpty)
    }
}
