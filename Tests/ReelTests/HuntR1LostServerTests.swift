import XCTest
@testable import Reel

/// A server that fails while the viewer jumps: that is a lost connection and never the end of the film (which would erase the place and open the next file).
@MainActor
final class HuntR1LostServerTests: XCTestCase {
    enum Way: String { case hangsUp, closes, busy = "503 Service Unavailable", gone = "404 Not Found" }

    /// Serves a film with ranges until it is told to fail.
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _way: Way?
        private var _failed = 0
        let stub: StubServer
        let url: URL
        var way: Way? { get { lock.withLock { _way } } set { lock.withLock { _way = newValue } } }
        /// Requests that got no film.
        var failed: Int { lock.withLock { _failed } }

        init(_ film: URL) throws {
            stub = try StubServer()
            url = stub.base("/\(film.lastPathComponent)")
            let data = try Data(contentsOf: film)
            stub.route("/") { [weak self] request, connection in
                guard let self else { connection.close(); return }
                if let way = self.way {
                    self.lock.withLock { self._failed += 1 }
                    switch way {
                    case .hangsUp: connection.drop()
                    case .closes: connection.close()
                    case .busy, .gone: connection.send("HTTP/1.1 \(way.rawValue)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); connection.close()
                    }
                    return
                }
                let from = min(request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0, data.count - 1)
                connection.send("HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\n"
                                + "Content-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n")
                // Slowly enough that the film is not in the buffers when the viewer jumps.
                for at in stride(from: from, to: data.count, by: 32 << 10) {
                    guard self.way == nil, connection.send(data[at..<min(data.count, at + 32 << 10)]) else { break }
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
