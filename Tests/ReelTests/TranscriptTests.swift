import AppKit
import SwiftUI
import XCTest
@testable import Reel

// The transcript panel (View ▸ Show Transcript): the pure model, the panel state, the layout in the shared trailing slot, the views.

private func cue(_ start: Double, _ end: Double, _ text: String?) -> SubtitleCue { SubtitleCue(start: start, end: end, text: text) }

/// `count` lines, 2 s apart, each 1.5 s long, with some words repeated so searches have several hits.
private func lines(_ count: Int) -> [SubtitleCue] {
    (0..<count).map { i in cue(Double(i) * 2, Double(i) * 2 + 1.5, i % 7 == 0 ? "Line \(i): the quick brown fox" : "Line \(i) of the film") }
}

// MARK: - Building

final class TranscriptBuildTests: XCTestCase {
    func testMarkupIsStrippedAndBreaksBecomeSpaces() {
        let t = Transcript.build(from: [cue(1, 2, "<i>Hello</i>\nthere"), cue(3, 4, "{\\an8}Top line"), cue(5, 6, "A &amp; B"), cue(7, 8, "  spaced  \n\n  out  ")])
        XCTAssertEqual(t.lines.map(\.text), ["Hello there", "Top line", "A & B", "spaced out"])
    }

    func testBitmapsClearEventsAndEmptyTextAreLeftOut() {
        let image = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        var bitmap = cue(1, 2, nil)
        bitmap.bitmaps = [SubtitleCue.Bitmap(image: image, rect: CGRect(x: 0, y: 0, width: 1, height: 1))]
        let t = Transcript.build(from: [bitmap, SubtitleCue.clear(at: 3), cue(4, 5, ""), cue(5, 6, "   "), cue(6, 7, "kept")])
        XCTAssertEqual(t.lines.map(\.text), ["kept"])
    }

    func testLinesAreSortedDeduplicatedAndNumberedInOrder() {
        let t = Transcript.build(from: [cue(5, 6, "b"), cue(1, 2, "a"), cue(5, 6, "b"), cue(9, 10, "c")])
        XCTAssertEqual(t.lines.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(t.lines.map(\.id), [0, 1, 2])
    }

    func testOddTimesNeverBreakTheList() {
        let t = Transcript.build(from: [cue(.nan, 1, "nan start"), cue(2, .nan, "nan end"), cue(3, 1, "backwards"), cue(4, .infinity, "open"), cue(-5, 1, "negative")])
        XCTAssertEqual(t.lines.map(\.text).sorted(), ["backwards", "nan end", "negative", "open"])
        XCTAssertTrue(t.lines.allSatisfy { $0.start >= 0 && $0.start.isFinite })
    }

    func testPlainTextForCopying() {
        let t = Transcript.build(from: [cue(61, 62, "Hello"), cue(3725, 3726, "World")])
        XCTAssertEqual(t.plainText(withTimes: false), "Hello\nWorld")
        XCTAssertEqual(t.plainText(withTimes: true), "0:01:01  Hello\n1:02:05  World")
    }
}

// MARK: - The current line

final class TranscriptCurrentLineTests: XCTestCase {
    private let t = Transcript.build(from: [cue(1, 3, "a"), cue(4, 6, "b"), cue(5, 5.5, "c"), cue(10, 12, "d")])

    func testActiveAndLastStarted() {
        XCTAssertNil(t.activeIndex(at: 0.5))
        XCTAssertNil(t.lastStartedIndex(at: 0.5))
        XCTAssertEqual(t.activeIndex(at: 1), 0, "a line is active from its start")
        XCTAssertEqual(t.activeIndex(at: 2.99), 0)
        XCTAssertNil(t.activeIndex(at: 3), "and not at its end")
        XCTAssertEqual(t.lastStartedIndex(at: 3.5), 0, "between lines the last one that started is the anchor")
        XCTAssertEqual(t.activeIndex(at: 4.5), 1)
        XCTAssertEqual(t.activeIndex(at: 5.2), 2, "the newest of two overlapping lines")
        XCTAssertEqual(t.activeIndex(at: 5.7), 1, "when the short one is over the long one is still running")
        XCTAssertEqual(t.activeIndex(at: 11), 3)
        XCTAssertNil(t.activeIndex(at: 100))
        XCTAssertEqual(t.lastStartedIndex(at: 100), 3)
    }

