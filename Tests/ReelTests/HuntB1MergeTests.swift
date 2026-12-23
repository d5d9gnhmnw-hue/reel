import XCTest
@testable import Reel

/// Holds the first `count` jumps that come by after it was set, until it is opened or `limit` seconds have passed.
final class B1Hold: @unchecked Sendable {
    private let condition = NSCondition()
    private var left: Int
    private var isOpen = false
    private var _held = 0, _onMain = 0
    private let limit: TimeInterval
    init(_ count: Int = 1, limit: TimeInterval = 20) { left = count; self.limit = limit }
    var held: Int { condition.withLock { _held } }
    var onMain: Int { condition.withLock { _onMain } }
    func pass() {
        condition.lock(); defer { condition.unlock() }
        if Thread.isMainThread { _onMain += 1 }
        guard left > 0 else { return }
        left -= 1
        _held += 1
        let end = Date().addingTimeInterval(limit)
        while !isOpen, condition.wait(until: end) {}
        _held -= 1
    }
    func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
}

/// What was measured, one line at a time, into the file REEL_B1_SAID names (swift test shows what a test prints only when it fails).
func b1Say(_ text: String) {
    guard let path = ProcessInfo.processInfo.environment["REEL_B1_SAID"] else { return }
    let f = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard f >= 0 else { return }
    let line = text + "\n"
    _ = line.withCString { write(f, $0, strlen($0)) }
    Darwin.close(f)
}

/// Merge check of 1.0.6, half B: the jump that waits (K6) together with the open that waits (O6), and with streaming (V6).
@MainActor
final class HuntB1MergeTests: HuntO6Case {
    private var holds: [B1Hold] = []

    override func tearDown() async throws {
        Demuxer.beforeSeek = nil
        Demuxer.beforeRead = nil
        holds.forEach { $0.open() }
        HybridEngine.slowDriveNotice = 3
        try await super.tearDown()
    }

    private func hold(_ count: Int = 1, limit: TimeInterval = 20) -> B1Hold {
        let h = B1Hold(count, limit: limit)
        holds.append(h)
        Demuxer.beforeSeek = { h.pass() }
        return h
    }

    private func say(_ text: String) { b1Say("\(name): \(text)") }

    private func player(_ change: (Preferences) -> Void = { _ in }) -> PlayerModel {
        model { $0.engineMode = .extended; $0.autoLoadSubtitles = false; $0.resumePlayback = true; change($0) }
    }

