import AppKit
import XCTest
@testable import Reel

/// Lane PX-SEAM, cures of its check: how the source of a title ends it, and where a list stands when its server is away.
@MainActor
final class PlexSeamStopTests: XCTestCase {
    private var px: PXSeam!

    override func setUp() { px = PXSeam() }
    override func tearDown() {
        NetworkSettings.shared.reconnectAutomatically = true
        px.end()
        px = nil
    }

    private static let order = "The owner of the server ended this session."
    private func prepares() -> Int { px.source.calls.filter { $0.hasPrefix("prepare") }.count }
    private func breaks() -> [Double] { px.source.events.compactMap { if case .failed(let place) = $0 { place } else { nil } } }

    // MARK: The source ends a title

    /// In both engines: the engine is ended once, the server is asked for nothing more, the text is on the card, and the place is neither lost to the source nor to Try Again.
    func testItsSourceEndsATitleThatPlays() throws {
        for file in ["chapters-titled.mkv", "chapters-titled.mp4"] {
            let server = try px.offer(PXSeam.film, file: file, place: 12, StubServer.FileBehavior(chunk: 16_384, pace: 0.05))
            if file.hasSuffix("mp4") { try px.serveExactly(file, on: server) }
            var ended = 0
            EngineCensus.watch = { _, end in if end { ended += 1 } }
            defer { EngineCensus.watch = nil }
            let model = px.player(.automatic)
            XCTAssertTrue(px.play(in: model))
            XCTAssertEqual(model.engineKind, file.hasSuffix("mp4") ? .native : .extended)
            K6.spin(0.5)
            let place = model.currentTime
            model.endBySource(Self.order)
            XCTAssertNil(model.engine)
            XCTAssertFalse(model.isPlaying)
            XCTAssertEqual(ended, 1)
            XCTAssertEqual(PXSeam.failure(model), Self.order)
            let card = try XCTUnwrap(model.sourceCard(for: Self.order))
            XCTAssertEqual(card.text, Self.order, "the words of the server are not on the card")
            XCTAssertTrue(card.heading.contains(PXSeam.title))
            XCTAssertEqual(try XCTUnwrap(breaks().last), place, accuracy: 0.5)
            guard case .place? = px.source.events.dropLast().last else { return XCTFail("the place to save is not told: \(px.source.events)") }
            K6.spin(0.5)   // (what was on its way)
            let asked = server.requests.count, prepared = prepares()
            K6.spin(2.5)
            XCTAssertEqual(server.requests.count, asked, "\(file): the server is asked for more")
            XCTAssertEqual(prepares(), prepared)
            XCTAssertTrue(px.source.failures.isEmpty, "nobody asks the source what its own order means")
            XCTAssertEqual(PXSeam.failure(model), Self.order)
            // Try Again goes on from there, as after a break.
            XCTAssertTrue(model.retryFailedOpen())
            K6.spin(15) { model.isPlaying && model.currentTime > place + 0.1 }
            XCTAssertTrue(model.isPlaying, "\(model.status)")
            XCTAssertEqual(model.currentTime, place, accuracy: 2)
            XCTAssertEqual(px.source.calls.last { $0.hasPrefix("prepare") }, "prepare again")
            model.endBySource(Self.order)
            model.close()
            guard case .closed(let kept?)? = px.source.events.last else { return XCTFail("the place is lost: \(px.source.events)") }
            XCTAssertGreaterThan(kept, 12)
            XCTAssertEqual(ended, 2)
        }
    }

    /// Before there is an engine: what is still being asked for opens nothing afterwards.
    func testItsSourceEndsATitleThatIsOpening() throws {
        let server = try px.offer(place: 21)
        px.source.takesTime(1)
        let model = px.player()
        model.open(PXSeam.film)
        K6.spin(0.3)
        model.endBySource(Self.order)
        K6.spin(1.5)
        XCTAssertEqual(PXSeam.failure(model), Self.order)
        XCTAssertNil(model.engine)
        XCTAssertEqual(server.requests.count, 0)
        XCTAssertEqual(breaks(), [], "it never got going")
        px.source.takesTime(0)
        XCTAssertTrue(model.retryFailedOpen())
        K6.spin(15) { model.isPlaying }
        XCTAssertGreaterThan(model.currentTime, 20.5, "it does not start where its source says")
    }