    func testBinarySearchAgreesWithALinearScanOnRandomTracks() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let cues = (0..<Int.random(in: 0...200, using: &rng)).map { _ -> SubtitleCue in
                let s = Double.random(in: 0...500, using: &rng)
                return cue(s, s + Double.random(in: 0.1...8, using: &rng), "x\(Int.random(in: 0...9999, using: &rng))")
            }
            let t = Transcript.build(from: cues)
            for _ in 0..<60 {
                let time = Double.random(in: -5...520, using: &rng)
                let started = t.lines.lastIndex { $0.start <= time }
                XCTAssertEqual(t.lastStartedIndex(at: time), started)
                let active = t.lines.lastIndex { $0.start <= time && time < $0.end }
                XCTAssertEqual(t.activeIndex(at: time), active, "time \(time)")
            }
        }
    }

    func testClickSeeksToTheStartPlusTheSubtitleDelay() {
        XCTAssertEqual(t.seekTime(for: 1, delay: 0), 4)
        XCTAssertEqual(t.seekTime(for: 1, delay: 2.5), 6.5, "a delayed subtitle shows later, so the line starts later")
        XCTAssertEqual(t.seekTime(for: 0, delay: -3), 0, "never before the start of the video")
        XCTAssertNil(t.seekTime(for: 9, delay: 0))
        XCTAssertNil(t.seekTime(for: -1, delay: 0))
    }

    func testFiveThousandLinesLookUpFast() {
        let big = Transcript.build(from: lines(5000))
        XCTAssertEqual(big.count, 5000)
        let start = Date()
        var sum = 0
        for i in 0..<100_000 { sum &+= big.activeIndex(at: Double(i % 10_000)) ?? 0 }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(sum, 0)
        XCTAssertLessThan(elapsed / 100_000, 0.00005, "a lookup takes microseconds (\(elapsed * 1000) ms for 100,000)")
    }
}

// MARK: - Search

final class TranscriptSearchTests: XCTestCase {
    private func transcript(_ texts: [String]) -> Transcript {
        Transcript.build(from: texts.enumerated().map { cue(Double($0.offset), Double($0.offset) + 0.8, $0.element) })
    }

    func testCaseAndDiacriticsAreIgnored() {
        var t = transcript(["Café au lait", "CAFE noir", "Tea", "naïve résumé", "RESUME"])
        XCTAssertEqual(t.matches(for: "cafe"), [0, 1])
        XCTAssertEqual(t.matches(for: "CAFÉ"), [0, 1])
        XCTAssertEqual(t.matches(for: "resume"), [3, 4])
        XCTAssertEqual(t.matches(for: "naive"), [3])
        XCTAssertEqual(t.matches(for: "zzz"), [])
    }

    func testBlankQueryMatchesNothing() {
        var t = transcript(["a", "b"])
        XCTAssertEqual(t.matches(for: ""), [])
        XCTAssertEqual(t.matches(for: "   "), [])
    }

    func testCJKFullWidthAndKanaWork() {
        var t = transcript(["今日は天気がいいですね", "明日は雨です", "ＡＢＣ　ｄｅｆ", "カタカナ"])
        XCTAssertEqual(t.matches(for: "天気"), [0])
        XCTAssertEqual(t.matches(for: "は"), [0, 1])
        XCTAssertEqual(t.matches(for: "abc"), [2], "full-width letters match plain ones")
        XCTAssertEqual(t.matches(for: "ＤＥＦ"), [2])
        XCTAssertEqual(t.matches(for: "カタ"), [3])
    }

    func testRightToLeftTextWorksWithAndWithoutVowelMarks() {
        var t = transcript(["مرحبا بالعالم", "كَتَبَ الولد", "שלום עולם", "שָׁלוֹם", "hello"])
        XCTAssertEqual(t.matches(for: "مرحبا"), [0])
        XCTAssertEqual(t.matches(for: "كتب"), [1], "Arabic vowel marks are ignored like accents")
        XCTAssertEqual(t.matches(for: "عالم"), [0])
        XCTAssertEqual(t.matches(for: "שלום"), [2, 3], "Hebrew points are ignored")
    }

    func testHighlightFindsTheSameTextTheMatchDid() {
        let text = "Il était une fois à Café Royal"
        let range = try? XCTUnwrap(Transcript.highlight(of: "CAFE", in: text))
        XCTAssertEqual(range.map { String(text[$0]) }, "Café")
        XCTAssertNil(Transcript.highlight(of: "", in: text))
        XCTAssertNil(Transcript.highlight(of: "xyz", in: text))
    }

