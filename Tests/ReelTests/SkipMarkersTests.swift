import XCTest
@testable import Reel

private func ch(_ start: Double, _ end: Double, _ title: String?) -> ChapterInfo { ChapterInfo(start: start, end: end, title: title) }

// MARK: - The name rule

/// The rule: the whole chapter name, folded (lowercase, no accents, punctuation as spaces), must be a marker phrase, optionally followed by
/// a small number; a few lead-ins ("Previously on …") take a show name after them. Names that merely contain the letters are ordinary.
final class SkipMarkerMatcherTests: XCTestCase {
    private let intro: [String] = [
        "Intro", "intro", "INTRO", "Opening", "Opening Credits", "Opening Titles", "OP", "Op", "OP1", "OP 2", "Opening 2", "Opening #3", "Opening part 2",
        "Title Sequence", "Main Titles", "Theme Song", "(Intro)", "Intro - ", "[Opening]", "Intro Sequence",
        "Vorspann", "Titelsequenz", "Générique d'ouverture", "Generique de debut", "Créditos iniciales", "Créditos de apertura",
        "オープニング", "オープニング 2", "Opening Credits 1",
    ]
    private let recap: [String] = [
        "Recap", "RECAP", "Recap 2", "Previously", "Previously on", "Previously on Lost", "Previously On The Show", "Last Time", "Last time on Foo",
        "The Story So Far", "Was bisher geschah", "Zuvor", "Rückblick", "Précédemment", "Précédemment dans Lost", "Anteriormente", "Previamente",
        "前回のあらすじ", "前回",
    ]
    private let credits: [String] = [
        "Credits", "End Credits", "Closing Credits", "End Titles", "Ending", "ending", "ED", "Ed", "ED 1", "ED2", "Outro", "Preview", "Next Time",
        "Next Episode", "Episode Preview", "Abspann", "Nachspann", "Vorschau", "Générique de fin", "Créditos", "Créditos finales",
        "エンディング", "エンディング 1", "次回予告",
    ]
    private let ordinary: [String] = [
        "Introduction to the Case", "Introduction", "Intro to Chemistry", "Opening Scene", "The Opening", "Opening Night", "Opening the Safe",
        "The Ending", "Ending Explained", "Credits Roll Confusion", "Ed's Diner", "Education", "Operation Overlord", "Optional", "Previous Chapter",
        "Chapter 1", "Chapter 12", "Scene 4", "The Heist", "Epilogue", "Épilogue", "第四章 – 逃亡", "Recapture", "Preview of Things to Come",
        "Credit Card", "Next Time Lucky", "Intro 1999", "OP 2024", "Opening 123", "", "   ", "Théme", "Outroduction", "Ending a Marriage",
        "Previously unseen footage", "Intro: the Movie", "Intro to the Intro to the Intro to the Intro to the Intro to the Intro to the Intro to the Intro",
    ]

    func testEveryIntroNameIsAnIntro() {
        for name in intro { XCTAssertEqual(SkipMarker.classify(name), .intro, name) }
    }

    func testEveryRecapNameIsARecap() {
        for name in recap { XCTAssertEqual(SkipMarker.classify(name), .recap, name) }
    }

    func testEveryCreditsNameIsCredits() {
        for name in credits { XCTAssertEqual(SkipMarker.classify(name), .credits, name) }
    }

    func testOrdinaryNamesThatMerelyContainTheLettersAreNotMarkers() {
        for name in ordinary { XCTAssertNil(SkipMarker.classify(name), "\"\(name)\"") }
        XCTAssertNil(SkipMarker.classify(nil))
    }

    func testAChapterThatMeansEitherIsDecidedByWhereItIs() {
        XCTAssertNil(SkipMarker.classify("Générique"), "without a position it is not guessed")
        XCTAssertEqual(SkipMarker.classify("Générique", position: 0.02), .intro)
        XCTAssertEqual(SkipMarker.classify("Générique", position: 0.9), .credits)
        XCTAssertEqual(SkipMarker.classify("GÉNÉRIQUE 2", position: 0.95), .credits)
    }

