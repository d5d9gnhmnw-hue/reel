import XCTest
@testable import Reel

/// Lane Y1: questions and notices that are still open when something else has happened.
@MainActor
final class HuntY1AskTests: XCTestCase {
    private final class Window: SleepTimerTarget {
        var offer = false
        var sleepIsPlaying: Bool { false }
        var sleepSecondsLeft: Double? { nil }
        var sleepVideoToken: Int { 0 }
        func sleepSetFade(_ factor: Double) {}
        func sleepPause() {}
        func sleepShow(symbol: String, text: String, duration: TimeInterval) {}
        func sleepSetOffer(_ visible: Bool) { offer = visible }
    }

    /// The Mac slept through the notice: the first look afterward is hours late.
    func testANoticeThatNobodySawRunOutDoesNothing() {
        for choice in [EndOfPlaylistAction.Action.sleepMac, .quitReel] {
            var clock = Date(timeIntervalSince1970: 1000)
            var done: [EndOfPlaylistAction.Action] = []
            let end = EndOfPlaylistAction(now: { clock }, drivesItself: false, perform: { done.append($0) },
                                          isPlaying: { false }, isRecording: { false }, isConverting: { false })
            let window = Window()
            end.choose(choice)
            end.playlistDidEnd(in: window)
            clock += 5; end.tick()
            clock += 8 * 3600; end.tick()
            XCTAssertEqual(done, [], "\(choice)")
            XCTAssertFalse(end.isCounting)
            XCTAssertFalse(window.offer)
            XCTAssertEqual(end.action, .nothing)
        }
    }

    func testRemoveAllBookmarksLeavesTheNextFilmsAlone() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let scratch = try X5.scratch("y1ask")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let films = try ["one.flac", "two.flac"].map { try Y1.sound($0, seconds: 60, in: scratch) }
        let model = Y1.model()
        defer { model.close() }
        let usual = PlayerModel.askToRemoveAll
        var answer: (@MainActor (Bool) -> Void)?
        PlayerModel.askToRemoveAll = { _, _, then in answer = then }
        defer { PlayerModel.askToRemoveAll = usual }
        var counts: [Int] = []
        for film in films.reversed() {
            model.open(film)
            XCTAssertTrue(Y1.ready(model, film))
            Y1.spin(20) { model.bookmarkKey != nil }
            model.pause()
            model.addBookmark()
            Y1.spin(5) { !model.bookmarks.isEmpty }
            counts.append(model.bookmarks.count)
        }
        XCTAssertEqual(counts, [1, 1])
        // Asked on the first film; the list moves on before the answer.
        model.confirmRemoveAllBookmarks()
        model.open(films[1])
        XCTAssertTrue(Y1.ready(model, films[1]))
        Y1.spin(20) { !model.bookmarks.isEmpty }
        answer?(true)
        XCTAssertEqual(model.bookmarks.count, 1, "the other film's bookmarks were removed")
        XCTAssertFalse(model.isPresentingSheet)
    }

    func testAChosenSubtitleFileDoesNotGoToAnotherFilm() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let scratch = try X5.scratch("y1sub")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let films = try ["one.mkv", "two.mkv"].map { try P1.film($0, in: scratch) }
        let subtitles = scratch.appendingPathComponent("chosen.srt")
        try "1\n00:00:01,000 --> 00:00:03,000\nfor the first\n".write(to: subtitles, atomically: true, encoding: .utf8)
        let manager = WindowManager.shared
        let usual = manager.chooseSubtitleFile
        var chosen: (@MainActor (URL) -> Void)?
        manager.chooseSubtitleFile = { chosen = $0 }
        defer { manager.chooseSubtitleFile = usual }
        let model = Y1.model()
        defer { model.close() }
        model.open(films[0])
        XCTAssertTrue(Y1.ready(model, films[0]))
        manager.showSubtitlePanel(for: model)
        model.open(films[1])
        XCTAssertTrue(Y1.ready(model, films[1]))
        chosen?(subtitles)
        Y1.spin(3) { !model.externalSubtitles.isEmpty }
        XCTAssertEqual(model.externalSubtitles.map(\.url.lastPathComponent), [], "loaded into the film that plays now")
    }
}
