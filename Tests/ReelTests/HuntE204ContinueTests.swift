import XCTest
@testable import Reel

/// Lane E204, point 1: a title taken out of Continue Watching stays out while its film stands paused. The stand-in server, the real player and reporter.
@MainActor
final class HuntE204ContinueTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private var film: PlexItemID { PlexItemID("100000")! }
    private func isStarted() throws -> Bool { try px.standIn.get("/hubs/continueWatching/items").items.contains { $0["ratingKey"] as? String == "100000" } }
    private func place() throws -> Double { ((try px.item("100000")["viewOffset"] as? NSNumber)?.doubleValue ?? 0) / 1000 }
    private func takeOut() throws {
        let reporter = px.reporter, item = film
        try PXPlay.finish { try await reporter.takeOutOfContinueWatching(item) }
    }

    private func paused() throws -> PlayerModel {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 15)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        XCTAssertTrue(try isStarted(), "not there to begin with")
        return model
    }

    func testAPausedFilmStaysTakenOut() throws {
        _ = try paused()
        try takeOut()
        K6.spin(2)   // the clock of the paused film goes on (0.5 s)
        XCTAssertFalse(try isStarted())
        XCTAssertGreaterThan(try place(), 13, "the place is kept")
    }

    func testClosingThePausedFilmLeavesItTakenOut() throws {
        let model = try paused()
        try takeOut()
        K6.spin(1)
        model.close()
        K6.spin(4) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        K6.spin(1.5)
        XCTAssertFalse(try isStarted())
        XCTAssertEqual(try px.standIn.counts().openSessions, [], "the session is closed")
        XCTAssertGreaterThan(try place(), 13, "the place is kept")
    }

    /// The report on its way when it is taken out must not arrive after that.
    func testAReportOnItsWayDoesNotBringItBack() throws {
        px = try PXPlay(long: true, clock: 30)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 15)
        K6.spin(1)
        try px.standIn.fault("slow", ["delay": "900", "path": "/:/timeline"])
        let before = try px.requests("/:/timeline").count
        model.pause()
        K6.spin(5) { (try? px.requests("/:/timeline").count) ?? 0 > before }
        try takeOut()
        K6.spin(2.5)
        XCTAssertFalse(try isStarted())
    }

    func testAFilmThatPlaysOnAfterwardComesBack() throws {
        let model = try paused()
        try takeOut()
        K6.spin(1)
        model.play()
        K6.spin(2)
        XCTAssertTrue(try isStarted())
    }

    func testARefusedRemovalLosesNoPlace() throws {
        let model = try paused()
        try px.standIn.fault("status", ["code": "503", "path": "/actions/removeFromContinueWatching"])
        XCTAssertThrowsError(try takeOut())
        try px.standIn.faultsOff()
        model.seek(to: 25)
        K6.spin(2)
        XCTAssertEqual(try place(), 25, accuracy: 1.5, "what happens after a refusal is told")
    }
}

/// Point 2: which show an episode belongs to is kept through a new sign-in.
@MainActor
final class HuntE204SignInTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    func testAfterANewSignInTheMarkOfAShowStillCoversItsEpisode() throws {
        px = try PXPlay(long: true)
        let model = px.play(["4000000"], from: .beginning)
        let show = try XCTUnwrap(PlexItemID(try XCTUnwrap(px.item("4000000")["grandparentRatingKey"] as? String)))
        model.seek(to: 15)
        K6.spin(1)
        px.provider.hush()          // (what PlexHouse.startSignIn does)
        px.outbox.removeAll()
        K6.spin(1.5)
        model.pause()
        K6.spin(1.5)
        let reporter = px.reporter
        try PXPlay.finish { try await reporter.mark([show], watched: false, when: Date()) }
        K6.spin(2)
        XCTAssertEqual(((try px.item("4000000")["viewOffset"] as? NSNumber)?.doubleValue ?? 0), 0, "the clock of the paused episode brings its place back")
    }
}
