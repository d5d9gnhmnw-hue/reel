import AppKit
import SwiftUI
import XCTest
@testable import Reel

// Round 31 (0.1.35 work): a hunt over the windowed transcript list of 0.1.34. Each bug was shown by a test that failed on the code before the fix
// (output kept in the round's scratch folder); the rest are locked in as "tried, not reproduced".

private func cue(_ start: Double, _ end: Double, _ text: String?) -> SubtitleCue { SubtitleCue(start: start, end: end, text: text) }
private func film(_ range: Range<Int>) -> [SubtitleCue] {
    range.map { i in cue(Double(i) * 2, Double(i) * 2 + 1.5, "Line \(i) of the film") }
}

// MARK: - Jumps that build their rows in steps

final class BugHunt31StagingTests: XCTestCase {
    /// A jump through three steps, then a second jump that needs only one (a short list took the place of the long one): the second one is not
    /// "staging", so scrolling must update the window again. Before the fix the first jump's flag stayed on for ever.
    func testASingleStepJumpAfterAMultiStepJumpLeavesNothingStuck() {
        var staging = TranscriptStaging()
        let first = staging.begin(stageCount: 3)
        XCTAssertTrue(staging.isStaging)
        let second = staging.begin(stageCount: 1)
        XCTAssertFalse(staging.isCurrent(first), "the older jump has been overtaken")
        XCTAssertTrue(staging.isCurrent(second))
        XCTAssertFalse(staging.isStaging, "the newest jump has nothing left to build, so the window follows the scroll again")
    }

    /// A manual scroll (wheel, scroll bar) while the steps are still being built: the rest of the old steps describe a place the viewer has left.
    func testAManualScrollEndsTheStepsOfTheJumpUnderWay() {
        var staging = TranscriptStaging()
        let token = staging.begin(stageCount: 3)
        staging.cancel()
        XCTAssertFalse(staging.isCurrent(token), "no stale step may be applied after the viewer scrolled")
        XCTAssertFalse(staging.isStaging)
        let next = staging.begin(stageCount: 3)
        XCTAssertTrue(staging.isCurrent(next))
        staging.finish(token)
        XCTAssertTrue(staging.isStaging, "a finished older jump does not end the newer one")
        staging.finish(next)
        XCTAssertFalse(staging.isStaging)
    }
}

// MARK: - Lines arriving above the window

@MainActor
final class BugHunt31LiveLinesTests: XCTestCase {
    private func track(_ cues: [SubtitleCue]) -> SubtitleTrack { let t = SubtitleTrack(); t.add(cues); return t }

    /// Two batches of lines arrive above the lines in sight before the list has had a frame to report where it moved. Each batch moved the lines by its
    /// own count, so the list has to move by both. Before the fix the second batch was measured from the old top and the list moved by half.
    func testTwoBatchesAboveBeforeTheListReportsMoveItByBoth() {
        let panel = TranscriptPanel()
        let t = track(film(20..<40))
        panel.refresh(track: t, reason: .waiting, time: 40.5)
        panel.visibleTop = 0
        t.add(film(10..<20))
        panel.refresh(track: t, reason: .waiting, time: 40.5)
        XCTAssertEqual(panel.lineShift?.rows, 10)
        t.add(film(0..<10))
        panel.refresh(track: t, reason: .waiting, time: 40.5)
        XCTAssertEqual(panel.lineShift?.rows, 20, "the lines that were in sight are now 20 rows further down")
        panel.viewReportedTop(20)
        t.add(film(40..<45))   // at the end: nothing moves
        let serial = panel.lineShift?.serial
        panel.refresh(track: t, reason: .waiting, time: 40.5)
        XCTAssertEqual(panel.lineShift?.serial, serial)
    }

    func testFiveHundredLinesArrivingOneAtATimeAboveKeepTheSameLinesInSight() {
        let panel = TranscriptPanel()
        let t = track(film(500..<520))
        panel.refresh(track: t, reason: .waiting, time: 1000.5)
        panel.select(3)
        var top = 0
        panel.viewReportedTop(top)
        for i in stride(from: 499, through: 0, by: -1) {
            t.add([cue(Double(i) * 2, Double(i) * 2 + 1.5, "Line \(i) of the film")])
            panel.refresh(track: t, reason: .waiting, time: 1000.5)
            if let shift = panel.lineShift { top += shift.rows; panel.viewReportedTop(top) }
        }
        XCTAssertEqual(panel.transcript.count, 520)
        XCTAssertEqual(top, 500, "the first line in sight is still Line 500")
        XCTAssertEqual(panel.selection.map { panel.transcript.lines[$0].text }, ["Line 503 of the film"])
    }
}

