import XCTest
@testable import Reel

/// Lane B203: a knob held on the timeline when a web film breaks off, and what the system player keeps of an address.
@MainActor
final class HuntB203NetworkTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private var urls: [URL] = []

    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        urls.forEach { NetworkRetry.clear($0); NetworkRegistry.shared.forget($0) }
        urls = []
        server?.stop()
    }

    private func playing() throws -> PlayerModel {
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: H8C.Fault()) { H8C.list(0..<60, ends: true) }
        let url = server.base("/list.m3u8")
        urls.append(url)
        let model = H8K.player([url])
        models.append(model)
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        return model
    }

    private func breakOff(_ model: PlayerModel) throws {
        let engine = try XCTUnwrap(model.engine)
        model.engine(engine, didFail: FFmpegError(-5, "gone"))
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "no try is waiting: the test shows nothing")
    }

    private func wentOn(_ model: PlayerModel, at place: Double, file: StaticString = #filePath, line: UInt = #line) {
        K6.spin(30) { model.isPlaying && model.status == .ready && model.currentTime > place + 0.5 }
        XCTAssertGreaterThan(model.currentTime, place - 1, "it went on at the old place", file: file, line: line)
        XCTAssertLessThan(model.currentTime, place + 6, file: file, line: line)
    }

    func testAHeldKnobKeepsItsPlaceWhenTheFilmBreaksOff() throws {
        let model = try playing()
        model.beginScrub()
        model.scrub(to: 40)
        try breakOff(model)
        XCTAssertEqual(model.networkPlayback.resumeAt ?? -1, 40, accuracy: 0.001)
        wentOn(model, at: 40)
    }

    /// Dragged on after the break, and let go before the try: that is where the viewer is.
    func testAKnobLetGoWhileTheTryWaitsCounts() throws {
        let model = try playing()
        model.beginScrub()
        model.scrub(to: 20)
        try breakOff(model)
        model.scrub(to: 45)
        model.endScrub()
        wentOn(model, at: 45)
    }

    /// Still held when the try comes: the place under the knob then.
    func testAKnobStillHeldWhenTheTryComesCounts() throws {
        let model = try playing()
        model.beginScrub()
        model.scrub(to: 20)
        try breakOff(model)
        model.scrub(to: 50)
        wentOn(model, at: 50)
    }

    /// The drag is called off: back to where it was before, also for the try that waits.
    func testADragCalledOffDuringTheWaitGoesBack() throws {
        let model = try playing()
        let before = model.currentTime
        model.beginScrub()
        model.scrub(to: 40)
        try breakOff(model)
        model.cancelScrub(to: before)
        XCTAssertEqual(model.networkPlayback.resumeAt ?? -1, before, accuracy: 0.001)
        wentOn(model, at: before)
    }

    // MARK: The system player's cache

    func testAnAddressWithAKeyOrALoginIsNotCachedByTheSystem() {
        for text in ["http://ann:invented@127.0.0.1:9/a.mp4", "http://127.0.0.1:9/a.mp4?token=invented", "https://127.0.0.1:9/a.mp4?x=1&api_key=invented", "http://127.0.0.1:9/a.mp4?Signature=invented"] {
            XCTAssertNotNil(NetworkSource.assetOptions(for: URL(string: text)!), text)
        }
        for text in ["http://127.0.0.1:9/a.mp4", "http://127.0.0.1:9/a.mp4?v=3&quality=high", "https://127.0.0.1:9/@name/a.mp4"] {
            XCTAssertNil(NetworkSource.assetOptions(for: URL(string: text)!), text)
        }
        XCTAssertNil(NetworkSource.assetOptions(for: URL(fileURLWithPath: "/tmp/a?token=1.mp4")))
    }
}
