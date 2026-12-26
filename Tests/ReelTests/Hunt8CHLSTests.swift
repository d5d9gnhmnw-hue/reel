import XCTest
@testable import Reel

/// HLS while the server fails for some seconds and is then well again.
@MainActor
final class Hunt8CHLSTests: XCTestCase {
    private var servers: [StubServer] = []
    private var models: [PlayerModel] = []

    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        servers.forEach { $0.stop() }
        servers = []
    }

    private func player(_ url: URL, next: URL?, place: Double? = nil) -> PlayerModel {
        let model = PlayerModel(preferences: K6.preferences())
        models.append(model)
        model.volume = 0
        if let place { model.preferences.savePosition(place, for: url, duration: 60) }
        model.open(url, playlist: Playlist.explicit([url] + (next.map { [$0] } ?? [])), autoplay: true)
        return model
    }

    private func film() throws -> (StubServer, H8C.Fault, H8C.Fault, URL) {
        let server = try StubServer(), pieces = H8C.Fault(), list = H8C.Fault()
        servers.append(server)
        try H8C.serveHLS(server, count: 60, pieces: pieces, list: list) { H8C.list(0..<60, ends: true) }
        return (server, pieces, list, server.base("/list.m3u8"))
    }

    /// The film is at 20 s of 60 when the server fails for 5 seconds.
    func testAFilmWhoseServerFailsForFiveSeconds() throws {
        let next = try K6.film("mkv")
        for way in [H8C.Way.busy, .tooMany, .forbidden, .gone, .hangsUp, .closes] {
            let (server, pieces, _, url) = try film()
            let model = player(url, next: next, place: 20)
            K6.spin(20) { model.isPlaying && model.currentTime > 21 }
            h8cLog(H8C.say("vod \(way) before", model, url))
            pieces.way = way
            let began = Date()
            K6.spin(5)
            pieces.way = nil
            h8cLog(H8C.say("vod \(way) at the end of the outage", model, url), "failed requests \(pieces.failed)")
            K6.spin(20) { model.url != url }
            h8cLog(H8C.say("vod \(way) later", model, url), "after \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
            XCTAssertEqual(model.url, url, "\(way): the next film was opened in the middle of this one")
            XCTAssertGreaterThan(model.currentTime, 30, "\(way)")
            model.shutdown()
            server.stop()
        }
    }

    /// A quarter of a second is enough when the refusals come at once; from a server farther away the film goes on somewhere else.
    func testAFilmWhoseServerFailsForAMoment() throws {
        for (name, delay, seconds) in [("at once, 0.25 s", 0, 0.25), ("60 ms each, 1.5 s", 60_000, 1.5)] as [(String, useconds_t, Double)] {
            let server = try StubServer(), pieces = H8C.Fault(delay: delay), list = H8C.Fault()
            servers.append(server)
            try H8C.serveHLS(server, count: 60, pieces: pieces, list: list) { H8C.list(0..<60, ends: true) }
            let url = server.base("/list.m3u8"), model = player(url, next: nil, place: 10)
            K6.spin(20) { model.isPlaying && model.currentTime > 11 }
            pieces.way = .busy
            let zero = pieces.failed
            K6.spin(3) { pieces.failed > zero }
            K6.spin(seconds)
            pieces.way = nil
            let began = Date()
            var places: [Int] = [], words: [String] = []
            K6.spin(12) {
                let p = Int(model.currentTime); if places.last != p { places.append(p) }
                if let t = model.hud?.text, words.last != t { words.append(t) }
                return false
            }
            h8cLog(H8C.say("vod moment, \(name)", model, url), "failed \(pieces.failed), \(Date().timeIntervalSince(began)) s", places, words)
            XCTAssertLessThan(model.currentTime, 27, name)
            XCTAssertGreaterThan(model.currentTime, 20, name)
            model.shutdown()
        }
    }

    /// A broadcast that is over in the regular way (its list gets the end mark).
    func testABroadcastThatIsOver() throws {
        let server = try StubServer(), began = Date()
        servers.append(server)
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: H8C.Fault()) {
            let newest = min(16, 10 + Int(Date().timeIntervalSince(began)))
            return H8C.list(max(0, newest - 6)..<newest, ends: false) + (newest == 16 ? "#EXT-X-ENDLIST\n" : "")
        }
        let url = server.base("/list.m3u8"), model = player(url, next: nil)
        K6.spin(30) { model.reachedEnd }
        h8cLog(H8C.say("live over", model, url), "end \(model.reachedEnd)")
        XCTAssertTrue(model.reachedEnd)
    }

    /// The same with one film only: what stays of its place.
    func testTheOnlyFilmAndItsPlace() throws {
        let (_, pieces, _, url) = try film()
        let model = player(url, next: nil, place: 20)
        K6.spin(20) { model.isPlaying && model.currentTime > 21 }
        pieces.way = .busy
        K6.spin(5)
        pieces.way = nil
        K6.spin(8)
        h8cLog(H8C.say("vod alone", model, url))
        XCTAssertTrue(model.isPlaying)
        model.shutdown()
        let again = player(url, next: nil)
        _ = again.preferences   // (its own store: only shows that the server is well)
        K6.spin(10) { again.isPlaying && again.currentTime > 1 }
        h8cLog(H8C.say("vod alone, opened afresh", again, url))
        XCTAssertTrue(again.isPlaying)
        XCTAssertNotNil(model.preferences.savedPosition(for: url))
    }

    /// A jump while the server is away.
    func testAJumpWhileTheServerIsAway() throws {
        let (_, pieces, _, url) = try film()
        let model = player(url, next: try K6.film("mkv"), place: 20)
        K6.spin(20) { model.isPlaying && model.currentTime > 20.5 }
        pieces.way = .hangsUp
        model.seek(to: 40)
        K6.spin(4)
        pieces.way = nil
        K6.spin(15) { model.url != url || model.currentTime > 43 && model.currentTime < 60 }
        h8cLog(H8C.say("vod jump", model, url))
        XCTAssertEqual(model.url, url)
        XCTAssertGreaterThan(model.currentTime, 40)
    }

    /// One piece that is not there: the film goes on behind the hole.
    func testOneMissingPiece() throws {
        let (server, _, _, url) = try film()
        server.route("/p024.ts") { _, conn in H8C.fail(.gone, conn) }
        let model = player(url, next: nil, place: 20)
        K6.spin(30) { model.currentTime > 28 }
        h8cLog(H8C.say("vod hole", model, url))
        XCTAssertGreaterThan(model.currentTime, 28)
        XCTAssertTrue(model.isPlaying)
    }

    /// A piece whose transfer breaks in the middle, and one that stops coming for a while.
    func testAPieceThatBreaksAndOneThatStalls() throws {
        let (server, _, _, url) = try film()
        let dir = try H8C.pieces(60), broken = try Data(contentsOf: dir.appendingPathComponent("p024.ts")), slow = try Data(contentsOf: dir.appendingPathComponent("p028.ts"))
        server.route("/p024.ts") { _, conn in
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(broken.count)\r\nConnection: close\r\n\r\n"); conn.send(broken.prefix(broken.count / 2)); usleep(20_000); conn.drop()
        }
        server.route("/p028.ts") { _, conn in
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(slow.count)\r\nConnection: close\r\n\r\n"); conn.send(slow.prefix(slow.count / 2)); Thread.sleep(forTimeInterval: 5); conn.send(slow.suffix(from: slow.count / 2)); conn.close()
        }
        let model = player(url, next: nil, place: 20)
        var words: [String] = []
        K6.spin(40) { if let t = model.hud?.text, words.last != t { words.append(t) }; return model.currentTime > 32 }
        h8cLog(H8C.say("vod broken and slow piece", model, url), words)
        XCTAssertGreaterThan(model.currentTime, 32)
    }

    /// Addresses that expire: from now on every piece is refused, a list asked for again gives new addresses.
    func testAddressesThatExpire() throws {
        let server = try StubServer(), dir = try H8C.pieces(60), good = StubServer.Box("a"), refused = StubServer.Counter()
        servers.append(server)
        server.route("/list.m3u8") { _, conn in
            let key = good.value
            server.respond(conn, type: "application/vnd.apple.mpegurl", text: H8C.list(0..<60, ends: true).replacingOccurrences(of: ".ts", with: ".ts?key=\(key)"))
        }
        server.route("/p") { request, conn in
            guard request.query["key"] == good.value else { _ = refused.next(); H8C.fail(.forbidden, conn); return }
            server.respond(conn, type: "video/mp2t", body: (try? Data(contentsOf: dir.appendingPathComponent(String(request.path.dropFirst())))) ?? Data())
        }
        let url = server.base("/list.m3u8")
        let model = player(url, next: try K6.film("mkv"), place: 20)
        K6.spin(20) { model.isPlaying && model.currentTime > 21 }
        good.value = "b"
        K6.spin(20) { model.url != url }
        h8cLog(H8C.say("vod expired", model, url), "refused \(refused.value)")
        XCTAssertEqual(model.url, url)
        XCTAssertGreaterThan(model.currentTime, 30)
    }

    // MARK: Live

    /// A broadcast that has been on for ten seconds when it is opened, and grows by a piece a second.
    private func broadcast() throws -> (StubServer, H8C.Fault, H8C.Fault, URL) {
        let server = try StubServer(), pieces = H8C.Fault(), list = H8C.Fault(), began = Date()
        servers.append(server)
        try H8C.serveHLS(server, count: 120, pieces: pieces, list: list) {
            let newest = min(120, 10 + Int(Date().timeIntervalSince(began)))
            return H8C.list(max(0, newest - 6)..<newest, ends: false)
        }
        return (server, pieces, list, server.base("/list.m3u8"))
    }

    private func live(_ name: String, _ way: H8C.Way, list: Bool, for seconds: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let (server, pieces, lists, url) = try broadcast()
        defer { server.stop() }
        let model = player(url, next: try K6.film("mkv"))
        defer { model.shutdown() }
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        h8cLog(H8C.say("live \(name) before", model, url))
        let fault = list ? lists : pieces
        fault.way = way
        K6.spin(seconds)
        fault.way = nil
        var words: [String] = []
        let place = model.currentTime
        K6.spin(20) { if let t = model.hud?.text, words.last != t { words.append(t) }; return model.url != url }
        h8cLog(H8C.say("live \(name) later", model, url), "failed requests \(fault.failed), was \(place)", words, "live \(String(describing: model.networkSession?.isLive))")
        XCTAssertEqual(model.url, url, "\(name): another entry was opened", file: file, line: line)
        XCTAssertTrue(model.isPlaying, name, file: file, line: line)
    }

    /// One channel only: it stops, and Play is pressed once the server is well.
    func testPlayAfterABroadcastWasTakenForOver() throws {
        let (_, _, lists, url) = try broadcast()
        let model = player(url, next: nil)
        K6.spin(20) { model.isPlaying && model.currentTime > 4 }
        lists.way = .busy
        K6.spin(15) { !model.isPlaying }
        lists.way = nil
        K6.spin(3)
        h8cLog(H8C.say("live alone, server well again for 3 s", model, url), "end \(model.reachedEnd)")
        XCTAssertTrue(model.isPlaying, "the broadcast goes on, Reel does not")
        guard !model.isPlaying else { return }
        let place = model.currentTime
        model.togglePlayPause()
        var places: [Double] = []
        K6.spin(12) { let p = (model.currentTime * 2).rounded() / 2; if places.last != p { places.append(p) }; return false }
        h8cLog(H8C.say("live alone, Play pressed at \(place)", model, url), places)
        XCTAssertGreaterThan(model.currentTime, place, "Play does not bring the broadcast back")
    }

    func testABroadcastWhoseListFailsForOneSecond() throws { try live("list 503 for 1 s", .busy, list: true, for: 1.2) }
    func testABroadcastWhoseListFailsForFiveSeconds() throws { try live("list 503 for 5 s", .busy, list: true, for: 5) }
    func testABroadcastWhoseListIsHungUpOn() throws { try live("list hung up for 5 s", .hangsUp, list: true, for: 5) }
    func testABroadcastWhosePiecesFail() throws { try live("pieces 404 for 5 s", .gone, list: false, for: 5) }
}
