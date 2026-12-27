import XCTest
@testable import Reel

/// Lane FH2B: a file that stops coming from a server that offers no pieces (no ranges), so that nothing can be asked again.
@MainActor
final class HuntFH2BEndTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    func testAFilmWithoutRangesThatStopsHalfwayIsNotMarkedAsWatched() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("noranges", ["path": "/library/parts/*"])
        try px.standIn.fault("short", ["path": "/library/parts/*"])
        let model = px.play(["100000"], from: .beginning)
        XCTAssertNil(PXSeam.failure(model))
        K6.spin(45) { !model.isPlaying && model.currentTime > 5 }
        let stoodAt = model.currentTime
        K6.spin(2)
        model.close()
        K6.spin(1.5)
        XCTAssertEqual(try px.requests("/:/scrobble").map { $0.query["key"] }, [], "marked as watched at \(stoodAt) s of 40")
        XCTAssertEqual((try px.item("100000")["viewCount"] as? Int) ?? 0, 0)
        XCTAssertLessThan(stoodAt, 30, "the fixture did not end early")
        let last = try XCTUnwrap(px.reports("100000").last)
        XCTAssertEqual(last.query["state"], "stopped")
        XCTAssertLessThan(Double(last.query["time"] ?? "") ?? 1e9, 30_000, "told at the film's end although it stood at \(stoodAt) s")
    }
}
