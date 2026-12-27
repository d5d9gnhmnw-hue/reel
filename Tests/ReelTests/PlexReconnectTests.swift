import XCTest
@testable import Reel

/// Lane PX-PLAY: a break, a token that is refused, a server that moved, a session that the server ends.
@MainActor
final class PlexReconnectTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private func prepare(_ url: URL) throws {
        let provider = px.provider
        try PXPlay.finish { try await provider.prepare(url, again: true, interrupt: IOInterruptToken()) }
    }

    func testWhatEachErrorAsksFor() throws {
        px = try PXPlay(long: true)
        let model = px.player(), url = px.url("100000")
        px.provider.add(.init(address: try XCTUnwrap(PlexItemAddress(url)), name: "Film"))
        func answer(_ error: Error) -> SourceAnswer { px.provider.answer(to: error, of: url, in: model) }
        XCTAssertEqual("\(answer(PlainFailure("broke")))", "tryAgain")
        XCTAssertEqual("\(answer(FFmpegError(NetworkError.unauthorized, "open")))", "tryAgain")
        XCTAssertEqual("\(answer(FFmpegError(NetworkError.invalidData, "open")))", "ordinary")
        XCTAssertEqual("\(answer(PlexError.gone))", "ordinary")
        XCTAssertEqual(px.provider.card(url)?.heading, "“Film” is not available right now")
        XCTAssertEqual("\(answer(PlexError.unreachable(server: "Den")))", "ordinary")
        XCTAssertNil(px.provider.card(url))
        XCTAssertEqual("\(answer(PlexError.starting(progress: nil)))", "tryAgain")
        XCTAssertEqual("\(answer(PlexError.signInExpired))", "card")
        XCTAssertEqual(px.provider.card(url)?.button, "Sign In…")
    }

    func testARefusedTokenIsRenewedAndTheFilmKeepsItsSession() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"])
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        let url = px.url("100000")
        let before = try XCTUnwrap(px.provider.openable(url)).url
        try px.standIn.fault("revoke")
        try prepare(url)
        let after = try XCTUnwrap(px.provider.openable(url)).url
        func value(_ url: URL, _ name: String) -> String? { URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
        XCTAssertNotEqual(value(before, "X-Plex-Token"), value(after, "X-Plex-Token"))
        XCTAssertEqual(value(after, "X-Plex-Token"), px.standIn.serverToken)
        XCTAssertEqual(value(before, "X-Plex-Session-Identifier"), value(after, "X-Plex-Session-Identifier"))
    }

    func testAServerThatMovedIsFoundAgain() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"])
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        model.pause()
        let url = px.url("100000")
        try px.standIn.fault("move", ["seconds": "0"])
        K6.spin(1)
        try prepare(url)
        XCTAssertEqual(px.provider.openable(url)?.url.port, px.standIn.server.port)
    }

    func testTheServersOrderToStopEndsTheFilmWithItsWords() throws {
        px = try PXPlay(long: true)
        try px.standIn.fault("termination")
        let model = px.play(["100000"])
        K6.spin(10) { PXSeam.failure(model) != nil }
        XCTAssertEqual(PXSeam.failure(model), "Stand-in: the server's owner ended this playback.")
        let card = try XCTUnwrap(model.sourceCard(for: PXSeam.failure(model) ?? ""))
        XCTAssertEqual(card.heading, "The server ended this playback")
        XCTAssertEqual(card.button, "Back to Xelp")
        // Nothing more is asked of the server about it.
        let told = try px.reports().count
        K6.spin(2)
        XCTAssertEqual(try px.reports().count, told)
        XCTAssertEqual(px.outbox.all, [])
    }

    func testEveryTimeAFilmIsPlayedItHasASessionOfItsOwnAndTheLastOneIsClosed() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(1)
        px.play(["100000"], from: .beginning, in: model)
        K6.spin(1)
        XCTAssertEqual(try px.standIn.counts().sessions, 2)
        XCTAssertEqual(try px.standIn.counts().openSessions.count, 1)
        model.close()
        K6.spin(2) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }

    func testOnAnotherNetworkAFilmWithoutEncryptionIsOpenedAnew() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        K6.spin(3)
        let stood = model.currentTime, provider = px.provider
        try PXPlay.finish { await provider.networkChanged() }
        K6.spin(20) { (try? px.requests("/video/:/transcode/universal/decision").count) == 2 && model.isPlaying && model.currentTime > stood }
        XCTAssertEqual(try px.requests("/video/:/transcode/universal/decision").count, 2)
        XCTAssertTrue(model.isPlaying && model.currentTime > stood - 1, "\(model.status) \(model.currentTime) from \(stood)")
        XCTAssertEqual(try px.standIn.counts().sessions, 1)
    }

    func testNoSessionIsLeftOpen() throws {
        px = try PXPlay(long: true)
        let model = px.play(["100000"])
        K6.spin(1)
        XCTAssertEqual(try px.standIn.counts().openSessions.count, 1)
        model.close()
        K6.spin(2) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
        XCTAssertEqual(try px.standIn.counts().sessions, 1)
    }
}
