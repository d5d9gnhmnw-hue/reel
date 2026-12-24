import AppKit
import AVFoundation
import XCTest
@testable import Reel

/// Lane Z1, points 1 and 8: what Reel does by itself when the Mac sleeps and when the screen locks.
@MainActor
class HuntZ1Case: XCTestCase {
    /// Waits for `until`, with a generous limit.
    func spin(_ limit: Double = 30, until: () -> Bool) {
        let end = Date().addingTimeInterval(limit)
        while !until(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// A stretch in which something must not happen.
    func stand(_ seconds: Double = 1) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    func film(_ ext: String = "mkv", seconds: Double = 20) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("huntz1-film-\(Int(seconds)).\(ext)", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    func song() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        return try Fixtures.make("huntz1-song.mka", ["-map", "1:a", "-c:a", "aac"], seconds: 20)
    }

    func playing(_ url: URL, _ given: Preferences? = nil) -> PlayerModel {
        let preferences = given ?? Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: preferences)
        model.isMuted = true
        addTeardownBlock { @MainActor in model.shutdown() }
        model.open(url)
        spin { model.status == .ready && model.isPlaying && model.currentTime > 0.3 }
        XCTAssertTrue(model.isPlaying, "the fixture does not play")
        return model
    }
}

final class HuntZ1SleepTests: HuntZ1Case {
    override func tearDown() async throws { WorkspaceEventHub.shared.postForTesting(sleep: false) }

    private func sleepAndWake(_ model: PlayerModel, _ name: String) {
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        spin { !model.isPlaying }
        let asleepAt = model.currentTime
        XCTAssertLessThan(asleepAt, 15, "\(name): the sleep did not stop it")
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        stand()
        XCTAssertFalse(model.isPlaying, "\(name): the film plays after the wake")
        XCTAssertEqual(model.currentTime, asleepAt, accuracy: 0.3, "\(name): not at the same place")
        model.play()
        spin { model.currentTime > asleepAt + 0.5 }
        XCTAssertGreaterThan(model.currentTime, asleepAt + 0.4, "\(name): Play does not go on")
    }

    func testAnMKVStandsAfterTheWake() throws {
        let model = playing(try film("mkv"))
        XCTAssertTrue(model.engine is HybridEngine)
        sleepAndWake(model, "MKV")
    }

    func testAnMP4StandsAfterTheWake() throws {
        let model = playing(try film("mp4"))
        XCTAssertTrue(model.engine is NativeEngine)
        sleepAndWake(model, "MP4")
    }

    func testMusicGoesOnAfterTheWake() throws {
        let model = playing(try song())
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        stand(0.3)
        let asleepAt = model.currentTime
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        spin { model.isPlaying && model.currentTime > asleepAt + 0.5 }
        XCTAssertTrue(model.isPlaying)
        XCTAssertGreaterThan(model.currentTime, asleepAt + 0.4)
    }

    func testPlayPressedBetweenSleepAndWakeCounts() throws {
        for ext in ["mkv", "mp4"] {
            let model = playing(try film(ext))
            WorkspaceEventHub.shared.postForTesting(sleep: true)
            spin { !model.isPlaying }
            model.play()
            WorkspaceEventHub.shared.postForTesting(sleep: false)
            let at = model.currentTime
            spin { model.currentTime > at + 0.5 }
            XCTAssertTrue(model.isPlaying, ext)
            model.shutdown()
        }
    }

    /// Recording, streaming and casting: the window says so, and the engine goes on after the wake as before.
    func testAnEngineWhoseWindowIsBusyGoesOn() throws {
        final class Busy: PlaybackEngineDelegate {
            func engineDidBecomeReady(_ engine: PlaybackEngine) {}
            func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
            func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
            func engineDidReachEnd(_ engine: PlaybackEngine) {}
            func engine(_ engine: PlaybackEngine, didFail error: Error) {}
            func engineTracksDidChange(_ engine: PlaybackEngine) {}
            func engine(_ engine: PlaybackEngine, hdrNotice text: String) {}
            func engineAudioEnhancementAvailabilityDidChange(_ engine: PlaybackEngine) {}
            func engineGoesOnAfterSleep(_ engine: PlaybackEngine) -> Bool { true }
        }
        let engine = try HybridEngine(url: try film(), options: EngineOptions())
        defer { engine.shutdown() }
        let busy = Busy()
        engine.delegate = busy
        engine.load()
        engine.play()
        spin { engine.currentTime > 0.3 }
        engine.handleSystemWillSleep()
        XCTAssertTrue(engine.willPlayAfterWake)
        engine.handleSystemDidWake()
        let at = engine.currentTime
        spin { engine.currentTime > at + 0.5 }
        XCTAssertTrue(engine.isPlaying)
    }
}

final class HuntZ1ScreenTests: HuntZ1Case {
    private func locking(_ on: Bool) -> Preferences {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.pauseWhenScreenLocks = on
        return preferences
    }

    func testTheSwitchIsOffAtFirstAndIsKept() {
        let defaults = MemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        XCTAssertFalse(preferences.pauseWhenScreenLocks)
        preferences.pauseWhenScreenLocks = true
        XCTAssertTrue(Preferences(defaults: defaults).pauseWhenScreenLocks)
    }

    func testAFilmPausesOnceAndStaysPaused() throws {
        for ext in ["mkv", "mp4"] {
            let model = playing(try film(ext), locking(true))
            WorkspaceEventHub.shared.postAwayForTesting()
            spin { !model.isPlaying }
            XCTAssertFalse(model.isPlaying, ext)
            XCTAssertLessThan(model.currentTime, 15, "\(ext): only the end of the file stopped it")
            stand()
            XCTAssertFalse(model.isPlaying, "\(ext): it goes on by itself")
            model.play()
            spin { model.isPlaying }
            XCTAssertTrue(model.isPlaying, ext)
            model.shutdown()
        }
    }

    func testASleepingScreenAndAUserSwitchPause() throws {
        let model = playing(try film(), locking(true))
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            model.play()
            spin { model.isPlaying }
            NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared)
            spin { !model.isPlaying }
            XCTAssertFalse(model.isPlaying, name.rawValue)
            XCTAssertLessThan(model.currentTime, 15, "\(name.rawValue): only the end of the file stopped it")
        }
    }

    func testNothingPausesWhileTheSwitchIsOff() throws {
        let model = playing(try film(), locking(false))
        WorkspaceEventHub.shared.postAwayForTesting()
        stand(0.5)
        XCTAssertTrue(model.isPlaying)
    }

    func testMusicPlaysOn() throws {
        let model = playing(try song(), locking(true))
        WorkspaceEventHub.shared.postAwayForTesting()
        stand(0.5)
        XCTAssertTrue(model.isPlaying)
    }
}
