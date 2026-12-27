import XCTest
@testable import Reel

/// Lane FH2B: no session stays open on the server, whichever way a title is left.
@MainActor
final class HuntFH2BSessionTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private func twoReels() throws -> PlexPlayable {
        let whole = (try px.item("100050")["duration"] as! Double) / 1000
        return PlexPlayable(item: PlexItemID("100050")!, title: "Two Reels", duration: whole, parts: 2)
    }

    /// A film in two files, and the list does not go on by itself: the first file ends, the person closes the window.
    func testAFilmInTwoFilesLeftAfterItsFirstOneIsToldAsStopped() throws {
        px = try PXPlay()
        let model = px.player()
        model.preferences.autoAdvance = false
        PlexPlayer.play([try twoReels()], from: .beginning, server: px.server.id, in: model)
        K6.spin(30) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd)
        XCTAssertEqual(model.url, px.url("100050", part: 0), "the fixture went on by itself")
        K6.spin(1.5)
        model.close()
        K6.spin(1.5)
        let told = try px.reports("100050")
        XCTAssertEqual(told.last?.query["state"], "stopped", "the session is still open there: \(told.map { $0.query["state"] ?? "" })")
        XCTAssertEqual(try px.requests("/:/scrobble").count, 0, "half a film is not a film seen")
    }

    /// The same, and the person opens another film in that window.
    func testAnotherFilmAfterTheFirstFileOfTwoClosesTheSessionOfTheFirst() throws {
        px = try PXPlay()
        let model = px.player()
        model.preferences.autoAdvance = false
        PlexPlayer.play([try twoReels()], from: .beginning, server: px.server.id, in: model)
        K6.spin(30) { model.reachedEnd }
        XCTAssertEqual(model.url, px.url("100050", part: 0))
        K6.spin(1.5)
        px.play(["100000"], from: .beginning, in: model)
        K6.spin(1.5)
        XCTAssertEqual(try px.reports("100050").last?.query["state"], "stopped")
        XCTAssertEqual(try px.reports("100000").last?.query["state"], "playing")
        XCTAssertEqual(try px.requests("/:/scrobble").count, 0)
    }

    /// The same, and Reel quits.
    func testQuitAfterTheFirstFileOfTwoTellsStopped() throws {
        px = try PXPlay()
        let model = px.player()
        model.preferences.autoAdvance = false
        PlexPlayer.play([try twoReels()], from: .beginning, server: px.server.id, in: model)
        K6.spin(30) { model.reachedEnd }
        XCTAssertEqual(model.url, px.url("100050", part: 0))
        K6.spin(1.5)
        px.provider.flush(within: 2)
        K6.spin(0.5)
        XCTAssertEqual(try px.reports("100050").last?.query["state"], "stopped")
        XCTAssertEqual(try px.requests("/:/scrobble").count, 0)
    }

    /// The same, and the person plays the first file once more: it is open again, and closing it says so.
    func testTheFirstFilePlayedOnceMoreIsOneSessionThatIsClosed() throws {
        px = try PXPlay()
        let model = px.player()
        model.preferences.autoAdvance = false
        PlexPlayer.play([try twoReels()], from: .beginning, server: px.server.id, in: model)
        K6.spin(30) { model.reachedEnd }
        model.play()
        K6.spin(10) { model.isPlaying && !model.reachedEnd }
        K6.spin(1)
        model.close()
        K6.spin(1.5)
        let told = try px.reports("100050")
        XCTAssertEqual(told.last?.query["state"], "stopped")
        XCTAssertEqual(told.filter { $0.query["state"] == "stopped" }.count, 1, "\(told.map { $0.query["state"] ?? "" })")
    }

    /// Going on by itself, the two files are still one session with one stop, at the film's end.
    func testAFilmInTwoFilesThatGoesOnIsStillOneSessionWithOneStop() throws {
        px = try PXPlay()
        let model = px.player()
        PlexPlayer.play([try twoReels()], from: .beginning, server: px.server.id, in: model)
        K6.spin(40) { model.reachedEnd && model.url == self.px.url("100050", part: 1) }
        XCTAssertEqual(model.url, px.url("100050", part: 1))
        K6.spin(1.5)
        model.close()
        K6.spin(1.5)
        let told = try px.reports("100050")
        XCTAssertEqual(told.filter { $0.query["state"] == "stopped" }.count, 1, "\(told.map { $0.query["state"] ?? "" })")
        XCTAssertEqual(told.last?.query["state"], "stopped")
        XCTAssertEqual(Set(told.compactMap { $0.headers.first { $0.key.lowercased() == "x-plex-session-identifier" }?.value }).count, 1)
        XCTAssertEqual(try px.requests("/:/scrobble").count, 1)
    }
}
