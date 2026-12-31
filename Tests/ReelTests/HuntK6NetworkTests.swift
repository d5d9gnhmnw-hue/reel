import XCTest
@testable import Reel

/// A server on 127.0.0.1 that answers a film late, or stops answering.
final class K6Server: @unchecked Sendable {
    enum Answer { case late(TimeInterval), silent, hangsUp }
    private let lock = NSLock()
    private var answer: Answer
    private let server: StubServer
    private var _requests = 0
    let url: URL
    var requests: Int { lock.withLock { _requests } }

    init(_ film: URL, answer: Answer = .late(0)) throws {
        self.answer = answer
        server = try StubServer()
        url = server.base("/\(film.lastPathComponent)")
        let data = try Data(contentsOf: film)
        server.route("/") { [weak self] request, connection in
            guard let self else { connection.close(); return }
            let answer = self.lock.withLock { self._requests += 1; return self.answer }
            switch answer {
            case .hangsUp: connection.drop(); return
            case .silent:
                // Until the player gives up and closes its end, twelve seconds at most.
                var byte: UInt8 = 0
                var wait = timeval(tv_sec: 12, tv_usec: 0)
                setsockopt(connection.fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
                _ = recv(connection.fd, &byte, 1, 0)
                connection.close()
                return
            case .late(let seconds): if seconds > 0 { Thread.sleep(forTimeInterval: seconds) }
            }
            let from = min(request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0, data.count - 1)
            connection.send("HTTP/1.1 206 Partial Content\r\nContent-Type: video/x-matroska\r\nAccept-Ranges: bytes\r\nContent-Length: \(data.count - from)\r\n"
                            + "Content-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\nConnection: close\r\n\r\n")
            for at in stride(from: from, to: data.count, by: 32 << 10) {
                // Hanging up ends what is still being sent too: over that connection FFmpeg 9.0.3 plays on to the end, and nothing would have failed.
                if case .hangsUp = self.lock.withLock({ self.answer }) { connection.drop(); return }
                guard connection.send(data[at..<min(data.count, at + 32 << 10)]) else { break }
            }
            connection.close()
        }
    }
    func answers(_ new: Answer) { lock.withLock { answer = new } }
    func stop() { server.stop() }
}

/// Jumps in films and live streams that come over the network.
@MainActor
final class HuntK6NetworkTests: XCTestCase {
    private var server: K6Server?
    private var live: StubServer?
    private var engine: HybridEngine?
    private let events = K6.Events()

    override func tearDown() {
        engine?.shutdown(); engine = nil
        server?.stop(); server = nil
        live?.stop(); live = nil
        HybridEngine.mainPatience = 0.025
        Demuxer.beforeSeek = nil
    }

    private func loaded(_ answer: K6Server.Answer, _ ext: String = "mkv") throws -> (HybridEngine, K6Server) {
        engine?.shutdown(); server?.stop()
        let s = try K6Server(try K6.film(ext), answer: answer)
        server = s
        let e = try HybridEngine(url: s.url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.delegate = events
        e.load()
        K6.spin(12) { e.diagnostics.videoFrames > 0 }
        XCTAssertGreaterThan(e.diagnostics.videoFrames, 0)
        e.play()
        K6.spin(8) { e.currentTime > 0.5 }
        return (e, s)
    }

    /// Forty percent of a second for every answer, as a server far away: jumps, a track change, and jumps in quick succession, without a hitch of the window.
    func testTheWindowGoesOnWithASlowServer() throws {
        for ext in ["mkv", "ts"] {
            let (e, _) = try loaded(.late(0.4), ext)
            var worst = 0.0
            for target in [40.25, 5.15, 50.65, 12.05] {
                let pulse = K6.Pulse()
                e.seek(to: target)
                XCTAssertEqual(e.currentTime, target, accuracy: 0.001)
                K6.spin(12) { e.firstFrameSpan.map { $0.start <= target + 0.001 && $0.end > target } ?? false }
                K6.spin(5) { e.currentTime > target + 0.2 }
                worst = max(worst, pulse.stop())
                let span = try XCTUnwrap(e.firstFrameSpan, "\(ext) \(target)")
                XCTAssertLessThanOrEqual(span.start, target + 0.001, ext)
                XCTAssertGreaterThan(span.end, target, ext)
                XCTAssertGreaterThan(e.currentTime, target + 0.1, ext)
            }
            let pulse = K6.Pulse()
            e.selectAudioTrack(e.audioTracks[1].id)
            for target in stride(from: 10.0, through: 30, by: 2) { e.seek(to: target); K6.spin(0.08) }
            K6.spin(12) { e.firstFrameSpan.map { $0.start <= 30.001 && $0.end > 30 } ?? false }
            worst = max(worst, pulse.stop())
            XCTAssertEqual(e.firstFrameSpan?.start ?? 0, 30, accuracy: 0.05, ext)
            XCTAssertLessThan(worst, K6.held, "\(ext): the main thread waited for the server")
            XCTAssertEqual(events.failures, [], ext)
        }
    }

    /// The server goes silent, the viewer jumps, then closes the window: both at once, and the connection is let go.
    func testClosingDuringASeekOnASilentServer() throws {
        let (first, server) = try loaded(.late(0))
        var e: HybridEngine? = first
        engine = nil
        weak let demuxer = first.demuxer
        server.answers(.silent)
        let asked = server.requests
        let pulse = K6.Pulse()
        e?.seek(to: 50)
        K6.spin(1.5) { server.requests > asked && pulse.longest > 5 }
        XCTAssertGreaterThan(server.requests, asked, "the jump needs an answer of the server")
        XCTAssertLessThan(pulse.stop(), K6.held, "the main thread waited for the server")
        XCTAssertTrue(e?.isPlaying ?? false)
        XCTAssertEqual(e?.currentTime ?? 0, 50, accuracy: 0.001)
        let closing = Date()
        e?.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(closing), 0.9)
        e = nil
        K6.spin(2) { demuxer == nil }
    }

