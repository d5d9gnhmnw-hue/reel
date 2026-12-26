import XCTest
@testable import Reel

/// A channel over plain http (MPEG-TS that never ends) and a radio station, while the server fails.
@MainActor
final class Hunt8CBroadcastTests: XCTestCase {
    private var server: StubServer!
    private var model: PlayerModel?

    override func setUp() { NetworkSettings.shared.cacheMode = .lowLatency }
    override func tearDown() {
        model?.shutdown(); model = nil
        server?.stop(); server = nil
        NetworkSettings.shared.cacheMode = .normal
    }

    /// The broadcast runs by the clock: whoever connects gets the piece of this moment and then one a second.
    private func channel(_ fault: H8C.Fault) throws -> URL {
        server = try StubServer()
        let dir = try H8C.pieces(120), began = Date()
        let pieces = try (0..<120).map { try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", $0))) }
        server.route("/channel") { _, conn in
            if let way = fault.way { fault.hit(); H8C.fail(way, conn); return }
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            var n = Int(Date().timeIntervalSince(began))
            for early in max(0, n - 2)..<max(1, n) { conn.send(pieces[early]) }
            while n < 120 {
                if fault.way != nil { conn.drop(); return }
                guard conn.send(pieces[n]) else { break }
                n += 1
                while Date().timeIntervalSince(began) < Double(n) { usleep(50_000); if fault.way != nil { conn.drop(); return } }
            }
            conn.close()
        }
        return server.base("/channel")
    }

    private func run(_ way: H8C.Way, for seconds: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let fault = H8C.Fault(), url = try channel(fault), next = try K6.film("mkv")
        let model = PlayerModel(preferences: K6.preferences())
        self.model = model
        model.volume = 0
        model.open(url, playlist: Playlist.explicit([url, next]), autoplay: true)
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        h8cLog(H8C.say("channel \(way) before", model, url), "live \(String(describing: model.networkSession?.isLive))")
        XCTAssertTrue(model.isPlaying)
        fault.way = way
        var words: [String] = []
        let began = Date()
        K6.spin(seconds) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
        h8cLog(H8C.say("channel \(way) at the end of the outage", model, url), "failed requests \(fault.failed)", words)
        fault.way = nil
        K6.spin(20) { if let t = model.hud?.text, words.last != t { words.append(t) }; return model.url != url }
        h8cLog(H8C.say("channel \(way) later", model, url), "\(String(format: "%.0f", Date().timeIntervalSince(began))) s", words)
        XCTAssertEqual(model.url, url, "the next entry was opened", file: file, line: line)
        XCTAssertTrue(model.isPlaying, file: file, line: line)
    }

    func testAChannelThatIsRefusedForAWhile() throws { try run(.hangsUp, for: 14) }
    func testAChannelThatIsBusyForAWhile() throws { try run(.busy, for: 14) }
    func testAChannelThatIsNotFoundForAWhile() throws { try run(.gone, for: 4) }
    func testAChannelThatIsForbiddenForAWhile() throws { try run(.forbidden, for: 4) }

    /// A film that is being reconnected when the server says "busy" or "not found" once.
    func testAStationThatAnswersNotFoundForAMoment() throws {
        server = try StubServer()
        let song = try Data(contentsOf: try Fixtures.make("h8c-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 60)), fault = H8C.Fault()
        server.route("/radio") { _, conn in
            if let way = fault.way { fault.hit(); H8C.fail(way, conn); return }
            conn.send("HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nicy-name: Test\r\nicy-br: 64\r\nConnection: close\r\n\r\n")
            for at in stride(from: 0, to: song.count, by: 2000) {
                if fault.way != nil { conn.drop(); return }
                guard conn.send(song[at..<min(song.count, at + 2000)]) else { break }
                usleep(200_000)
            }
            conn.close()
        }
        let url = server.base("/radio")
        for way in [H8C.Way.gone, .forbidden, .busy] {
            let model = PlayerModel(preferences: K6.preferences())
            self.model = model
            model.volume = 0
            model.open(url, playlist: Playlist.explicit([url, try K6.film("mkv")]), autoplay: true)
            K6.spin(20) { model.isPlaying && model.currentTime > 2 }
            fault.way = way
            var words: [String] = []
            K6.spin(3) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
            fault.way = nil
            K6.spin(15) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
            h8cLog(H8C.say("radio \(way)", model, url), "failed requests \(fault.failed)", words)
            XCTAssertEqual(model.url, url)
            XCTAssertTrue(model.isPlaying, "\(way)")
            model.shutdown()
        }
    }
}