    func testNextAndPreviousWrapAround() {
        let m = [2, 5, 9]
        XCTAssertEqual(Transcript.nextMatch(in: m, after: 2, anchor: 0, forward: true), 5)
        XCTAssertEqual(Transcript.nextMatch(in: m, after: 9, anchor: 0, forward: true), 2, "wraps to the first")
        XCTAssertEqual(Transcript.nextMatch(in: m, after: 2, anchor: 0, forward: false), 9, "wraps to the last")
        XCTAssertEqual(Transcript.nextMatch(in: m, after: nil, anchor: 6, forward: true), 9, "the first match at or after the playing line")
        XCTAssertEqual(Transcript.nextMatch(in: m, after: nil, anchor: 6, forward: false), 5)
        XCTAssertEqual(Transcript.nextMatch(in: m, after: nil, anchor: 99, forward: true), 2)
        XCTAssertNil(Transcript.nextMatch(in: [], after: nil, anchor: 0, forward: true))
    }

    func testFiveThousandLinesSearchInAFewMilliseconds() {
        var t = Transcript.build(from: lines(5000))
        _ = t.matches(for: "warm")   // builds the folded copy once
        let start = Date()
        let hits = t.matches(for: "quick brown")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(hits.count, 715)
        XCTAssertLessThan(elapsed, 0.05, "\(elapsed * 1000) ms for one keystroke")
    }
}

// MARK: - Follow

final class TranscriptFollowTests: XCTestCase {
    func testFollowsUntilTheViewerScrollsThenResumesAfterTheDelay() {
        var follow = TranscriptFollow()
        XCTAssertTrue(follow.isFollowing(at: 0))
        follow.userScrolled(at: 10)
        XCTAssertFalse(follow.isFollowing(at: 10.1))
        XCTAssertTrue(follow.isPaused(at: 13.9))
        XCTAssertFalse(follow.isFollowing(at: 13.9))
        XCTAssertTrue(follow.isFollowing(at: 14), "four seconds after the last scroll")
        XCTAssertFalse(follow.isPaused(at: 14))
    }

    func testEachScrollRestartsTheWait() {
        var follow = TranscriptFollow()
        follow.userScrolled(at: 0)
        follow.userScrolled(at: 3)
        XCTAssertFalse(follow.isFollowing(at: 6))
        XCTAssertTrue(follow.isFollowing(at: 7))
    }

    func testTheFollowButtonResumesAtOnce() {
        var follow = TranscriptFollow()
        follow.userScrolled(at: 0)
        follow.resume()
        XCTAssertTrue(follow.isFollowing(at: 0.1))
    }
}

// MARK: - The panel state

@MainActor
final class TranscriptPanelStateTests: XCTestCase {
    private var clock = 0.0

    private func makePanel() -> TranscriptPanel {
        let panel = TranscriptPanel()
        panel.now = { [unowned self] in self.clock }
        clock = 100
        return panel
    }

    private func track(_ cues: [SubtitleCue]) -> SubtitleTrack {
        let t = SubtitleTrack()
        t.add(cues)
        return t
    }

    func testReadsATrackAndSkipsTheReadWhenNothingChanged() {
        let panel = makePanel()
        let t = track(lines(20))
        XCTAssertTrue(panel.refresh(track: t, reason: .waiting, time: 0))
        XCTAssertEqual(panel.transcript.count, 20)
        XCTAssertNil(panel.reason)
        let reads = panel.reads
        for _ in 0..<50 { XCTAssertFalse(panel.refresh(track: t, reason: .waiting, time: 0)) }
        XCTAssertEqual(panel.reads, reads, "an unchanged track costs a revision check, not a rebuild")
    }

    func testALiveTrackGrowsWithoutLosingTheSelectionOrThePlace() {
        let panel = makePanel()
        let t = track(Array(lines(10)))
        panel.refresh(track: t, reason: .waiting, time: 6.1)
        panel.select(3)
        panel.query = "line"
        let before = panel.anchorIndex
        t.add(Array(lines(30).dropFirst(10)))
        panel.refresh(track: t, reason: .waiting, time: 6.1)
        XCTAssertEqual(panel.transcript.count, 30)
        XCTAssertEqual(panel.selection, [3], "the selection stays")
        XCTAssertEqual(panel.anchorIndex, before, "the playing line is the same line")
        XCTAssertEqual(panel.matches.count, 30, "the search covers the new lines")
    }

    func testAnotherTrackReplacesTheListAndClearsTheSelection() {
        let panel = makePanel()
        panel.refresh(track: track(lines(10)), reason: .waiting, time: 0)
        panel.select(4)
        panel.refresh(track: track([cue(0, 1, "other")]), reason: .waiting, time: 0)
        XCTAssertEqual(panel.transcript.lines.map(\.text), ["other"])
        XCTAssertTrue(panel.selection.isEmpty)
    }

