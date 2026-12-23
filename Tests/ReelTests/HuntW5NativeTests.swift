import AVFoundation
import XCTest
@testable import Reel

/// Lane W5: the player model and the native engine.
@MainActor
final class HuntW5NativeTests: XCTestCase {
    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func preferences() -> Preferences {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        return prefs
    }

    private func clip(_ name: String = "w5-30.mp4", seconds: Double = 30) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    private func ready(_ url: URL, _ prefs: Preferences, playlist: Playlist? = nil, autoplay: Bool = false) async throws -> PlayerModel {
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        model.open(url, playlist: playlist, autoplay: autoplay)
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return model
    }

    func testALoopedFileIsNotAtItsEndAnyMore() async throws {
        let url = try clip()
        for useLoop in [true, false] {
            let model = try await ready(url, preferences())
            defer { model.shutdown() }
            if useLoop { model.loopEnabled = true } else { model.playlist.repeatMode = .one }
            model.engineDidReachEnd(try XCTUnwrap(model.engine))
            XCTAssertFalse(model.reachedEnd, "a new pass: Play must not throw the viewer back to the start")
        }
    }

    func testTheEndOfACutShortFileIsNoResumePlace() async throws {
        let url = try clip()
        let prefs = preferences()
        let model = try await ready(url, prefs)
        defer { model.shutdown() }
        model.seek(to: 12)   // the file "ends" here, well before its stated length
        model.reachedEnd = true
        model.saveResumePoint()
        XCTAssertNil(prefs.savedPosition(for: url))
    }

    func testPlayFromOutsideAfterTheEndStartsOver() async throws {
        let url = try clip("w5-end.mkv")
        let model = try await ready(url, preferences())
        defer { model.shutdown() }
        model.seek(to: 20)
        model.reachedEnd = true
        model.play()   // Picture in Picture, the Play media key, a script
        XCTAssertEqual(model.currentTime, 0)
        XCTAssertFalse(model.reachedEnd)
    }

    func testClearingThePlaylistDoesNotBringItBack() async throws {
        let first = try clip(), second = try clip("w5-b.mp4", seconds: 4), third = try clip("w5-c.mp4", seconds: 4)
        let prefs = preferences()
        let model = try await ready(first, prefs, playlist: .explicit([first, second, third]))
        defer { model.shutdown() }
        XCTAssertNotNil(prefs.savedPlaylistData)
        model.clearPlaylist()
        XCTAssertNil(prefs.savedPlaylistData, "Clear Playlist")

        model.insertIntoPlaylist([second, third])
        XCTAssertNotNil(prefs.savedPlaylistData)
        model.removeFromPlaylist([second, third])
        XCTAssertNil(prefs.savedPlaylistData, "rows removed until one is left")
    }

    func testTheEndOfTheFileWaitsWhileTheKnobIsHeld() async throws {
        let first = try clip(), second = try clip("w5-b.mp4", seconds: 4)
        let model = try await ready(first, preferences(), playlist: .explicit([first, second]))
        defer { model.shutdown() }
        model.beginScrub()
        model.scrub(to: model.duration)
        model.engineDidReachEnd(try XCTUnwrap(model.engine))
        XCTAssertEqual(model.url, first, "nothing moves on under the drag")
        model.scrub(to: 5)
        model.endScrub()
        XCTAssertEqual(model.url, first)
        await wait(5) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "dragged back: it plays on")