    func testFoldingIgnoresCaseAccentsPunctuationAndWidth() {
        XCTAssertEqual(SkipMarker.fold("  Générique   D’Ouverture! "), "generique d ouverture")
        XCTAssertEqual(SkipMarker.fold("ＯＰ１"), "op1")
        XCTAssertEqual(SkipMarker.fold("[[Intro]]"), "intro")
    }

    func testEveryPhraseInTheTableMatchesItself() {
        for (kind, list) in SkipMarker.phrases {
            for phrase in list { XCTAssertEqual(SkipMarker.classify(phrase), kind, phrase) }
        }
    }

    // MARK: A chapter list

    func testMarkersOfAChapterListUseTheRulesAboutLengthAndPosition() {
        let list = ChapterList.normalized([ch(0, 4, "Recap"), ch(4, 10, "Opening"), ch(10, 20, "Introduction to the Case"), ch(20, 30, "The Heist"),
                                           ch(30, 37, "End Credits"), ch(37, 40, "Preview")], duration: 40)
        XCTAssertEqual(SkipMarker.markers(in: list, duration: 40), [0: .recap, 1: .intro, 4: .credits, 5: .credits])
        // An "Intro" that is most of the movie, or longer than six minutes, is a title, not an intro.
        let long = ChapterList.normalized([ch(0, 3000, "Intro"), ch(3000, 7200, "Film")], duration: 7200)
        XCTAssertEqual(SkipMarker.markers(in: long, duration: 7200), [:])
        // Credits at the start of a film are not the ending.
        let early = ChapterList.normalized([ch(0, 60, "Credits"), ch(60, 7200, "Film")], duration: 7200)
        XCTAssertEqual(SkipMarker.markers(in: early, duration: 7200), [:])
        // The French title sequence is an intro at the start and credits at the end.
        let french = ChapterList.normalized([ch(0, 90, "Générique"), ch(90, 1300, "Épisode"), ch(1300, 1400, "Générique")], duration: 1400)
        XCTAssertEqual(SkipMarker.markers(in: french, duration: 1400), [0: .intro, 2: .credits])
        // An unknown duration keeps the name rule and the absolute limits.
        XCTAssertEqual(SkipMarker.markers(in: list, duration: 0), [0: .recap, 1: .intro, 4: .credits, 5: .credits])
    }
}

// MARK: - The timeline

final class SkipMarkerTrackerTests: XCTestCase {
    private let chapters = ChapterList.normalized([ch(0, 4, "Recap"), ch(4, 10, "Opening"), ch(10, 20, "Introduction to the Case"), ch(20, 30, "The Heist"),
                                                   ch(30, 37, "End Credits"), ch(37, 40, "Preview")], duration: 40)
    private var markers: [Int: SkipMarker] { SkipMarker.markers(in: chapters, duration: 40) }
    private let t0 = Date(timeIntervalSince1970: 5_000_000)

    private func step(_ tracker: inout SkipMarkerTracker, at time: Double, wall: Double = 0, hasNext: Bool = false, loop: Bool = false, playing: Bool = true,
                      autoIntros: Bool = false, autoCredits: Bool = false) -> SkipMarkerTracker.Step {
        tracker.update(time: time, chapters: chapters, markers: markers, duration: 40, hasNext: hasNext, loopActive: loop, playing: playing,
                       autoIntros: autoIntros, autoCredits: autoCredits, now: t0.addingTimeInterval(wall))
    }