    /// A jump back while the server is silent: the window says what it waits for, although the place before it had plenty read ahead.
    func testAJumpBackOnASilentServerSaysWhatItWaitsFor() throws {
        let s = try K6Server(try K6.film(), answer: .late(0))
        server = s
        let model = PlayerModel(preferences: K6.preferences())
        defer { model.shutdown() }
        model.volume = 0
        model.open(s.url, playlist: Playlist.explicit([s.url]), autoplay: true)
        K6.spin(15) { model.isPlaying && model.currentTime > 0.5 }
        model.seek(to: 40)
        K6.spin(8) { model.currentTime > 40.5 }
        s.answers(.silent)
        let pulse = K6.Pulse()
        // Back to a place that was never read (the start and what was read ahead of it are in memory, and so is what came after 40).
        model.seek(to: 25)
        K6.spin(7) { model.hud?.text == "Waiting for the stream…" }
        XCTAssertEqual(model.hud?.text, "Waiting for the stream…")
        XCTAssertEqual(model.currentTime, 25, accuracy: 0.01)
        XCTAssertTrue(model.isPlaying)
        XCTAssertLessThan(pulse.stop(), K6.held)
    }

    /// A server that hangs up on the jump: the same message as ever, and the window is there all the while.
    func testAFailedSeekGivesTheSameMessage() throws {
        let (e, server) = try loaded(.late(0))
        server.answers(.hangsUp)
        let pulse = K6.Pulse()
        e.seek(to: 50)
        // Usually 13 s. When the open connection goes silent too, FFmpeg waits for it twice (20 s each) between its tries: 55 s, and never longer (it was without an end).
        K6.spin(75) { !events.failures.isEmpty || events.ends > 0 }
        let longest = pulse.stop()
        print("K6 failed seek: \(events.failures) ends \(events.ends) longest \(longest)")
        XCTAssertEqual(events.failures, [ResilienceWording.driveGone])
        XCTAssertLessThan(longest, K6.held)
    }

    /// Jumps while the first jump still reads the index of a Matroska film do not cost the index: later jumps stay exact and short.
    func testTheIndexOfAFilmSurvivesJumpsInQuickSuccession() throws {
        let s = try K6Server(try K6.film(), answer: .late(0.25))
        server = s
        let e = try HybridEngine(url: s.url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.delegate = events
        e.load()
        // The first jumps come while the opening's own is still on its way, with changes that start the run again in between.
        for i in 0..<12 {
            e.seek(to: Double(5 + i * 4))
            if i % 3 == 2 { e.audioDelay = Double(i) * 0.01 }
            K6.spin(0.15)
        }
        e.seek(to: 55)
        K6.spin(12) { e.firstFrameSpan.map { $0.start <= 55.001 && $0.end > 55 } ?? false }
        XCTAssertEqual(e.firstFrameSpan?.start ?? 0, 55, accuracy: 0.05)
        for target in [8.0, 47] {
            let asked = s.requests
            e.seek(to: target)
            K6.spin(12) { e.firstFrameSpan.map { $0.start <= target + 0.001 && $0.end > target } ?? false }
            XCTAssertEqual(e.firstFrameSpan?.start ?? 0, target, accuracy: 0.05)
            XCTAssertLessThanOrEqual(s.requests - asked, 3, "the film is read through to find the place")
        }
    }

    /// A live stream with its rewind buffer, every run ending on the side: back, forward and "Go to Live" land where they did.
    func testRewindAndGoToLiveWhenRunsEndLate() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-k6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = folder
        defer { TimeShiftFolders.baseOverride = nil; try? FileManager.default.removeItem(at: folder) }
        let file = try TimeShiftStreamTests.liveFile()
        let stub = try StubServer()
        live = stub
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true; b.chunk = 9400; b.pace = 9400 / (file.bytesPerSecond * 3)
        stub.serve("/live.ts", data: try Data(contentsOf: file.url), b)
        HybridEngine.mainPatience = 0
        let demuxer = try Demuxer(url: stub.base("/live.ts"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30))
        let e = HybridEngine(demuxer: demuxer, options: EngineOptions())
        engine = e
        e.volume = 0
        e.delegate = events
        e.load()
        e.play()
        K6.spin(15) { (e.liveTimeline?.end ?? 0) > 14 && e.currentTime > 1 }
        let pulse = K6.Pulse()
        for target in [10.2, 4.6] {
            e.seek(to: target)
            XCTAssertEqual(e.currentTime, target, accuracy: 0.001)
            K6.spin(6) { e.firstFrameSpan.map { $0.start <= target + 0.001 && $0.end > target } ?? false }
            XCTAssertEqual(e.firstFrameSpan?.start ?? 0, target, accuracy: 0.05)
            K6.spin(4) { e.currentTime > target + 0.3 }
            XCTAssertLessThan(e.currentTime, target + 4)
        }
        e.pause()
        e.goToLiveEdge()
        let edge = e.liveTimeline?.end ?? 0
        K6.spin(6) { e.isPlaying && (e.firstFrameSpan?.start ?? 0) > edge - 4 }
        XCTAssertGreaterThan(e.firstFrameSpan?.start ?? 0, edge - 4)
        XCTAssertTrue(e.isPlaying)
        XCTAssertLessThan(pulse.stop(), K6.held)
        XCTAssertEqual(events.failures, [])
    }
}