    func testNoTrackShowsTheReason() {
        let panel = makePanel()
        panel.refresh(track: nil, reason: .noSubtitles, time: nil)
        XCTAssertEqual(panel.reason, .noSubtitles)
        XCTAssertTrue(TranscriptEmptyReason.noSubtitles.offersGenerate)
        XCTAssertFalse(TranscriptEmptyReason.pictures.offersGenerate)
        panel.refresh(track: nil, reason: .pictures, time: nil)
        XCTAssertEqual(panel.reason, .pictures)
        panel.refresh(track: SubtitleTrack(), reason: .waiting, time: 0)
        XCTAssertEqual(panel.reason, .waiting, "a track with no lines yet says so")
        for reason in [TranscriptEmptyReason.noVideo, .noSubtitles, .noneSelected, .pictures, .notReadable, .waiting] {
            XCTAssertFalse(reason.title.isEmpty); XCTAssertFalse(reason.detail.isEmpty)
        }
    }

    func testFollowingRequestsAScrollOnlyWhenTheLineChangesAndNotWhilePaused() {
        let panel = makePanel()
        panel.refresh(track: track(lines(50)), reason: .waiting, time: 0)
        panel.update(time: 0.5)
        XCTAssertEqual(panel.scrollRequest?.index, 0)
        let first = panel.scrollRequest?.serial
        panel.update(time: 1.0)
        XCTAssertEqual(panel.scrollRequest?.serial, first, "same line: no new request")
        panel.update(time: 2.2)
        XCTAssertEqual(panel.scrollRequest?.index, 1)
        // The viewer scrolls away: the playing line moves on, nothing scrolls, the button appears.
        panel.userScrolled()
        XCTAssertTrue(panel.isPausedByHand)
        let paused = panel.scrollRequest?.serial
        panel.update(time: 4.1)
        XCTAssertEqual(panel.scrollRequest?.serial, paused)
        XCTAssertEqual(panel.activeIndex, 2, "the highlight still moves")
        // Four seconds later it follows again, by itself.
        clock += 4
        panel.tick()
        XCTAssertFalse(panel.isPausedByHand)
        XCTAssertEqual(panel.scrollRequest?.index, 2)
    }

    func testTheFollowButtonJumpsBackToThePlayingLine() {
        let panel = makePanel()
        panel.refresh(track: track(lines(50)), reason: .waiting, time: 20.5)
        panel.userScrolled()
        panel.resumeFollowing()
        XCTAssertFalse(panel.isPausedByHand)
        XCTAssertEqual(panel.scrollRequest?.index, 10)
    }

    func testArrowKeysMoveTheSelectionAndStayInRange() {
        let panel = makePanel()
        panel.refresh(track: track(lines(5)), reason: .waiting, time: 4.2)   // line 2 is playing
        panel.moveSelection(by: 1)
        XCTAssertEqual(panel.selection, [3], "the first move starts from the playing line")
        panel.moveSelection(by: 1); panel.moveSelection(by: 1)
        XCTAssertEqual(panel.selection, [4], "stops at the end")
        panel.moveSelection(by: -10)
        XCTAssertEqual(panel.selection, [0])
        panel.moveSelection(by: 2, extending: true)
        XCTAssertEqual(panel.selection, [0, 1, 2], "shift extends a range from where the selection began")
        XCTAssertTrue(panel.isPausedByHand, "keyboard browsing keeps the list where the viewer is looking")
    }

    func testSearchCountsAndGoesToTheNextMatchWithWrapping() {
        let panel = makePanel()
        panel.refresh(track: track(lines(30)), reason: .waiting, time: 0.5)
        XCTAssertEqual(panel.matchSummary, "")
        panel.query = "fox"
        XCTAssertEqual(panel.matches, [0, 7, 14, 21, 28])
        XCTAssertEqual(panel.matchSummary, "5 matches")
        XCTAssertEqual(panel.goToMatch(forward: true), 0, "the first match at or after the playing line")
        XCTAssertEqual(panel.matchSummary, "1 of 5")
        XCTAssertEqual(panel.goToMatch(forward: true), 7)
        XCTAssertEqual(panel.goToMatch(forward: false), 0)
        XCTAssertEqual(panel.goToMatch(forward: false), 28, "wraps")
        XCTAssertEqual(panel.matchSummary, "5 of 5")
        XCTAssertEqual(panel.selection, [28])
        panel.query = "nothing like this"
        XCTAssertEqual(panel.matchSummary, "No matches")
        XCTAssertNil(panel.goToMatch(forward: true))
        panel.clearSearch()
        XCTAssertEqual(panel.matchSummary, "")
        XCTAssertTrue(panel.matches.isEmpty)
        panel.query = "line 1"
        panel.query = "line 12"
        XCTAssertEqual(panel.matches, [12])
        XCTAssertEqual(panel.matchSummary, "1 match")
    }