    /// Next pressed while a jump waits for a silent drive, the next file on it too.
    func testNextWhileAJumpWaits() async throws {
        let film = try K6.film(), next = try drive.put("pattern-h264-aac.mp4", as: "next.mp4")
        let model = player(); defer { model.shutdown() }
        model.open(film, playlist: .explicit([film, next]))
        await assertPlays(model, film)
        let h = hold()
        model.seek(to: 40)
        await wait(3) { h.held == 1 }
        XCTAssertEqual(h.held, 1)
        let stop = held { model.openNext() }
        say("Next held the window \(stop) s")
        XCTAssertLessThan(stop, quick)
        XCTAssertEqual(model.preferences.savedPosition(for: film) ?? 0, 40, accuracy: 0.1, "the place of the jump is the one that is kept")
        XCTAssertEqual(model.status, .loading)
        XCTAssertEqual(model.currentTime, 0)
        await wait(0.5)
        h.open()
        await wait(0.3)
        XCTAssertEqual(model.currentTime, 0, "the old film still moves the clock")
        drive.wake()
        await assertPlays(model, next)
        XCTAssertLessThan(model.currentTime, 3)
        XCTAssertEqual(model.playlist.index, 1)
        XCTAssertEqual(model.preferences.savedPosition(for: film) ?? 0, 40, accuracy: 0.1)
        XCTAssertEqual(h.onMain, 0)
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    /// The same, but nothing that follows is there: the film goes on at the place of the jump.
    func testTheFilmGoesOnAtTheJumpWhenNothingFollows() async throws {
        for opensFirst in [true, false] {
            let film = try K6.film(), missing = drive.address("missing.mp4")
            drive.fallAsleep()
            let model = player(); defer { model.shutdown() }
            model.open(film, playlist: .explicit([film, missing]))
            await assertPlays(model, film)
            let h = hold()
            model.seek(to: 40)
            await wait(3) { h.held == 1 }
            XCTAssertLessThan(held { model.openNext() }, quick)
            await wait(0.4)
            if opensFirst { h.open(); await wait(0.2) }
            drive.wake()
            await wait(8) { model.url == film && model.status == .ready && model.isPlaying && model.currentTime > 40.2 }
            h.open()
            say("back at \(model.currentTime), playing \(model.isPlaying)")
            XCTAssertEqual(model.url, film)
            XCTAssertEqual(model.status, .ready)
            XCTAssertTrue(model.isPlaying)
            XCTAssertEqual(model.currentTime, 41, accuracy: 1.5)
        }
    }

    /// Closing while the jump of the open film waits, and right after another open that waits too.
    func testClosingWhileBothWait() async throws {
        let film = try K6.film(), other = try drive.put("pattern-h264-aac.mp4", as: "other.mp4")
        let model = player(); defer { model.shutdown() }
        model.open(film)
        await assertPlays(model, film)
        let feeders = feederCounter
        let h = hold()
        model.seek(to: 40)
        await wait(3) { h.held == 1 }
        XCTAssertLessThan(held { model.open(other) }, quick)
        let stop = held { model.close() }
        say("close held \(stop) s")
        XCTAssertLessThan(stop, quick)
        XCTAssertEqual(model.status, .empty)
        drive.wake(); h.open()
        await wait(1)
        XCTAssertEqual(model.status, .empty, "something was opened in a closed window")
        XCTAssertNil(model.engine)
        XCTAssertNil(model.url)
        XCTAssertEqual(model.preferences.savedPosition(for: film) ?? 0, 40, accuracy: 0.1)
        _ = feeders
    }

    /// The same film opened again (the Finder) while its jump waits: it goes on at the jump.
    func testTheSameFilmAgainWhileItsJumpWaits() async throws {
        let film = try K6.film()
        let model = player(); defer { model.shutdown() }
        model.open(film)
        await assertPlays(model, film)
        let h = hold()
        model.seek(to: 40)
        await wait(3) { h.held == 1 }
        model.open(film)
        await wait(10) { model.status == .ready && model.isPlaying && model.currentTime > 40.2 }
        XCTAssertEqual(model.currentTime, 41, accuracy: 1.5)
        h.open()
        await wait(0.6)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.currentTime, 41, accuracy: 2)
    }

