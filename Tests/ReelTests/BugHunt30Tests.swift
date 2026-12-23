import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

// Round 30 (0.1.34 work): a hunt over the transcript panel. Each bug found here was proven by a test that failed on the code before the fix
// (the output is kept in the round's scratch folder); the rest are locked in as "tried, not reproduced".

private func cue(_ start: Double, _ end: Double, _ text: String?) -> SubtitleCue { SubtitleCue(start: start, end: end, text: text) }

/// Lines "Line i of the film", 2 s apart.
private func film(_ range: Range<Int>) -> [SubtitleCue] {
    range.map { i in cue(Double(i) * 2, Double(i) * 2 + 1.5, "Line \(i) of the film") }
}

// MARK: - The panel's state

@MainActor
final class BugHunt30PanelStateTests: XCTestCase {
    private var clock = 100.0

    private func makePanel() -> TranscriptPanel {
        let panel = TranscriptPanel()
        panel.now = { [unowned self] in self.clock }
        return panel
    }

    private func track(_ cues: [SubtitleCue]) -> SubtitleTrack {
        let t = SubtitleTrack()
        t.add(cues)
        return t
    }

    /// Translating and generating start at the playhead, so the lines that arrive later belong BEFORE the ones already shown.
    func testLinesThatArriveBeforeTheSelectedOneLeaveTheSelectionAndTheSearchOnTheirLines() {
        let panel = makePanel()
        let t = track(film(10..<20))
        panel.refresh(track: t, reason: .waiting, time: 28.5)   // Line 14 of the film is playing: row 4
        panel.select(4)
        panel.query = "line 1"
        XCTAssertEqual(panel.goToMatch(forward: true), 4, "the match at the playing line")
        XCTAssertEqual(panel.matchSummary, "5 of 10")
        t.add(film(0..<10))
        panel.refresh(track: t, reason: .waiting, time: 28.5)
        XCTAssertEqual(panel.transcript.count, 20)
        XCTAssertEqual(panel.selection.map { panel.transcript.lines[$0].text }, ["Line 14 of the film"], "the selection stays on its line, now row 14")
        XCTAssertEqual(panel.activeIndex, 14, "the playing line is the same line")
        XCTAssertEqual(panel.matchSummary, "6 of 11", "the count updates and the current match is still Line 14")
    }

    /// A different track (another file, another language) is a new list: the viewer should be following it, whatever the last one was doing.
    func testAnotherTrackBringsFollowingBack() {
        let panel = makePanel()
        panel.refresh(track: track(film(0..<30)), reason: .waiting, time: 10.5)
        panel.userScrolled()
        XCTAssertTrue(panel.isPausedByHand)
        panel.refresh(track: track(film(0..<40)), reason: .waiting, time: 10.5)
        XCTAssertFalse(panel.isPausedByHand, "the Follow button is for the old list")
        XCTAssertEqual(panel.scrollRequest?.index, 5, "the new list opens on the playing line")
    }

    /// Changing the subtitle delay while paused moves the playing line; nothing else ticks while paused.
    func testChangingTheTimeWithoutChangingTheTrackMovesThePlayingLine() {
        let panel = makePanel()
        let t = track(film(0..<30))
        panel.refresh(track: t, reason: .waiting, time: 2.2)
        XCTAssertEqual(panel.activeIndex, 1)
        panel.refresh(track: t, reason: .waiting, time: 4.2)   // what refreshTranscript passes after a delay change
        XCTAssertEqual(panel.activeIndex, 2, "an unchanged track still moves the playing line to the time it is given")
    }