    func testSkipTargetsAreTheEndsOfTheChapters() {
        var tracker = SkipMarkerTracker()
        XCTAssertEqual(step(&tracker, at: 1).offer, SkipOffer(kind: .recap, chapterIndex: 0, action: .seek(4)))
        XCTAssertEqual(step(&tracker, at: 5).offer, SkipOffer(kind: .intro, chapterIndex: 1, action: .seek(10)))
        XCTAssertNil(step(&tracker, at: 12).offer, "an ordinary chapter")
        XCTAssertEqual(step(&tracker, at: 31).offer, SkipOffer(kind: .credits, chapterIndex: 4, action: .seek(37)))
        XCTAssertEqual(step(&tracker, at: 31).offer?.label, "Skip Credits")
        XCTAssertNil(step(&tracker, at: 9.2).offer, "less than a second of the intro left")
        XCTAssertEqual(step(&tracker, at: 8.9).offer?.label, "Skip Intro")
    }

    func testCreditsAtTheEndOfTheFileNeedANextEpisode() {
        var tracker = SkipMarkerTracker()
        XCTAssertNil(step(&tracker, at: 38).offer, "the last chapter and nothing to play next: not shown")
        XCTAssertEqual(step(&tracker, at: 38, hasNext: true).offer, SkipOffer(kind: .credits, chapterIndex: 5, action: .nextEpisode))
        XCTAssertEqual(step(&tracker, at: 38, hasNext: true).offer?.label, "Next Episode")
        XCTAssertNil(step(&tracker, at: 39.5, hasNext: true).offer, "the end is a second away")
    }

    /// The pill is on screen with the controls, and for the first 8 seconds of the visit even with them hidden (the clock is a parameter).
    func testThePillStaysEightSecondsWithTheControlsHiddenAndFollowsTheControlsAfter() {
        var tracker = SkipMarkerTracker()
        var shown: [(Double, Bool, Bool)] = []
        let offer = step(&tracker, at: 4.5, wall: 0).offer
        for wall in stride(from: 0.0, through: 12.0, by: 0.5) {
            let pill = tracker.pill(for: offer, controlsShown: false, now: t0.addingTimeInterval(wall))
            let withControls = tracker.pill(for: offer, controlsShown: true, now: t0.addingTimeInterval(wall))
            shown.append((wall, pill != nil, withControls != nil))
        }
        XCTAssertTrue(shown.filter { $0.0 < 8 }.allSatisfy { $0.1 }, "hidden controls: shown for the first 8 s")
        XCTAssertTrue(shown.filter { $0.0 >= 8 }.allSatisfy { !$0.1 }, "then gone with the controls")
        XCTAssertTrue(shown.allSatisfy { $0.2 }, "with the controls it is always there")
        XCTAssertEqual(tracker.nextChange(now: t0.addingTimeInterval(1)), t0.addingTimeInterval(8))
        XCTAssertNil(tracker.nextChange(now: t0.addingTimeInterval(9)))
    }

    func testANewVisitStartsTheEightSecondsAgain() {
        var tracker = SkipMarkerTracker()
        _ = step(&tracker, at: 5, wall: 0)
        _ = step(&tracker, at: 12, wall: 6)
        let again = step(&tracker, at: 5, wall: 30).offer
        XCTAssertNotNil(tracker.pill(for: again, controlsShown: false, now: t0.addingTimeInterval(33)), "back in the chapter: 8 seconds from the new arrival")
        XCTAssertNil(tracker.pill(for: again, controlsShown: false, now: t0.addingTimeInterval(39)))
    }

    func testNoOfferAndNoSkipWhileALoopRuns() {
        var tracker = SkipMarkerTracker()
        let looped = step(&tracker, at: 5, loop: true, autoIntros: true)
        XCTAssertNil(looped.offer)
        XCTAssertNil(looped.autoSkip)
        XCTAssertNil(tracker.pill(for: looped.offer, controlsShown: true, now: t0))
        XCTAssertNil(tracker.undo)
        XCTAssertNotNil(step(&tracker, at: 5).offer, "back when the loop is cleared")
    }

    // MARK: Automatic skipping