    /// While Reel waits for the server to come back: the tries end, and the place from before the break stays.
    func testItsSourceEndsATitleThatReconnects() throws {
        try px.offer(place: 12)
        px.source.answer { _ in .tryAgain }
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        px.source.refuse(with: PlexError.unreachable(server: "Den Server"))
        model.engine(try XCTUnwrap(model.engine), didFail: FFmpegError(-5, "the connection broke"))
        K6.spin(8) { self.prepares() == 3 && model.networkPlayback.isAwaitingRetry }   // the first open, and two tries
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry, "\(model.status)")
        XCTAssertNotNil(model.hud)
        model.endBySource(Self.order)
        XCTAssertNil(model.hud, "it still says that it reconnects")
        let prepared = prepares()
        K6.spin(5)   // (the next try would have come after four seconds)
        XCTAssertEqual(prepares(), prepared)
        XCTAssertEqual(PXSeam.failure(model), Self.order)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(breaks().last), 12)
        px.source.refuse(with: nil)
        XCTAssertTrue(model.retryFailedOpen())
        K6.spin(15) { model.isPlaying }
        XCTAssertGreaterThanOrEqual(model.currentTime, 12)
        XCTAssertLessThan(model.currentTime, 15)
    }

    /// Seen to its end and still in the window: Try Again is not for its last tenth of a second.
    func testItsSourceEndsATitleThatIsOver() throws {
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        model.seek(to: 38.5)
        K6.spin(8) { px.source.events.contains(.ended) }
        XCTAssertTrue(px.source.events.contains(.ended))
        model.endBySource(Self.order)
        XCTAssertEqual(breaks(), [], "it did not break off")
        XCTAssertTrue(model.retryFailedOpen())
        K6.spin(15) { model.isPlaying }
        XCTAssertLessThan(model.currentTime, 5)
    }

    /// Translating a subtitle track reads the whole film a second time, beside the player.
    func testWhatReadsTheFilmBesideThePlayerEndsToo() throws {
        let server = try px.server(), film = try Data(contentsOf: PXSeam.fixture("subs-movtext.mp4")), slow = StubServer.Box(false), reading = StubServer.Box(0), lock = NSLock()
        server.route("/library") { [server] request, conn in
            let from = request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0
            guard slow.value else { server.respond(conn, status: "206 Partial Content", type: "video/mp4", body: film[from...], extra: "Accept-Ranges: bytes\r\nContent-Range: bytes \(from)-\(film.count - 1)/\(film.count)\r\n"); return }
            lock.withLock { reading.value += 1 }
            conn.send("HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\nContent-Length: \(film.count - from)\r\nContent-Range: bytes \(from)-\(film.count - 1)/\(film.count)\r\nConnection: close\r\n\r\n")
            var at = from
            while at < film.count, conn.send(film[at..<min(film.count, at + 1_024)]) { at += 1_024; Thread.sleep(forTimeInterval: 0.05) }
            conn.close()
            lock.withLock { reading.value -= 1 }
        }
        px.source.offer(PXSeam.film, .init(media: OpenableMedia(url: PXSeam.address(on: server)), name: PXSeam.title))
        let model = px.player()
        model.subtitleTranslator = StubTranslator()
        model.open(PXSeam.film, autoplay: false)
        K6.spin(15) { model.status == .ready && !model.embeddedSubtitleTracks.isEmpty }
        model.selectSubtitleTrack(try XCTUnwrap(model.embeddedSubtitleTracks.first).id)
        slow.value = true
        model.translateSubtitles(from: "de", to: "en")
        K6.spin(5) { reading.value > 0 }
        XCTAssertEqual(reading.value, 1, "this test shows nothing: \(model.hud?.text ?? "-")")
        model.endBySource(Self.order)
        XCTAssertFalse(model.translated.isRunning)
        K6.spin(3) { reading.value == 0 }
        XCTAssertEqual(reading.value, 0, "the film is still being read from the server")
    }

    /// The text of a server goes on the card as plain text; none at all has Reel's own words.
    func testTheTextOfAServerIsMadePlain() throws {
        try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model))
        model.endBySource("Enough\u{202E}\nfor today. X-Plex-Token=\(PXSeam.token) " + String(repeating: "x", count: 900))
        let shown = try XCTUnwrap(PXSeam.failure(model))
        XCTAssertTrue(shown.hasPrefix("Enough for today."), shown)
        XCTAssertFalse(shown.contains(PXSeam.token))
        XCTAssertLessThanOrEqual(shown.count, 300)
        model.endBySource(" \n ")
        XCTAssertEqual(PXSeam.failure(model), "The server ended this playback.")
    }

    /// For a file and a web address there is no source, so there is nobody who could.
    func testAFileAndAWebAddressAreNotEndedByASource() throws {
        let server = try px.server()
        server.serve("/evening.mkv", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), StubServer.FileBehavior(contentType: "video/x-matroska", chunk: 65_536))
        for url in [try PXSeam.fixture("chapters-titled.mkv"), server.base("/evening.mkv")] {
            let model = px.player()
            XCTAssertTrue(px.play(url, in: model))
            model.endBySource(Self.order)
            XCTAssertEqual(model.status, .ready)
            XCTAssertTrue(model.isPlaying)
        }
    }

    // MARK: The words of the source

    /// "Den Server does not answer." is for people. The ordinary wording made "Reel could not open this file." of it.
    func testWhatTheSourceSaysIsOnTheCardAlsoWithoutACardOfItsOwn() throws {
        try px.offer()
        let model = px.player()
        for error in [PlexError.unreachable(server: "Den Server"), .gone, .refused(code: 4_000, serverSays: "This film is not for you."), .certificateRefused] {
            px.source.refuse(with: error)
            XCTAssertFalse(px.play(in: model))
            XCTAssertEqual(PXSeam.failure(model), error.sentence)
            XCTAssertEqual(model.sourceCard(for: error.sentence)?.text, error.sentence)
        }
    }

    // MARK: A list (row 7)

    private func title(_ number: Int) -> URL { PlexItemAddress(server: PlexServerKey(machineIdentifier: "an invented server"), item: PlexItemID("\(8_000 + number)")!, part: 0).url }

    /// The first of `count` plays from a server that is there; the others are on one that is gone.
    private func evening(_ count: Int = 8) throws -> (model: PlayerModel, titles: [URL]) {
        try px.offer(title(0), name: "Part 1")
        let gone = try px.server(), dead = PXSeam.address(on: gone), all = (0..<count).map(title)
        gone.stop()
        for (number, item) in all.enumerated().dropFirst() { px.source.offer(item, .init(media: OpenableMedia(url: dead), name: "Part \(number + 1)")) }
        let model = px.player(.automatic)
        model.open(all[0], playlist: Playlist.explicit(all))
        K6.spin(15) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        return (model, all)
    }

    /// As for web addresses (`testAListOfWebAddressesStaysToo`): the list stays at the entry it came to, also after its tries.
    func testAListStaysWhereItIsWhileTheServerIsAway() throws {
        enum Way { case refusedConnection, prepareSaysSo, byItself }
        for way in [Way.refusedConnection, .prepareSaysSo, .byItself] {
            let (model, all) = try evening()
            if way != .refusedConnection { px.source.refuse(with: PlexError.unreachable(server: "Den Server")) }
            let before = prepares()
            if way == .byItself { model.seek(to: 38.5) } else { model.openNext() }
            K6.spin(12) { self.prepares() >= before + 3 && model.networkPlayback.isAwaitingRetry || model.url == all.last }
            XCTAssertEqual(model.url, all[1], "\(way): the list ran on to entry \(all.firstIndex(of: model.url ?? all[0]) ?? -1)")
            XCTAssertTrue(model.hud?.text?.hasPrefix("Reconnecting") == true, "\(way): \(model.hud?.text ?? "-")")
            // The server is back: this entry plays.
            px.source.refuse(with: nil)
            try px.offer(all[1], name: "Part 2")
            K6.spin(15) { model.isPlaying }
            XCTAssertTrue(model.isPlaying && model.url == all[1], "\(way): \(model.status)")
            model.close()
        }
    }

    /// The tries come to an end, and the list still stays: the card, with the words of the source.
    func testAListStaysWithACardWhenTheTriesAreOver() throws {
        for error in [PlexError.unreachable(server: "Den Server"), .ended(serverSays: "The owner needs the whole line tonight. " + String(repeating: "Another evening, then. ", count: 5))] {
            let (model, all) = try evening()
            px.source.refuse(with: error)
            model.openNext()
            K6.spin(4) { model.networkPlayback.isAwaitingRetry }
            XCTAssertEqual(model.networkPlayback.attempts, 1)
            model.networkPlayback.attempts = 5   // (as if the other four, half a minute of them, had failed too)
            K6.spin(6) { PXSeam.failure(model) != nil || model.url != all[1] }
            XCTAssertEqual(model.url, all[1])
            let why = try XCTUnwrap(PXSeam.failure(model))
            XCTAssertTrue(why.hasPrefix("The server did not answer, and 5 more tries did not work. " + error.sentence.prefix(40)), why)
            XCTAssertEqual(model.sourceCard(for: why)?.text, error.sentence)
            XCTAssertFalse(model.networkPlayback.isAwaitingRetry)
            model.close()
            px.source.refuse(with: nil)
        }
    }

    /// "Reconnect automatically" switched off: the card at once, and still no running on. What the source answers makes no difference.
    func testAListStaysWithACardWhenTryingAgainIsSwitchedOff() throws {
        NetworkSettings.shared.reconnectAutomatically = false
        for answer in [SourceAnswer.tryAgain, .ordinary] {
            px.source.answer { _ in answer }
            let (model, all) = try evening()
            px.source.refuse(with: PlexError.unreachable(server: "Den Server"))
            let before = prepares()
            model.openNext()
            K6.spin(4) { PXSeam.failure(model) != nil && model.url == all.last }
            XCTAssertEqual(model.url, all[1], "\(answer)")
            XCTAssertEqual(PXSeam.failure(model), "Den Server does not answer. It may be asleep.")
            XCTAssertEqual(prepares(), before + 1)
            model.close()
            px.source.refuse(with: nil)
        }
    }

    func testAListOfWebAddressesStaysToo() throws {
        let server = try px.server(), gone = try px.server()
        server.serve("/a.mkv", data: try Data(contentsOf: PXSeam.fixture("chapters-titled.mkv")), StubServer.FileBehavior(contentType: "video/x-matroska", chunk: 65_536))
        let all = [server.base("/a.mkv")] + (1..<8).map { gone.base("/b\($0).mkv") }
        gone.stop()
        let model = px.player(.automatic)
        model.open(all[0], playlist: Playlist.explicit(all))
        K6.spin(15) { model.isPlaying }
        model.openNext()
        K6.spin(4) { model.url == all.last }
        XCTAssertEqual(model.url, all[1])
    }

    /// The server is there and speaks of one title: the list goes on, past as many as it takes.
    func testTitlesThatAreNotThereAreSkipped() throws {
        let all = (0..<5).map(title)
        try px.offer(all[0], name: "Part 1")
        try px.offer(all[4], name: "Part 5")   // (the server knows nothing of the three in between)
        let model = px.player()
        model.open(all[0], playlist: Playlist.explicit(all))
        K6.spin(15) { model.isPlaying }
        model.openNext()
        K6.spin(15) { model.isPlaying && model.url == all[4] }
        XCTAssertTrue(model.isPlaying && model.url == all[4], "\(model.status)")
    }

    /// A refusal can be meant for one title or for all of them (no pass for watching away from home): one is skipped, the second in a row is not.
    func testOneRefusalIsSkippedAndTheSecondInARowIsNot() throws {
        let all = (0..<8).map(title), no = PlexError.refused(code: 4_000, serverSays: "Watching away from home needs a pass.")
        for item in all { try px.offer(item, name: "Part") }
        let model = px.player()
        model.open(all[0], playlist: Playlist.explicit(all))
        K6.spin(15) { model.isPlaying }
        px.source.refuse(with: no)
        px.source.whilePreparing { [source = px.source] _, _ in source.refuse(with: nil) }   // only this once
        model.openNext()
        K6.spin(15) { model.isPlaying && model.url == all[2] }
        XCTAssertTrue(model.isPlaying && model.url == all[2], "\(model.status)")
        px.source.whilePreparing(nil)
        px.source.refuse(with: no)
        model.openNext()
        K6.spin(4) { model.url == all.last }
        XCTAssertEqual(model.url, all[4])
        XCTAssertEqual(PXSeam.failure(model), "Watching away from home needs a pass.")
    }
}

