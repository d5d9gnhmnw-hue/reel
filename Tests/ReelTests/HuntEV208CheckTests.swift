import AppKit
import XCTest
@testable import Reel

/// After the check of lane EV208: jumps while a film is opened again after a sleep, the knob of a broadcast, and an MP4 with reconnecting switched off.
@MainActor
private func spin(_ seconds: Double, _ until: () -> Bool = { false }) { EV208.spin(seconds, until: until) }

/// As EV208Server, with a speed that can change and the lines that are open now cut off for good.
private final class CheckServer: @unchecked Sendable {
    let stub: StubServer, url: URL
    private let lock = NSLock()
    private var _rate: Double, _away = false, _silent = false, _generation = 0, silentUpTo = -1, _sent = 0
    var rate: Double { get { lock.withLock { _rate } } set { lock.withLock { _rate = newValue } } }
    var away: Bool { get { lock.withLock { _away } } set { lock.withLock { _away = newValue } } }
    /// Lines are taken and nothing is ever sent, as from a machine that was switched off.
    var silent: Bool { get { lock.withLock { _silent } } set { lock.withLock { _silent = newValue } } }
    var sent: Int { lock.withLock { _sent } }
    func hangUp() { lock.withLock { _generation += 1 } }
    func forgetOpenLines() { lock.withLock { silentUpTo = _generation; _generation += 1 } }

    init(_ film: URL, rate: Double) throws {
        _rate = rate
        stub = try StubServer()
        url = stub.base("/\(film.lastPathComponent)")
        let data = try Data(contentsOf: film), type = film.pathExtension == "mp4" ? "video/mp4" : "video/x-matroska"
        stub.route("/") { [weak self] request, line in
            guard let self else { line.close(); return }
            let (away, mine) = self.lock.withLock { (self._away, self._generation) }
            if away { line.drop(); return }
            while self.silent { usleep(20_000); if self.stub.isStoppingForEV208(line.fd) { line.close(); return } }
            let asked = request.headers["range"]?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) } ?? [0, nil]
            let from = min(asked.first.flatMap { $0 } ?? 0, data.count - 1), to = min((asked.count > 1 ? asked[1] : nil) ?? data.count - 1, data.count - 1)
            line.send("HTTP/1.1 206 Partial Content\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(to - from + 1)\r\nContent-Range: bytes \(from)-\(to)/\(data.count)\r\nConnection: close\r\n\r\n")
            guard request.method != "HEAD" else { line.close(); return }
            var at = from
            _ = fcntl(line.fd, F_SETFL, O_NONBLOCK)
            while at <= to {
                let (now, silent, rate) = self.lock.withLock { (self._generation, self._silent || self.silentUpTo >= mine, self._rate) }
                if silent { usleep(20_000); if self.stub.isStoppingForEV208(line.fd) { break }; continue }
                if now != mine { break }
                let piece = min(32 << 10, max(2048, Int(rate / 20))), end = min(to + 1, at + piece)
                let n = data[at..<end].withUnsafeBytes { Darwin.send(line.fd, $0.baseAddress!, end - at, 0) }
                if n < 0 { if errno == EAGAIN { usleep(5_000); continue }; break }
                at += n
                self.lock.withLock { self._sent += n }
                usleep(useconds_t(Double(n) / rate * 1_000_000))
            }
            line.close()
        }
    }
}

@MainActor
private func sleepAndWake(_ server: CheckServer?) {
    WorkspaceEventHub.shared.postForTesting(sleep: true)
    server?.forgetOpenLines()
    spin(0.4)
    WorkspaceEventHub.shared.postForTesting(sleep: false)
    spin(1)
}

