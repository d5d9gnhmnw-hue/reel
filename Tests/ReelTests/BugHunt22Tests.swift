import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Round 22 (0.1.26 work).
@MainActor
final class BugHunt22AudioDelayTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, didFail error: Error) {}
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }
    private let events = Events()

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// GOP of 0.5 s (the common case); 20 s long so a +5 s delay has room.
    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("bh22-gop15.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-keyint_min", "15", "-sc_threshold", "0", "-c:a", "aac"], seconds: 20)
    }

    private func engine(_ url: URL) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.delegate = events
        e.load()
        spin(6) { e.diagnostics.audioBuffers > 0 }
        return e
    }

    /// A positive audio delay above the 1 s look-back: after a seek the sound that belongs at the target starts at the target (no
    /// silence for the part of the delay above 1 s), the picture resumes as fast as without a delay, and the sound has no hole where
    /// the look-back hands over to the main reader.
    func testALargePositiveAudioDelayLeavesNoSilenceAfterASeekAndResumesAtOnce() throws {
        let e = try engine(try clip())
        for delay in [0.0, 0.5, 2.0, 5.0] {
            e.audioDelay = delay
            e.play()
            spin(3) { e.currentTime > 1.0 }
            var worstGap = 0.0, worstResume = 0.0, worstHole = 0.0
            for target in [8.3, 12.6, 9.05] {
                e.seek(to: target)
                let started = Date()
                spin(4) { e.currentTime > target + 0.15 }
                worstResume = max(worstResume, Date().timeIntervalSince(started))
                spin(4) { e.firstAudioTimestamp.map { $0 > target - 0.1 } ?? false }
                let first = try XCTUnwrap(e.firstAudioTimestamp)
                worstGap = max(worstGap, first - target)
                spin(1.5)
                worstHole = max(worstHole, (e.audioPlacement?.largestGap ?? 0))
            }
            print("BH22 delay \(delay): worst resume \(String(format: "%.3f", worstResume)) s, worst first-sound gap \(String(format: "%.3f", worstGap)) s, worst hole \(String(format: "%.3f", worstHole)) s")
            XCTAssertLessThan(worstGap, 0.06, "delay \(delay): first sound lands at the seek target (worst gap \(worstGap) s)")
            XCTAssertLessThan(worstResume, 1.0, "delay \(delay): picture resumes within a second (worst \(worstResume) s)")
            XCTAssertLessThan(worstHole, 0.03, "delay \(delay): no hole in the sound (worst \(worstHole) s)")
        }
        e.shutdown()
    }

    /// The same when the delay is changed while playing or a switch restarts the audio.
    func testAnAudioRestartWithALargeDelayHasSoundFromTheFirstMoment() throws {
        let e = try engine(try clip())
        e.audioDelay = 4.0
        e.play()
        spin(4) { e.currentTime > 6.0 }
        e.setAudioEnhancement(night: true, dialogue: false)
        spin(4) { e.firstAudioTimestamp != nil && (e.audioPlacement?.count ?? 0) > 2 }
        let restartAt = try XCTUnwrap(e.firstAudioTimestamp)
        XCTAssertLessThan(restartAt - e.currentTime, 0.4, "sound is back at the playhead: first buffer \(restartAt), playhead \(e.currentTime)")
        e.shutdown()
    }
}



// MARK: - Volume boost (0.1.25)