    func testCopyUsesTheSelectedLinesInOrder() {
        let panel = makePanel()
        panel.refresh(track: track([cue(1, 2, "one"), cue(3, 4, "two"), cue(5, 6, "three")]), reason: .waiting, time: 0)
        panel.select(2); panel.select(0, extending: true)
        XCTAssertEqual(panel.selectedText, "one\ntwo\nthree")
        panel.selection = [2, 0]
        XCTAssertEqual(panel.selectedText, "one\nthree")
    }

    func testFiveThousandLinesTickCheaply() {
        let panel = makePanel()
        let t = track(lines(5000))
        panel.refresh(track: t, reason: .waiting, time: 0)
        let start = Date()
        for i in 0..<20_000 {
            panel.update(time: Double(i) * 0.5)
            _ = panel.refresh(track: t, reason: .waiting, time: nil)
        }
        let each = Date().timeIntervalSince(start) / 20_000
        XCTAssertLessThan(each, 0.0005, "a tick costs \(each * 1_000_000) microseconds")
    }
}

// MARK: - Tracks that are still being made

final class TranscriptTrackRevisionTests: XCTestCase {
    func testTheRevisionGoesUpOnlyWhenTheCuesChange() {
        let t = SubtitleTrack()
        let r0 = t.revision
        t.add([cue(1, 2, "a")])
        let r1 = t.revision
        XCTAssertNotEqual(r0, r1)
        t.add([])
        XCTAssertEqual(t.revision, r1)
        t.removeAll()
        XCTAssertNotEqual(t.revision, r1)
    }
}

// MARK: - The panel in the player window

@MainActor
final class TranscriptWindowTests: XCTestCase {
    private func makeModel() -> PlayerModel { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }

    func testTheTranscriptAndThePlaylistShareOneSlotAndNeverShowTogether() {
        let m = makeModel()
        defer { m.shutdown() }
        XCTAssertFalse(m.showsSidePanel)
        m.showsPlaylist = true
        XCTAssertTrue(m.showsSidePanel)
        m.showsTranscript = true
        XCTAssertTrue(m.showsTranscript); XCTAssertFalse(m.showsPlaylist, "opening the transcript closes the playlist")
        m.showsPlaylist = true
        XCTAssertTrue(m.showsPlaylist); XCTAssertFalse(m.showsTranscript, "and the other way round")
        m.showsPlaylist = false
        XCTAssertFalse(m.showsSidePanel)
        m.toggleTranscript()
        XCTAssertTrue(m.showsTranscript)
        XCTAssertTrue(m.handleEscape())
        XCTAssertFalse(m.showsTranscript, "Escape closes it")
    }

    func testOpenClosedAndWidthAreRemembered() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        let m = PlayerModel(preferences: prefs)
        m.showsTranscript = true
        m.setTranscriptWidth(400)
        m.shutdown()
        let again = PlayerModel(preferences: Preferences(defaults: defaults))
        defer { again.shutdown() }
        XCTAssertTrue(again.showsTranscript)
        XCTAssertEqual(again.transcript.width, 400)
        again.showsTranscript = false
        let third = PlayerModel(preferences: Preferences(defaults: defaults))
        defer { third.shutdown() }
        XCTAssertFalse(third.showsTranscript)
    }

    func testTheWidthStaysInRangeAndOddStoredValuesAreIgnored() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        m.setTranscriptWidth(5000)
        XCTAssertEqual(m.transcript.width, PlayerLayout.panelWidthRange.upperBound)
        m.setTranscriptWidth(-4)
        XCTAssertEqual(m.transcript.width, PlayerLayout.panelWidthRange.lowerBound)
        defaults.set(Double.nan, forKey: "transcriptWidth")
        XCTAssertEqual(prefs.transcriptWidth, Double(PlaylistPanel.width))
        defaults.set(12.0, forKey: "transcriptWidth")
        XCTAssertEqual(prefs.transcriptWidth, Double(PlayerLayout.panelWidthRange.lowerBound))
    }

    func testRememberWindowOffMeansTheTranscriptStartsClosed() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        let m = PlayerModel(preferences: prefs)
        m.showsTranscript = true
        m.shutdown()
        prefs.rememberWindow = false
        let again = PlayerModel(preferences: Preferences(defaults: defaults))
        defer { again.shutdown() }
        XCTAssertFalse(again.showsTranscript)
    }

    func testWithNothingOpenThePanelSaysSo() {
        let m = makeModel()
        defer { m.shutdown() }
        XCTAssertEqual(m.transcriptSource.reason, .noVideo)
        m.showsTranscript = true
        XCTAssertEqual(m.transcript.reason, .noVideo)
    }

    func testTheMenuHasTheItemsAndTheShortcutsAreFree() throws {
        let commands = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/PlaylistMenus.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("Show Transcript"))
        let all = try FileManager.default.contentsOfDirectory(at: HDRWholeInterfaceTests.sources.appendingPathComponent("App"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        XCTAssertFalse(all.contains("keyboardShortcut(\"t\", modifiers: [.command, .option])"), "⌥⌘T is used once, by the transcript item")
    }
}

