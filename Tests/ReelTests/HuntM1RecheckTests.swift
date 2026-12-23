import SwiftUI
import XCTest
@testable import Reel

/// Lane M1, the findings of the check, by their numbers.
@MainActor
final class HuntM1RecheckTests: HuntM1Case {
    private var savedMode = ReplayGainInfo.Mode.track

    override func setUp() async throws {
        try await super.setUp()
        savedMode = MusicPreferences.shared.replayGainMode
    }

    override func tearDown() async throws {
        MusicPreferences.shared.replayGainMode = savedMode
        try await super.tearDown()
    }

    private func audioServer() throws -> StubServer {
        let file = try tone("net.mp3", seconds: 20, codec: ["-c:a", "libmp3lame", "-b:a", "64k"])
        let server = try StubServer()
        server.serve("/song.mp3", data: try Data(contentsOf: file))
        return server
    }

    private func drop(_ model: PlayerModel) {
        model.engine?.pause()   // the drop stops the engine
        XCTAssertTrue(model.networkPlaybackFailed(NSError(domain: "Reel", code: -5)), "a try is scheduled")
    }

    // MARK: 1 — Pause, Go to Live, a dropped connection

    func testAfterGoToLiveADroppedStreamComesBackPlaying() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-m1-shift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
        defer { TimeShiftFolders.baseOverride = nil; try? FileManager.default.removeItem(at: base) }
        let file = try TimeShiftStreamTests.liveFile()
        let server = try StubServer(); defer { server.stop() }
        var behavior = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        behavior.unknownLength = true
        behavior.chunk = 9400
        behavior.pace = 9400 / (file.bytesPerSecond * 2)
        server.serve("/live.ts", data: try Data(contentsOf: file.url), behavior)
        let model = makeModel(); defer { model.shutdown() }
        model.open(server.base("/live.ts"), autoplay: true)
        await spin(30) { model.status == .ready && model.displayTime > 2 }
        XCTAssertTrue(model.canGoToLive)
        model.pause()
        await spin(1)
        model.goToLive()
        await spin(10) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "Go to Live plays")
        drop(model)
        XCTAssertTrue(model.playIsWanted, "and a play is on its way after the drop")
        await spin(20) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    // MARK: 2 — the button is drawn again

    private final class Seen { var values: [Bool] = [] }
    private struct Button: View {
        let model: PlayerModel
        let seen: Seen
        var body: some View {
            let wanted = model.playIsWanted
            seen.values.append(wanted)
            return Text(wanted ? "Pause" : "Play")
        }
    }

    private func host(_ model: PlayerModel, _ seen: Seen) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Button(model: model, seen: seen))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func redraw(_ window: NSWindow) async {
        for _ in 0..<5 {
            await spin(0.02)
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    func testTheButtonIsDrawnAgainWhenPausedWhileReconnecting() async throws {
        let server = try audioServer(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        model.open(server.base("/song.mp3"), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        let seen = Seen(), window = host(model, seen)
        defer { window.close() }
        drop(model)
        await redraw(window)
        XCTAssertEqual(seen.values.last, true, "a play is on its way")
        model.pause()
        await redraw(window)
        XCTAssertEqual(seen.values.last, false, "the button shows Play")
    }

    func testTheButtonIsDrawnAgainWhenPausedWhileBuffering() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let video = try Fixtures.make("m1-buffering.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let model = makeModel(); defer { model.shutdown() }
        model.open(video, autoplay: false)
        await spin(10) { model.status == .ready }
        await spin(0.3)
        // Seek and Play in one turn, so the queues are still empty; the bar is put up in the same turn and shows Pause.
        model.seek(to: 2)
        model.play()
        XCTAssertFalse(model.isPlaying, "still filling its queues")
        let seen = Seen(), window = host(model, seen)
        defer { window.close() }
        XCTAssertEqual(seen.values.last, true, "a play is on its way")
        model.pause()
        await redraw(window)
        XCTAssertEqual(seen.values.last, false, "the button shows Play")
    }

    // MARK: 3 — a broken entry

    func testAPauseWhileABrokenEntryOpensIsKeptForTheEntryAfterIt() async throws {
        let broken = Fixtures.dir.appendingPathComponent("m1-broken.mp4")
        let songs = [try tone("br-a.flac", seconds: 8), broken, try tone("br-c.flac", seconds: 8)]
        try Data(repeating: 7, count: 4096).write(to: broken)
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(300)) }
        model.openNext()
        XCTAssertEqual(model.url, broken)
        model.pause()
        await spin(20) { model.url == songs[2] && model.status == .ready }
        await spin(0.8)
        XCTAssertEqual(model.url, songs[2], "the broken one was skipped")
        XCTAssertFalse(model.isPlaying, "still paused")
    }

    // MARK: 4 — no engine yet

    private func whileOpening(_ model: PlayerModel) async throws -> URL {
        let songs = [try tone("op-a.flac", seconds: 8), try tone("op-b.flac", seconds: 8)]
        model.open(songs[0], autoplay: true)
        await spin(10) { model.status == .ready && model.isPlaying }
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(500)) }
        model.open(songs[1], autoplay: true)
        XCTAssertNil(model.engine)
        XCTAssertTrue(model.canPlayPause, "the menu item is on")
        return songs[1]
    }

    private func assertStaysPaused(_ model: PlayerModel) async {
        await spin(10) { model.status == .ready }
        await spin(0.8)
        XCTAssertFalse(model.isPlaying)
    }

    func testTheMediaKeyPausesAFileThatIsStillOpening() async throws {
        let model = makeModel(); defer { model.shutdown() }
        _ = try await whileOpening(model)
        NowPlayingController.shared.attach(model)
        XCTAssertEqual(NowPlayingController.shared.handle(.toggle), .success)
        await assertStaysPaused(model)
    }

    func testAScriptPausesAFileThatIsStillOpening() async throws {
        let model = makeModel(); defer { model.shutdown() }
        _ = try await whileOpening(model)
        let outcome = ExternalControl.shared.pause(via: .script, on: model)
        XCTAssertEqual(outcome, .done("Paused."))
        await assertStaysPaused(model)
    }

    // MARK: 5 — two fades

    func testAShortSongDoesNotCutTheOneBeforeItOff() async throws {
        handOver(gapless: true, crossfade: 4)
        let songs = [try tone("fade-a.flac", seconds: 10), try tone("fade-b.flac", seconds: 6), try tone("fade-c.flac", seconds: 10)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        let first = try XCTUnwrap(ledger.engines.first as? any PlaybackEngine)
        var lastHeard: Float = 1
        await spin(20) {
            if self.ledger.closed(first) > 0 { return true }
            lastHeard = first.volume
            return false
        }
        XCTAssertEqual(ledger.closed(first), 1)
        XCTAssertLessThan(lastHeard, 0.1, "it had faded nearly to silence when it was closed (the volume is 0.5)")
        await spin(8) { model.url == songs[2] }
        await spin(5)
        XCTAssertEqual(ledger.stillOpen.count, 1, ledger.countsText)
        model.close()
        await spin(0.3)
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, Array(repeating: 1, count: ledger.engines.count), ledger.countsText)
    }

    // MARK: 6 — the volume during a fade

    func testAVolumeChangeOrTheSleepFadeDoesNotLiftTheNewSongAboveItsCurve() async throws {
        handOver(gapless: true, crossfade: 6)
        let songs = [try tone("cv-a.flac", seconds: 10), try tone("cv-b.flac", seconds: 12)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(14) { model.url == songs[1] && model.engine != nil }
        let new = try XCTUnwrap(model.engine)
        model.volume = 0.6
        XCTAssertLessThan(new.volume, 0.35, "early in the fade")
        model.sleepFade = 0.9
        XCTAssertLessThan(new.volume, 0.35)
    }

    // MARK: 7 — Opus R128 tags

    func testTheModeReachesAnOpusSongPlayedBefore() async throws {
        MusicPreferences.shared.replayGainMode = .track
        let song = try tone("r128.opus", seconds: 6, codec: ["-metadata", "R128_TRACK_GAIN=-2304", "-metadata", "R128_ALBUM_GAIN=-768", "-c:a", "libopus"])
        let model = makeModel(); defer { model.shutdown() }
        model.preferences.audio.normalizeVolume = true
        model.preferences.rememberTracks = true
        model.open(song, autoplay: false)
        await spin(10) { model.audioStage.estimate?.source == .tag }
        let track = try XCTUnwrap(model.audioStage.estimate?.lufs)
        model.close()
        MusicPreferences.shared.replayGainMode = .album
        model.open(song, autoplay: false)
        await spin(10) { model.status == .ready && model.audioStage.estimate != nil }
        await spin(1)
        XCTAssertEqual(try XCTUnwrap(model.audioStage.estimate?.lufs), track - 6, accuracy: 0.1)
    }

    // MARK: 8 — Space twice while reconnecting

    func testSpaceTwiceWhileReconnectingDoesNotPlayTheDeadStream() async throws {
        let server = try audioServer(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        model.open(server.base("/song.mp3"), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        drop(model)
        model.togglePlayPause()
        model.togglePlayPause()
        XCTAssertFalse(model.engine?.isPlaying ?? true, "the engine that failed stays stopped")
        model.play()
        XCTAssertFalse(model.engine?.isPlaying ?? true)
        XCTAssertTrue(model.playIsWanted, "the try will play")
        await spin(10) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    // MARK: After the recheck

    func testAListOfShortSongsKeepsItsVolumeWithALongCrossfade() async throws {
        handOver(gapless: true, crossfade: 6)
        let songs = try (0..<8).map { try tone("short-\(String(repeating: "s", count: $0)).flac", seconds: 7) }
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(15) { model.url == songs[2] && model.engine != nil }
        var quietest: Float = 1, most = 0
        await spin(8) {
            // Equal-power fades: the squares of the volumes add up to the viewer's volume (0.5).
            let volumes = ([model.engine].compactMap { $0 } + model.music.gapless.fades.map(\.old.engine)).map(\.volume)
            quietest = min(quietest, volumes.reduce(0) { $0 + $1 * $1 }.squareRoot())
            most = max(most, self.ledger.stillOpen.count)
            return false
        }
        XCTAssertGreaterThan(quietest, 0.4, "the list does not fade away")
        XCTAssertLessThanOrEqual(most, 3, "the song on screen, the one going out, the one queued")
    }

    func testPlayWorksInALiveSourceOpenedAfterAReconnectWait() async throws {
        let server = try audioServer(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        let address = server.base("/song.mp3")
        model.open(address, playlist: .explicit([address]), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        drop(model)
        model.removeFromPlaylist([address])
        XCTAssertEqual(model.status, .empty)
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Camera", kind: .camera),
                        request: LiveRequest(kind: .camera, title: "Camera"))
        await spin(5) { model.status == .ready && model.isPlaying }
        model.togglePlayPause()
        XCTAssertFalse(model.isPlaying)
        model.togglePlayPause()
        await spin(1) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "Play is not held back by a wait that is over")
    }

    func testASongShorterThanTheCrossfadeDoesNotCutTheOneBeforeItOff() async throws {
        handOver(gapless: true, crossfade: 4)
        let songs = [try tone("tiny-a.flac", seconds: 10), try tone("tiny-bb.flac", seconds: 3), try tone("tiny-ccc.flac", seconds: 10)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        let first = try XCTUnwrap(ledger.engines.first as? any PlaybackEngine)
        var lastHeard: Float = 1
        await spin(20) {
            if self.ledger.closed(first) > 0 { return true }
            lastHeard = first.volume
            return false
        }
        XCTAssertEqual(ledger.closed(first), 1)
        XCTAssertLessThan(lastHeard, 0.1, "it had faded nearly to silence when it was closed (the volume is 0.5)")
    }

    func testAClosedWindowIsNotWaitingToPlay() async throws {
        let server = try audioServer(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        model.open(server.base("/song.mp3"), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        drop(model)
        model.close()
        XCTAssertFalse(model.playIsWanted, "nothing is left that could play")
    }

    func testPlayWorksWhenACameraTakesOverDuringAReconnectWait() async throws {
        let server = try audioServer(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        model.open(server.base("/song.mp3"), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        drop(model)
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Camera", kind: .camera),
                        request: LiveRequest(kind: .camera, title: "Camera"))
        await spin(5) { model.status == .ready && model.isPlaying }
        model.togglePlayPause()
        XCTAssertFalse(model.isPlaying)
        model.togglePlayPause()
        await spin(1) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "Play is not held back by a wait that is over")
    }

    func testRemovingTheEntryThatIsStillOpeningPlaysTheNextOne() async throws {
        let songs = [try tone("rm-a.flac", seconds: 6), try tone("rm-bb.flac", seconds: 6)]
        let model = makeModel(); defer { model.shutdown() }
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(600)) }
        model.open(songs[0], playlist: .explicit(songs), autoplay: true)
        XCTAssertEqual(model.status, .loading)
        model.removeFromPlaylist([songs[0]])
        XCTAssertEqual(model.url, songs[1])
        await spin(10) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    func testAnEditedFileThatWasAboutToPlayIsReopenedPlaying() async throws {
        let song = try tone("edited.flac", seconds: 6)
        let model = makeModel(); defer { model.shutdown() }
        model.open(song, autoplay: true)
        await spin(10) { model.status == .ready && model.isPlaying }
        // A play that is on its way but not running yet (set up as a wait, which holds still long enough to be asked).
        model.engine?.pause()
        await spin(1) { !model.isPlaying }
        model.networkPlayback.isAwaitingRetry = true
        XCTAssertTrue(model.playIsWanted)
        model.reopenAfterEditing()
        await spin(10) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    func testAPauseStopsTheFadingSongAlsoWhenTheQueuedFileVanished() async throws {
        handOver(gapless: true, crossfade: 3)
        let first = try tone("van-a.flac", seconds: 7)
        let original = try tone("van-bb.flac", seconds: 8)
        let third = try tone("van-ccc.flac", seconds: 9)
        let second = Fixtures.dir.appendingPathComponent("m1-van-copy.flac")
        try? FileManager.default.removeItem(at: second)
        try FileManager.default.copyItem(at: original, to: second)
        let model = makeModel(); defer { model.shutdown() }
        await play([first, second, third], in: model)
        await spin(8) { model.music.gapless.scheduledHost != nil }
        let playing = try XCTUnwrap(model.engine)
        model.openHoldForTests = { try? await Task.sleep(for: .seconds(6)) }
        try FileManager.default.removeItem(at: second)
        await spin(8) { model.engine == nil && !model.music.gapless.fades.isEmpty }
        XCTAssertNil(model.engine)
        XCTAssertNil(model.music.gapless.adopted, "the queued engine was not taken over")
        XCTAssertFalse(model.music.gapless.fades.isEmpty)
        model.pause()
        XCTAssertTrue(model.music.gapless.fades.isEmpty, "a pause ends the fade")
        XCTAssertEqual(ledger.closed(playing), 1)
    }

    func testAShortSongAfterAJumpKeepsItsVolumeOnceItIsIn() async throws {
        handOver(gapless: true, crossfade: 8)
        let songs = [try tone("jump-a.flac", seconds: 18), try tone("jump-bb.flac", seconds: 18), try tone("jump-ccc.flac", seconds: 4)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        model.seek(to: 8)
        await spin(10) { model.url == songs[1] && model.isPlaying }
        await spin(0.5)
        model.seek(to: 14.5)   // the first song is still going out; the third one comes in over 2 s
        await spin(10) { model.url == songs[2] && model.isPlaying }
        XCTAssertEqual(model.music.gapless.fades.count, 2)
        var highest: Float = 0, lowest: Float = 1
        await spin(3.5) {
            guard let volume = model.engine?.volume else { return false }
            highest = max(highest, volume)
            if highest > 0.49 { lowest = min(lowest, volume) }
            return false
        }
        XCTAssertGreaterThan(highest, 0.49, "it came in fully (the volume is 0.5)")
        XCTAssertGreaterThan(lowest, 0.45, "and stays there while the first song still fades")
    }
}
