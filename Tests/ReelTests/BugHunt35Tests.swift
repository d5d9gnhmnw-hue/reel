import AVFoundation
import AppKit
import MediaPlayer
import XCTest
@testable import Reel

/// Round 35 (0.1.39 work): a hunt over everything that closes or replaces an engine, after 0.1.38 made `HybridEngine.shutdown()` drop
/// its delegate and refuse later starts.
@MainActor
class BugHunt35Case: XCTestCase {
    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// A short generated clip: `.mkv` plays on the extended engine, `.mp4` on the native one.
    func clip(_ name: String, seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "10", "-c:a", "aac"], seconds: seconds)
    }

    func makePrefs() -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = true
        prefs.autoLoadSubtitles = false
        prefs.autoAdvance = true
        return prefs
    }

    /// Counts what each engine tells its delegate, then passes everything on to the model (like the real wiring).
    final class Spy: PlaybackEngineDelegate {
        let model: PlayerModel
        var ends: [URL?] = []
        var states: [Bool] = []
        init(_ model: PlayerModel) { self.model = model }
        func engineDidBecomeReady(_ engine: PlaybackEngine) { model.engineDidBecomeReady(engine) }
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) { model.engine(engine, timeDidChange: time) }
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) { states.append(isPlaying); model.engine(engine, playbackStateDidChange: isPlaying) }
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends.append(model.url); model.engineDidReachEnd(engine) }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { model.engine(engine, didFail: error) }
        func engineTracksDidChange(_ engine: PlaybackEngine) { model.engineTracksDidChange(engine) }
        func engine(_ engine: PlaybackEngine, hdrNotice text: String) { model.engine(engine, hdrNotice: text) }
    }

    /// Keeps the spy on whichever engine the model has now until `done`.
    func drive(_ model: PlayerModel, spy: Spy, timeout: Double, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            if let engine = model.engine, !(engine.delegate === spy) { engine.delegate = spy }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func window(_ model: PlayerModel) -> PlayerWindowController {
        let controller = PlayerWindowController(model: model)
        controller.window?.orderBack(nil)
        return controller
    }
}

// MARK: - End of file through the model

@MainActor
final class BugHunt35EndOfFileTests: BugHunt35Case {
    /// The end of a file is reported once, the resume point is cleared, the next file of the list plays and the display layer is reused.
    func testEndOfFileAdvancesOnceAndTheNextFilePlays() throws {
        let a = try clip("bh35-a.mkv", seconds: 2), b = try clip("bh35-b.mkv", seconds: 3)
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let spy = Spy(model)
        let lateBefore = HybridEngine.lateStartTotal
        let layersBefore = DisplayLayerPool.shared.created
        model.open(a, playlist: .explicit([a, b]), autoplay: true)
        drive(model, spy: spy, timeout: 15) { model.url == b && model.status == .ready && model.isPlaying && model.currentTime > 0.5 }
        XCTAssertEqual(model.url, b)
        XCTAssertTrue(model.isPlaying, "the next file did not start playing")
        XCTAssertEqual(spy.ends.compactMap { $0 }.filter { $0 == a }.count, 1, "the end of the first file was reported \(spy.ends.count) times")
        XCTAssertNil(prefs.savedPosition(for: a), "a finished file must not keep a resume point")
        XCTAssertLessThanOrEqual(DisplayLayerPool.shared.created - layersBefore, 1, "the next file made its own display layer instead of reusing the first")
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "a start was attempted on a closed engine, last from \(HybridEngine.lastLateStartEver ?? "-")")
        drive(model, spy: spy, timeout: 15) { spy.ends.count >= 2 }
        XCTAssertEqual(spy.ends.count, 2, "the last file's end was not reported exactly once: \(spy.ends)")
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// The layer is handed back after an asynchronous clearing. A file opened while that is still going on waits for it (it used to make a second
    /// layer about one time in four on an idle machine: 13 of 50 runs of the test above).
    func testAnOpenDuringTheClearingOfTheLastLayerWaitsForItInsteadOfMakingAnother() throws {
        let a = try clip("bh35-pool.mkv", seconds: 3)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let pool = DisplayLayerPool.shared
        // The clearing of this window's layer is held (a slow renderer), then a file is opened.
        var held = true
        HybridEngine.clearHook = { while held { try? await Task.sleep(for: .milliseconds(5)) } }
        defer { held = false; HybridEngine.clearHook = nil }
        model.open(a, autoplay: false)
        spin(10) { model.status == .ready }
        let before = pool.created
        model.open(a, autoplay: false)
        spin(0.6) { model.engine != nil }
        XCTAssertNil(model.engine, "the file did not wait for the layer that is being cleared")
        held = false
        spin(10) { model.status == .ready }
        XCTAssertNotNil(model.engine)
        XCTAssertEqual(pool.created, before, "a second layer was made")
    }