/// From the launch on (ReelApp), and in the player's windows. The only class of these that opens windows.
@MainActor
final class PlexSeamLaunchTests: XCTestCase {
    private var px: PXSeam!

    override func setUp() { px = PXSeam() }
    override func tearDown() {
        PlexHouse.shared.windows.forEach { $0.close() }
        WindowManager.shared.controllers.forEach { $0.window?.close() }
        px.end()
        px = nil
        PlexFeature.forced = nil
    }

    /// The launch itself cannot run in a test: its lines are read. After the debug commands (they never get there), before Reel asks for an empty window.
    func testTheFeatureIsToldOfTheLaunchBeforeTheEmptyWindow() throws {
        let app = try String(contentsOf: HDRWholeInterfaceTests.sources.appendingPathComponent("ReelApp.swift"), encoding: .utf8)
        let launch = try XCTUnwrap(app.range(of: "func applicationDidFinishLaunching")).upperBound
        func place(_ line: String) throws -> String.Index { try XCTUnwrap(app.range(of: line, range: launch..<app.endIndex), line).lowerBound }
        let told = try place("\n        if PlexFeature.isShown { PlexHouse.shared.launched() }\n")
        XCTAssertLessThan(try place("if DebugCommands.runIfRequested() { return }"), told)
        XCTAssertLessThan(told, try place("openEmptyWindowIfNeeded()"))
    }