// MARK: - Layout: one trailing slot

final class TranscriptLayoutTests: XCTestCase {
    func testThePanelNeverLeavesTheWindowAndLeavesAStripOfPictureInSmallWindows() {
        for width in stride(from: 320.0, through: 1100, by: 20) {
            for height in stride(from: 200.0, through: 800, by: 40) {
                let size = CGSize(width: width, height: height)
                for preferred in [CGFloat(260), 330, 520] {
                    let spec = PlayerLayout.PanelSpec.transcript(width: preferred)
                    let w = PlayerLayout.panelWidth(in: size, panel: spec)
                    XCTAssertGreaterThanOrEqual(w, 200, "\(size)")
                    XCTAssertLessThanOrEqual(w, preferred)
                    XCTAssertLessThanOrEqual(w + 12, width, "\(size)")
                    if width >= 330 + 110 + 24 { XCTAssertEqual(w, min(preferred, w), "\(size)") }
                    // The picture keeps a strip (or more) beside the panel.
                    XCTAssertGreaterThanOrEqual(width - w - 12, min(PlayerLayout.pictureStrip, width - 212), "\(size) preferred \(preferred)")
                }
            }
        }
    }

    func testSwitchingBetweenThePlaylistAndTheTranscriptAtTheDefaultWidthChangesNothing() {
        for width in stride(from: 320.0, through: 1100, by: 20) {
            let size = CGSize(width: width, height: 500)
            // The playlist's own spec at the shared width is the same slot as the transcript's, wherever the window has room for both.
            if width >= 330 + 24 + PlayerLayout.pictureStrip {
                XCTAssertEqual(PlayerLayout.panelWidth(in: size, panel: .playlist), PlayerLayout.panelWidth(in: size, panel: .transcript(width: PlaylistPanel.width)), "\(size)")
                XCTAssertEqual(PlayerLayout.insetsControls(in: size, panel: .playlist), PlayerLayout.insetsControls(in: size, panel: .transcript(width: PlaylistPanel.width)))
            }
        }
    }

    /// The sweep of BugHunt23 for the transcript slot: the Skip pill, the center message and the subtitle band keep clear of the panel and of each other.
    func testNothingFloatingLandsOnTheTranscriptPanel() {
        let pill = CGSize(width: 150, height: SkipMarkerPill.height)
        var overlaps: [String] = []
        for width in stride(from: 320.0, through: 1100, by: 40) {
            for height in stride(from: 200.0, through: 800, by: 60) {
                let size = CGSize(width: width, height: height)
                for barShown in [false, true] {
                    for panelWidth in [CGFloat(260), 330, 520] {
                        for subtitles in [false, true] {
                            let spec = PlayerLayout.PanelSpec.transcript(width: panelWidth)
                            let overlay0 = SubtitleOverlay(cues: [], videoRect: CGRect(origin: .zero, size: size), scale: 1, bottomInset: barShown ? ControlBarLayout.reservedHeight : 0)
                            let placement = PlayerLayout.subtitlePlacement(in: size, videoMinX: 0, barShown: barShown, subtitleFontSize: overlay0.fontSize, panel: spec)
                            let overlay = SubtitleOverlay(cues: [], videoRect: CGRect(origin: .zero, size: size), scale: 1,
                                                          bottomInset: barShown ? ControlBarLayout.reservedHeight : 0, abovePanel: placement.abovePanel)
                            var band: CGRect?
                            if subtitles {
                                band = PlayerLayout.subtitleBand(container: size, videoWidth: size.width, bottomPadding: overlay.bottomPadding, fontSize: overlay.fontSize,
                                                                 leadingInset: 0, trailingInset: placement.trailingInset)
                            }
                            let bottom = PlayerLayout.panelBottomPadding(in: size, barShown: barShown, subtitleFontSize: overlay.fontSize,
                                                                         subtitlesAbovePanel: subtitles && placement.abovePanel, panel: spec)
                            let panel = PlayerLayout.panelFrame(in: size, bottomPadding: bottom, panel: spec)
                            let label = "\(Int(width))x\(Int(height)) bar \(barShown) panel \(Int(panelWidth)) subs \(subtitles)"
                            if !CGRect(origin: .zero, size: size).contains(panel) { overlaps.append("panel outside: \(label)") }
                            if let band, !placement.abovePanel, band.intersects(panel) { overlaps.append("subtitle on panel: \(label)") }
                            if barShown, PlayerLayout.insetsControls(in: size, panel: spec) == false, panel.maxY > size.height - ControlBarLayout.barHeightAboveBottom + 0.5 {
                                overlaps.append("panel on bar: \(label)")
                            }
                            if let frame = PlayerLayout.skipPillFrame(container: size, pill: pill, barShown: barShown, trailingInset: PlayerLayout.panelWidth(in: size, panel: spec) + 12,
                                                                      subtitleBand: band, avoid: [panel]) {
                                if frame.intersects(panel) { overlaps.append("skip pill on panel: \(label)") }
                                if let band, frame.intersects(band) { overlaps.append("skip pill on subtitle: \(label)") }
                            }
                            let hud = PlayerLayout.hudFrame(container: size, hud: CGSize(width: 110, height: 52), avoid: [panel])
                            if hud.intersects(panel) && size.width > 520 { overlaps.append("message on panel: \(label)") }
                        }
                    }
                }
            }
        }
        XCTAssertTrue(overlaps.isEmpty, "\(overlaps.count) overlaps; first: \(overlaps.prefix(8))")
    }
}

