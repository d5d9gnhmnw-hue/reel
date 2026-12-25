import XCTest
@testable import Reel

/// A server that fails while the viewer jumps: that is a lost connection and never the end of the film (which would erase the place and open the next file).
@MainActor
final class HuntR1LostServerTests: XCTestCase {
    enum Way: String {
        case hangsUp, closes, busy = "503 Service Unavailable", gone = "404 Not Found"
        /// Answers for the first and the last byte only: Reel's question gets its answer, nothing else does.
        case onlyEnds
        /// Is back for the question and what follows it, and gone for good when the viewer's place is asked for again.
        case flickers
    }

    /// Serves a film with ranges until it is told to fail.
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _way: Way?
        private var _failed = 0
        private var asked = false, over = false
        /// One break of the running transfer at this place of the file, after which so many requests fail; then all is well again.
        private var breakAt: Int?, refusals = 0
        func breakOnce(at place: Int, refusing: Int) { lock.withLock { breakAt = place; refusals = refusing } }
        private func refused() -> Bool { lock.withLock { guard breakAt == -1, refusals > 0 else { return false }; refusals -= 1; _failed += 1; return true } }
        private func breaks(_ at: Int) -> Bool { lock.withLock { guard let place = breakAt, place >= 0, at >= place else { return false }; breakAt = -1; return true } }
        let stub: StubServer
        let url: URL
        var way: Way? { get { lock.withLock { _way } } set { lock.withLock { _way = newValue } } }
        /// Requests that got no film.
        var failed: Int { lock.withLock { _failed } }

        /// Whether the server fails for what starts at this place.
        private func fails(_ from: Int, of size: Int) -> Bool {
            lock.withLock {
                let isQuestion = from == 0 || from == size - 1
                switch _way {
                case nil: return false
                case .hangsUp, .closes, .busy, .gone: return true
                case .onlyEnds: return !isQuestion
                case .flickers:
                    if over { return true }
                    if isQuestion { asked = true; return false }
                    if asked, from > size * 6 / 10 { over = true }
                    return over || !asked
                }
            }
        }

        init(_ film: URL) throws {
            stub = try StubServer()
            url = stub.base("/\(film.lastPathComponent)")
            let data = try Data(contentsOf: film)
            stub.route("/") { [weak self] request, connection in
                guard let self else { connection.close(); return }
                let from = min(request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0, data.count - 1)
                if self.refused() { connection.drop(); return }
                if let way = self.way, self.fails(from, of: data.count) {
                    self.lock.withLock { self._failed += 1 }
                    switch way {
                    case .hangsUp, .onlyEnds, .flickers: connection.drop()
                    case .closes: connection.close()
                    case .busy, .gone: connection.send("HTTP/1.1 \(way.rawValue)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); connection.close()
                    }
                    return
                }
                connection.send("HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\n"
                                + "Content-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n")
                // Slowly enough that the film is not in the buffers when the viewer jumps.
                for at in stride(from: from, to: data.count, by: 32 << 10) {
                    if self.breaks(at) { connection.drop(); return }
                    guard at == from || !self.fails(at, of: data.count), connection.send(data[at..<min(data.count, at + 32 << 10)]) else { break }
                    usleep(4_000)
                }
                connection.close()
            }
        }
    }

    private var servers: [Server] = []
    private var engines: [HybridEngine] = []

    override func tearDown() {
        engines.forEach { $0.shutdown() }; engines = []
        servers.forEach { $0.stub.stop() }; servers = []
    }

    private func jump(whileTheServer way: Way, line: UInt = #line) throws {
        var runs: [(ext: String, engine: HybridEngine, server: Server, events: K6.Events)] = []
        for ext in ["mkv", "mp4", "ts"] {
            let server = try Server(try K6.film(ext)), events = K6.Events()
            servers.append(server)
            let engine = try HybridEngine(url: server.url, options: EngineOptions())
            engines.append(engine)
            engine.volume = 0
            engine.delegate = events
            engine.load()
            runs.append((ext, engine, server, events))
        }
        K6.spin(15) { runs.allSatisfy { $0.engine.diagnostics.videoFrames > 0 } }
        runs.forEach { $0.engine.play() }
        K6.spin(8) { runs.allSatisfy { $0.engine.currentTime > 0.5 } }
        for run in runs {
            XCTAssertGreaterThan(run.engine.currentTime, 0.5, run.ext, line: line)
            run.server.way = way
            run.engine.seek(to: 50)
        }
        K6.spin(75) { runs.allSatisfy { !$0.events.failures.isEmpty || $0.events.ends > 0 } }
        for run in runs {
            print("R1 \(way) \(run.ext): failures \(run.events.failures) ends \(run.events.ends) at \(run.engine.currentTime) asked \(run.server.failed)")
            XCTAssertGreaterThan(run.server.failed, 0, "\(run.ext): the jump needs the server", line: line)
            XCTAssertEqual(run.events.ends, 0, "\(run.ext): not the end of the film", line: line)
            XCTAssertEqual(run.events.failures, [ResilienceWording.driveGone], run.ext, line: line)
        }
    }

    func testAServerThatHangsUp() throws { try jump(whileTheServer: .hangsUp) }
    func testAServerThatClosesWithoutAnAnswer() throws { try jump(whileTheServer: .closes) }
    func testAServerThatIsBusy() throws { try jump(whileTheServer: .busy) }
    func testAServerThatLostTheFile() throws { try jump(whileTheServer: .gone) }
    /// It answers again when Reel asks, and fails once more during the second jump.
    func testAServerThatFailsAgainDuringTheSecondJump() throws { try jump(whileTheServer: .flickers) }

