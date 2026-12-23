import XCTest
@testable import Reel

@MainActor
final class EndOfPlaylistActionTests: XCTestCase {
    final class Window: SleepTimerTarget {
        var playing = false, offer = false
        var shown: [String] = []
        var sleepIsPlaying: Bool { playing }
        var sleepSecondsLeft: Double? { nil }
        var sleepVideoToken: Int { 0 }
        func sleepSetFade(_ factor: Double) {}
        func sleepPause() { playing = false }
        func sleepShow(symbol: String, text: String, duration: TimeInterval) { shown.append(text) }
        func sleepSetOffer(_ visible: Bool) { offer = visible }
    }

    private func make() -> (EndOfPlaylistAction, Window, () -> [EndOfPlaylistAction.Action], (Double) -> Void) {
        var clock = Date(timeIntervalSince1970: 1000)
        var done: [EndOfPlaylistAction.Action] = []
        let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) })
        return (end, Window(), { done }, { clock = clock.addingTimeInterval($0) })
    }

    func testDoNothingNeverStartsANotice() {
        let (end, w, done, _) = make()
        end.playlistDidEnd(in: w)
        XCTAssertFalse(end.isCounting)
        XCTAssertTrue(done().isEmpty)
    }

    func testTheActionWaitsThirtySecondsThenRunsOnceAndIsSpent() {
        for choice in [EndOfPlaylistAction.Action.sleepMac, .quitReel] {
            let (end, w, done, advance) = make()
            end.choose(choice)
            end.playlistDidEnd(in: w)
            XCTAssertTrue(w.offer)
            XCTAssertEqual(end.secondsLeft, 30)
            advance(29); end.tick()
            XCTAssertTrue(done().isEmpty, "not before 30 seconds")
            advance(1.1); end.tick()
            XCTAssertEqual(done(), [choice])
            XCTAssertFalse(w.offer)
            XCTAssertEqual(end.action, .nothing, "spent")
            end.playlistDidEnd(in: w); advance(60); end.tick()
            XCTAssertEqual(done().count, 1, "a second end does nothing unless chosen again")
        }
    }

    func testCancelStopsItAndPlayingAgainDoes() {
        let (end, w, done, advance) = make()
        end.choose(.sleepMac); end.playlistDidEnd(in: w)
        end.cancel()
        advance(60); end.tick()
        XCTAssertTrue(done().isEmpty)
        XCTAssertFalse(w.offer)
        end.choose(.quitReel); end.playlistDidEnd(in: w)
        w.playing = true
        advance(10); end.tick()
        XCTAssertFalse(end.isCounting, "pressing play ends the notice")
        advance(60); end.tick()
        XCTAssertTrue(done().isEmpty)
    }

    func testChoosingDoNothingDuringTheNoticeEndsIt() {
        let (end, w, done, advance) = make()
        end.choose(.sleepMac); end.playlistDidEnd(in: w)
        end.choose(.nothing)
        advance(60); end.tick()
        XCTAssertTrue(done().isEmpty)
        XCTAssertFalse(end.isCounting)
    }

    func testTheRealPerformerUsesOnlyTheDocumentedCalls() throws {
        let src = try String(contentsOfFile: #filePath.replacingOccurrences(of: "Tests/ReelTests/EndOfPlaylistActionTests.swift", with: "Sources/Reel/Services/EndOfPlaylistAction.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("IOPMSleepSystem"))
        for forbidden in ["Process(", "NSAppleScript", "osascript", "/usr/bin/pmset", "shutdown"] { XCTAssertFalse(src.contains(forbidden), forbidden) }
    }
}