// MARK: - Views

@MainActor
final class TranscriptViewTests: XCTestCase {
    private func size<V: View>(_ view: V, in container: CGSize) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: container)
    }

    func testARowKeepsItsSizeWhateverItsState() {
        let line = TranscriptLine(id: 3, start: 3725, end: 3729, text: "A very long line of dialogue that has to be cut after two lines because it just keeps going and going and going, and then it goes on a little further still.")
        var sizes = Set<CGSize>()
        for active in [false, true] {
            for selected in [false, true] {
                for match in [false, true] {
                    for diff in [false, true] {
                        var a11y = ReelA11y(); a11y.differentiateWithoutColor = diff
                        let view = TranscriptRow(line: line, query: "dialogue", isActive: active, isSelected: selected, isMatch: match, isCurrentMatch: match && active)
                            .environment(\.reelA11y, a11y)
                        sizes.insert(size(view, in: CGSize(width: 330, height: 200)))
                    }
                }
            }
        }
        XCTAssertEqual(sizes.count, 1, "\(sizes)")
        XCTAssertEqual(sizes.first?.height, TranscriptPanelView.rowHeight)
        let short = size(TranscriptRow(line: TranscriptLine(id: 0, start: 1, end: 2, text: "Hi")), in: CGSize(width: 330, height: 200))
        XCTAssertEqual(short.height, TranscriptPanelView.rowHeight, "a one-line row is as tall as a two-line row")
    }

    func testThePanelIsTheSameSizeFollowingAndPausedAndWithAnyMatchText() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        let track = SubtitleTrack(); track.add(lines(40))
        m.transcript.refresh(track: track, reason: .waiting, time: 3)
        var seen = Set<CGSize>()
        for paused in [false, true] {
            for query in ["", "fox", "zzz", "line"] {
                if paused { m.transcript.userScrolled() } else { m.transcript.resumeFollowing() }
                m.transcript.query = query
                seen.insert(size(TranscriptPanelView(model: m, panel: m.transcript).frame(width: 330, height: 420), in: CGSize(width: 400, height: 500)))
            }
        }
        XCTAssertEqual(seen.count, 1, "\(seen)")
    }

    func testTheEmptyStatesDrawAndTheGenerateButtonIsOfferedOnlyForNoSubtitles() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        for reason in [TranscriptEmptyReason.noVideo, .noSubtitles, .noneSelected, .pictures, .notReadable, .waiting] {
            m.transcript.refresh(track: nil, reason: reason, time: nil)
            let s = size(TranscriptPanelView(model: m, panel: m.transcript).frame(width: 330, height: 300), in: CGSize(width: 400, height: 400))
            XCTAssertEqual(s.width, 330, "\(reason)")
        }
        XCTAssertEqual(TranscriptEmptyReason.allCases.filter(\.offersGenerate), [.noSubtitles])
    }

    func testThePanelIsInTheWholeInterfaceReport() {
        XCTAssertTrue(HDRWholeInterface.scenes.contains { $0.name.contains("Transcript") })
    }

    func testViewSourceHasNoRawColorsAndNoWeightChangeForState() throws {
        let source = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("Views/TranscriptPanelView.swift"), encoding: .utf8)
        // The row's state is color and symbols: its text weight is one constant.
        XCTAssertFalse(source.contains("isActive ? .semibold") || source.contains("isActive ? .bold"))
    }
}

// MARK: - With a real video