    func testAutomaticSkipHappensOnceWhenPlaybackEntersTheChapterAndOffersTheWayBack() {
        var tracker = SkipMarkerTracker()
        XCTAssertNil(step(&tracker, at: 4.1, playing: true, autoIntros: false).autoSkip, "off by default")
        tracker.reset()
        let first = step(&tracker, at: 4.1, autoIntros: true)
        XCTAssertEqual(first.autoSkip, SkipOffer(kind: .intro, chapterIndex: 1, action: .seek(10)))
        XCTAssertEqual(tracker.undo?.returnTo, 4)
        XCTAssertNil(step(&tracker, at: 4.2, wall: 0.1, autoIntros: true).autoSkip, "a late report of the old place does not skip twice")
        let pill = tracker.pill(for: nil, controlsShown: false, now: t0.addingTimeInterval(0.2))
        XCTAssertEqual(pill, SkipPillContent(kind: .intro, label: "Watch Intro", isUndo: true, isNextEpisode: false), "the way back, even with the controls hidden")
        XCTAssertNotNil(tracker.pill(for: nil, controlsShown: false, now: t0.addingTimeInterval(4.9)))
        _ = step(&tracker, at: 10.5, wall: 0.5, autoIntros: true)
        XCTAssertNil(tracker.pill(for: nil, controlsShown: false, now: t0.addingTimeInterval(5.2)), "five seconds, then it is gone")
        XCTAssertNil(tracker.pill(for: nil, controlsShown: true, now: t0.addingTimeInterval(5.2)))
    }

    func testUndoGoesBackToTheStartAndTheChapterIsNotSkippedAgainUntilItHasBeenLeft() {
        var tracker = SkipMarkerTracker()
        _ = step(&tracker, at: 4.1, autoIntros: true)
        _ = step(&tracker, at: 10.2, wall: 1, autoIntros: true)
        XCTAssertEqual(tracker.performUndo(now: t0.addingTimeInterval(2)), 4)
        XCTAssertNil(tracker.performUndo(now: t0.addingTimeInterval(2)), "once")
        XCTAssertNil(step(&tracker, at: 10.2, wall: 2.1, autoIntros: true).autoSkip, "a late report from after the skip")
        XCTAssertNil(step(&tracker, at: 4.0, wall: 2.2, autoIntros: true).autoSkip, "back at the start: watching it this time")
        XCTAssertNil(step(&tracker, at: 6, wall: 4, autoIntros: true).autoSkip)
        XCTAssertNotNil(step(&tracker, at: 6, wall: 4, autoIntros: true).offer, "the pill is still on offer to skip by hand")
        _ = step(&tracker, at: 12, wall: 10, autoIntros: true)   // watched to the end
        XCTAssertEqual(step(&tracker, at: 4.2, wall: 60, autoIntros: true).autoSkip?.kind, .intro, "a later visit skips again")
    }

    func testUndoAfterTheFiveSecondsDoesNothing() {
        var tracker = SkipMarkerTracker()
        _ = step(&tracker, at: 4.1, autoIntros: true)
        XCTAssertNil(tracker.performUndo(now: t0.addingTimeInterval(5.5)))
    }

    func testOnlyEnteringThePlaybackCountsAndOnlyWhilePlaying() {
        var tracker = SkipMarkerTracker()
        XCTAssertNil(step(&tracker, at: 7, autoIntros: true).autoSkip, "a seek into the middle of the intro")
        tracker.reset()
        XCTAssertNil(step(&tracker, at: 4.1, playing: false, autoIntros: true).autoSkip, "paused")
        tracker.reset()
        XCTAssertNotNil(step(&tracker, at: 0.0, autoIntros: true).autoSkip, "the recap at the very start of the file")
    }

    func testIntrosAndCreditsHaveTheirOwnSwitches() {
        var tracker = SkipMarkerTracker()
        XCTAssertNil(step(&tracker, at: 30.2, autoIntros: true, autoCredits: false).autoSkip)
        XCTAssertNil(step(&tracker, at: 4.2, autoIntros: false, autoCredits: true).autoSkip)
        XCTAssertEqual(step(&tracker, at: 30.2, wall: 1, autoIntros: false, autoCredits: true).autoSkip?.action, .seek(37))
    }