// MARK: - The stress run's quiet check

final class BugHunt31QuietCheckTests: XCTestCase {
    private func run(loop: Bool, clock: (Double) -> Double) -> Bool {
        var window = QuietWindow(startTime: 100, now: 0)
        var now = 0.0
        while now < 6.3 {
            now += 0.2
            window.sample(time: clock(now), now: now)
            if window.isOver(now: now, changedFile: false) { break }
        }
        return window.failed(now: now, changedFile: false, atEnd: false, loopActive: loop, ready: true)
    }

    func testAStuckClockFailsWithAndWithoutALoop() {
        XCTAssertTrue(run(loop: false) { _ in 100 })
        XCTAssertTrue(run(loop: true) { _ in 100 }, "an active A-B loop never excuses a clock that does not move")
        XCTAssertTrue(run(loop: true) { now in now < 0.5 ? 100 + now * 0.1 : 100.05 }, "a clock that stopped half a second in")
    }

    func testARunningClockAndAShortLoopPass() {
        XCTAssertFalse(run(loop: false) { 100 + $0 })
        // A 1 s loop: the clock runs and wraps, never more than 1 s from where it began (and so never "progressed" by 0.3 s measured from the start... it is).
        XCTAssertFalse(run(loop: true) { 100 + $0.truncatingRemainder(dividingBy: 0.25) }, "a 0.25 s loop keeps moving inside its range")
    }
}

// MARK: - Rows of tall scripts

@MainActor
final class BugHunt31RowHeightTests: XCTestCase {
    /// The natural height of two lines of `text` in the row's text column at the narrowest panel.
    private func height(_ text: String) -> CGFloat {
        let columns = PlayerLayout.panelWidthRange.lowerBound - 2 * 8 - TranscriptPanelView.indicatorWidth - TranscriptPanelView.timeWidth - 12 - 3 * 8
        let view = Text(verbatim: text).font(.system(size: 13)).lineLimit(2).frame(width: columns, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 400, height: 4000)).height
    }

    func testTwoLinesOfTallScriptsFitInARow() {
        let long = { (s: String) in String(repeating: s + " ", count: 30) }
        let samples = [
            "Thai": long("สวัสดีครับ ผู้ชมทุกท่าน ยินดีต้อนรับ ก๊ะ ก้ะ กั๊ะ"),
            "Devanagari": long("क्षत्रिय ज्ञानी श्रृंगार द्वारा कृपया धन्यवाद"),
            "Arabic": long("مَرْحَبًا بِكُمْ فِي الْعَالَمِ الْجَمِيلِ شُكْرًا"),
            "Emoji": long("😀👩‍👩‍👧‍👦🏳️‍🌈👍🏽 hello"),
            "Hebrew": long("שָׁלוֹם עֲלֵיכֶם חֲבֵרִים"),
            "Myanmar": long("မင်္ဂလာပါ ကျေးဇူးတင်ပါတယ်"),
            "Tibetan": long("བཀྲ་ཤིས་བདེ་ལེགས། ཁྱེད་རང་"),
            "Latin": long("The quick brown fox Åéîõü"),
        ]
        for (name, text) in samples {
            let h = height(text)
            XCTAssertLessThanOrEqual(h, TranscriptPanelView.rowHeight - 4, "\(name): two lines are \(h) pt in a \(TranscriptPanelView.rowHeight) pt row")
        }
    }
}

// MARK: - Selection across rows that are not built, and what VoiceOver hears

@MainActor
final class BugHunt31SelectionTests: XCTestCase {
    private func panel(lines count: Int) -> TranscriptPanel {
        let panel = TranscriptPanel()
        let t = SubtitleTrack()
        t.add(film(0..<count))
        panel.refresh(track: t, reason: .waiting, time: 0.5)
        return panel
    }

    func testSelectAllThenCopyHoldsEveryLineInOrder() {
        let panel = panel(lines: 20_000)
        panel.selectAll()
        XCTAssertEqual(panel.selection.count, 20_000)
        let text = panel.selectedText.split(separator: "\n")
        XCTAssertEqual(text.count, 20_000)
        XCTAssertEqual(text.first, "Line 0 of the film")
        XCTAssertEqual(text.last, "Line 19999 of the film")
        XCTAssertEqual(Array(text[9_999...10_001]), ["Line 9999 of the film", "Line 10000 of the film", "Line 10001 of the film"])
    }