    /// A sound track chosen while the jump waits goes with the series to the next episode, which itself waits for its drive; every jump there is slow, and it has a saved place.
    func testTheSeriesGoesOnWhileAJumpWaits() async throws {
        let source = try Fixtures.make("b1-languages.mkv", ["-map", "0:v", "-map", "1:a", "-map", "1:a", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger"] + E1Joined.h264, seconds: 60)
        let one = drive.folder.appendingPathComponent("Show S01E01.mkv"), two = drive.folder.appendingPathComponent("Show S01E02.mkv")
        try FileManager.default.copyItem(at: source, to: one)
        try FileManager.default.copyItem(at: source, to: two)
        drive.wake()
        let model = player { $0.rememberTracks = true }; defer { model.shutdown() }
        model.preferences.savePosition(22, for: two, duration: 60)
        model.open(one, playlist: .explicit([one, two]))
        await assertPlays(model, one)
        XCTAssertEqual(model.audioTracks.count, 2)
        let first = model.selectedAudioTrackID
        let h = hold()
        model.seek(to: 40)
        await wait(3) { h.held == 1 }
        let other = try XCTUnwrap(model.audioTracks.map(\.id).first { $0 != first })
        model.selectAudioTrack(other)
        XCTAssertEqual(model.selectedAudioTrackID, other, "the menu shows the choice at once")
        drive.fallAsleep()
        XCTAssertLessThan(held { model.openNext() }, quick)
        await wait(0.3)
        h.open()
        Demuxer.beforeSeek = { Thread.sleep(forTimeInterval: 0.5) }
        drive.wake()
        await wait(12) { model.url == two && model.status == .ready && model.isPlaying && model.currentTime > 22.2 }
        say("episode 2: \(model.currentTime) s, sound \(model.selectedAudioTrackID ?? "-"), was \(first ?? "-")")
        XCTAssertEqual(model.url, two)
        XCTAssertEqual(model.currentTime, 23, accuracy: 1.2)
        XCTAssertEqual(model.selectedAudioTrackID, other, "the language chosen in the last episode")
        XCTAssertEqual(model.preferences.savedPosition(for: one) ?? 0, 40, accuracy: 0.1)
    }

    /// Streaming starts while the jump waits: from the place of the jump, and the player goes on there too.
    func testStreamingStartsAtThePlaceOfAWaitingJump() async throws {
        let film = try K6.film()
        let model = player(); defer { model.shutdown() }
        model.open(film)
        await assertPlays(model, film)
        let h = hold()
        model.seek(to: 40)
        await wait(3) { h.held == 1 }
        let state = model.streamState
        state.selectedAddress = "127.0.0.1"
        let began = Date()
        await state.start(model: model)
        defer { state.stopSession() }
        XCTAssertTrue(state.isActive, state.failure ?? "")
        XCTAssertEqual(state.session?.startAt ?? 0, 40, accuracy: 0.05)
        let ready = await state.firstPieceReady(limit: 15)
        XCTAssertTrue(ready)
        say("first piece after \(Date().timeIntervalSince(began)) s while the player's jump still waits (\(h.held))")
        h.open()
        await wait(6) { model.currentTime > 40.3 }
        XCTAssertEqual(model.currentTime, 41, accuracy: 1.5)
        XCTAssertTrue(state.isActive, "the player's jump ended the stream")
        XCTAssertLessThan(held { model.seek(to: 10) }, 0.3)
        await wait(3) { model.currentTime > 10.2 && model.currentTime < 20 }
        XCTAssertTrue(state.isActive, "a jump in the window ended the stream")
    }

    /// How long "Waiting for the drive…" stays once the drive has answered, and whether it is there for as long as the drive is silent.
    func testHowLongTheMessageStays() async throws {
        let film = try K6.film()
        for silent in [4.0, 13.0] {
            let model = player(); defer { model.shutdown() }
            model.open(film)
            await assertPlays(model, film)
            let h = hold(1, limit: silent)
            let began = Date()
            model.seek(to: 40)
            var shown: [Double] = [], landed = 0.0
            await wait(silent + 8) {
                let now = Date().timeIntervalSince(began)
                if model.hud?.text == ResilienceWording.waitingForDrive { shown.append(now) }
                if landed == 0, model.currentTime > 40.05 { landed = now }
                return false
            }
            say(String(format: "drive silent for %.0f s: message from %.1f to %.1f s, film goes on at %.1f s", silent, shown.first ?? -1, shown.last ?? -1, landed))
            _ = h
            XCTAssertLessThan(zip(shown, shown.dropFirst()).map { $1 - $0 }.max() ?? 0, 0.15, "the message blinked")
            XCTAssertGreaterThan(shown.last ?? 0, landed - 0.5, "the message went away while the drive was still silent")
            XCTAssertLessThan(shown.last ?? 99, landed + 0.5, "the message stayed on the film that goes on")
        }
    }

    /// The message goes with the film: not into the next one that is opened meanwhile, and not onto the card of one that failed.
    func testTheMessageGoesWithTheFilm() async throws {
        HybridEngine.slowDriveNotice = 0.3
        let film = try K6.film(), next = fixture("pattern-h264-aac.mp4")
        let model = player(); defer { model.shutdown() }
        model.open(film)
        await assertPlays(model, film)
        let h = hold()
        model.seek(to: 40)
        await wait(3) { model.hud?.text == ResilienceWording.waitingForDrive }
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        HybridEngine.slowDriveNotice = 3
        model.open(next)
        await wait(0.5)
        XCTAssertNotEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        h.open()
    }

    func testTheCardOfADriveThatWentSilentWhileTheFilePlayed() {
        XCTAssertEqual(FailureWording.plain(for: "The stream stopped responding", fileExists: false), ResilienceWording.driveSilent)
        XCTAssertNotEqual(FailureWording.plain(for: "The stream stopped responding", fileExists: true, isRemote: true), ResilienceWording.driveSilent)
    }
}

/// The next song of a list comes on by itself: not while the song on screen still waits for a jump.
@MainActor
final class HuntB1HandOverTests: HuntM1Case {
    private func jumpNearTheEnd(crossfade: Double, left: Double, silent: Double, _ note: String) async throws {
        handOver(gapless: true, crossfade: crossfade)
        defer { Demuxer.beforeSeek = nil }
        let songs = [try tone("b1-a.flac", seconds: 20), try tone("b1-bb.flac", seconds: 20)]
        let model = makeModel(); defer { model.shutdown() }
        model.preferences.engineMode = .extended
        await play(songs, in: model)
        XCTAssertTrue(model.engine is HybridEngine)
        model.seek(to: 11)
        await spin(10) { model.music.gapless.prepared != nil && model.currentTime > 11.2 }
        let next = try XCTUnwrap(model.music.gapless.prepared?.engine)
        await spin(0.3)
        let h = B1Hold(1, limit: silent)
        Demuxer.beforeSeek = { h.pass() }
        let began = Date()
        model.seek(to: model.duration - left)
        var nextStarted = -1.0, nextAt = 0.0, landed = -1.0, switched = -1.0, firstOfB = -1.0, nextWas = 0.0
        await spin(silent + left + 3) {
            let now = Date().timeIntervalSince(began)
            if landed < 0, h.held == 0, now > 0.2 { landed = now; nextWas = next.currentTime }
            if nextStarted < 0, next.currentTime > 0.02 { nextStarted = now; nextAt = next.currentTime }
            if switched < 0, model.url == songs[1] { switched = now }
            if switched > 0, firstOfB < 0, model.engine === next, model.isPlaying { firstOfB = next.currentTime }
            return switched > 0 && now > switched + 0.5
        }
        b1Say(String(format: "%@: jump to %.1f s before the end, drive silent %.1f s: jump answered %.2f, next song sounds from %.2f (its clock then %.2f; %.2f when the jump was answered), window moves on at %.2f with the next song at %.2f",
                     note, left, silent, landed, nextStarted, nextAt, nextWas, switched, firstOfB))
        XCTAssertGreaterThan(nextStarted, landed, "\(note): the next song began while the jump in this one still waited")
    }

    func testGaplessSlow() async throws { try await jumpNearTheEnd(crossfade: 0, left: 1.2, silent: 2, "gapless, slow drive") }
    func testGaplessShortWait() async throws { try await jumpNearTheEnd(crossfade: 0, left: 0.6, silent: 0.5, "gapless, 0.5 s") }
    func testGaplessFast() async throws { try await jumpNearTheEnd(crossfade: 0, left: 1.2, silent: 0, "gapless, fast drive") }
    func testCrossfadeSlow() async throws { try await jumpNearTheEnd(crossfade: 3, left: 4, silent: 2, "crossfade 3 s, slow drive") }
    func testCrossfadeFast() async throws { try await jumpNearTheEnd(crossfade: 3, left: 4, silent: 0, "crossfade 3 s, fast drive") }
}