    func testAutomaticCreditsAtTheEndGoToTheNextEpisodeWithoutAnUndo() {
        var tracker = SkipMarkerTracker()
        let result = step(&tracker, at: 37.2, hasNext: true, autoCredits: true)
        XCTAssertEqual(result.autoSkip?.action, .nextEpisode)
        XCTAssertNil(tracker.undo, "another file is not undone")
        var alone = SkipMarkerTracker()
        XCTAssertNil(step(&alone, at: 37.2, hasNext: false, autoCredits: true).autoSkip, "nothing next: nothing happens")
    }
}

// MARK: - Layout

final class SkipPillLayoutTests: XCTestCase {
    private let pill = CGSize(width: 150, height: 40)
    private let sizes = [CGSize(width: 480, height: 270), CGSize(width: 640, height: 360), CGSize(width: 960, height: 600), CGSize(width: 1280, height: 720),
                         CGSize(width: 1920, height: 1080), CGSize(width: 320, height: 240)]

    func testSitsBottomTrailingAboveTheBarWhenItIsShownAndLowerWhenNot() throws {
        let size = CGSize(width: 1280, height: 720)
        let shown = try XCTUnwrap(PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: true, trailingInset: 0, subtitleBand: nil))
        let hidden = try XCTUnwrap(PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: false, trailingInset: 0, subtitleBand: nil))
        XCTAssertEqual(shown.maxX, size.width - PlayerLayout.skipPillMargin)
        XCTAssertLessThanOrEqual(shown.maxY, size.height - ControlBarLayout.barHeightAboveBottom, "above the bar")
        XCTAssertGreaterThan(hidden.minY, shown.minY, "lower with the controls gone")
        XCTAssertEqual(shown.size, pill)
    }

    func testStaysLeftOfThePlaylistPanel() throws {
        let size = CGSize(width: 1280, height: 720)
        let frame = try XCTUnwrap(PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: true, trailingInset: PlayerLayout.panelWidth(in: size) + 12, subtitleBand: nil))
        XCTAssertLessThanOrEqual(frame.maxX, PlayerLayout.panelFrame(in: size, bottomPadding: 12).minX)
    }

    func testNeverCoversTheSubtitleBlockAtAnyWindowSizeOrBarState() {
        for size in sizes {
            for barShown in [true, false] {
                let rect = CGRect(origin: .zero, size: size)
                let overlay = SubtitleOverlay(cues: [], videoRect: rect, scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0)
                let band = PlayerLayout.subtitleBand(container: size, videoWidth: size.width, bottomPadding: overlay.bottomPadding, fontSize: overlay.fontSize, leadingInset: 0, trailingInset: 0)
                guard let frame = PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: barShown, trailingInset: 0, subtitleBand: band) else {
                    XCTAssertLessThan(size.height, 300, "\(size) bar \(barShown): only a window too small for pill and subtitles together hides the pill")
                    continue
                }
                XCTAssertFalse(frame.intersects(band), "\(size) bar \(barShown): pill \(frame) vs subtitles \(band)")
                XCTAssertGreaterThanOrEqual(frame.minY, PlayerLayout.skipPillTopLimit, "\(size)")
                XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame), "\(size) bar \(barShown): inside the window")
            }
        }
    }

    func testNeverCoversTheStatisticsPanelOrThePlaylistPanelOrTheBar() throws {
        let panel = CGSize(width: 300, height: 360)
        for size in sizes where size.width >= 640 {
            for barShown in [true, false] {
                let stats = CGRect(origin: PlayerLayout.statisticsOrigin, size: panel)
                let frame = try XCTUnwrap(PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: barShown, trailingInset: 0, subtitleBand: nil))
                if size.height >= 600 { XCTAssertFalse(frame.intersects(stats), "\(size): statistics panel") }
                if barShown { XCTAssertLessThanOrEqual(frame.maxY, size.height - ControlBarLayout.barHeightAboveBottom + 0.5, "\(size): bar") }
            }
        }
    }

    func testTheBandIsTheReservedTwoLineBlockWhetherOrNotACueIsShowing() {
        let size = CGSize(width: 960, height: 600)
        let band = PlayerLayout.subtitleBand(container: size, videoWidth: 960, bottomPadding: 40, fontSize: 27, leadingInset: 0, trailingInset: 0)
        XCTAssertEqual(band.height, SubtitleLayout.textBlockHeight(fontSize: 27, lines: 2), accuracy: 0.001)
        XCTAssertEqual(band.maxY, 560, accuracy: 0.5)
        XCTAssertEqual(band.midX, 480, accuracy: 0.5)
        XCTAssertEqual(band.width, 960 * 0.85, accuracy: 0.5)
    }
}