    func testEscapeTakesOneLayerAtATime() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        m.showsTranscript = true
        m.transcript.searchHasFocus = true
        m.transcript.refresh(track: track(film(0..<5)), reason: .waiting, time: 0)
        m.transcript.query = "line"
        XCTAssertTrue(m.handleEscape())
        XCTAssertEqual(m.transcript.query, "", "the first Escape clears the search")
        XCTAssertTrue(m.showsTranscript, "and leaves the panel open")
        XCTAssertTrue(m.handleEscape())
        XCTAssertTrue(m.showsTranscript, "the second leaves the search field")
        m.transcript.searchHasFocus = false
        XCTAssertTrue(m.handleEscape())
        XCTAssertFalse(m.showsTranscript, "the third closes the panel")
    }

    /// The pointer was over the panel when it went away: nothing will say it left, and the control bar would never hide again.
    func testClosingThePanelUnderThePointerReleasesTheHover() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        m.showsTranscript = true
        m.panelHoverChanged(true)
        XCTAssertTrue(m.isHoveringControls)
        m.showsTranscript = false
        XCTAssertFalse(m.isHoveringControls)
        m.showsPlaylist = true
        m.panelHoverChanged(true)
        m.showsTranscript = true   // replaces the playlist, under the same pointer
        XCTAssertFalse(m.isHoveringControls)
        // A pointer on the control bar is not the panel's business.
        m.showsTranscript = false
        m.isHoveringControls = true
        m.showsTranscript = true
        m.showsTranscript = false
        XCTAssertTrue(m.isHoveringControls, "the bar's own hover stays")
    }
}

// MARK: - The look

@MainActor
final class BugHunt30LookTests: XCTestCase {
    /// The playing line must be the most prominent one. The accent mixed toward white measures about 0.73 luminance against 1.0 for white.
    func testThePlayingLineReadsBrighterThanTheOthers() {
        let accent = AccentOnDark.rgb(accent: NSColor.controlAccentColor)
        let accentLuminance = Contrast.luminance(r: accent.r, g: accent.g, b: accent.b)
        print("MEASURED accent text luminance \(accentLuminance), white 1.0")
        XCTAssertLessThan(accentLuminance, 1, "the premise: the accent is dimmer than white")
        let active = TranscriptRow.textWhite(isActive: true)
        let other = TranscriptRow.textWhite(isActive: false)
        XCTAssertGreaterThan(active, other, "the playing line is the brightest text in the list")
        XCTAssertEqual(active, 1)
        // The other lines still read: at least 4.5:1 over the lightest the dark glass gets (luminance 0.12).
        XCTAssertGreaterThanOrEqual(Contrast.whiteText(alpha: other, over: 0.12), 4.5)
    }

    /// The search row at the narrowest panel (a 320 pt window leaves 200 pt): the field must still show a word.
    func testTheSearchFieldKeepsARealWidthAtEveryPanelWidth() {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { m.shutdown() }
        let track = SubtitleTrack(); track.add(film(0..<20))
        m.transcript.refresh(track: track, reason: .waiting, time: 3)
        for width in [200.0, 230, 260, 290, 330, 420, 520] {
            let host = NSHostingView(rootView: TranscriptPanelView(model: m, panel: m.transcript).frame(width: width, height: 300))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            host.layoutSubtreeIfNeeded()
            var fields: [NSView] = []
            func walk(_ v: NSView) { if v is NSTextField || v is NSTextView { fields.append(v) }; v.subviews.forEach(walk) }
            walk(host)
            let widest = fields.map(\.frame.width).max() ?? 0
            XCTAssertGreaterThanOrEqual(widest, 96, "the search field is \(widest) pt wide in a \(width) pt panel")
        }
    }
}

// MARK: - Statistics after a file change

@MainActor
final class BugHunt30StatisticsTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(1)) }
    }

    /// Opening another file must not leave the previous file's numbers on the panel until the next half-second tick.
    func testTheStatisticsOfThePreviousFileAreGoneTheMomentTheEngineIsReplaced() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let first = try Fixtures.make("bh30-a.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 6)
        let second = try Fixtures.make("bh30-b.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 6)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        m.showsStatistics = true
        m.open(first, autoplay: false)
        await waitUntil { m.status == .ready && m.statistics != nil }
        try reelSkipUnless(m.statistics?.engine == .native, "the first file did not open in the native engine")
        let firstEngine = m.engine
        m.open(second, autoplay: false)
        await waitUntil { m.engine != nil && m.engine !== firstEngine }
        XCTAssertNotNil(m.engine)
        XCTAssertTrue(m.statistics == nil || m.statistics?.engine == m.engine?.kind, "the panel shows \(String(describing: m.statistics?.engine)) numbers for a \(String(describing: m.engine?.kind)) file")
    }
}