        model.beginScrub()
        model.scrub(to: model.duration)
        model.engineDidReachEnd(try XCTUnwrap(model.engine))
        model.endScrub()
        XCTAssertEqual(model.url, second, "let go at the end: the next file")
    }

    func testAFileOpenedAgainStillStepsThroughItsFolder() async throws {
        let first = try clip("w5-walk1.mp4", seconds: 4)
        _ = try clip("w5-walk2.mp4", seconds: 4)
        let model = try await ready(first, preferences())
        defer { model.shutdown() }
        await wait(10) { !model.folderWalk.isEmpty }
        XCTAssertFalse(model.folderWalk.isEmpty)
        model.open(first, autoplay: false)
        await wait(10) { !model.folderWalk.isEmpty }
        XCTAssertFalse(model.folderWalk.isEmpty, "Previous and Next went dim")
    }

    // MARK: The place in the file survives a crash

    func testThePlaceIsKeptWhilePlayingAndOnPause() async throws {
        let url = try clip()
        let prefs = preferences()
        let saved = PlayerModel.placeSaveInterval
        PlayerModel.placeSaveInterval = 0.3
        defer { PlayerModel.placeSaveInterval = saved }
        let model = try await ready(url, prefs)
        defer { model.shutdown() }
        model.seek(to: 8)
        model.play()
        await wait(6) { prefs.savedPosition(for: url) != nil }
        XCTAssertNotNil(prefs.savedPosition(for: url), "while playing")
        PlayerModel.placeSaveInterval = 1000
        model.seek(to: 15)
        await wait(1)
        model.pause()
        await wait(3) { (prefs.savedPosition(for: url) ?? 0) >= 15 }
        XCTAssertGreaterThanOrEqual(prefs.savedPosition(for: url) ?? 0, 15, "on pause")
    }

    func testQuitBySignalKeepsThePlace() async throws {
        let url = try clip()
        let controller = WindowManager.shared.newWindow()
        let model = controller.model
        defer { controller.window?.close() }
        model.volume = 0
        model.open(url, autoplay: false)
        await wait(20) { model.status == .ready }
        model.seek(to: 9)
        model.preferences.savePosition(nil, for: url)
        QuitCleanup.run()
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? 0, 9, accuracy: 0.5)
        model.preferences.savePosition(nil, for: url)
    }

    // MARK: Network

    func testAReconnectGoesOnFromWhereItDroppedWithResumeOff() async throws {
        let prefs = preferences()
        prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(try XCTUnwrap(URL(string: "http://127.0.0.1:9/w5.mp4")), autoplay: false)
        model.showSampleReadouts(statistics: nil, system: nil, time: 100, duration: 600)
        XCTAssertTrue(model.networkPlaybackFailed(FFmpegError(-5, "read")))
        await wait(10) { model.fallbackSeek == 100 }
        XCTAssertEqual(model.fallbackSeek, 100)
    }

    // MARK: The native engine

    private func native(_ url: URL) async throws -> NativeEngine {
        let engine = NativeEngine(url: url, info: try MediaProbe.probe(url))
        engine.volume = 0
        engine.load()
        await wait(20) { engine.canStartAtHostTime }
        try reelSkipUnless(engine.canStartAtHostTime, "AVFoundation did not load the clip")
        return engine
    }

    func testPlayFromTheSmallWindowIsNoticed() async throws {
        let engine = try await native(try clip())
        defer { engine.shutdown() }
        engine.rate = 1.5
        XCTAssertEqual(engine.player.defaultRate, 1.5, "the small window's own Play keeps the speed")
        engine.player.play()   // what AVKit does for a player layer
        await wait(5) { engine.isPlaying }
        XCTAssertTrue(engine.isPlaying)
    }

    func testATimedStartDoesNotLeaveWaitingSwitchedOff() async throws {
        let engine = try await native(try clip())
        defer { engine.shutdown() }
        engine.startPlaying(atHostTime: CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.3, preferredTimescale: 90_000)))
        await wait(5) { engine.player.automaticallyWaitsToMinimizeStalling }
        XCTAssertTrue(engine.player.automaticallyWaitsToMinimizeStalling)
    }

    func testAShortLoopIsNotTakenForAStalledFile() async throws {
        final class Delegate: PlaybackEngineDelegate {
            var failed = false
            func engineDidBecomeReady(_ engine: PlaybackEngine) {}
            func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
            func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
            func engineDidReachEnd(_ engine: PlaybackEngine) {}
            func engine(_ engine: PlaybackEngine, didFail error: Error) { failed = true }
            func engineTracksDidChange(_ engine: PlaybackEngine) {}
        }
        let saved = NativeEngine.silenceLimit
        NativeEngine.silenceLimit = 2.5
        defer { NativeEngine.silenceLimit = saved }
        let delegate = Delegate()
        let engine = try await native(try clip())
        engine.delegate = delegate
        defer { engine.shutdown() }
        engine.play()
        await wait(1.5) { false }
        XCTAssertGreaterThan(engine.currentTime, 0.3)
        engine.player.rate = 0
        engine.seek(to: 0)   // a loop is back at its start when the check looks
        await wait(2.5) { false }
        XCTAssertFalse(delegate.failed)
    }

    // MARK: Let go at the end

    private func knobStaysAtTheEnd(_ name: String) async throws {
        let model = try await ready(try clip(name), preferences())
        defer { model.shutdown() }
        model.play()
        await wait(8) { model.isPlaying && model.currentTime > 0.5 }
        model.beginScrub()
        model.scrub(to: model.duration)
        await wait(8) { !model.isPlaying }
        await wait(0.5)
        model.endScrub()
        await wait(1)
        XCTAssertEqual(model.displayTime, model.duration, accuracy: 0.5, "the knob jumped back to where the drag began")
    }

    func testTheKnobStaysAtTheEndOfAnMP4() async throws { try await knobStaysAtTheEnd("w5-30.mp4") }
    func testTheKnobStaysAtTheEndOfAnMKV() async throws { try await knobStaysAtTheEnd("w5-end.mkv") }

    // MARK: Play from the small window after the end

    private func ended(_ model: PlayerModel) async throws -> AVPlayer {
        model.seek(to: 13)
        model.play()
        await wait(10) { model.reachedEnd && !model.isPlaying }
        XCTAssertTrue(model.reachedEnd)
        await wait(0.5)
        return try XCTUnwrap((model.engine as? NativeEngine)?.player)
    }

    func testPlayAtTheEndFromTheSmallWindowDoesNotStickAsPlaying() async throws {
        let model = try await ready(try clip("w5-14.mp4", seconds: 14), preferences())
        defer { model.shutdown() }
        let player = try await ended(model)
        player.play()   // AVKit's small window, no jump to the start first
        await wait(2) { false }
        XCTAssertFalse(model.isPlaying && player.rate == 0, "shown as playing while the player stands at the end")
    }

    func testAReplayFromTheSmallWindowIsANewPass() async throws {
        let model = try await ready(try clip("w5-14.mp4", seconds: 14), preferences())
        defer { model.shutdown() }
        let player = try await ended(model)
        await player.seek(to: .zero)
        player.play()
        await wait(8) { model.isPlaying && model.currentTime > 1.5 }
        XCTAssertFalse(model.reachedEnd)
        model.togglePlayPause()
        let paused = model.currentTime
        model.togglePlayPause()
        XCTAssertEqual(model.currentTime, paused, accuracy: 0.3, "thrown back to the start")
    }

    func testAnOrdinaryEndStaysTheEnd() async throws {
        let model = try await ready(try clip("w5-14.mp4", seconds: 14), preferences())
        defer { model.shutdown() }
        for round in 0..<12 {
            model.seek(to: 13.4)
            model.play()
            await wait(6) { model.reachedEnd && !model.isPlaying }
            await wait(0.3)
            XCTAssertTrue(model.reachedEnd && !model.isPlaying, "round \(round): at \(model.currentTime)")
        }
    }

    // MARK: Clear Playlist with only the folder queued

    func testClearingAFolderQueueForgetsTheOlderSavedList() async throws {
        let source = try clip("w5-14.mp4", seconds: 14), other = try clip()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-w5-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let episodes = ["Show S01E01.mp4", "Show S01E02.mp4"].map { folder.appendingPathComponent($0) }
        for url in episodes { try FileManager.default.copyItem(at: source, to: url) }
        let prefs = preferences()
        prefs.queueNextEpisodes = true
        let model = try await ready(other, prefs)
        defer { model.shutdown() }
        prefs.savedPlaylistData = PlaylistStore.encode(.explicit([other, source]))
        model.open(episodes[0], autoplay: false)
        await wait(10) { model.playlist.count == 2 && model.playlist.isAutoQueued }
        XCTAssertFalse(model.playlist.isExplicit)
        XCTAssertNotNil(prefs.savedPlaylistData)
        model.clearPlaylist()
        XCTAssertNil(prefs.savedPlaylistData, "the old list is back at the next launch")
    }
}