// MARK: - A real player window

@MainActor
final class SkipMarkerModelTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func fixture(_ name: String = "chapters-markers.mkv") throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run tools/make-chapter-fixtures.sh --markers-only")
        return url
    }

    /// The fixture copied into a folder of its own (so no neighbor files count as "next"), plus `count - 1` more copies as other episodes.
    private func lone(copies count: Int = 1) throws -> [URL] {
        let source = try fixture()
        let dir = Fixtures.dir.appendingPathComponent("skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try (1...count).map { i in
            let url = dir.appendingPathComponent("Episode \(i).mkv")
            try FileManager.default.copyItem(at: source, to: url)
            return url
        }
    }

    private func model(_ configure: (Preferences) -> Void = { _ in }) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.volume = 0
        configure(prefs)
        return PlayerModel(preferences: prefs)
    }

    private func ready(_ m: PlayerModel, _ url: URL, autoplay: Bool = false, playlist: Playlist? = nil) {
        m.open(url, playlist: playlist, autoplay: autoplay)
        spin(8) { m.status == .ready && !m.chapters.isEmpty }
    }

    func testThePillOffersTheSkipForTheChapterPlayingAndJumpsToItsEnd() throws {
        let m = model()
        ready(m, try lone()[0])
        XCTAssertEqual(m.chapters.count, 6)
        XCTAssertEqual(m.skipMarkers, [0: .recap, 1: .intro, 4: .credits, 5: .credits])
        XCTAssertEqual(m.skipMarkerRanges.map { $0.range.lowerBound }, [0, 4, 30, 37])
        m.seek(to: 5)
        XCTAssertEqual(m.skipPill?.label, "Skip Intro")
        XCTAssertEqual(m.skipOffer?.action, .seek(10))
        m.performSkipPill()
        spin(2) { abs(m.currentTime - 10) < 0.3 }
        XCTAssertEqual(m.currentTime, 10, accuracy: 0.3)
        XCTAssertEqual(m.hud?.text, "Skipped Intro")
        XCTAssertNil(m.skipPill, "an ordinary chapter now")
        XCTAssertNil(m.skipOffer)
        m.seek(to: 31)
        XCTAssertEqual(m.skipPill?.label, "Skip Credits")
        m.skipMarkerFromMenu()
        spin(2) { abs(m.currentTime - 37) < 0.3 }
        XCTAssertEqual(m.currentTime, 37, accuracy: 0.3)
        XCTAssertNil(m.skipPill, "the last chapter and no next episode: nothing to show")
        m.shutdown()
    }

    func testTheMenuItemAndThePillAreOnlyThereInsideAMarkerChapter() throws {
        let m = model()
        ready(m, try lone()[0])
        m.seek(to: 12)
        XCTAssertNil(m.skipOffer, "the Playback menu item is dimmed")
        m.skipMarkerFromMenu()
        XCTAssertEqual(m.currentTime, 12, accuracy: 0.5, "nothing happens")
        m.abLoop.a = 5; m.abLoop.b = 8
        m.seek(to: 6)
        XCTAssertNil(m.skipOffer, "no skipping while a loop runs")
        XCTAssertNil(m.skipPill)
        m.shutdown()
    }

    func testTheLastChapterOfAPlaylistItemOffersTheNextEpisode() throws {
        let files = try lone(copies: 2)
        let a = files[0], b = files[1]
        let m = model()
        ready(m, a, playlist: .explicit([a, b]))
        m.seek(to: 38)
        XCTAssertEqual(m.skipPill?.label, "Next Episode")
        XCTAssertEqual(m.skipPill?.isNextEpisode, true)
        m.performSkipPill()
        spin(8) { m.url == b && m.status == .ready }
        XCTAssertEqual(m.url, b, "the playlist moved on")
        m.shutdown()
    }

    func testAutomaticSkipHappensOnceWithAWatchIntroPillThatGoesBack() throws {
        let m = model { $0.skipIntrosAutomatically = true }
        ready(m, try lone()[0], autoplay: true)
        spin(8) { m.currentTime >= 10 }
        XCTAssertGreaterThanOrEqual(m.currentTime, 9.8, "recap and opening were both skipped")
        XCTAssertEqual(m.skipPill, SkipPillContent(kind: .intro, label: "Watch Intro", isUndo: true, isNextEpisode: false))
        let reached = m.currentTime
        spin(1.5)
        XCTAssertGreaterThan(m.currentTime, reached, "playing on")
        m.performSkipPill()
        spin(2) { m.currentTime < 6 }
        XCTAssertLessThan(m.currentTime, 6, "back at the start of the intro")
        XCTAssertGreaterThanOrEqual(m.currentTime, 3.5)
        spin(2.5)
        XCTAssertLessThan(m.currentTime, 8, "it is not skipped again")
        m.shutdown()
    }

    func testNothingIsSkippedByDefault() throws {
        let m = model()
        ready(m, try lone()[0], autoplay: true)
        spin(3)
        XCTAssertLessThan(m.currentTime, 6)
        XCTAssertFalse(m.preferences.skipIntrosAutomatically)
        XCTAssertFalse(m.preferences.skipCreditsAutomatically)
        m.shutdown()
    }

    func testThePillTimingFollowsTheInjectedClockWithTheControlsHidden() throws {
        let m = model()
        var now = Date(timeIntervalSince1970: 7_000_000)
        m.skipClock = { now }
        ready(m, try lone()[0], autoplay: false)
        m.seek(to: 5)
        XCTAssertNotNil(m.skipPill)
        m.controlsVisible = false
        XCTAssertNotNil(m.skipPill, "the first eight seconds")
        now = now.addingTimeInterval(8.5)
        m.refreshSkipMarkers()
        XCTAssertNotNil(m.skipPill, "paused: the controls are on screen, so the pill is too")
        m.shutdown()
    }

    func testTheSettingsAreOffByDefaultAndRemembered() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        XCTAssertFalse(prefs.skipIntrosAutomatically)
        XCTAssertFalse(prefs.skipCreditsAutomatically)
        prefs.skipIntrosAutomatically = true
        prefs.skipCreditsAutomatically = true
        let again = Preferences(defaults: defaults)
        XCTAssertTrue(again.skipIntrosAutomatically)
        XCTAssertTrue(again.skipCreditsAutomatically)
    }

    func testPillAccessibility() {
        let skip = SkipPillContent(kind: .intro, label: "Skip Intro", isUndo: false, isNextEpisode: false)
        XCTAssertEqual(skip.accessibilityHint, "Jumps to the end of the intro")
        XCTAssertEqual(SkipPillContent(kind: .credits, label: "Next Episode", isUndo: false, isNextEpisode: true).accessibilityHint, "Plays the next episode")
        XCTAssertEqual(SkipPillContent(kind: .recap, label: "Watch Recap", isUndo: true, isNextEpisode: false).accessibilityHint, "Goes back to the start of the recap")
        let source = try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Views/SkipMarkerPill.swift"), encoding: .utf8)
        XCTAssertTrue(source?.contains(".accessibilityLabel(content.label)") ?? false)
        XCTAssertTrue(source?.contains(".accessibilityHint(content.accessibilityHint)") ?? false)
    }
}