// MARK: - Search and copy at size

final class BugHunt30SearchTests: XCTestCase {
    private func big(_ n: Int) -> Transcript {
        Transcript.build(from: (0..<n).map { i in cue(Double(i) * 2, Double(i) * 2 + 1.5, "Line \(i): the quick brown fox jumps over the lazy dog \(i % 97) and the café ΑΒΓ مرحبا") })
    }

    /// CPU seconds this thread has used. Wall-clock time would also count the time another process held the core, which says nothing
    /// about the search (a machine busy with other builds made a 0.15 s search read 0.43 s).
    private func cpuSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    func testTwentyThousandLinesSearchAndCopyWithoutAStall() {
        var t = big(20_000)
        var start = cpuSeconds()
        _ = t.matches(for: "lazy")   // first search: builds the folded keys
        let first = cpuSeconds() - start
        start = cpuSeconds()
        for q in ["l", "la", "lazy", "lazy d", "lazy dog 5"] { _ = t.matches(for: q) }
        let typing = (cpuSeconds() - start) / 5
        start = cpuSeconds()
        let text = t.plainText(withTimes: true)
        let copy = cpuSeconds() - start
        print("MEASURED 20,000 lines (CPU time): first search \(Int(first * 1000)) ms, a keystroke \(Int(typing * 1000)) ms, Copy Transcript \(Int(copy * 1000)) ms (\(text.count) characters)")
        XCTAssertLessThan(first, 0.25)
        XCTAssertLessThan(typing, 0.06)
        XCTAssertLessThan(copy, 0.25)
    }

    func testOddQueriesNeverBreakAnything() {
        var t = Transcript.build(from: [cue(0, 1, "Price: $5 (approx.) [sale] *now* \\d+ ^start$"), cue(2, 3, "Hello 👋🏽 world"), cue(4, 5, "e\u{301} vs é"), cue(6, 7, "ＡＢＣ abc"), cue(8, 9, "ไทยภาษา"), cue(10, 11, "שָׁלוֹם")])
        XCTAssertEqual(t.matches(for: "(approx.)"), [0])
        XCTAssertEqual(t.matches(for: "[sale]"), [0])
        XCTAssertEqual(t.matches(for: "\\d+"), [0], "no pattern matching, the text is the text")
        XCTAssertEqual(t.matches(for: "^start$"), [0])
        XCTAssertEqual(t.matches(for: "*now*"), [0])
        XCTAssertEqual(t.matches(for: "👋"), [1])
        XCTAssertEqual(t.matches(for: "👋🏽"), [1])
        XCTAssertEqual(t.matches(for: "e\u{301}"), [0, 1, 2], "accents are ignored, so this is an e")
        XCTAssertEqual(t.matches(for: "é"), [0, 1, 2])
        XCTAssertEqual(t.matches(for: "abc"), [3])
        XCTAssertEqual(t.matches(for: "ＡＢＣ"), [3], "full-width and half-width are one")
        XCTAssertEqual(t.matches(for: "ภาษา"), [4])
        XCTAssertEqual(t.matches(for: "שלום"), [5], "Hebrew points do not matter")
        XCTAssertEqual(t.matches(for: "   "), [])
        XCTAssertEqual(t.matches(for: ""), [])
        XCTAssertEqual(t.matches(for: String(repeating: "x", count: 1000)), [])
        XCTAssertEqual(t.matches(for: String(repeating: "Hello ", count: 200)), [])
    }
}

// MARK: - The last numbers of a run

