import XCTest
@testable import Reel

/// Lane FH2: a film that ends before its end has not been seen to its end.
@MainActor
final class HuntFH2EndTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    /// Plays the 40 second film from `place` until it ends by itself, then closes it. `missing`: so many bytes less are on the server, which knows it: every answer is whole.
    private func seen(from place: Double, missing: Int) throws -> PlexStandIn.Seen {
        px = try PXPlay(long: true)
        try px.standIn.fault("wronglength", ["path": "/library/parts/*", "by": "-\(missing)"])
        let model = px.play(["100000"], from: .beginning)
        XCTAssertNil(PXSeam.failure(model))
        model.seek(to: place)
        K6.spin(25) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd, "it stands at \(model.currentTime)")
        K6.spin(1)
        model.close()
        K6.spin(1)
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        return try XCTUnwrap(px.reports("100000").last)
    }

    /// A copy that is under way, or a damaged file: about 20 s of the 40 are there. It ends without any error.
    func testAFilmOfWhichHalfIsThereIsNotMarkedAsWatched() throws {
        let last = try seen(from: 14, missing: 677_200)
        XCTAssertEqual(try px.requests("/:/scrobble").map { $0.query["key"] }, [])
        XCTAssertEqual((try px.item("100000")["viewCount"] as? Int) ?? 0, 0)
        XCTAssertEqual(last.query["state"], "stopped")
        let place = Double(last.query["time"] ?? "") ?? -1
        XCTAssertTrue(place > 15_000 && place < 25_000, "the place told is \(place) ms")
    }

    /// Two seconds of 40 are missing: that was the film.
    func testAFilmThatLacksItsLastMomentIsMarked() throws {
        _ = try seen(from: 33, missing: 67_700)
        XCTAssertEqual(try px.requests("/:/scrobble").map { $0.query["key"] }, ["100000"])
    }

    /// More is promised than comes: that is a break, and Reel tries again.
    func testAFilmWhoseLineEndsHalfwayIsNotMarkedAsWatched() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("short", ["path": "/library/parts/*"])
        let model = px.play(["100000"], from: .beginning)
        XCTAssertNil(PXSeam.failure(model))
        model.rate = 2
        K6.spin(45) { !model.isPlaying && model.currentTime > 5 }
        let stoodAt = model.currentTime
        XCTAssertLessThan(stoodAt, 30, "the fixture did not end early")
        K6.spin(2)
        model.close()
        K6.spin(1.5)
        XCTAssertEqual(try px.requests("/:/scrobble").map { $0.query["key"] }, [], "marked as watched at \(stoodAt) s of 40")
        XCTAssertEqual((try px.item("100000")["viewCount"] as? Int) ?? 0, 0)
        let last = try XCTUnwrap(px.reports("100000").last)
        XCTAssertEqual(last.query["state"], "stopped")
        let place = Double(last.query["time"] ?? "") ?? -1
        XCTAssertTrue(place > 5_000 && place < 30_000, "the place told is \(place) ms; the film stood at \(stoodAt) s")
    }
}