    func testAShiftClickAcrossThousandsOfUnbuiltRowsCopiesThemAll() {
        let panel = panel(lines: 20_000)
        panel.select(120)
        panel.select(14_000, extending: true)
        XCTAssertEqual(panel.selection.count, 14_000 - 120 + 1)
        let text = panel.selectedText.split(separator: "\n")
        XCTAssertEqual(text.first, "Line 120 of the film")
        XCTAssertEqual(text.last, "Line 14000 of the film")
        panel.select(100, extending: true)   // back past the anchor
        XCTAssertEqual(panel.selection, Set(100...120))
    }

    func testSelectAllOnAnEmptyListIsNothing() {
        let panel = TranscriptPanel()
        panel.selectAll()
        XCTAssertTrue(panel.selection.isEmpty)
    }

    /// The list builds a dozen rows, but it has to read as one list: each row says where it is in all of it.
    func testEveryRowSaysItsPlaceInTheWholeList() {
        let line = TranscriptLine(id: 4, start: 72, end: 74, text: "Hello there")
        let spoken = TranscriptRow.spoken(line: line, total: 20_000, isActive: false)
        XCTAssertTrue(spoken.label.contains("Hello there"), spoken.label)
        XCTAssertEqual(spoken.value, "line 5 of 20,000")
        XCTAssertEqual(TranscriptRow.spoken(line: line, total: 20_000, isActive: true).value, "line 5 of 20,000, playing")
        XCTAssertEqual(TranscriptRow.spoken(line: TranscriptLine(id: 0, start: 1, end: 2, text: "Hi"), total: 1, isActive: false).value, "line 1 of 1")
    }

    func testTheListCanBeSteeredWithoutTheMouse() throws {
        let source = try String(contentsOfFile: "Sources/Reel/Views/TranscriptPanelView.swift", encoding: .utf8)
        for name in ["Go to Playing Line", "Go to First Line", "Go to Last Line", "Next Match", "Previous Match"] {
            XCTAssertTrue(source.contains("accessibilityAction(named: \"\(name)\")"), name)
        }
        XCTAssertTrue(source.contains("case .transcriptSelectAll: panel.selectAll()"), "Command-A selects every line")
    }
}

// MARK: - Window math at the edges (tried, not reproduced)

final class BugHunt31WindowEdgeTests: XCTestCase {
    private let h = TranscriptPanelView.rowHeight
    private let inset = TranscriptPanelView.listInset

    func testShortListsAndTinyAndHugePanelsAndRubberBand() {
        for count in [0, 1, 2, 3, 7, 12] {
            for viewport in [CGFloat(0), 40, 104, 300, 4000] {
                for offset in [CGFloat(-300), -1, 0, 10, 500, 1e6, .infinity, -.infinity, .nan] {
                    let rows = TranscriptWindow.rows(offset: offset, viewport: viewport, count: count, rowHeight: h, inset: inset)
                    XCTAssertLessThanOrEqual(rows.upperBound, count)
                    XCTAssertGreaterThanOrEqual(rows.lowerBound, 0)
                    if count > 0, offset.isFinite, offset <= 0 { XCTAssertEqual(rows.lowerBound, 0, "the top of the list, pulled past its end") }
                    if count > 0, offset == 1e6 { XCTAssertEqual(rows.upperBound, count, "the bottom of the list, pulled past its end") }
                    for focus in [nil, 0, count - 1, count + 5] as [Int?] {
                        let stages = TranscriptWindow.stages(offset: offset, viewport: viewport, count: count, rowHeight: h, inset: inset, focus: focus)
                        XCTAssertFalse(stages.isEmpty)
                        XCTAssertEqual(stages.last, rows)
                    }
                }
            }
        }
    }

    /// The panel gets taller and shorter while the playing line is followed: the rows in sight are always inside the window.
    func testResizingWhileFollowingKeepsTheSightedRowsBuilt() {
        let count = 20_000
        for viewport in stride(from: CGFloat(104), through: 1400, by: 37) {
            let y = inset + 9_000 * h - (viewport - h) / 2
            let rows = TranscriptWindow.rows(offset: y, viewport: viewport, count: count, rowHeight: h, inset: inset)
            XCTAssertTrue(rows.contains(9_000), "viewport \(viewport)")
            XCTAssertTrue(rows.contains(Int((y - inset) / h) + 1))
            XCTAssertTrue(rows.contains(Int((y - inset + viewport) / h)))
        }
    }
}