    func testNoEmptyPlayerWindowBesideAWindowOfTheFeature() {
        let manager = WindowManager.shared
        XCTAssertTrue(manager.controllers.isEmpty)
        PlexFeature.forced = true
        PlexHouse.shared.launched()
        PlexHouse.shared.show()
        XCTAssertTrue(PlexHouse.shared.hasWindow)
        manager.openEmptyWindowIfNeeded()
        XCTAssertTrue(manager.controllers.isEmpty, "an empty window beside the one that came back")
        PlexHouse.shared.windows.forEach { $0.close() }
        XCTAssertFalse(PlexHouse.shared.hasWindow)
        manager.openEmptyWindowIfNeeded()
        XCTAssertEqual(manager.controllers.count, 1)
    }

    /// Signing out while a film plays: it ends, and its window says why. A file in another window plays on.
    func testForgettingTheSignInEndsWhatPlaysFromTheServer() throws {
        try px.offer(file: "chapters-titled.mp4", needsExtendedEngine: true)
        let title = WindowManager.shared.newWindow().model, file = WindowManager.shared.newWindow().model
        for model in [title, file] { model.volume = 0 }
        XCTAssertTrue(px.play(in: title))
        XCTAssertTrue(px.play(try PXSeam.fixture("chapters-titled.mp4"), in: file))
        PlexHouse.shared.forget()
        XCTAssertEqual(PXSeam.failure(title), PlexError.notSignedIn.sentence)
        XCTAssertNil(title.engine)
        XCTAssertEqual(file.status, .ready)
        XCTAssertNotNil(file.engine)
    }
}
