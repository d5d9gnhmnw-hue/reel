import XCTest
@testable import Reel

/// Check of lane FH2B: the other ways out between two files of a film. The server itself is asked which sessions are still open there.
@MainActor
final class HuntFH2BReviewTests: XCTestCase {
    private var px: PXPlay!
    private var first = 0.0, whole = 0.0

    override func tearDown() {
        px?.end()
        px = nil
    }

    private var film: PlexPlayable { PlexPlayable(item: PlexItemID("100050")!, title: "Two Reels", duration: whole, parts: 2) }
    private func open() throws -> [String] { try px.standIn.counts().openSessions }
    private func place() throws -> Double { ((try px.item("100050")["viewOffset"] as? NSNumber)?.doubleValue ?? 0) / 1000 }

    /// The short files (6 s each), so that what the server knows of them is true.
    private func start(goesOn: Bool = false, _ prepare: () throws -> Void = {}) throws -> PlayerModel {
        px = try PXPlay(realDurations: true)
        let item = try px.item("100050")
        whole = (item["duration"] as! NSNumber).doubleValue / 1000
        let version = try XCTUnwrap((item["Media"] as? [[String: Any]])?.first), files = try XCTUnwrap(version["Part"] as? [[String: Any]])
        first = (files[0]["duration"] as! NSNumber).doubleValue / 1000
        try prepare()
        let model = px.player()
        model.preferences.autoAdvance = goesOn
        PlexPlayer.play([film], from: .beginning, server: px.server.id, in: model)
        K6.spin(15) { model.isPlaying && model.currentTime > 0.2 }
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        XCTAssertEqual(model.url, px.url("100050", part: 0))
        return model
    }

    private func standing() throws -> PlayerModel {
        let model = try start()
        K6.spin(25) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd)
        XCTAssertEqual(model.url, px.url("100050", part: 0))
        K6.spin(1.5)
        XCTAssertEqual(try open().count, 1, "the fixture has no open session")
        return model
    }

    private func leaves(_ model: PlayerModel) throws {
        model.close()
        K6.spin(4) { (try? self.open().isEmpty) == true }
        let told = try px.reports("100050").map { $0.query["state"] ?? "" }
        XCTAssertEqual(try open(), [], "\(told)")
        XCTAssertEqual(try px.requests("/:/scrobble").count, 0)
    }

    func testAnotherDevicesPlaceStays() throws {
        let model = try standing()
        K6.spin(2.5)
        try px.place("100050", first + 3)
        model.close()
        K6.spin(3)
        XCTAssertEqual(try place(), first + 3, accuracy: 0.1, "closing takes it back")
        XCTAssertEqual(try open(), [])
    }

    /// Resume, which goes on in the second file.
    func testPlayedAgainFromThePage() throws {
        let model = try standing()
        PlexPlayer.play([film], from: .resume, server: px.server.id, in: model)
        K6.spin(15) { model.isPlaying && model.currentTime > 0.5 && !model.reachedEnd }
        K6.spin(1)
        XCTAssertEqual(model.url, px.url("100050", part: 1), "the film begins again instead of going on")
        XCTAssertEqual(try open().count, 1, "the session of the first time is still open")
        try leaves(model)
    }

    func testPlayedInAnotherWindowFromThePage() throws {
        let model = try standing()
        let other = px.player()
        PlexPlayer.play([film], from: .beginning, server: px.server.id, in: other)
        K6.spin(15) { other.isPlaying && other.currentTime > 0.5 }
        K6.spin(1)
        XCTAssertEqual(try open().count, 1, "the session of the first time is still open")
        model.close()
        K6.spin(1)
        XCTAssertEqual(try open().count, 1, "the other window still plays")
        try leaves(other)
    }

    func testTheSecondFileDoesNotOpen() throws {
        let model = try start(goesOn: true) { try self.px.standIn.fault("decision", ["code": "4000", "after": "1"]) }
        K6.spin(40) { model.url == self.px.url("100050", part: 1) && PXSeam.failure(model) != nil }
        XCTAssertNotNil(PXSeam.failure(model), "the fixture's second file opened")
        K6.spin(1)
        try leaves(model)
    }

    private func whileTheSecondOpens() throws -> PlayerModel {
        let model = try start(goesOn: true) { try self.px.standIn.fault("slow", ["delay": "4000", "path": "/video/:/transcode/universal/decision", "after": "1"]) }
        K6.spin(25) { model.url == self.px.url("100050", part: 1) }
        XCTAssertEqual(model.url, px.url("100050", part: 1))
        K6.spin(0.5)
        XCTAssertNotEqual(model.status, .ready)
        return model
    }
    func testClosedWhileTheSecondFileOpens() throws { try leaves(try whileTheSecondOpens()) }

    func testQuitWhileTheSecondFileOpens() throws {
        _ = try whileTheSecondOpens()
        px.provider.flush(within: 2)
        K6.spin(0.5)
        XCTAssertEqual(try open(), [])
    }

    func testClosedAndQuitInOneMoment() throws {
        let model = try standing()
        model.close()
        px.provider.flush(within: 2)
        XCTAssertEqual(try open(), [])
    }

    /// As `PlexHouse.forget` does it: the films end, then everything is forgotten, then what waits is sent.
    func testSignedOut() throws {
        let model = try standing()
        model.endBySource(PlexError.notSignedIn.sentence)
        let reports = px.provider.allLinks.map(\.reports)
        px.provider.forgetAll()
        try PXPlay.finish { for one in reports { await one.sendWaiting() } }
        XCTAssertEqual(try open(), [])
    }
}
