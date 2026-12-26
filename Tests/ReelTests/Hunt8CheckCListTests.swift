import XCTest
@testable import Reel

/// C6: the next film of a list on a server that is busy, or that has lost one of its films.
@MainActor
final class Hunt8CheckCListTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private var data = Data()

    override func setUpWithError() throws { server = try StubServer(); data = try Data(contentsOf: K6.film("mkv")) }
    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop(); server = nil
    }

    private func player(_ urls: [URL]) -> PlayerModel { let model = H8K.player(urls); models.append(model); return model }

    /// Decides (fails before the cure for "busy" and "not found": a card at once).
    func testTheNextFilmIsBusyForAMoment() throws {
        for way in [H8C.Way.busy, .tooMany, .hangsUp] {
            let fault = H8C.Fault(), one = H8K.film(server, "/one-\(way).mkv", data), two = H8K.film(server, "/two-\(way).mkv", data, fault)
            let model = player([one, two])
            K6.spin(20) { model.isPlaying && model.currentTime > 1 }
            fault.way = way
            model.openNext()
            let first = H8K.watch(model, 2)
            fault.way = nil
            let r = H8K.watch(model, 20) { model.url == two && model.isPlaying && model.currentTime > 1 }
            h8cLog(H8C.say("check: next film, \(way) for 2 s", model, two), "asked \(fault.failed)", first.words, r.words)
            XCTAssertGreaterThan(fault.failed, 0, "\(way): the fault was never met")
            XCTAssertEqual(model.url, two, "\(way)")
            XCTAssertTrue(model.isPlaying, "\(way): \(model.status)")
            model.shutdown()
        }
    }

    /// Decides (fails before the cure: the evening ends on a card): one film of the list is not on the server any more.
    func testAFilmThatIsGoneIsSkipped() throws {
        for way in [H8C.Way.gone, .busy] {
            let fault = H8C.Fault(), one = H8K.film(server, "/a-\(way).mkv", data), two = H8K.film(server, "/b-\(way).mkv", data, fault), three = H8K.film(server, "/c-\(way).mkv", data)
            fault.way = way
            let model = player([one, two, three])
            K6.spin(20) { model.isPlaying && model.currentTime > 1 }
            model.openNext()
            let r = H8K.watch(model, 40) { model.url == three && model.isPlaying && model.currentTime > 1 }
            h8cLog(H8C.say("check: one film of the list is \(way)", model, three), "after \(r.seconds) s, asked \(fault.failed)", r.words)
            XCTAssertEqual(model.url, three, "\(way)")
            XCTAssertTrue(model.isPlaying, "\(way): \(model.status)")
            XCTAssertTrue(r.words.contains { $0.contains("Skipped") }, "\(way): nothing says that one was left out")
            model.shutdown()
        }
    }

    /// Stays: an address the person opened himself, alone or as the first of a list, fails at once.
    func testATypedAddressThatIsBusyFailsAtOnce() throws {
        let fault = H8C.Fault(), good = H8K.film(server, "/good.mkv", data)
        fault.way = .busy
        for (n, list) in [false, true].enumerated() {
            let url = H8K.film(server, "/typed\(n).mkv", data, fault), model = player(list ? [url, good] : [url])
            let r = H8K.watch(model, 15) { H8K.failure(model) != nil }
            h8cLog(H8C.say("check: typed address, busy", model, url), "after \(r.seconds) s, asked \(fault.failed)", r.words)
            XCTAssertNotNil(H8K.failure(model))
            XCTAssertLessThan(r.seconds, 5)
            XCTAssertEqual(model.url, url)
            model.shutdown()
        }
    }

    /// Stays: the whole server is gone under a list that repeats. It comes to rest on a card and stops asking.
    func testAListInWhichNothingAnswersEnds() throws {
        let fault = H8C.Fault(), urls = (0..<3).map { H8K.film(server, "/all\($0).mkv", data, fault) }
        let model = player(urls)
        model.playlist.repeatMode = .all
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        fault.way = .gone
        model.openNext()
        var last = -1, since = Date()
        let r = H8K.watch(model, 90) {
            if fault.failed != last { last = fault.failed; since = Date() }
            return H8K.failure(model) != nil && Date().timeIntervalSince(since) > 8
        }
        h8cLog(H8C.say("check: nothing in the list answers", model, urls[1]), "after \(r.seconds) s, asked \(fault.failed)", r.words)
        XCTAssertNotNil(H8K.failure(model), "it goes round and round")
        XCTAssertLessThan(r.seconds, 80)
        XCTAssertLessThan(fault.failed, 40)
    }
}
