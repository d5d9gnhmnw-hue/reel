import XCTest
@testable import Reel

/// C1: what must hold beside the hunter's tests. A real end stays an end, a server that never comes back ends on a card with the place kept.
@MainActor
final class Hunt8CheckCFilmTests: XCTestCase {
    private var servers: [StubServer] = []
    private var models: [PlayerModel] = []

    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        servers.forEach { $0.stop() }
        servers = []
    }

    private func player(_ urls: [URL], place: Double? = nil) -> PlayerModel {
        let model = H8K.player(urls, place: place)
        models.append(model)
        return model
    }

    private func film(_ text: @escaping @Sendable () -> String) throws -> (server: StubServer, pieces: H8C.Fault, list: H8C.Fault, url: URL) {
        let server = try StubServer(), pieces = H8C.Fault(), list = H8C.Fault()
        servers.append(server)
        try H8C.serveHLS(server, count: 60, pieces: pieces, list: list, text)
        return (server, pieces, list, server.base("/list.m3u8"))
    }

    /// Decides (fails before the cure: the next film is open and the place erased within a second): the server is away for good.
    func testAFilmWhoseServerNeverComesBackEndsOnACardWithItsPlace() throws {
        let next = try K6.film("mkv")
        for way in [H8C.Way.hangsUp, .busy] {
            let f = try film { H8C.list(0..<60, ends: true) }
            let model = player([f.url, next], place: 20)
            K6.spin(20) { model.isPlaying && model.currentTime > 21 }
            XCTAssertTrue(model.isPlaying, "\(way): it never played")
            f.pieces.way = way
            f.list.way = way
            let r = H8K.watch(model, H8K.allTries) { H8K.failure(model) != nil || model.url != f.url }
            h8cLog(H8C.say("check: film away for good, \(way)", model, f.url), "after \(r.seconds) s", r.words)
            XCTAssertEqual(model.url, f.url, "\(way): the next film was opened in the middle of this one")
            XCTAssertNotNil(H8K.failure(model), "\(way): nothing says that it is over")
            XCTAssertGreaterThan(model.preferences.savedPosition(for: f.url) ?? 0, 15, "\(way): the place is gone")
            // And nothing goes on asking.
            K6.spin(1)
            let asked = f.server.requests.count
            K6.spin(6)
            XCTAssertLessThanOrEqual(f.server.requests.count, asked + 1, "\(way): it goes on asking behind the card")
            model.shutdown()
        }
    }

    /// Stays: the film is over, the next one opens, and its place is forgotten.
    func testTheRealEndOfAFilmOpensTheNextOne() throws {
        let next = try K6.film("mkv"), f = try film { H8C.list(0..<60, ends: true) }
        let model = player([f.url, next], place: 48)   // (a place in the last 10 seconds is not gone back to)
        K6.spin(20) { model.isPlaying && model.currentTime > 48 }
        XCTAssertGreaterThan(model.currentTime, 48, "it never stood there")
        let r = H8K.watch(model, 25) { model.url != f.url }
        h8cLog(H8C.say("check: real end", model, f.url), "after \(r.seconds) s", r.words)
        XCTAssertEqual(model.url, next.ownAddress)
        XCTAssertNil(model.preferences.savedPosition(for: f.url))
        XCTAssertFalse(r.words.contains { $0.contains("Reconnecting") }, "a real end was taken for a loss")
    }

    /// Stays: the list says two seconds for every piece of one second (old lists round up). The clock is no witness: the last piece was read, it is over.
    func testAListThatPromisesMoreThanItsPiecesHold() throws {
        let next = try K6.film("mkv")
        let f = try film { H8C.list(0..<10, ends: true).replacingOccurrences(of: "#EXTINF:1.0,", with: "#EXTINF:2.0,").replacingOccurrences(of: "TARGETDURATION:1", with: "TARGETDURATION:2") }
        let model = player([f.url, next])
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        XCTAssertGreaterThan(model.duration, 15, "the list does not promise too much: this test shows nothing")
        let r = H8K.watch(model, 25) { model.url != f.url }
        h8cLog(H8C.say("check: list promises too much", model, f.url), "after \(r.seconds) s", r.words)
        XCTAssertEqual(model.url, next.ownAddress, "a real end is waited for")
        XCTAssertFalse(r.words.contains { $0.contains("Reconnecting") }, "a real end was taken for a loss")
    }

    /// Stays: the last three pieces are missing on the server for good. It comes to an end (the next film or a card), whatever the tries, and stops asking.
    func testAFilmWhoseLastPiecesAreMissingForGood() throws {
        let next = try K6.film("mkv"), f = try film { H8C.list(0..<60, ends: true) }
        for n in 57..<60 { f.server.route("/p0\(n).ts") { _, conn in H8C.fail(.gone, conn) } }
        let model = player([f.url, next], place: 48)   // (a place in the last 10 seconds is not gone back to)
        K6.spin(20) { model.isPlaying && model.currentTime > 48 }
        XCTAssertGreaterThan(model.currentTime, 48, "it never stood there")
        // (A film that is being opened stands at 0 until it is ready.)
        var earliest = Double.infinity
        let r = H8K.watch(model, H8K.allTries + 10) {
            if model.url == f.url, model.currentTime > 1 { earliest = min(earliest, model.currentTime) }
            return model.url != f.url || H8K.failure(model) != nil
        }
        h8cLog(H8C.say("check: last pieces missing", model, f.url), "after \(r.seconds) s", r.words)
        XCTAssertGreaterThan(earliest, 45, "the film was shown a second time from its beginning")
        XCTAssertTrue(model.url != f.url || H8K.failure(model) != nil, "it is still trying")
    }

    /// Stays: closing the window, and another film, while the reader waits for a piece: neither holds the main thread, and the old server is left alone.
    func testClosingAndAnotherFilmWhileAPieceIsWaitedFor() throws {
        let other = try K6.film("mkv")
        for (name, leave) in [("close", { $0.close() }), ("another film", { $0.open(other, autoplay: true) })] as [(String, (PlayerModel) -> Void)] {
            let f = try film { H8C.list(0..<60, ends: true) }
            let model = player([f.url], place: 20)
            K6.spin(20) { model.isPlaying && model.currentTime > 21 }
            let zero = f.pieces.failed
            f.pieces.way = .busy
            K6.spin(5) { f.pieces.failed > zero }
            K6.spin(0.5)
            let began = Date()
            leave(model)
            let held = Date().timeIntervalSince(began)
            K6.spin(3)
            let asked = f.server.requests.count
            K6.spin(5)
            h8cLog("H8C check: \(name) while a piece is waited for: main thread held \(held) s, asked \(asked) then \(f.server.requests.count)")
            XCTAssertLessThan(held, 0.5, name)
            XCTAssertLessThanOrEqual(f.server.requests.count, asked + 1, "\(name): the old film goes on asking")
            model.shutdown()
        }
    }
}