@MainActor
final class HuntEV208CheckSleepTests: XCTestCase {
    override func setUp() async throws { PlayerModel.lineOutlivesSleep = 0 }
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false); PlayerModel.lineOutlivesSleep = 60 }

    private func standing(_ ext: String, at place: Double = 3, seconds: Double = 40, playing: Bool = false) throws -> (CheckServer, PlayerModel) {
        let server = try CheckServer(try EV208.heavy(ext, seconds: seconds), rate: 1_500_000)
        let model = EV208.model { $0.autoAdvance = false; $0.skipInterval = 5 }
        model.open(server.url)
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > place }, EV208.status(model))
        if !playing { model.pause(); spin(0.5) }
        return (server, model)
    }

    func testFiftyNineAndSixtyOneSecondsAndTwoSleeps() throws {
        PlayerModel.lineOutlivesSleep = 60
        let (server, model) = try standing("mkv")
        defer { model.shutdown(); server.stub.stop() }
        func sleep(_ seconds: Double) {
            WorkspaceEventHub.shared.postForTesting(sleep: true)
            XCTAssertNotNil(model.fellAsleepAt)
            model.fellAsleepAt = Date().addingTimeInterval(-seconds)
            WorkspaceEventHub.shared.postForTesting(sleep: false)
            spin(0.3)
        }
        sleep(59)
        XCTAssertFalse(model.networkPlayback.lineIsDoubtful)
        sleep(61)
        XCTAssertTrue(model.networkPlayback.lineIsDoubtful)
        sleep(2)
        XCTAssertTrue(model.networkPlayback.lineIsDoubtful, "a short nap after the night changes nothing")
        let first = model.engine
        model.play()
        XCTAssertFalse(model.engine === first)
        XCTAssertTrue(EV208.spin(10) { model.isPlaying })
        XCTAssertFalse(model.networkPlayback.lineIsDoubtful)
        let second = model.engine
        model.pause(); spin(0.3); model.play(); spin(0.3)
        XCTAssertTrue(model.engine === second, "once")
    }

    /// Three times the arrow key, as anybody does who looks for the place he fell asleep at.
    func testJumpsOneAfterAnother() throws {
        for ext in ["mkv", "mp4"] {
            let (server, model) = try standing(ext)
            defer { model.shutdown(); server.stub.stop() }
            sleepAndWake(server)
            let place = model.currentTime
            for _ in 0..<3 { model.skipForward(); spin(0.15) }
            spin(4)
            XCTAssertEqual(model.currentTime, place + 15, accuracy: 1, "\(ext) \(EV208.status(model))")
            XCTAssertFalse(model.isPlaying)
        }
    }

    func testPlayAndThenAJump() throws {
        for ext in ["mkv"] {
            let (server, model) = try standing(ext)
            defer { model.shutdown(); server.stub.stop() }
            sleepAndWake(server)
            let place = model.currentTime
            model.togglePlayPause(); spin(0.15)
            model.skipForward()
            spin(4)
            XCTAssertGreaterThan(model.currentTime, place + 5, "\(ext) \(EV208.status(model))")
        }
    }

    func testPauseWhileItOpensAgainHolds() throws {
        for ext in ["mp4"] {
            let (server, model) = try standing(ext)
            defer { model.shutdown(); server.stub.stop() }
            sleepAndWake(server)
            let place = model.currentTime
            model.togglePlayPause(); spin(0.1); model.togglePlayPause()
            spin(3)
            XCTAssertEqual(model.status, .ready)
            XCTAssertFalse(model.isPlaying, ext)
            XCTAssertEqual(model.currentTime, place, accuracy: 0.5, ext)
        }
    }

    func testAsleepWhilePlaying() throws {
        for ext in ["mkv", "mp4"] {
            let (server, model) = try standing(ext, playing: true)
            defer { model.shutdown(); server.stub.stop() }
            let place = model.currentTime
            sleepAndWake(server)
            let engine = model.engine
            spin(2)
            XCTAssertFalse(model.isPlaying, "\(ext): nobody pressed Play")
            XCTAssertTrue(model.engine === engine)
            model.togglePlayPause()
            var least = 99.0
            XCTAssertTrue(EV208.spin(10) { if model.isPlaying { least = min(least, model.currentTime) }; return model.isPlaying && model.currentTime > place + 2 }, EV208.status(model))
            XCTAssertEqual(least, place, accuracy: 0.5, ext)
        }
    }

    /// To the very beginning while the network is still away: that is where it goes on.
    func testToTheBeginningWithTheNetworkAway() throws {
        let (server, model) = try standing("mkv", at: 8)
        defer { model.shutdown(); server.stub.stop() }
        server.away = true
        sleepAndWake(server)
        model.seek(to: 0)
        XCTAssertTrue(EV208.spin(8) { model.hud?.text?.hasPrefix("Reconnecting") == true }, EV208.status(model))
        server.away = false
        XCTAssertTrue(EV208.spin(15) { model.status == .ready }, EV208.status(model))
        spin(0.7)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.5, EV208.status(model))
        XCTAssertFalse(model.isPlaying)
    }

    /// Pressed back to the very beginning while the film is already being opened again, and the network is still away.
    func testBackToTheBeginningWhileItOpensAgain() throws {
        let (server, model) = try standing("mkv", at: 8)
        defer { model.shutdown(); server.stub.stop() }
        server.away = true
        sleepAndWake(server)
        model.seek(to: 20)
        model.seek(to: 0)
        XCTAssertTrue(EV208.spin(8) { model.hud?.text?.hasPrefix("Reconnecting") == true }, EV208.status(model))
        server.away = false
        XCTAssertTrue(EV208.spin(15) { model.status == .ready }, EV208.status(model))
        spin(0.7)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.5, EV208.status(model))
    }

    /// A broadcast with a rewind buffer whose line outlived the sleep: the picture still follows the knob.
    func testTheKnobOfABroadcastAfterASleep() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-ev208-shift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
        defer { TimeShiftFolders.baseOverride = nil; try? FileManager.default.removeItem(at: base) }
        let file = try TimeShiftStreamTests.liveFile()
        let stub = try StubServer()
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true; b.chunk = 9400; b.pace = 9400 / file.bytesPerSecond
        stub.serve("/live.ts", data: try Data(contentsOf: file.url), b)
        let model = EV208.model()
        defer { model.shutdown(); stub.stop() }
        model.open(stub.base("/live.ts"))
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && (model.liveTimeline?.end ?? 0) > 6 }, EV208.status(model))
        sleepAndWake(nil)
        model.play()
        XCTAssertTrue(EV208.spin(10) { model.isPlaying }, EV208.status(model))
        spin(1)
        let before = model.liveSeekCount
        model.beginScrub()
        for t in [2.0, 3, 4] { model.scrub(to: t); spin(0.15) }
        model.endScrub()
        XCTAssertGreaterThan(model.liveSeekCount, before, "doubtful \(model.networkPlayback.lineIsDoubtful), \(EV208.status(model))")
    }

    /// The keys stay with the film that is opened again although another window has one too.
    func testTheKeysStayWithTheFilmThatIsOpenedAgain() throws {
        let other = EV208.model()
        other.open(try EV208.film("mkv", seconds: 30))
        spin(10) { other.isPlaying }
        other.pause(); spin(0.3)
        let (server, model) = try standing("mp4")
        defer { model.shutdown(); server.stub.stop(); other.shutdown() }
        XCTAssertTrue(NowPlayingController.shared.owner === model)
        sleepAndWake(server)
        model.seek(to: 20)
        XCTAssertTrue(NowPlayingController.shared.owner === model)
        XCTAssertTrue(EV208.spin(8) { model.status == .ready && abs(model.currentTime - 20) < 0.6 }, EV208.status(model))
        XCTAssertTrue(NowPlayingController.shared.owner === model)
    }

    /// The knob is drawn along: no picture is asked for over the doubtful line, and letting go goes there.
    func testTheKnobAfterASleep() throws {
        let (server, model) = try standing("mkv")
        defer { model.shutdown(); server.stub.stop() }
        sleepAndWake(server)
        model.beginScrub()
        for t in [5.0, 9, 14, 21] { model.scrub(to: t); spin(0.1) }
        model.endScrub()
        XCTAssertTrue(EV208.spin(8) { model.status == .ready && abs(model.currentTime - 21) < 0.6 }, EV208.status(model))
        XCTAssertFalse(model.isPlaying)
    }
}