@MainActor
final class BugHunt30SettledStatisticsTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The native engine reads the player's access log asynchronously, so a plain read trails by one call; the end-of-run report waits for the last one.
    func testTheNativeEnginesLastNumbersAreFinal() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let video = try Fixtures.make("bh30-native.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 6)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        m.open(video, autoplay: true)
        await waitUntil { m.status == .ready && m.currentTime > 1.5 }
        guard let native = m.engine as? NativeEngine else { throw reelSkip("the file did not open in the native engine") }
        // A local file has no access log at all (the player keeps one for streams), so the bit rate comes from the file and there is no number to trail
        // there. The dropped-frame count comes from the frame meter, which the FIRST read attaches: that read has no pictures counted yet (nil, never a
        // made-up 0), and every later read agrees with the settled one or is ahead of it by pictures played in between, never behind.
        let plain = native.statistics()
        XCTAssertNil(plain.droppedFrames, "the first read only starts the meter")
        await waitUntil { (native.statistics().framesDelivered ?? 0) > 20 }
        let before = native.statistics()
        await native.settleStatistics()
        let settled = native.statistics()
        print("MEASURED native statistics: plain read dropped=\(plain.droppedFrames.map(String.init) ?? "-") bit rate=\(plain.bitRate ?? "-"); settled dropped=\(settled.droppedFrames.map(String.init) ?? "-")")
        XCTAssertNotNil(settled.droppedFrames)
        XCTAssertGreaterThanOrEqual(settled.droppedFrames ?? -1, before.droppedFrames ?? 0)
        XCTAssertGreaterThanOrEqual(settled.framesDelivered ?? 0, before.framesDelivered ?? 0)
        XCTAssertEqual(plain.bitRate, settled.bitRate)
    }
}

// MARK: - The rows that exist

final class BugHunt30WindowTests: XCTestCase {
    private let rowHeight = TranscriptPanelView.rowHeight
    private let inset = TranscriptPanelView.listInset

    func testTheWindowAlwaysHoldsTheRowsInSightAndStaysSmall() {
        for count in [0, 1, 5, 40, 5000, 20_000] {
            for viewport in [CGFloat(104), 300, 560, 900] {
                let maxOffset = max(0, 2 * inset + CGFloat(count) * rowHeight - viewport)
                for offset in stride(from: CGFloat(0), through: maxOffset, by: max(1, maxOffset / 97)) {
                    let rows = TranscriptWindow.rows(offset: offset, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset)
                    XCTAssertLessThanOrEqual(rows.upperBound, count)
                    guard count > 0 else { XCTAssertTrue(rows.isEmpty); continue }
                    let first = max(0, Int(((offset - inset) / rowHeight).rounded(.down)))
                    let last = min(count - 1, Int(((offset - inset + viewport) / rowHeight).rounded(.down)))
                    XCTAssertLessThanOrEqual(rows.lowerBound, first, "count \(count) viewport \(viewport) offset \(offset)")
                    XCTAssertGreaterThanOrEqual(rows.upperBound, last + 1, "count \(count) viewport \(viewport) offset \(offset)")
                    XCTAssertLessThanOrEqual(rows.count, Int((max(viewport, rowHeight * 8) / rowHeight).rounded(.up)) + 2 * (TranscriptWindow.buffer + TranscriptWindow.step) + 2, "a window never grows with the transcript")
                }
            }
        }
        XCTAssertEqual(TranscriptWindow.rows(offset: .nan, viewport: .infinity, count: 10, rowHeight: rowHeight, inset: inset).lowerBound, 0)
    }

    func testAJumpBuildsItsRowsInStepsThatEachHoldTheLast() {
        for count in [3, 40, 5000, 20_000] {
            for index in [0, 1, 2, count / 2, count - 2, count - 1] where index >= 0 && index < count {
                let viewport: CGFloat = 560
                let y = min(max(0, inset + CGFloat(index) * rowHeight - (viewport - rowHeight) / 2), max(0, 2 * inset + CGFloat(count) * rowHeight - viewport))
                let stages = TranscriptWindow.stages(offset: y, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset, focus: index)
                XCTAssertFalse(stages.isEmpty)
                XCTAssertEqual(stages.last, TranscriptWindow.rows(offset: y, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset), "the last step is the whole window")
                for (a, b) in zip(stages, stages.dropFirst()) {
                    XCTAssertLessThanOrEqual(b.lowerBound, a.lowerBound); XCTAssertGreaterThanOrEqual(b.upperBound, a.upperBound)
                }
                XCTAssertTrue(stages.first!.contains(index) || count < 3, "the first step holds the line that was jumped to (\(index) in \(stages.first!))")
                XCTAssertLessThanOrEqual(stages.first!.count, 3)
            }
        }
    }

