import AVFoundation
import XCTest
@testable import Reel

/// Lane M1: the hand-over between songs (audit ENGINES 3, 4, 7, 8, 12 and what was found beside them).
@MainActor
final class HuntM1HandOverTests: HuntM1Case {
    // MARK: 3 — Stop After Current with gapless playback

    func testStopAfterCurrentLeavesNoNextSongQueuedOrSounding() async throws {
        handOver(gapless: true)
        let songs = [try tone("stop-a.flac", seconds: 4), try tone("stop-b.flac", seconds: 4)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        model.toggleStopAfterCurrent()
        await spin(12) { !model.isPlaying && model.currentTime > 3.5 }
        await spin(1.5)
        XCTAssertEqual(model.url, songs[0])
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.music.gapless.prepared, "no next song waits or plays behind the stopped one")
        XCTAssertEqual(ledger.stillOpen.count, 1, "only the song on screen has an engine: \(ledger.countsText)")
        XCTAssertTrue(ledger.stillOpen.first === model.engine)
    }

    // MARK: 4 — Crossfade and the two "stop at the end" choices

    private func assertTheFirstSongIsTheLast(_ model: PlayerModel, _ songs: [URL]) async {
        await spin(9)
        XCTAssertEqual(model.url, songs[0], "the next song was not opened")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.music.gapless.prepared)
        XCTAssertEqual(ledger.stillOpen.count, 1, "one engine left: \(ledger.countsText)")
        XCTAssertTrue(ledger.closings.values.allSatisfy { $0 == 1 }, "nothing is closed twice: \(ledger.countsText)")
    }

    func testStopAfterCurrentStopsACrossfadingPlaylist() async throws {
        handOver(gapless: true, crossfade: 2)
        let songs = [try tone("xstop-a.flac", seconds: 6), try tone("xstop-b.flac", seconds: 6)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        model.toggleStopAfterCurrent()
        await assertTheFirstSongIsTheLast(model, songs)
    }

    func testTheEndOfVideoSleepTimerStopsACrossfadingPlaylist() async throws {
        handOver(gapless: true, crossfade: 2)
        let songs = [try tone("xsleep-a.flac", seconds: 6), try tone("xsleep-b.flac", seconds: 6)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        SleepTimer.shared.start(.endOfVideo, in: model)
        await assertTheFirstSongIsTheLast(model, songs)
    }

    func testASongThatCrossfadesIntoTheNextCountsAsFinished() async throws {
        handOver(gapless: true, crossfade: 2)
        let songs = [try tone("xfin-a.flac", seconds: 5), try tone("xfin-b.flac", seconds: 8)]
        let model = makeModel(); defer { model.shutdown() }
        XCTAssertFalse(LibraryHistory.shared.isFinished(songs[0].path))
        await play(songs, in: model)
        await spin(10) { model.url == songs[1] && model.isPlaying }
        XCTAssertEqual(model.url, songs[1])
        XCTAssertTrue(LibraryHistory.shared.isFinished(songs[0].path), "it played to its end")
    }

    // MARK: 7 — a fade that begins while the one before is still running

    func testAShortInterludeDoesNotDropTheSongThatIsFadingOut() async throws {
        handOver(gapless: true, crossfade: 4)
        let songs = [try tone("fade-a.flac", seconds: 10), try tone("fade-b.flac", seconds: 6), try tone("fade-c.flac", seconds: 10)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(20) { model.url == songs[2] }
        XCTAssertEqual(model.url, songs[2])
        await spin(5)
        XCTAssertEqual(ledger.engines.count, 3)
        XCTAssertEqual(ledger.closed(ledger.engines[0]), 1, "the first song's engine was closed, once: \(ledger.countsText)")
        XCTAssertEqual(ledger.closed(ledger.engines[1]), 1, ledger.countsText)
        XCTAssertEqual(ledger.closed(ledger.engines[2]), 0, ledger.countsText)
        model.close()
        await spin(0.3)
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, [1, 1, 1], "each exactly once")
    }

    // MARK: 8 — a next entry that cannot be prepared

    private func assertOneProbe(_ songs: [URL]) async {
        handOver(gapless: true)
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(3)
        XCTAssertEqual(model.url, songs[0])
        XCTAssertNil(model.music.gapless.prepared, "it cannot be queued")
        XCTAssertEqual(model.music.gapless.probes, 1, "the file that cannot be queued is opened once, not once a tick")
    }

    func testAVideoAfterASongIsProbedOnce() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let video = try Fixtures.make("m1-next-video.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3)
        await assertOneProbe([try tone("probe-a.flac", seconds: 8), video])
    }

    func testABrokenFileAfterASongIsProbedOnce() async throws {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let broken = Fixtures.dir.appendingPathComponent("m1-broken.mp4")
        try Data(repeating: 7, count: 4096).write(to: broken)
        await assertOneProbe([try tone("probe-b.flac", seconds: 8), broken])
    }

    // MARK: 12 — the start of a crossfade

    func testTheNewSongDoesNotStartTheFadeAtFullVolume() async throws {
        handOver(gapless: true, crossfade: 4)
        let songs = [try tone("vol-a.flac", seconds: 8), try tone("vol-b.flac", seconds: 10)]
        let model = makeModel(); defer { model.shutdown() }
        var adopted: [Float] = []
        await play(songs, in: model)
        model.adoptionProbeForTests = { adopted.append($0.volume) }
        await spin(12) { !adopted.isEmpty }
        XCTAssertEqual(adopted.count, 1)
        XCTAssertLessThan(adopted.first ?? 1, 0.3, "it comes in quietly, on the fade's curve (the viewer's volume is 0.5)")
        await spin(5)
        XCTAssertEqual(model.engine?.volume ?? 0, 0.5, accuracy: 0.01, "and reaches the viewer's volume")
    }

    func testASlowOpenDoesNotCutTheOutgoingSongOff() async throws {
        handOver(gapless: true, crossfade: 3)
        let songs = [try tone("slow-a.flac", seconds: 7), try tone("slow-b.flac", seconds: 8)]
        let model = makeModel(); defer { model.shutdown() }
        var closedAtAdoption: Int?
        await play(songs, in: model)
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(800)) }
        model.adoptionProbeForTests = { [ledger] _ in closedAtAdoption = ledger.closed(ledger.engines[0]) }
        await spin(14) { closedAtAdoption != nil }
        XCTAssertEqual(closedAtAdoption, 0, "the old song was still there when the new one took the window")
        await spin(4)
        XCTAssertEqual(ledger.closed(ledger.engines[0]), 1, ledger.countsText)
        XCTAssertEqual(ledger.stillOpen.count, 1, ledger.countsText)
    }

    // MARK: Events while the hand-over is under way

    /// Plays into a crossfade whose open is held back, and returns once the window has let go of the first song.
    private func intoAHeldOpen(_ model: PlayerModel, _ name: String) async throws -> [URL] {
        handOver(gapless: true, crossfade: 3)
        let songs = [try tone("\(name)-a.flac", seconds: 7), try tone("\(name)-b.flac", seconds: 8), try tone("\(name)-c.flac", seconds: 8)]
        await play(songs, in: model)
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(900)) }
        await spin(14) { model.url == songs[1] && model.engine == nil }
        XCTAssertNil(model.engine, "the open is pending")
        return songs
    }

    func testAPauseWhileTheNextSongIsOpeningIsKept() async throws {
        let model = makeModel(); defer { model.shutdown() }
        _ = try await intoAHeldOpen(model, "hp")
        model.pause()
        await spin(3) { model.status == .ready }
        await spin(0.5)
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.engine?.isPlaying ?? true, "the queued engine was stopped too")
        XCTAssertEqual(ledger.stillOpen.count, 1, "the fading song is gone: \(ledger.countsText)")
    }

    func testClosingWhileTheNextSongIsOpeningClosesEveryEngineOnce() async throws {
        let model = makeModel()
        _ = try await intoAHeldOpen(model, "hc")
        model.close()
        await spin(2)
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, Array(repeating: 1, count: ledger.engines.count), ledger.countsText)
        model.shutdown()
    }

    func testSkippingWhileTheNextSongIsOpeningClosesTheQueuedEngine() async throws {
        let model = makeModel()
        let songs = try await intoAHeldOpen(model, "hs")
        model.openHoldForTests = nil
        model.openNext()
        await spin(3) { model.url == songs[2] && model.status == .ready }
        await spin(1)
        XCTAssertEqual(ledger.stillOpen.count, 1, ledger.countsText)
        model.shutdown()
        await spin(0.3)
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, Array(repeating: 1, count: ledger.engines.count), ledger.countsText)
    }

    func testClosingTheWindowDuringAFadeClosesBothEnginesAtOnce() async throws {
        handOver(gapless: true, crossfade: 3)
        let songs = [try tone("wc-a.flac", seconds: 6), try tone("wc-b.flac", seconds: 8)]
        let model = makeModel()
        await play(songs, in: model)
        await spin(12) { model.url == songs[1] && model.engine != nil }
        model.shutdown()
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, [1, 1], "without waiting for a timer: \(ledger.countsText)")
    }

    func testMutingDuringAFadeMutesTheOutgoingSongToo() async throws {
        handOver(gapless: true, crossfade: 3)
        let songs = [try tone("mu-a.flac", seconds: 6), try tone("mu-b.flac", seconds: 8)]
        let model = makeModel(); defer { model.shutdown() }
        model.isMuted = false
        model.volume = 0.01
        await play(songs, in: model)
        await spin(12) { model.url == songs[1] && model.engine != nil }
        let old = try XCTUnwrap(ledger.engines.first as? any PlaybackEngine)
        XCTAssertEqual(ledger.closed(old), 0, "still fading")
        model.toggleMute()
        XCTAssertTrue(old.isMuted)
    }

    func testNightModeChosenWhileTheNextSongIsQueuedReachesIt() async throws {
        handOver(gapless: true)
        let songs = [try tone("nm-a.flac", seconds: 6), try tone("nm-b.flac", seconds: 8)]
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(8) { model.music.gapless.prepared != nil }
        let queued = try XCTUnwrap(model.music.gapless.prepared?.engine)
        model.setNightMode(true)
        await spin(12) { model.url == songs[1] && model.status == .ready }
        XCTAssertTrue(model.engine === queued, "taken over, not opened again")
        XCTAssertEqual((queued as? any AudioStageEngine)?.enhancementBox.nightMode, true)
    }

    func testANextSongThatVanishesAtTheFadeDoesNotCloseThePlayingOne() async throws {
        handOver(gapless: true, crossfade: 3)
        let first = try tone("gone-a.flac", seconds: 7)
        let original = try tone("gone-b.flac", seconds: 8)
        let second = Fixtures.dir.appendingPathComponent("m1-gone-copy.flac")
        try? FileManager.default.removeItem(at: second)
        try FileManager.default.copyItem(at: original, to: second)
        let model = makeModel(); defer { model.shutdown() }
        await play([first, second], in: model)
        await spin(8) { model.music.gapless.scheduledHost != nil }
        let playing = try XCTUnwrap(model.engine)
        try FileManager.default.removeItem(at: second)
        await spin(5)
        if model.engine === playing { XCTAssertEqual(ledger.closed(playing), 0, "the engine the window still shows was closed: \(ledger.countsText)") }
        model.close()
        await spin(0.3)
        XCTAssertEqual(ledger.engines.map { ledger.closed($0) }, Array(repeating: 1, count: ledger.engines.count), ledger.countsText)
    }
}
