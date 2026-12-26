import XCTest
@testable import Reel

/// P16: servers that stumble (the branches that the Hunt8C classes do not reach). Loopback only.
@MainActor
final class HuntP16ServerTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []

    override func setUpWithError() throws { server = try StubServer(); NetworkSettings.shared.cacheMode = .lowLatency }
    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop(); server = nil
        NetworkSettings.shared.cacheMode = .normal
        NetworkSettings.shared.reconnectAutomatically = true
    }

    private func player(_ urls: [URL]) -> PlayerModel { let model = H8K.player(urls); models.append(model); return model }

    private func broadcast(_ list: H8C.Fault) throws -> URL {
        let began = Date()
        try H8C.serveHLS(server, count: 120, pieces: H8C.Fault(), list: list) {
            let newest = min(120, 10 + Int(Date().timeIntervalSince(began)))
            return H8C.list(max(0, newest - 6)..<newest, ends: false)
        }
        return server.base("/list.m3u8")
    }

    /// The list of a broadcast is not found: the last picture stands while it is asked for, and it goes on when it is there again.
    func testABroadcastWhoseListIsNotFoundForAWhile() throws {
        let list = H8C.Fault(), url = try broadcast(list), model = player([url, try K6.film("mkv")])
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        list.way = .gone
        let r = H8K.watch(model, 25) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "\(r.words)")
        XCTAssertNotNil(model.engine, "the last picture is gone")
        XCTAssertTrue(model.playIsWanted)
        list.way = nil
        K6.spin(20) { model.isPlaying }
        h8cLog(H8C.say("P16 list not found for a while", model, url), r.words)
        XCTAssertEqual(model.url, url)
        XCTAssertTrue(model.isPlaying)
        K6.spin(6)
        XCTAssertTrue(model.isPlaying)
    }

    /// It stays away: that is the end, soon, with the last picture, and nothing is asked any more.
    func testABroadcastWhoseListIsGoneForGood() throws {
        let list = H8C.Fault(), url = try broadcast(list), model = player([url])
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        list.way = .gone
        let r = H8K.watch(model, 40) { model.reachedEnd || H8K.failure(model) != nil }
        h8cLog(H8C.say("P16 list gone for good", model, url), "after \(r.seconds) s", r.words)
        XCTAssertTrue(model.reachedEnd)
        XCTAssertNil(H8K.failure(model))
        XCTAssertNotNil(model.engine)
        XCTAssertFalse(model.playIsWanted)
        let asked = list.failed
        K6.spin(6)
        XCTAssertEqual(list.failed, asked)
    }

    /// Next while an ended broadcast is asked about: the next one plays, and the answer changes nothing.
    func testNextWhileAnEndedBroadcastIsAskedAbout() throws {
        let list = H8C.Fault(), url = try broadcast(list), next = try K6.film("mkv"), model = player([url, next])
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        list.way = .gone
        K6.spin(25) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry)
        model.openNext()
        list.way = nil
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        K6.spin(4)
        XCTAssertEqual(model.url, next.ownAddress)
        XCTAssertTrue(model.isPlaying)
    }

    /// The five tries are used up; the card's button goes on where the film stood, with its loop, although Resume is off.
    func testTryAgainAfterTheTriesGoesOnAtThePlace() throws {
        let fault = H8C.Fault(), url = H8K.film(server, "/film.mkv", try Data(contentsOf: K6.film("mkv")), fault), model = player([url])
        model.preferences.resumePlayback = false
        K6.spin(20) { model.isPlaying && model.currentTime > 6 }
        XCTAssertGreaterThan(model.currentTime, 6)
        model.setLoopStart()
        let loop = model.abLoop.a, place = model.currentTime
        fault.way = .forbidden
        XCTAssertTrue(model.networkPlaybackFailed(FFmpegError(-5, "read")))
        model.networkPlayback.attempts = 5
        _ = H8K.watch(model, 30) { H8K.failure(model) != nil }
        XCTAssertTrue(H8K.failure(model)?.contains("tries to reconnect did not work") == true, H8K.failure(model) ?? "no card")
        fault.way = nil
        XCTAssertTrue(model.retryFailedOpen())
        K6.spin(20) { model.isPlaying && model.currentTime > place }
        h8cLog(H8C.say("P16 Try Again after the tries", model, url), "was \(place)")
        XCTAssertTrue(model.isPlaying)
        XCTAssertGreaterThan(model.currentTime, place - 2)
        XCTAssertLessThan(model.currentTime, place + 8)
        XCTAssertEqual(model.abLoop.a, loop, "the loop is lost")
    }

    // MARK: A list while the server is away (review of P16, M1)

    /// Four entries on one server; the first one plays.
    private func series(_ name: String, _ fault: H8C.Fault) throws -> (model: PlayerModel, urls: [URL]) {
        let data = try Data(contentsOf: K6.film("mkv")), urls = (1...4).map { H8K.film(server, "/\(name)\($0).mkv", data, fault) }, model = player(urls)
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        XCTAssertTrue(model.isPlaying, "the first one did not start")
        return (model, urls)
    }

    /// The server hangs up for good when the list moves on: the card stands on the next entry, and Play goes on with that one.
    func testAServerThatIsAwayDoesNotRunThroughTheList() throws {
        let fault = H8C.Fault(), (model, urls) = try series("away", fault)
        fault.way = .hangsUp
        model.openNext()
        K6.spin(20) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "no try was made: the test shows nothing")
        model.networkPlayback.attempts = 5   // (the last of the tries: the others only take time)
        let r = H8K.watch(model, 30) { H8K.failure(model) != nil }
        K6.spin(6)
        h8cLog(H8C.say("P16 server away at Next", model, urls[1]), "after \(r.seconds) s", r.words)
        XCTAssertEqual(model.url, urls[1], "the list ran on")
        XCTAssertEqual(model.playlist.current, urls[1])
        XCTAssertTrue(H8K.failure(model)?.contains("did not answer") == true, H8K.failure(model) ?? "no card")
        XCTAssertFalse(r.words.contains { $0.contains("Skipped") }, "\(r.words)")
        fault.way = nil
        model.togglePlayPause()
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        XCTAssertEqual(model.url, urls[1])
        XCTAssertTrue(model.isPlaying)
    }

    /// The same with "reconnect" switched off: no tries, but no run through the list either.
    func testAServerThatIsAwayWithoutTries() throws {
        let fault = H8C.Fault(), (model, urls) = try series("notries", fault)
        NetworkSettings.shared.reconnectAutomatically = false
        fault.way = .hangsUp
        model.openNext()
        _ = H8K.watch(model, 30) { H8K.failure(model) != nil }
        K6.spin(3)
        h8cLog(H8C.say("P16 server away at Next, no tries", model, urls[1]))
        XCTAssertEqual(model.url, urls[1], "the list ran on")
        XCTAssertNotNil(H8K.failure(model))
    }

    /// Every entry is busy: one is skipped, the second in a row keeps its card.
    func testABusyServerSkipsOnlyOne() throws {
        for way in [H8C.Way.busy, .tooMany] {
            let fault = H8C.Fault(), (model, urls) = try series("busy\(way)", fault)
            fault.way = way
            model.openNext()
            let r = H8K.watch(model, 60) { H8K.failure(model) != nil && model.url == urls[2] || model.url == urls[3] }
            K6.spin(6)
            h8cLog(H8C.say("P16 every entry \(way)", model, urls[2]), "after \(r.seconds) s", r.words)
            XCTAssertEqual(model.url, urls[2], "\(way)")
            XCTAssertNotNil(H8K.failure(model), "\(way)")
            XCTAssertTrue(r.words.contains { $0.contains("Skipped") }, "\(way): \(r.words)")
            model.shutdown()
        }
    }

    /// A sign-in page has come up in front of everything: the same.
    func testASignInPageSkipsOnlyOne() throws {
        let one = H8K.film(server, "/first.mkv", try Data(contentsOf: K6.film("mkv")))
        let pages = (1...3).map { n -> URL in
            server.route("/page\(n).mkv") { [server] _, conn in server!.respond(conn, type: "text/html", text: "<!doctype html><html><body><h1>Welcome to the hotel</h1></body></html>") }
            return server.base("/page\(n).mkv")
        }
        let model = player([one] + pages)
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        XCTAssertTrue(model.isPlaying)
        model.openNext()
        let r = H8K.watch(model, 60) { H8K.failure(model) != nil && model.url == pages[1] || model.url == pages[2] }
        K6.spin(3)
        h8cLog(H8C.say("P16 a page for every entry", model, pages[1]), "after \(r.seconds) s", r.words)
        XCTAssertEqual(model.url, pages[1])
        XCTAssertNotNil(H8K.failure(model))
    }

    // MARK: Going back while a broadcast is asked about (review of P16, S2)

    /// Plays for a while; then its list is gone and the question is open.
    private func askedAbout(_ list: H8C.Fault, then next: URL? = nil) throws -> PlayerModel {
        let model = player([try broadcast(list)] + (next.map { [$0] } ?? []))
        K6.spin(40) { model.isPlaying && model.currentTime > 9 }
        XCTAssertGreaterThan(model.currentTime, 9)
        list.way = .gone
        K6.spin(25) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "nothing was asked: the test shows nothing")
        return model
    }

    /// The jump counts: it plays from there, no answer takes the picture away, and at the next end the broadcast is asked about again and goes on.
    func testGoingBackWhileTheEndIsAskedAbout() throws {
        let list = H8C.Fault(), model = try askedAbout(list, then: try K6.film("mkv")), url = model.url, engine = model.engine, end = model.currentTime
        model.seek(by: -6)
        XCTAssertFalse(model.networkPlayback.isAwaitingRetry)
        K6.spin(3) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "only a picture")
        XCTAssertLessThan(model.currentTime, end - 2)
        list.way = nil
        K6.spin(2)
        XCTAssertTrue(model.engine === engine, "taken away by the answer")
        K6.spin(30) { model.engine !== engine && model.isPlaying }
        h8cLog(H8C.say("P16 back while the end is asked about", model, url!))
        XCTAssertEqual(model.url, url, "the next entry was opened although the broadcast is there again")
        XCTAssertFalse(model.engine === engine, "the end that came again was not asked about")
        XCTAssertTrue(model.isPlaying)
    }

    /// The same with the knob, held for longer than the question takes, and once with a pause before: that one stands.
    func testTheKnobAndAPauseWhileTheEndIsAskedAbout() throws {
        let list = H8C.Fault(), model = try askedAbout(list), engine = model.engine, end = model.currentTime
        model.beginScrub()
        model.scrub(to: end - 6)
        list.way = nil
        K6.spin(4)
        XCTAssertTrue(model.isScrubbing, "the drag was taken away")
        model.endScrub()
        K6.spin(3) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.engine === engine)
        XCTAssertLessThan(model.currentTime, end - 2)
        list.way = .gone
        K6.spin(25) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "not asked again")
        model.pause()
        model.seek(by: -6)
        K6.spin(9)
        h8cLog(H8C.say("P16 paused, then back", model, model.url!))
        XCTAssertFalse(model.isPlaying, "nobody pressed Play")
        XCTAssertFalse(model.reachedEnd)
        XCTAssertNil(H8K.failure(model))
        let place = model.currentTime
        model.togglePlayPause()
        K6.spin(5) { model.isPlaying && model.currentTime > place + 1 }
        XCTAssertGreaterThan(model.currentTime, place + 0.5)
    }

    func testWhatIsTriedAgain() {
        for code in [NetworkError.forbidden, NetworkError.notFound] {
            XCTAssertFalse(ReconnectPolicy.isRetryable(code: code))
            XCTAssertTrue(ReconnectPolicy.isRetryable(code: code, addressIsGood: true))
        }
        XCTAssertFalse(ReconnectPolicy.isRetryable(code: NetworkError.unauthorized, addressIsGood: true))
        XCTAssertTrue(NetworkError.isRefusal(-959591672), "429, as FFmpeg says it")
        XCTAssertTrue(NetworkError.isRefusal(-1482175992), "503")
        XCTAssertFalse(NetworkError.isRefusal(NetworkError.otherClient))
    }

    /// "Resumed" only once something came again.
    func testAReconnectCountsWhenSomethingComes() {
        let session = NetworkSession(address: "http://127.0.0.1/", protocolLabel: "HTTP", cacheMode: .normal)
        session.noteReconnects(2)
        XCTAssertEqual(session.resumedReconnects, 0)
        session.noteRead(bytesRead: 10, pts: 1)   // what was still on its way when the connection broke
        session.noteRead(bytesRead: 10, pts: 1.1)
        XCTAssertEqual(session.resumedReconnects, 0, "a packet from before the break is no sign of the server")
        session.noteRead(bytesRead: 20, pts: 1.2)
        XCTAssertEqual(session.resumedReconnects, 2)
    }
}
