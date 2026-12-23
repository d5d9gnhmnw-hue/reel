import XCTest
@testable import Reel

/// Round 42 (H8): the player window against a stub server: reconnect messages, logins, secrets kept out of what is stored.
@MainActor
final class NetworkPlaybackTests: XCTestCase {
    private var server: StubServer!
    private var mp3: Data!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        mp3 = try Data(contentsOf: Fixtures.make("net-tone.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "64k"], seconds: 20))
        server = try StubServer()
        CredentialVault.shared.forgetAllInMemory()
    }

    override func tearDown() {
        server?.stop()
        NetworkLoginSheet.testAnswer = nil
    }

    private func makePrefs() -> Preferences { Preferences(defaults: MemoryDefaults()) }

    private func wait(_ timeout: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(40)) }
    }

    func testALiveStationThatHangsUpAndStaysDownIsRetriedWithAMessageThenPlaysAgain() async throws {
        server.serveICY("/station", data: mp3, metaint: 4096, titles: ["Artist - One", "Artist - Two"], pace: 0.03, endFirstConnectionAfter: 1.5, refuseAfterFirstFor: 2.5)
        let model = PlayerModel(preferences: makePrefs())
        model.volume = 0
        model.open(server.base("/station"), autoplay: true)
        await wait { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.engineKind, .extended, "a live station is played by the engine that reconnects and reads titles")
        var sawMessage = false
        var attempts = 0
        // The drop is either resumed inside the read (FFmpeg's own reconnect, announced as "Connection dropped and resumed")
        // or, when the read gives up, retried by the player ("Reconnecting…"). Either way the owner is told.
        await wait(40) {
            if let text = model.hud?.text, text.hasPrefix("Reconnecting…") || text.hasPrefix("Connection dropped") { sawMessage = true }
            attempts = max(attempts, model.networkPlayback.attempts)
            let reconnects = model.networkSession?.snapshot().reconnects ?? 0
            return sawMessage && model.status == .ready && (attempts >= 1 || reconnects >= 1)
        }
        XCTAssertTrue(sawMessage, "the middle of the picture says what happened")
        XCTAssertEqual(model.status, .ready, "playing again after the station came back")
        XCTAssertNotNil(model.networkSession)
        XCTAssertEqual(model.title.hasPrefix("Artist - "), true, "the song is the window title: \(model.title)")
        model.shutdown()
    }

    func testRetriesAreBoundedAndEndInAPlainMessage() async throws {
        server.route("/down") { _, conn in
            conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
        }
        // Opening a dead station fails at once (nothing was playing); only a stream that dropped is retried.
        let model = PlayerModel(preferences: makePrefs())
        model.open(server.base("/down"), autoplay: true)
        await wait(15) { if case .failed = model.status { return true }; return false }
        guard case .failed(let message) = model.status else { return XCTFail("expected a failure card, got \(model.status)") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(model.networkPlayback.attempts, 0)
        XCTAssertEqual(ReconnectPolicy.standard.maxAttempts, 5)
    }

    func testALoginIsAskedForThenTheStreamPlays() async throws {
        server.protect("/private.mp3", user: "reel", password: "pw", digest: false) { _, conn in self.server.respond(conn, type: "audio/mpeg", body: self.mp3) }
        var asked: [(String, Bool)] = []
        NetworkLoginSheet.testAnswer = { host, wrong in
            asked.append((host, wrong))
            return (NetworkSource.Credentials(user: "reel", password: "pw"), false)
        }
        let model = PlayerModel(preferences: makePrefs())
        model.volume = 0
        model.open(server.base("/private.mp3"), autoplay: false)
        await wait(15) { model.status == .ready }
        XCTAssertEqual(model.status, .ready, "signed in with the answer from the sheet")
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.0, "127.0.0.1")
        XCTAssertEqual(asked.first?.1, false)
        XCTAssertEqual(model.url?.absoluteString, server.base("/private.mp3").absoluteString, "the address never holds the login")
        model.shutdown()
    }

    func testRefusedLoginEndsInAPlainMessageAndThe404IsNotRetried() async throws {
        server.protect("/private.mp3", user: "reel", password: "pw", digest: false) { _, conn in self.server.respond(conn, type: "audio/mpeg", body: self.mp3) }
        NetworkLoginSheet.testAnswer = { _, _ in nil }   // the owner cancels
        let model = PlayerModel(preferences: makePrefs())
        model.open(server.base("/private.mp3"), autoplay: false)
        await wait(10) { if case .failed = model.status { return true }; return false }
        XCTAssertEqual(model.status, .failed("The server wants a user name and password"))
        let before = server.requests.count
        model.open(server.base("/missing.mp3"), autoplay: false)
        await wait(10) { if case .failed = model.status { return true }; return false }
        XCTAssertEqual(model.status, .failed("The server does not have anything at this address"))
        XCTAssertLessThanOrEqual(server.requests.count - before, 2, "a missing file is not retried")
    }

    func testLoginsAndTokensStayOutOfTheModelTheTitleAndTheStoredPositions() throws {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        let model = PlayerModel(preferences: prefs)
        let typed = URL(string: "http://alice:s3cret@127.0.0.1:\(server.port)/clip.mp3?token=TOPSECRET&n=1")!
        model.open(typed, autoplay: false)
        let shown = [model.url?.absoluteString ?? "", model.title]
        for text in shown { XCTAssertFalse(text.contains("s3cret") || text.contains("alice"), text) }
        XCTAssertEqual(CredentialVault.shared.credentials(for: model.url!)?.password, "s3cret", "the vault has it for this run")
        prefs.savePosition(42, for: model.url!, duration: 100)
        let stored = ["positions", "positionDurations", "positionsOrder"].map { "\(defaults.object(forKey: $0) ?? "")" }.joined()
        XCTAssertFalse(stored.contains("s3cret") || stored.contains("TOPSECRET") || stored.contains("alice"), "resume points hold no secrets: \(stored)")
        XCTAssertEqual(prefs.savedPosition(for: model.url!), 42)
        StreamHistory.shared.clear()
        StreamHistory.shared.note(typed)
        XCTAssertFalse(StreamHistory.shared.entries.joined().contains("TOPSECRET"))
        XCTAssertFalse(StreamHistory.shared.entries.joined().contains("s3cret"))
        XCTAssertFalse(StreamHistory.isComplete(StreamHistory.shared.entries[0]), "an entry with a hidden part asks to be completed")
        StreamHistory.shared.clear()
        model.shutdown()
    }

    func testHistoryKeepsTwentyNewestFirstWithoutRepeats() {
        let history = StreamHistory(defaults: MemoryDefaults())
        for i in 0..<30 { history.note(URL(string: "https://x.test/\(i)")!) }
        history.note(URL(string: "https://x.test/25")!)
        history.note(URL(fileURLWithPath: "/tmp/not-a-stream.mp4"))
        XCTAssertEqual(history.entries.count, 20)
        XCTAssertEqual(history.entries.first, "https://x.test/25")
        XCTAssertEqual(Set(history.entries).count, 20)
    }

    func testStallNeedsSilenceAndAnEmptyBuffer() {
        func snap(ahead: Double?) -> NetworkSession.Snapshot {
            NetworkSession.Snapshot(address: "x", protocolLabel: "HTTP", cacheMode: .normal, reconnects: 0, title: nil, station: nil, genre: nil, advertisedKbps: nil, bytes: 0, inKbps: nil, lastDataAge: nil, readAheadSeconds: ahead, openedInSeconds: nil)
        }
        XCTAssertTrue(PlayerModel.isStalled(playing: true, snapshot: snap(ahead: 0.2), idle: 5))
        XCTAssertFalse(PlayerModel.isStalled(playing: true, snapshot: snap(ahead: 8), idle: 30), "a full queue stops reading; that is not a stall")
        XCTAssertFalse(PlayerModel.isStalled(playing: true, snapshot: snap(ahead: 0.2), idle: 1))
        XCTAssertFalse(PlayerModel.isStalled(playing: false, snapshot: snap(ahead: 0.2), idle: 30))
        XCTAssertFalse(PlayerModel.isStalled(playing: true, snapshot: snap(ahead: nil), idle: 30))
    }

    func testLongCacheDeepensTheReadAheadOnlyForNetworkSources() throws {
        NetworkSettings.shared.cacheMode = .long
        defer { NetworkSettings.shared.cacheMode = .normal }
        server.serve("/long.mp3", data: mp3)
        let remote = try Demuxer(url: server.base("/long.mp3"))
        XCTAssertEqual(remote.network?.cacheMode.extraReadAheadSeconds, 30)
        let local = try Demuxer(url: try Fixtures.make("net-local.mp3", ["-map", "1:a", "-c:a", "libmp3lame"], seconds: 2))
        XCTAssertNil(local.network, "a local file never gets a network session or a deeper queue")
    }
}