    /// The server answers the question and then refuses the way back: the film must not go on from its beginning.
    func testAServerThatRefusesTheWayBack() throws {
        let server = try Server(try K6.film("ts"))
        servers.append(server)
        let demuxer = try Demuxer(url: server.url)
        try demuxer.seek(to: 42)
        var newest = 0.0
        while newest < 44, case .packet(let packet) = demuxer.readPacket() { newest = max(newest, FFmpeg.seconds(packet.pts, demuxer.timeBase(packet.streamIndex)) ?? 0) }
        XCTAssertGreaterThan(newest, 43)
        server.way = .onlyEnds
        // The player reads on after a failed read, so this does too.
        var oldest = newest, last: Demuxer.ReadResult?, failures = 0
        while failures < 5 {
            let result = demuxer.readPacket()
            last = result
            if case .endOfStream = result { break }
            guard case .packet(let packet) = result else { failures += 1; continue }
            guard oldest > 40 else { break }
            if let time = FFmpeg.seconds(packet.pts, demuxer.timeBase(packet.streamIndex)) { oldest = min(oldest, time) }
        }
        XCTAssertGreaterThan(server.failed, 0)
        XCTAssertGreaterThan(oldest, 40, "went back to the beginning")
        guard case .failure = last else { return XCTFail("a lost connection, not \(String(describing: last))") }
    }

    /// The server breaks off once and is back just when FFmpeg has given up trying. What was read then is no proof of anything: only a film that reached its end has ended,
    /// and a film that did reach it is not a lost connection.
    func testAServerThatIsBackWhenTheTriesRunOut() throws {
        final class Result: @unchecked Sendable { let lock = NSLock(); var lines: [String] = []; var early: [String] = []; var lost: [String] = [] }
        for (ext, extra) in [("mp4", ["-chunk_duration", "2000000"]), ("mkv", [])] {
            let film = try Fixtures.make("r1-minute-apart.\(ext)", ["-map", "0:v", "-map", "1:a"] + E1Joined.h264 + extra, seconds: 60), size = try Data(contentsOf: film).count, result = Result()
            let places = [0.55, 0.62, 0.68, 0.74, 0.79, 0.83, 0.85, 0.88, 0.91, 0.94]
            let made = try places.map { _ in try Server(film) }
            servers += made
            DispatchQueue.concurrentPerform(iterations: places.count) { i in
                guard let demuxer = try? Demuxer(url: made[i].url), (try? demuxer.seek(to: 20)) != nil else { return }
                made[i].breakOnce(at: Int(Double(size) * places[i]), refusing: 4)
                var newest = 0.0, ending = "none", failures = 0
                while failures < 30 {
                    let read = demuxer.readPacket()
                    if case .packet(let packet) = read { newest = max(newest, FFmpeg.seconds(packet.pts, demuxer.timeBase(packet.streamIndex)) ?? 0); continue }
                    if case .endOfStream = read { ending = "end"; break }
                    failures += 1; ending = "lost"
                }
                result.lock.withLock {
                    result.lines.append("\(places[i]): \(ending) at \(newest), refused \(made[i].failed)")
                    if ending == "end", newest < 58 { result.early.append("\(places[i])") }
                    if ending == "lost", newest > 59.5 { result.lost.append("\(places[i])") }
                }
            }
            print("R1 outage \(ext): \(result.lines.sorted().joined(separator: " | "))")
            XCTAssertEqual(result.lines.count, places.count)
            XCTAssertEqual(result.early, [], "\(ext): taken for the end in the middle of the film")
            XCTAssertEqual(result.lost, [], "\(ext): the real end taken for a lost connection")
        }
    }

    /// The whole player: the server is busy for a few seconds, then the film goes on where the viewer wanted to be.
    func testTheFilmGoesOnWhereTheViewerJumpedTo() throws {
        let server = try Server(try K6.film("mp4"))
        servers.append(server)
        let model = PlayerModel(preferences: K6.preferences())
        defer { model.shutdown() }
        model.volume = 0
        model.open(server.url, playlist: Playlist.explicit([server.url]), autoplay: true)
        K6.spin(15) { model.isPlaying && model.currentTime > 0.5 }
        server.way = .busy
        model.seek(to: 40)
        K6.spin(4) { server.failed > 2 }
        XCTAssertGreaterThan(server.failed, 0)
        server.way = nil
        K6.spin(40) { model.currentTime > 41 && model.currentTime < 50 && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        XCTAssertGreaterThan(model.currentTime, 40)
        XCTAssertLessThan(model.currentTime, 50)
    }

    /// A film that really ends still ends, whatever its container puts behind the pictures.
    func testARealEndStaysTheEnd() throws {
        for ext in ["mkv", "mp4", "ts"] {
            let server = try Server(try K6.film(ext)), events = K6.Events()
            servers.append(server)
            let engine = try HybridEngine(url: server.url, options: EngineOptions())
            engines.append(engine)
            engine.volume = 0
            engine.delegate = events
            engine.load()
            K6.spin(12) { engine.diagnostics.videoFrames > 0 }
            engine.play()
            engine.seek(to: 57)
            K6.spin(15) { events.ends > 0 || !events.failures.isEmpty }
            XCTAssertEqual(events.ends, 1, ext)
            XCTAssertEqual(events.failures, [], ext)
        }
    }
}