    func testALineOfAnOlderReadingIsFoundByItsStartAndText() {
        let t = Transcript.build(from: [SubtitleCue(start: 1, end: 2, text: "a"), SubtitleCue(start: 3, end: 4, text: "b"), SubtitleCue(start: 3, end: 5, text: "c"), SubtitleCue(start: 6, end: 7, text: "d")])
        for (i, line) in t.lines.enumerated() { XCTAssertEqual(t.index(of: line), i) }
        XCTAssertNil(t.index(of: TranscriptLine(id: 0, start: 3, end: 4, text: "zzz")))
        XCTAssertNil(t.index(of: TranscriptLine(id: 0, start: 9, end: 10, text: "a")))
    }
}

// MARK: - Panel events

@MainActor
final class BugHunt30EventTests: XCTestCase {
    private func track(_ cues: [SubtitleCue]) -> SubtitleTrack { let t = SubtitleTrack(); t.add(cues); return t }

    func testLinesArrivingAboveTheLinesInSightTellTheListHowFarToMove() {
        let panel = TranscriptPanel()
        let t = track(film(10..<30))
        panel.refresh(track: t, reason: .waiting, time: 30.5)
        panel.visibleTop = 5
        XCTAssertNil(panel.lineShift)
        t.add(film(0..<10))
        panel.refresh(track: t, reason: .waiting, time: 30.5)
        XCTAssertEqual(panel.lineShift?.rows, 10, "the line that was the 6th row is now the 16th")
        let serial = panel.lineShift?.serial
        // Lines added at the end change nothing in sight.
        t.add(film(30..<40))
        panel.refresh(track: t, reason: .waiting, time: 30.5)
        XCTAssertEqual(panel.lineShift?.serial, serial)
    }

    func testEscapeAsksTheSearchFieldToLetGoOnce() {
        let panel = TranscriptPanel()
        panel.searchHasFocus = true
        let before = panel.searchReleaseRequest
        XCTAssertTrue(panel.escape())
        XCTAssertEqual(panel.searchReleaseRequest, before + 1)
        panel.searchHasFocus = false
        XCTAssertFalse(panel.escape(), "with nothing to peel off, Escape is the window's")
    }

    /// Keys decided for the panel: the list owns Up, Down and the paging keys; Space, K, J, L and the left and right arrows still reach the player,
    /// and a focused search field owns every plain key.
    func testWhichKeysBelongToTheListAndWhichStayWithThePlayer() throws {
        let commands = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        let lines = commands.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() where line.contains("keyboardShortcut(.space") {
            let next = lines[i + 1]
            XCTAssertFalse(next.contains("listKeysOwned"), "Space plays and pauses while the list has the keyboard")
            XCTAssertTrue(next.contains("keysFree"), "and types a space in the search field")
        }
        for (i, line) in lines.enumerated() where line.contains("keyboardShortcut(.leftArrow, modifiers: [])") || line.contains("keyboardShortcut(.rightArrow, modifiers: [])") {
            XCTAssertFalse(lines[i + 1].contains("listKeysOwned"), "the arrows seek while the list has the keyboard")
        }
        for (i, line) in lines.enumerated() where line.contains("keyboardShortcut(.upArrow, modifiers: [])") || line.contains("keyboardShortcut(.downArrow, modifiers: [])") {
            XCTAssertTrue(lines[i + 1].contains("listKeysOwned"), "Up and Down move the list's selection, not the volume")
        }
    }

    func testAWaveWithASkinToneIsFoundByTheWave() {
        var t = Transcript.build(from: [SubtitleCue(start: 0, end: 1, text: "Hello 👋🏽 there"), SubtitleCue(start: 2, end: 3, text: "plain")])
        XCTAssertEqual(t.matches(for: "👋"), [0])
        XCTAssertNotNil(Transcript.highlight(of: "👋", in: "Hello 👋🏽 there"), "and the line is tinted")
    }
}