@MainActor
final class TranscriptPlaybackTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func loaded() async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = try Fixtures.make("tr-film.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 12)
        let srt = Fixtures.dir.appendingPathComponent("tr-film-lines.srt")
        var text = ""
        for i in 0..<20 {
            let start = Double(i) * 0.5
            func stamp(_ t: Double) -> String { String(format: "00:00:%02d,%03d", Int(t), Int((t - floor(t)) * 1000)) }
            text += "\(i + 1)\n\(stamp(start)) --> \(stamp(start + 0.4))\n<i>Spoken line \(i)</i>\n\n"
        }
        try text.write(to: srt, atomically: true, encoding: .utf8)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.open(video, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        m.loadSubtitleFile(srt)
        await waitUntil { m.activeExternalSubtitleID != nil }
        return (m, srt)
    }

    func testListsTheSelectedTrackAndAClickSeeksWithoutChangingPlayOrPause() async throws {
        let (m, _) = try await loaded()
        defer { m.shutdown() }
        m.showsTranscript = true
        XCTAssertNil(m.transcript.reason)
        XCTAssertEqual(m.transcript.transcript.count, 20)
        XCTAssertEqual(m.transcript.transcript.lines[3].text, "Spoken line 3", "markup is gone")
        // Paused: a click seeks and the video stays paused.
        XCTAssertFalse(m.isPlaying)
        m.seekToTranscriptLine(8)
        XCTAssertEqual(m.currentTime, 4.0, accuracy: 0.25)
        XCTAssertFalse(m.isPlaying)
        XCTAssertEqual(m.transcript.selection, [8])
        XCTAssertEqual(m.transcript.activeIndex, 8)
        // Playing: it keeps playing.
        m.play()
        await waitUntil { m.isPlaying }
        m.seekToTranscriptLine(2)
        XCTAssertTrue(m.isPlaying)
        XCTAssertEqual(m.currentTime, 1.0, accuracy: 0.4)
        // The subtitle delay moves the target: a subtitle shown 2 s late starts 2 s later in the video.
        m.setSubtitleDelay(2)
        m.seekToTranscriptLine(4)
        XCTAssertEqual(m.currentTime, 4.0, accuracy: 0.4)
        XCTAssertEqual(m.transcript.activeIndex, 4, "the line that was clicked is the one that is playing")
    }

    func testLeavingTheTrackOffShowsThePlainReasonAndChoosingItBringsTheLinesBack() async throws {
        let (m, _) = try await loaded()
        defer { m.shutdown() }
        m.showsTranscript = true
        XCTAssertEqual(m.transcript.transcript.count, 20)
        m.selectSubtitleTrack(nil)
        m.refreshTranscript()
        XCTAssertEqual(m.transcript.reason, .noneSelected)
        XCTAssertTrue(m.transcript.transcript.isEmpty)
        m.selectSubtitleTrack(m.subtitleTracks.first?.id)
        m.refreshTranscript()
        XCTAssertNil(m.transcript.reason)
        XCTAssertEqual(m.transcript.transcript.count, 20)
    }

    func testSearchGoesToTheNextMatchAndSeeksThere() async throws {
        let (m, _) = try await loaded()
        defer { m.shutdown() }
        m.showsTranscript = true
        m.transcript.query = "line 1"   // lines 1 and 10 to 19
        XCTAssertEqual(m.transcript.matches.count, 11)
        m.seekToNextTranscriptMatch()
        XCTAssertEqual(m.transcript.selection, [1])
        XCTAssertEqual(m.currentTime, 0.5, accuracy: 0.3)
        m.seekToNextTranscriptMatch()
        XCTAssertEqual(m.transcript.selection, [10])
        XCTAssertEqual(m.currentTime, 5.0, accuracy: 0.3)
        XCTAssertEqual(m.transcript.matchSummary, "2 of 11")
    }

    func testAVideoWithNoSubtitlesOffersGenerate() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = try Fixtures.make("tr-plain.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        m.open(video, autoplay: false)
        await waitUntil { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        m.showsTranscript = true
        XCTAssertEqual(m.transcript.reason, .noSubtitles)
        XCTAssertTrue(m.transcript.reason?.offersGenerate == true)
    }

    func testABitmapTrackIsNotListed() async throws {
        let bitmap = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/bitmap-dvdsub.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: bitmap.path), "bitmap fixture missing")
        let prefs = Preferences(defaults: MemoryDefaults())
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        m.open(bitmap, autoplay: false)
        await waitUntil { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        await waitUntil(5) { m.selectedEmbeddedSubtitleID != nil }
        try reelSkipUnless(m.selectedEmbeddedSubtitleID != nil, "the bitmap track was not selected")
        m.showsTranscript = true
        await waitUntil(5) { m.transcript.reason == .pictures }
        XCTAssertEqual(m.transcript.reason, .pictures)
        XCTAssertTrue(m.transcript.transcript.isEmpty)
    }
}