    /// A long playlist at one window: every file change reuses the one layer, however the clearing and the next open fall.
    func testALongPlaylistKeepsOneDisplayLayer() throws {
        let files = try (0..<12).map { try clip("bh35-long\($0).mkv", seconds: 1) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let before = DisplayLayerPool.shared.created
        model.open(files[0], playlist: .explicit(files), autoplay: true)
        spin(60) { model.url == files.last && model.status == .ready && model.isPlaying }
        XCTAssertEqual(model.url, files.last, "the list did not play through")
        XCTAssertLessThanOrEqual(DisplayLayerPool.shared.created - before, 1, "files in one window made \(DisplayLayerPool.shared.created - before) display layers")
    }

    /// Next and Previous pressed in quick succession while playing: the last request wins and plays, nothing starts on a closed engine.
    func testRapidNextAndPreviousLandOnTheLastRequest() throws {
        let files = try (0..<4).map { try clip("bh35-r\($0).mkv", seconds: 4) }
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(files[0], playlist: .explicit(files), autoplay: true)
        spin(10) { model.status == .ready && model.isPlaying }
        for step in [1, 1, -1, 1, 1, -1, -1, 1] {
            if step > 0 { model.openNext() } else { model.openPrevious() }
            spin(Double.random(in: 0...0.12))
        }
        let expected = model.playlist.current
        spin(15) { model.url == expected && model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertEqual(model.url, expected)
        XCTAssertTrue(model.isPlaying, "the last file does not play")
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// Opening the very same file again while it plays (Open Recent, Open, dropping it again) starts it over and plays.
    func testReopeningTheSameFileWhilePlayingPlaysIt() throws {
        let a = try clip("bh35-same.mkv", seconds: 5)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(a)
        spin(10) { model.status == .ready && model.currentTime > 0.5 }
        for _ in 0..<5 {
            model.open(a)
            spin(0.05)
        }
        spin(10) { model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// An A-B loop whose B is the end of the file: the file wraps to A, plays on, and the end is not reported as a finish.
    func testLoopToTheEndOfTheFileWrapsAndKeepsPlaying() throws {
        let a = try clip("bh35-loop.mkv", seconds: 4)
        let prefs = makePrefs()
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(a)
        spin(10) { model.status == .ready && model.currentTime > 0.3 }
        model.seek(to: 1.0)
        spin(3) { model.currentTime > 1.1 }
        model.setLoopStart()
        // Paused for the placing, so a slow machine cannot run off the end of the 4 s clip before B is set.
        model.pause()
        model.seek(to: model.duration - 0.2)
        spin(1)
        model.setLoopEnd()
        model.play()
        // The loop's end sits at the file's end: playing through it wraps instead of finishing.
        let first = Date()
        spin(12) { Date().timeIntervalSince(first) > 8 && model.currentTime < 3.5 && model.isPlaying }
        XCTAssertTrue(model.isPlaying, "the loop stopped at the end of the file")
        XCTAssertNil(prefs.savedPosition(for: a))
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// A window closed with a seek still waiting: nothing plays, nothing starts later, no end is reported.
    func testClosingTheWindowWithASeekPendingLeavesNothingRunning() throws {
        let a = try clip("bh35-seek.mkv", seconds: 20)
        let lateBefore = HybridEngine.lateStartTotal
        for round in 0..<6 {
            let model = PlayerModel(preferences: makePrefs())
            model.isMuted = true
            let controller = window(model)
            let spy = Spy(model)
            model.open(a)
            drive(model, spy: spy, timeout: 10) { model.status == .ready && model.currentTime > 0.3 }
            model.seek(to: 12)
            model.seek(to: 15)
            if round % 2 == 0 { spin(0.01 * Double(round)) }
            controller.window?.close()
            XCTAssertNil(model.engine)
            XCTAssertFalse(model.isPlaying)
            spin(0.4)
            XCTAssertEqual(spy.ends.count, 0)
        }
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// Two windows, each playing its own list to the end at the same time.
    func testTwoWindowsAdvanceIndependently() throws {
        let a1 = try clip("bh35-w1a.mkv", seconds: 2), a2 = try clip("bh35-w1b.mkv", seconds: 3)
        let b1 = try clip("bh35-w2a.mkv", seconds: 3), b2 = try clip("bh35-w2b.mkv", seconds: 2)
        let m1 = PlayerModel(preferences: makePrefs()), m2 = PlayerModel(preferences: makePrefs())
        m1.isMuted = true; m2.isMuted = true
        let c1 = window(m1), c2 = window(m2)
        defer { c1.window?.close(); c2.window?.close() }
        let s1 = Spy(m1), s2 = Spy(m2)
        let lateBefore = HybridEngine.lateStartTotal
        m1.open(a1, playlist: .explicit([a1, a2]))
        m2.open(b1, playlist: .explicit([b1, b2]))
        let deadline = Date().addingTimeInterval(25)
        while (s1.ends.count < 2 || s2.ends.count < 2), Date() < deadline {
            for (m, s) in [(m1, s1), (m2, s2)] { if let e = m.engine, !(e.delegate === s) { e.delegate = s } }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(s1.ends.count, 2, "window 1: \(s1.ends)")
        XCTAssertEqual(s2.ends.count, 2, "window 2: \(s2.ends)")
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// A Mac that sleeps while the file changes: the wake must not start the old file's run on the new engine, and a paused window stays paused.
    func testSleepAndWakeAroundAFileChange() throws {
        let a = try clip("bh35-sl-a.mkv", seconds: 6), b = try clip("bh35-sl-b.mkv", seconds: 6)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(a, playlist: .explicit([a, b]))
        spin(10) { model.status == .ready && model.isPlaying && model.currentTime > 0.5 }
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        model.openNext()
        spin(0.2)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin(10) { model.url == b && model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertEqual(model.url, b)
        XCTAssertTrue(model.isPlaying, "the file opened around a sleep does not play")
        model.pause()
        spin(0.3)
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        model.openPrevious()
        spin(0.1)
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin(5) { model.url == a && model.status == .ready }
        spin(0.5)
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }
}

// MARK: - Replacing the engine: fallback, close, Now Playing

@MainActor
final class BugHunt35ReplacementTests: BugHunt35Case {
    private func multiTrackMP4() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sub = try Fixtures.srt()
        return try Fixtures.make("bh35-multi.mp4", ["-f", "lavfi", "-i", "sine=frequency=660:sample_rate=48000", "-i", sub.path,
                                                    "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s",
                                                    "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "10", "-c:a", "aac", "-c:s", "mov_text",
                                                    "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu",
                                                    "-metadata:s:s:0", "language=eng"], seconds: 12)
    }

    /// When the system player gives up part way, the extended engine takes over at the same second with the same sound and subtitle choice.
    func testFallbackToTheExtendedEngineKeepsPositionAndChoices() throws {
        let url = try multiTrackMP4()
        let prefs = makePrefs()
        prefs.engineMode = .native
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(url)
        spin(15) { model.status == .ready && model.engineKind == .native && model.audioTracks.count == 2 && model.currentTime > 0.3 }
        try reelSkipUnless(model.engineKind == .native && model.audioTracks.count == 2, "the system player did not list the tracks")
        let german = try XCTUnwrap(model.audioTracks.first { $0.language == "de" }, "audio: \(model.audioTracks)")
        model.selectAudioTrack(german.id)
        if let sub = model.embeddedSubtitleTracks.first { model.selectSubtitleTrack(sub.id) }
        model.seek(to: 5)
        spin(5) { model.currentTime > 5.3 }
        let subtitleBefore = model.selectedEmbeddedSubtitleID != nil
        let native = try XCTUnwrap(model.engine)
        model.engine(native, didFail: NSError(domain: "Reel", code: 99))
        XCTAssertNil(model.engine === native ? model.engine : nil, "the failed engine is still the model's")
        spin(15) { model.status == .ready && model.engineKind == .extended && model.currentTime > 5.2 && model.isPlaying }
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertTrue(model.isPlaying, "playback did not carry over to the replacement")
        XCTAssertGreaterThan(model.currentTime, 5.0, "the replacement started over instead of where the system player stopped")
        XCTAssertTrue(model.audioTracks.first { $0.id == model.selectedAudioTrackID }?.title.contains("German") == true, "the sound track choice was lost: tracks \(model.audioTracks) selected \(String(describing: model.selectedAudioTrackID))")
        if subtitleBefore { XCTAssertNotNil(model.selectedEmbeddedSubtitleID, "the subtitle choice was lost") }
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// The system player's own open watchdog: a file it refuses must end up playing on the extended engine, once.
    func testTheSystemPlayersRefusalOfAnMKVFallsBackAndPlays() throws {
        let url = try clip("bh35-wd.mkv", seconds: 8)
        let prefs = makePrefs()
        prefs.engineMode = .native
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let lateBefore = HybridEngine.lateStartTotal
        model.open(url)
        spin(30) { model.status == .ready && model.engineKind == .extended && model.isPlaying && model.currentTime > 0.5 }
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }

    /// Now Playing must not keep showing a video that is gone: the card is cleared when the playing video is taken out of the list and the window has nothing left.
    func testNowPlayingClearsWhenTheLastVideoLeavesTheList() throws {
        let a = try clip("bh35-np.mkv", seconds: 8)
        let fake = FakeNowPlaying()
        let controller = NowPlayingController(center: fake, commands: fake)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let window = window(model)
        defer { window.window?.close() }
        model.open(a, playlist: .explicit([a]))
        spin(10) { model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        controller.attach(model)
        controller.update(for: model)
        XCTAssertEqual(fake.published.last?.state, .playing)
        model.removeFromPlaylist([a])
        XCTAssertFalse(model.hasMedia)
        controller.update(for: model)
        XCTAssertGreaterThan(fake.clears, 0, "the card still shows a video that was removed; last state \(String(describing: fake.published.last?.state))")
    }
}

@MainActor
final class FakeNowPlaying: NowPlayingPublishing, RemoteCommandSurface {
    var published: [(info: [String: Any], state: MPNowPlayingPlaybackState)] = []
    var clears = 0
    func publish(_ info: [String: Any], state: MPNowPlayingPlaybackState) { published.append((info, state)) }
    func clear() { clears += 1 }
    func install(_ handler: @escaping @MainActor (RemoteCommand) -> MPRemoteCommandHandlerStatus) {}
    func configure(skipInterval: Double, canNext: Bool, canPrevious: Bool, rates: [Float]) {}
}

// MARK: - End of file on both engines, with the sleep timer

@MainActor
final class BugHunt35NativeEndTests: BugHunt35Case {
    /// The same advance on the system player: one end, the next file plays, the finished file keeps no resume point.
    func testNativeEngineAdvancesOnceAtTheEnd() throws {
        let a = try clip("bh35-n1.mp4", seconds: 2), b = try clip("bh35-n2.mp4", seconds: 2)
        let prefs = makePrefs()
        prefs.engineMode = .native
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close() }
        let spy = Spy(model)
        model.open(a, playlist: .explicit([a, b]))
        drive(model, spy: spy, timeout: 20) { model.url == b && model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(spy.ends.filter { $0 == a }.count, 1)
        XCTAssertNil(prefs.savedPosition(for: a))
        drive(model, spy: spy, timeout: 15) { spy.ends.count >= 2 }
        spin(1)
        XCTAssertEqual(spy.ends.count, 2, "\(spy.ends)")
    }

    /// "End of Current Video" on the sleep timer: the file ends, the timer takes over, the next file does not start by itself and pressing Next still works.
    func testSleepTimerAtTheEndOfTheVideoStopsBeforeTheNextFile() throws {
        let a = try clip("bh35-s1.mkv", seconds: 2), b = try clip("bh35-s2.mkv", seconds: 3)
        let model = PlayerModel(preferences: makePrefs())
        model.isMuted = true
        let controller = window(model)
        defer { controller.window?.close(); SleepTimer.shared.start(nil) }
        let spy = Spy(model)
        let lateBefore = HybridEngine.lateStartTotal
        SleepTimer.shared.targets = { [model] }
        model.open(a, playlist: .explicit([a, b]))
        drive(model, spy: spy, timeout: 10) { model.status == .ready && model.currentTime > 0.3 }
        SleepTimer.shared.start(.endOfVideo, in: model)
        drive(model, spy: spy, timeout: 12) { spy.ends.count >= 1 }
        spin(1.5)
        XCTAssertEqual(model.url, a, "the next file started under an End of Current Video timer")
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(spy.ends.count, 1)
        model.openNext()
        drive(model, spy: spy, timeout: 10) { model.url == b && model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        SleepTimer.shared.targets = { WindowManager.shared.controllers.map { $0.model } }
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore, "last from \(HybridEngine.lastLateStartEver ?? "-")")
    }
}

// MARK: - A window closed while its file is still being opened

@MainActor
final class BugHunt35LateOpenTests: BugHunt35Case {
    /// The probe of a file runs off the main thread. A window that is closed meanwhile must stay empty: no engine, no sound, no run.
    func testACloseDuringTheProbeLeavesNoEngineBehind() throws {
        let files = [try clip("bh35-late.mkv", seconds: 10), try clip("bh35-late.mp4", seconds: 10)]
        let lateBefore = HybridEngine.lateStartTotal
        for round in 0..<12 {
            let model = PlayerModel(preferences: makePrefs())
            model.isMuted = true
            let controller = window(model)
            model.open(files[round % 2])
            spin(Double(round % 4) * 0.004)
            controller.window?.close()
            spin(1.5)
            XCTAssertNil(model.engine, "round \(round): an engine appeared in a window that was already closed")
            XCTAssertFalse(model.isPlaying, "round \(round): a closed window is playing")
        }
        XCTAssertEqual(HybridEngine.lateStartTotal, lateBefore)
    }
}