@MainActor
final class HuntEV208CheckGoneTests: XCTestCase {
    override func tearDown() async throws { PlayerModel.silenceAtMost = 45; NetworkSettings.shared.reconnectAutomatically = true }

    private func playing(rate: Double = 700_000, seconds: Double = 40) throws -> (CheckServer, PlayerModel) {
        let server = try CheckServer(try EV208.heavy("mp4", seconds: seconds), rate: rate)
        let model = EV208.model()
        model.open(server.url)
        XCTAssertTrue(EV208.spin(20) { model.isPlaying && model.currentTime > 2 }, EV208.status(model))
        return (server, model)
    }

    /// The machine of the server is off (nothing refuses, nothing answers) and the person jumps: the tries come all the same, for the new place.
    func testAJumpWhileTheServerIsSilent() throws {
        PlayerModel.silenceAtMost = 4
        let (server, model) = try playing()
        defer { server.silent = false; model.shutdown(); server.stub.stop() }
        server.silent = true
        XCTAssertTrue(EV208.spin(30) { model.hud?.text?.hasPrefix("Waiting") == true }, EV208.status(model))
        model.seek(to: 30)
        XCTAssertTrue(EV208.spin(40) { model.hud?.text?.hasPrefix("Reconnecting") == true }, EV208.status(model))
        XCTAssertEqual(model.networkPlayback.resumeAt ?? -1, 30, accuracy: 0.6)
    }

    /// Reconnecting is switched off in the settings: then the film ends on its card, as one of the other engine does.
    func testWithReconnectingSwitchedOff() throws {
        PlayerModel.silenceAtMost = 6
        NetworkSettings.shared.reconnectAutomatically = false
        let (server, model) = try playing()
        defer { model.shutdown(); server.stub.stop() }
        server.away = true; server.hangUp()
        let card = EV208.spin(40) { if case .failed = model.status { return true }; return false }
        XCTAssertTrue(card, EV208.status(model))
    }
}
