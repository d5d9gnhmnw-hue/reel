import XCTest
@testable import Reel

/// C2, C3, C4: a broadcast that is really over must end, and be over soon enough; what stands on the picture while nothing comes.
@MainActor
final class Hunt8CheckCBroadcastTests: XCTestCase {
    private var server: StubServer!
    private var model: PlayerModel?

    override func setUp() { NetworkSettings.shared.cacheMode = .lowLatency }
    override func tearDown() {
        model?.shutdown(); model = nil
        server?.stop(); server = nil
        NetworkSettings.shared.cacheMode = .normal
    }

    /// Stays (today it ends too, for the wrong reason): the list fails for three seconds and has its end mark when it is back. It is over: no tries
    /// without end, and the minutes that are still in the list are not played again.
    func testABroadcastThatEndsWhileItsListFails() throws {
        server = try StubServer()
        let lists = H8C.Fault(), began = Date()
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: lists) {
            let newest = min(30, 20 + Int(Date().timeIntervalSince(began)))
            return H8C.list(max(0, newest - 20)..<newest, ends: false) + (newest == 30 ? "#EXT-X-ENDLIST\n" : "")
        }
        let url = server.base("/list.m3u8"), model = H8K.player([url])
        self.model = model
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        XCTAssertTrue(model.isPlaying, "it never played")
        K6.spin(10) { Date().timeIntervalSince(began) > 8 }
        lists.way = .busy
        _ = H8K.watch(model, 3)
        lists.way = nil
        let before = server.requests.count
        let r = H8K.watch(model, 60) { model.reachedEnd || H8K.failure(model) != nil }
        let again = Set(server.requests.dropFirst(before).map(\.path).filter { $0.hasPrefix("/p") && $0 < "/p024" })
        h8cLog(H8C.say("check: broadcast over while its list failed", model, url), "after \(r.seconds) s, end \(model.reachedEnd)", r.words, "asked for again \(again.sorted())")
        XCTAssertTrue(model.reachedEnd, "a broadcast that is over is waited for")
        // (Opening the list once more reads its first pieces, to see what is in them.)
        XCTAssertLessThan(again.count, 6, "what was seen already is played again")
    }

    /// The endless kind: one connection, a piece a second, everything as `Fault` says. `radio` instead of a channel: a station with a name.
    private func endless(_ fault: H8C.Fault, radio: Bool) throws -> URL {
        server = try StubServer()
        let dir = try H8C.pieces(120)
        let parts: [Data]
        if radio {
            let song = try Data(contentsOf: try Fixtures.make("h8c-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 60))
            parts = stride(from: 0, to: song.count, by: 8000).map { song[$0..<min(song.count, $0 + 8000)] }
        } else { parts = try (0..<120).map { try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", $0))) } }
        let head = radio ? "Content-Type: audio/mpeg\r\nicy-name: Test\r\nicy-br: 64\r\n" : "Content-Type: video/mp2t\r\n"
        server.route("/channel") { _, conn in
            if let way = fault.way { fault.hit(); H8C.fail(way, conn); return }
            guard conn.send("HTTP/1.1 200 OK\r\n\(head)Connection: close\r\n\r\n") else { conn.close(); return }
            for (n, part) in parts.enumerated() {
                guard fault.way == nil else { conn.drop(); return }
                guard conn.send(part) else { break }
                if n > 2 { for _ in 0..<20 where fault.way == nil { usleep(50_000) } }
            }
            conn.close()
        }
        return server.base("/channel")
    }

    private func goneForGood(radio: Bool, _ ways: [H8C.Way]) throws {
        for way in ways {
            let fault = H8C.Fault(), url = try endless(fault, radio: radio), next = try K6.film("mkv")
            let model = H8K.player([url, next])
            self.model = model
            K6.spin(20) { model.isPlaying && model.currentTime > 2 }
            XCTAssertTrue(model.isPlaying, "\(way): it never played")
            fault.way = way
            let r = H8K.watch(model, H8K.allTries) { model.url != url || H8K.failure(model) != nil }
            h8cLog(H8C.say("check: \(radio ? "station" : "channel") gone for good, \(way)", model, url), "after \(r.seconds) s, asked \(fault.failed)", r.words)
            XCTAssertTrue(model.url != url || H8K.failure(model) != nil, "\(way): it is waited for without end")
            if !radio, way == .gone { XCTAssertEqual(model.url, next.ownAddress, "an address that is gone for good is the end of a broadcast (HuntF1StationTests), not a card") }
            K6.spin(1)
            let asked = fault.failed
            K6.spin(6)
            XCTAssertLessThanOrEqual(fault.failed, asked + 1, "\(way): it goes on asking")
            model.shutdown()
            server.stop()
        }
    }

    /// Stays: over for good. Tries, but not for ever.
    func testAChannelThatIsGoneForGood() throws { try goneForGood(radio: false, [.gone, .forbidden]) }
    func testAStationThatIsGoneForGood() throws { try goneForGood(radio: true, [.gone, .forbidden]) }

    /// Stays: a media server sends an episode without a length, closes in the ordinary way, and does not know the address any more. That is an end: the
    /// next episode opens, soon, and no card says that a connection was lost.
    func testAnEpisodeWithoutALengthThatIsOverOpensTheNextOne() throws {
        server = try StubServer()
        let dir = try H8C.pieces(60), whole = try (0..<8).map { try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", $0))) }
        let connections = StubServer.Counter()
        server.route("/episode") { _, conn in
            guard connections.next() == 1 else { H8C.fail(.gone, conn); return }
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
            for part in whole { guard conn.send(part) else { break } }
            conn.close()
        }
        let url = server.base("/episode"), next = try K6.film("mkv"), model = H8K.player([url, next])
        self.model = model
        K6.spin(20) { model.isPlaying && model.currentTime > 1 }
        XCTAssertTrue(model.isPlaying, "it never played")
        let r = H8K.watch(model, 40) { model.url != url || H8K.failure(model) != nil }
        h8cLog(H8C.say("check: episode without a length is over", model, url), "after \(r.seconds) s, asked \(connections.value)", r.words)
        XCTAssertEqual(model.url, next.ownAddress, "\(model.status)")
    }

    /// Decides (the small part of C3): "resumed" is said while the server refuses every connection.
    func testNothingIsCalledResumedBeforeItIs() throws {
        let fault = H8C.Fault(), url = try endless(fault, radio: false), model = H8K.player([url])
        self.model = model
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        XCTAssertTrue(model.isPlaying, "it never played")
        fault.way = .hangsUp
        let r = H8K.watch(model, 10)
        h8cLog(H8C.say("check: words of an outage", model, url), "refused \(fault.failed)", r.words)
        XCTAssertGreaterThan(fault.failed, 0, "nothing was asked: this test shows nothing")
        XCTAssertFalse(r.words.contains { $0.contains("resumed") || $0 == "Reconnected" || $0 == "Stream is back" }, "\(r.words)")
    }
}