@MainActor
final class BugHunt22VolumeTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func model(volume: Double = 1) -> (PlayerModel, Preferences) {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.volume = volume
        return (PlayerModel(preferences: prefs), prefs)
    }

    /// Repeated 5 % steps are sums of binary fractions: 0.3 minus six steps is 5e-17, not zero, so the level showed "0%" with the
    /// speaker icon of a quiet-but-audible level and Mute treated it as audible; 20 steps up from zero is 1.0000000000000002.
    func testKeyStepsLandOnExactLevels() {
        let (m, _) = model(volume: 0.3)
        for _ in 0..<6 { m.adjustVolume(by: -0.05) }
        XCTAssertEqual(m.volume, 0, "six steps down from 30 % is exactly zero")
        XCTAssertEqual(m.hud?.symbol, "speaker.slash.fill")
        for _ in 0..<20 { m.adjustVolume(by: 0.05) }
        XCTAssertEqual(m.volume, 1, "twenty steps up from zero is exactly 100 %")
        for _ in 0..<19 { m.adjustVolume(by: 0.05) }
        XCTAssertEqual(m.volume, 1.95, accuracy: 1e-12)
        m.adjustVolume(by: 0.05)
        XCTAssertEqual(m.volume, 2)
        m.adjustVolume(by: 0.05)
        XCTAssertEqual(m.volume, 2)
        XCTAssertEqual(m.hud?.text, "200%")
    }

    /// The slider cannot be dropped on 100 % exactly with a mouse; a level that is a hair above it used to install the boost (and
    /// restart the sound) while the slider still showed "100 percent". Within one percent of full counts as full.
    func testTheSliderSnapsToFullVolumeNearTheMark() {
        let (m, prefs) = model()
        for value in [0.995, 1.003, 1.0099, 0.9901] {
            m.volume = value
            XCTAssertEqual(m.volume, 1, "\(value)")
            XCTAssertEqual(prefs.volume, 1)
        }
        m.volume = 1.02
        XCTAssertEqual(m.volume, 1.02, accuracy: 1e-12)
        m.volume = 0.98
        XCTAssertEqual(m.volume, 0.98, accuracy: 1e-12)
    }

    /// A drag across 100 % in both directions on the extended engine: one restart after the drag stops (not one per step), the
    /// playhead never jumps, the level ends where the slider ended.
    func testADragAcrossFullVolumeRestartsTheSoundOnceAndNeverMovesThePlayhead() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh22-drag.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 20)
        let e = try HybridEngine(url: url, options: EngineOptions())
        e.load()
        spin(6) { e.diagnostics.audioBuffers > 0 }
        e.play()
        spin(4) { e.currentTime > 1.0 }
        for (from, to) in [(0.6, 1.6), (1.6, 0.6)] {
            var sessions = Set<ObjectIdentifier>()
            var previous = e.currentTime, worstBack = 0.0, worstForward = 0.0, last = Date()
            func watch() {
                if let p = e.audioPlacement { sessions.insert(ObjectIdentifier(p)) }
                let now = e.currentTime, wall = Date().timeIntervalSince(last)
                last = Date()
                worstBack = max(worstBack, previous - now)
                worstForward = max(worstForward, now - previous - wall - 0.1)
                previous = now
            }
            watch()
            for i in 0...100 {
                e.volume = Float(from + (to - from) * Double(i) / 100)
                spin(0.015)
                watch()
            }
            let dragEnd = Date()
            while Date().timeIntervalSince(dragEnd) < 1.5 { spin(0.02); watch() }
            XCTAssertLessThanOrEqual(sessions.count, 2, "drag \(from) to \(to): at most one restart (\(sessions.count) sessions)")
            XCTAssertLessThan(worstBack, 0.05, "the playhead never goes back")
            XCTAssertLessThan(worstForward, 0.4, "the playhead never jumps ahead (\(worstForward))")
            XCTAssertEqual(e.volume, Float(to), accuracy: 1e-6)
            XCTAssertEqual(e.enhancementBox.volumeBoost, max(1, to), accuracy: 1e-6)
            XCTAssertTrue(e.isPlaying)
        }
        e.shutdown()
    }

    /// The same drag on the system player: the tap follows the final level, the playhead keeps moving.
    func testADragAcrossFullVolumeOnTheNativeEngineEndsWithTheRightTap() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh22-drag.m4a", ["-map", "1:a", "-c:a", "aac", "-b:a", "192k"], seconds: 20)
        let e = NativeEngine(url: url, info: nil)
        e.load()
        e.play()
        spin(4) { e.currentTime > 1.0 }
        for (from, to, tap) in [(0.6, 1.6, true), (1.6, 0.6, false), (0.9, 1.1, true), (1.1, 1.0, false)] {
            let before = e.currentTime
            for i in 0...60 {
                e.volume = Float(from + (to - from) * Double(i) / 60)
                spin(0.015)
            }
            spin(2) { e.hasEnhancementTap == tap }
            XCTAssertEqual(e.hasEnhancementTap, tap, "drag \(from) to \(to)")
            XCTAssertGreaterThan(e.currentTime, before + 0.5, "playback kept going")
            XCTAssertTrue(e.isPlaying)
        }
        e.shutdown()
    }

    /// A boosted level fades with the sleep timer without restarting the sound for every step of the fade.
    func testTheSleepFadeAtOneHundredFiftyPercentRestartsTheSoundAtMostTwice() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh22-fade.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 20)
        let (m, _) = model(volume: 1.5)
        m.open(url, autoplay: true)
        spin(8) { m.isPlaying }
        let e = try XCTUnwrap(m.engine as? HybridEngine)
        var sessions = Set<ObjectIdentifier>()
        for step in 0...100 {
            m.sleepFade = SleepTimer.fadeFactor(secondsLeft: 10 - Double(step) / 10)
            spin(0.1)
            if let p = e.audioPlacement { sessions.insert(ObjectIdentifier(p)) }
        }
        m.sleepFade = 1
        spin(1)
        XCTAssertLessThanOrEqual(sessions.count, 3, "restarts during a 10 s fade from 150 %: \(sessions.count - 1)")
        m.shutdown()
    }

    /// The remembered level (180 %) is what the next window and the next file start with, and the engine gets it.
    func testARememberedBoostReachesTheNextFileAndASecondWindow() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh22-remember.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let prefs = Preferences(defaults: MemoryDefaults())
        let first = PlayerModel(preferences: prefs)
        first.open(url, autoplay: false)
        spin(6) { first.status == .ready }
        first.volume = 1.8
        let second = PlayerModel(preferences: prefs)
        XCTAssertEqual(second.volume, 1.8, accuracy: 1e-9, "a second window starts at the remembered level")
        second.open(url, autoplay: false)
        spin(6) { second.status == .ready }
        XCTAssertEqual(Double(try XCTUnwrap(second.engine).volume), 1.8, accuracy: 1e-6)
        first.open(url, autoplay: false)   // the next file in the same window
        spin(6) { first.status == .ready }
        XCTAssertEqual(Double(try XCTUnwrap(first.engine).volume), 1.8, accuracy: 1e-6)
        first.shutdown(); second.shutdown()
    }

    /// The model's level with the sleep fade applied to a boosted level: the fade multiplies the whole level, the setting is untouched.
    func testMuteAndUnmuteAtOneHundredFiftyKeepTheBoost() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh22-mute.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let (m, _) = model(volume: 1.5)
        m.open(url, autoplay: false)
        spin(6) { m.status == .ready }
        let e = try XCTUnwrap(m.engine as? HybridEngine)
        m.toggleMute()
        XCTAssertTrue(e.isMuted)
        XCTAssertEqual(m.volume, 1.5)
        XCTAssertEqual(e.enhancementBox.volumeBoost, 1.5, "muting does not touch the boost")
        m.toggleMute()
        XCTAssertFalse(e.isMuted)
        XCTAssertEqual(m.hud?.text, "150%")
        XCTAssertEqual(m.volume, 1.5)
        m.shutdown()
    }

    /// A stream the system player gives no audio track to: the boost does nothing, so the slider stops at 100 % and the window says why.
    func testAStreamCannotBeBoostedAndTheSliderStopsAtFullVolume() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let dir = Fixtures.dir.appendingPathComponent("hls22-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let make = Process()
        make.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        make.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                          "-af", "volume=0.01", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-t", "6",
                          "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", dir.appendingPathComponent("index.m3u8").path]
        try make.run()
        make.waitUntilExit()
        try reelSkipUnless(make.terminationStatus == 0, "ffmpeg could not build an HLS fixture")
        let port = 20_000 + Int(ProcessInfo.processInfo.processIdentifier) % 20_000   // parallel test runs on one Mac must not share a port
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1", "-d", dir.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        spin(1.0)
        let (m, prefs) = model(volume: 1.8)
        prefs.engineMode = .native   // by default a stream goes to Reel's own player, where the boost works; this is the system player
        m.open(URL(string: "http://127.0.0.1:\(port)/index.m3u8")!, autoplay: true)
        // The notice leaves the window by itself after a few seconds, and on a busy machine playback can start later than that, so the
        // test watches for the notice while it waits instead of looking for it afterwards.
        var sawNotice = false
        spin(20) {
            if m.hud?.text == "This video cannot be played louder than 100%" { sawNotice = true }
            return m.audioEnhancementUnavailableReason != nil && m.isPlaying && sawNotice
        }
        try reelSkipUnless(m.audioEnhancementUnavailableReason != nil, "the stream did not open here")
        XCTAssertEqual(m.volumeCeiling, 1, "no gain can be added to a stream")
        XCTAssertEqual(m.effectiveVolume, 1)
        XCTAssertEqual(m.volume, 1.8, "the remembered level is kept for the next video")
        XCTAssertEqual(prefs.volume, 1.8)
        XCTAssertTrue(sawNotice, "the window said why the boost does nothing")
        m.adjustVolume(by: 0.05)
        XCTAssertEqual(m.volume, 1, "a key press cannot go above 100 % here")
        XCTAssertEqual(m.hud?.text, "100%")
        m.shutdown()
    }
}


// MARK: - Sleep timer (0.1.25)

@MainActor
final class BugHunt22SleepTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private final class ClockBox { var now = Date(timeIntervalSince1970: 3_000_000) }

    private func clip(_ name: String, seconds: Double = 12) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: seconds)
    }

    private func playingModel(_ url: URL) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.volume = 0.7
        let m = PlayerModel(preferences: prefs)
        m.open(url, autoplay: true)
        spin(8) { m.isPlaying && m.currentTime > 0.3 }
        return m
    }

    override func tearDown() {
        // The shared hub must not stay asleep for the tests that follow.
        if WorkspaceEventHub.shared.isAsleep { WorkspaceEventHub.shared.postForTesting(sleep: false) }
        SleepTimer.shared.start(nil)
        SleepTimer.shared.targets = { WindowManager.shared.controllers.map { $0.model } }
    }

    /// The Mac slept through the deadline. Reel's own player had stopped for the sleep (it is not "playing" while the Mac is out), so the
    /// timer found nothing to pause and the wake started the video again: the sleep timer had run out and the video played on.
    func testAWakeAfterTheDeadlineDoesNotLetTheVideoPlayOn() throws {
        for tickFirst in [true, false] {
            let m = playingModel(try clip("bh22-wake.mkv"))
            XCTAssertTrue(m.isPlaying)
            let clock = ClockBox()
            let timer = SleepTimer(now: { clock.now }, targets: { [m] }, drivesItself: false)
            timer.start(.minutes(15), in: m)
            WorkspaceEventHub.shared.postForTesting(sleep: true)
            spin(1) { !m.isPlaying }
            XCTAssertFalse(m.isPlaying, "the player stops for the sleep")
            clock.now = clock.now.addingTimeInterval(3 * 3600)
            if tickFirst { timer.tick() }
            WorkspaceEventHub.shared.postForTesting(sleep: false)
            if !tickFirst { spin(1.5) { m.isPlaying }; timer.tick() }
            spin(2.5)
            XCTAssertFalse(m.isPlaying, "tick first \(tickFirst): paused after the wake")
            XCTAssertEqual(timer.firedCount, 1, "fires once")
            timer.tick()
            XCTAssertEqual(timer.firedCount, 1, "and never twice")
            XCTAssertEqual(m.sleepFade, 1)
            XCTAssertEqual(Double(try XCTUnwrap(m.engine).volume), 0.7, accuracy: 1e-6, "the volume setting is back")
            m.shutdown()
        }
    }

    /// A video the viewer paused before the timer ran out: the timer fires at its time and finds nothing to pause (no message, no second pause).
    func testAPausedWindowWhenTheTimerRunsOutIsLeftAlone() {
        let a = SleepTimerTests.Window(playing: false)
        let timer = SleepTimer(now: { Date(timeIntervalSince1970: 0) }, targets: { [a] }, drivesItself: false)
        var now = Date(timeIntervalSince1970: 0)
        timer.now = { now }
        timer.start(.minutes(15), in: a)
        for second in stride(from: 0.0, through: 15 * 60 + 1, by: 1) {
            now = Date(timeIntervalSince1970: second)
            timer.tick()
        }
        XCTAssertEqual(timer.firedCount, 1)
        XCTAssertEqual(a.pauses, 0)
        XCTAssertEqual(a.fade, 1)
        XCTAssertFalse(a.messages.contains("Sleep timer: paused"), "nothing was paused, so nothing is announced")
        XCTAssertFalse(timer.isRunning)
    }

    /// Set while nothing plays (no window at all): runs and spends itself without trouble; End of Current Video needs a window.
    func testSetWhileNothingPlaysIsHarmless() {
        var now = Date(timeIntervalSince1970: 0)
        let timer = SleepTimer(now: { now }, targets: { [] }, drivesItself: false)
        timer.start(.minutes(15))
        XCTAssertEqual(timer.secondsLeft, 900)
        now = Date(timeIntervalSince1970: 901)
        timer.tick()
        XCTAssertEqual(timer.firedCount, 1)
        XCTAssertFalse(timer.isRunning)
        timer.start(.endOfVideo)
        XCTAssertFalse(timer.isRunning, "no window, nothing to wait for")
    }

    /// Keep Watching pressed twice (a double click, or the pill still on screen for a frame) adds the time once.
    func testKeepWatchingPressedRepeatedlyAddsTheTimeOnce() {
        var now = Date(timeIntervalSince1970: 0)
        let w = SleepTimerTests.Window()
        let timer = SleepTimer(now: { now }, targets: { [w] }, drivesItself: false)
        timer.start(.minutes(15), in: w)
        now = Date(timeIntervalSince1970: 15 * 60 - 30)
        timer.tick()
        timer.noteInteraction()
        timer.keepWatching()
        timer.keepWatching()
        timer.keepWatching()
        XCTAssertEqual(timer.secondsLeft, 30 + 15 * 60, "one extension of the same amount")
        // Outside the last minute the call does nothing at all.
        timer.keepWatching()
        XCTAssertEqual(timer.secondsLeft, 30 + 15 * 60)
    }

    /// The viewer jumps back in the last seconds of an End of Current Video countdown: the fade climbs back, nothing fires.
    func testSeekingBackInTheLastSecondsBringsTheVolumeBack() {
        let w = SleepTimerTests.Window(left: 8)
        var now = Date(timeIntervalSince1970: 0)
        let timer = SleepTimer(now: { now }, targets: { [w] }, drivesItself: false)
        timer.start(.endOfVideo, in: w)
        for _ in 0..<50 { now = now.addingTimeInterval(0.1); w.left! -= 0.1; timer.tick() }
        XCTAssertLessThan(w.fade, 0.2, "deep in the fade")
        w.left = 120   // jumped back
        for _ in 0..<15 { now = now.addingTimeInterval(0.1); timer.tick() }
        XCTAssertEqual(w.fade, 1, accuracy: 1e-9)
        XCTAssertEqual(timer.firedCount, 0)
        XCTAssertTrue(timer.isRunning)
    }

    /// Closing a window in the middle of the fade: the others carry on and the timer pauses what is left; the closed one is not touched again.
    func testAWindowClosingDuringTheFadeLeavesTheOthersFading() {
        let a = SleepTimerTests.Window(), b = SleepTimerTests.Window()
        var list: [SleepTimerTests.Window] = [a, b]
        var now = Date(timeIntervalSince1970: 0)
        let timer = SleepTimer(now: { now }, targets: { list }, drivesItself: false)
        timer.start(.minutes(15), in: a)
        now = Date(timeIntervalSince1970: 15 * 60 - 5)
        timer.tick()
        let aFades = a.fades.count
        list = [b]
        for _ in 0..<52 { now = now.addingTimeInterval(0.1); timer.tick() }
        XCTAssertEqual(a.fades.count, aFades, "the closed window gets nothing more")
        XCTAssertEqual(b.pauses, 1)
        XCTAssertEqual(b.fade, 1)
        XCTAssertEqual(timer.firedCount, 1)
    }

    /// Quitting or closing mid-fade can never leave a lowered volume behind: the fade lives on the window, the stored volume is never written.
    func testTheStoredVolumeIsNeverLoweredByTheFade() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.volume = 0.7
        let m = PlayerModel(preferences: prefs)
        m.sleepFade = 0.1
        XCTAssertEqual(prefs.volume, 0.7)
        XCTAssertEqual(m.volume, 0.7)
        let defaults = MemoryDefaults()
        let p2 = Preferences(defaults: defaults)
        let m2 = PlayerModel(preferences: p2)
        m2.volume = 0.8
        m2.sleepFade = 0.05
        m2.adjustVolume(by: 0.05)
        XCTAssertEqual(defaults.double(forKey: "volume"), 0.85, accuracy: 1e-9, "what is stored is the setting, not the faded level")
    }

    /// End of Current Video with an A–B loop running: the loop would repeat for ever, so the video ends where the loop would start over.
    func testEndOfCurrentVideoStopsAtTheEndOfAnABLoop() throws {
        let m = playingModel(try clip("bh22-loop.mkv", seconds: 20))
        m.abLoop.a = 1
        m.abLoop.b = 3
        m.seek(to: 1.2)
        spin(1.5) { m.currentTime > 1.3 }
        SleepTimer.shared.targets = { [m] }
        SleepTimer.shared.start(.endOfVideo, in: m)
        XCTAssertEqual(try XCTUnwrap(m.sleepSecondsLeft), 3 - m.currentTime, accuracy: 0.3, "the countdown runs to the loop's end, not the file's")
        spin(6) { !m.isPlaying }
        XCTAssertFalse(m.isPlaying, "stopped at B")
        XCTAssertEqual(m.currentTime, 3, accuracy: 0.6)
        XCTAssertEqual(SleepTimer.shared.firedCount >= 1, true)
        m.shutdown()
    }

    /// End of Current Video with Loop on stops at the end instead of starting over.
    func testEndOfCurrentVideoWithLoopFileStopsAtTheEnd() throws {
        let m = playingModel(try clip("bh22-loopfile.mkv", seconds: 4))
        m.loopEnabled = true
        SleepTimer.shared.targets = { [m] }
        SleepTimer.shared.start(.endOfVideo, in: m)
        spin(8) { !m.isPlaying }
        XCTAssertFalse(m.isPlaying)
        spin(1.5)
        XCTAssertFalse(m.isPlaying, "did not start over")
        XCTAssertGreaterThan(m.currentTime, 3.0)
        m.shutdown()
    }

    /// The menu is as wide for "Time left: 1:04:09" as for anything else in it: the widest line is a fixed title.
    func testTheTimeLeftLineNeverWidensTheMenu() {
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let fixed = ["Off", "15 Minutes", "30 Minutes", "45 Minutes", "60 Minutes", "90 Minutes", "End of Current Video"].map(width).max() ?? 0
        let worst = ["0:00", "88:88", "8:88:88", "88:88:88"].map { width("Time left: \($0)") }.max() ?? 0
        XCTAssertLessThanOrEqual(worst, fixed, "the countdown (\(worst) pt) fits inside the widest fixed title (\(fixed) pt)")
    }
}
