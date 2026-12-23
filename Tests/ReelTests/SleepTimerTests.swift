import XCTest
@testable import Reel

/// The sleep timer (0.1.25): driven by a clock the tests move by hand, with stand-in windows (and real player models for the wiring).
@MainActor
final class SleepTimerTests: XCTestCase {
    final class Window: SleepTimerTarget {
        var playing: Bool
        var left: Double?
        var token = 1
        var fade = 1.0
        var fades: [Double] = []
        var offer = false
        var pauses = 0
        var messages: [String] = []
        var userVolume = 0.8
        init(playing: Bool = true, left: Double? = 3600) { self.playing = playing; self.left = left }
        var sleepIsPlaying: Bool { playing }
        var sleepSecondsLeft: Double? { left }
        var sleepVideoToken: Int { token }
        func sleepSetFade(_ factor: Double) { fade = factor; fades.append(factor) }
        func sleepPause() { pauses += 1; playing = false }
        func sleepShow(symbol: String, text: String, duration: TimeInterval) { messages.append(text) }
        func sleepSetOffer(_ visible: Bool) { offer = visible }
        /// What reaches the speakers: the viewer's volume times the fade.
        var audible: Double { userVolume * fade }
    }

    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var windows: [Window] = []

    private func makeTimer(windows count: Int = 1) -> SleepTimer {
        windows = (0..<count).map { _ in Window() }
        clock = Date(timeIntervalSince1970: 1_000_000)
        return SleepTimer(now: { [unowned self] in self.clock }, targets: { [unowned self] in self.windows }, drivesItself: false)
    }

    private func advance(_ timer: SleepTimer, by seconds: Double, step: Double = 0.1) {
        var left = seconds
        while left > 1e-9 {
            let d = min(step, left)
            clock = clock.addingTimeInterval(d)
            for w in windows where w.left != nil && w.playing { w.left = max(0, w.left! - d) }
            timer.tick()
            left -= d
        }
    }

    // MARK: Firing, fade, restore

    func testFiresAfterTheChosenMinutesAndPausesEveryWindowWithoutClosingAnything() {
        for minutes in SleepTimer.minuteChoices {
            let timer = makeTimer(windows: 3)
            windows[2].playing = false      // one window was already paused
            timer.start(.minutes(minutes), in: windows[0])
            XCTAssertEqual(timer.secondsLeft, minutes * 60)
            advance(timer, by: Double(minutes * 60) - 5, step: 5)
            XCTAssertTrue(windows.allSatisfy { $0.pauses == 0 }, "not before the time (\(minutes) min)")
            XCTAssertTrue(timer.isRunning)
            advance(timer, by: 5.2, step: 0.1)
            XCTAssertEqual(windows.map(\.pauses), [1, 1, 0], "\(minutes) min: the two playing windows pause, the paused one is left alone")
            XCTAssertFalse(timer.isRunning, "the timer is spent")
            XCTAssertNil(timer.secondsLeft)
            XCTAssertEqual(timer.firedCount, 1)
            XCTAssertEqual(windows[0].messages.last, "Sleep timer: paused")
            XCTAssertEqual(windows[0].fade, 1, "the volume setting is back")
            XCTAssertEqual(windows[0].audible, 0.8, accuracy: 1e-9)
        }
    }

    func testTheFadeCurve() {
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: 60), 1)
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: 10), 1)
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: 5), 0.25, accuracy: 1e-12)
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: 0), 0)
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: -3), 0)
        XCTAssertEqual(SleepTimer.fadeFactor(secondsLeft: .nan), 1)
        var previous = 1.0
        for tenth in stride(from: 100, through: 0, by: -1) {
            let f = SleepTimer.fadeFactor(secondsLeft: Double(tenth) / 10)
            XCTAssertLessThanOrEqual(f, previous + 1e-12, "falls steadily")
            XCTAssertLessThan(previous - f, 0.2 + 1e-9, "no step of more than 0.02 s worth of curve is a jump")
            previous = f
        }
    }

    func testTheVolumeFadesOverTheLastTenSecondsOnlyAndComesBack() {
        let timer = makeTimer()
        timer.start(.minutes(15), in: windows[0])
        advance(timer, by: 15 * 60 - 10.5, step: 0.5)
        XCTAssertEqual(windows[0].fade, 1, "no fade before the last 10 seconds")
        XCTAssertFalse(windows[0].fades.contains { $0 < 1 })
        advance(timer, by: 5.5, step: 0.1)          // 5 s to go
        XCTAssertEqual(windows[0].fade, 0.25, accuracy: 0.03)
        XCTAssertEqual(windows[0].audible, 0.8 * 0.25, accuracy: 0.03)
        advance(timer, by: 5.2, step: 0.1)
        XCTAssertEqual(windows[0].pauses, 1)
        XCTAssertEqual(windows[0].fade, 1, "restored once paused, so the next play is at the viewer's volume")
        XCTAssertEqual(windows[0].fades.min() ?? 1, 0, accuracy: 0.1, "it really went down to (almost) silence first")
        let down = windows[0].fades.dropLast()
        XCTAssertTrue(zip(down, down.dropFirst()).allSatisfy { $0 >= $1 - 1e-12 }, "monotonic on the way down")
    }

    // MARK: Cancel, extend, warning

    func testOffCancelsAtOnceAndPutsTheVolumeBack() {
        let timer = makeTimer()
        timer.start(.minutes(30), in: windows[0])
        advance(timer, by: 30 * 60 - 6, step: 1)
        XCTAssertLessThan(windows[0].fade, 1, "in the middle of the fade")
        timer.start(nil)
        XCTAssertFalse(timer.isRunning)
        XCTAssertEqual(windows[0].fade, 1)
        advance(timer, by: 60, step: 1)
        XCTAssertEqual(windows[0].pauses, 0, "nothing fires after Off")
        XCTAssertNil(timer.secondsLeft)
    }

    func testTheWarningComesOnceOneMinuteBefore() {
        let timer = makeTimer()
        timer.start(.minutes(15), in: windows[0])
        advance(timer, by: 15 * 60 - 61, step: 1)
        XCTAssertFalse(windows[0].messages.contains("Pausing in 1 minute"))
        advance(timer, by: 2, step: 0.5)
        XCTAssertEqual(windows[0].messages.filter { $0 == "Pausing in 1 minute" }.count, 1)
        advance(timer, by: 30, step: 0.5)
        XCTAssertEqual(windows[0].messages.filter { $0 == "Pausing in 1 minute" }.count, 1, "only once")
    }

    func testAKeyOrClickInTheLastMinuteOffersKeepWatchingAndItExtendsByTheSameAmount() {
        let timer = makeTimer()
        timer.start(.minutes(30), in: windows[0])
        timer.noteInteraction()
        XCTAssertFalse(windows[0].offer, "an early key press offers nothing")
        advance(timer, by: 30 * 60 - 40, step: 1)
        XCTAssertFalse(windows[0].offer)
        timer.noteInteraction()
        XCTAssertTrue(windows[0].offer)
        XCTAssertTrue(timer.isOffering)
        timer.keepWatching()
        XCTAssertFalse(windows[0].offer)
        XCTAssertFalse(timer.isOffering)
        XCTAssertEqual(timer.secondsLeft, 40 + 30 * 60, "the same 30 minutes on top of what was left")
        XCTAssertEqual(windows[0].pauses, 0)
        advance(timer, by: 40 + 30 * 60 - 58, step: 1)
        XCTAssertEqual(windows[0].pauses, 0)
        XCTAssertEqual(windows[0].messages.filter { $0 == "Pausing in 1 minute" }.count, 2, "the warning comes again before the new end")
        advance(timer, by: 62, step: 0.5)
        XCTAssertEqual(windows[0].pauses, 1)
    }

    func testKeepWatchingDuringTheFadeBringsTheVolumeBackWithinAboutASecond() {
        let timer = makeTimer()
        timer.start(.minutes(15), in: windows[0])
        advance(timer, by: 15 * 60 - 4, step: 1)
        timer.noteInteraction()
        XCTAssertLessThan(windows[0].fade, 0.2)
        timer.keepWatching()
        advance(timer, by: 1.2, step: 0.1)
        XCTAssertEqual(windows[0].fade, 1, accuracy: 1e-9)
        let rise = zip(windows[0].fades.suffix(14), windows[0].fades.suffix(13)).map { $1 - $0 }
        XCTAssertLessThan(rise.max() ?? 0, 0.2, "no jump back to full: it climbs")
    }

    func testChoosingAgainReplacesTheRunningTimer() {
        let timer = makeTimer()
        timer.start(.minutes(15), in: windows[0])
        advance(timer, by: 300, step: 5)
        timer.start(.minutes(60), in: windows[0])
        XCTAssertEqual(timer.minutes, 60)
        XCTAssertEqual(timer.secondsLeft, 3600)
        advance(timer, by: 900, step: 5)
        XCTAssertEqual(windows[0].pauses, 0)
    }

    func testTheTimerIsNotSavedAndSharedStartsOff() {
        XCTAssertFalse(SleepTimer.shared.isRunning)
        let all = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.lowercased().contains("sleeptimer") }
        XCTAssertEqual(all, [], "nothing about the sleep timer is stored in the defaults")
        let source = try? String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Services/SleepTimer.swift"), encoding: .utf8)
        XCTAssertFalse(source?.contains("UserDefaults") ?? true, "the timer never touches the defaults")
    }

    func testAWakeAfterTheDeadlinePausesAtOnceWithoutAFade() {
        let timer = makeTimer()
        timer.start(.minutes(15), in: windows[0])
        clock = clock.addingTimeInterval(3 * 3600)      // the Mac slept through it
        timer.tick()
        XCTAssertEqual(windows[0].pauses, 1)
        XCTAssertEqual(windows[0].fade, 1)
    }

    // MARK: End of Current Video

    func testEndOfCurrentVideoStopsAtTheEndAndSpansAPlaylistWithoutAdvancing() {
        let timer = makeTimer(windows: 2)
        windows[0].left = 120
        timer.start(.endOfVideo, in: windows[0])
        XCTAssertTrue(timer.isEndOfVideo)
        advance(timer, by: 50, step: 1)
        XCTAssertEqual(windows[0].pauses, 0)
        advance(timer, by: 20, step: 1)         // 50 s to go: inside the warning
        XCTAssertTrue(windows[0].messages.contains("Pausing in 1 minute"))
        advance(timer, by: 45, step: 0.5)       // 5 s to go
        XCTAssertEqual(windows[0].fade, 0.25, accuracy: 0.04, "the last 10 seconds of the video fade out")
        advance(timer, by: 5, step: 0.5)
        XCTAssertEqual(windows[0].pauses, 0, "the end itself comes from the engine, not the clock")
        XCTAssertTrue(timer.videoDidEnd(in: windows[0]), "the model stops here: no loop and no next file")
        XCTAssertEqual(windows[0].pauses, 1)
        XCTAssertEqual(windows[1].pauses, 1, "all windows pause")
        XCTAssertEqual(windows[0].messages.last, "Sleep timer: stopped after this video")
        XCTAssertEqual(windows[0].fade, 1)
        XCTAssertFalse(timer.isRunning)
        XCTAssertFalse(timer.videoDidEnd(in: windows[0]), "afterwards the next end advances as usual")
    }

    func testEndOfCurrentVideoFollowsItsWindowThroughAPlaylistAdvanceAndIgnoresOtherWindows() {
        let timer = makeTimer(windows: 2)
        timer.start(.endOfVideo, in: windows[0])
        XCTAssertFalse(timer.videoDidEnd(in: windows[1]), "another window's video ending does not count")
        // The viewer skips to the next file by hand: the timer now waits for the end of that one.
        windows[0].token = 2
        timer.videoDidLoad(in: windows[0])
        XCTAssertFalse(timer.videoDidEnd(in: windows[1]))
        XCTAssertTrue(timer.videoDidEnd(in: windows[0]))
    }

    func testKeepWatchingOnEndOfVideoMovesTheStopToTheNextVideo() {
        let timer = makeTimer()
        windows[0].left = 30
        timer.start(.endOfVideo, in: windows[0])
        timer.noteInteraction()
        XCTAssertTrue(windows[0].offer)
        timer.keepWatching()
        XCTAssertFalse(windows[0].offer)
        XCTAssertTrue(timer.isEndOfVideo)
        XCTAssertFalse(timer.videoDidEnd(in: windows[0]), "this video may end and the playlist advances")
        windows[0].token = 2        // the next file loads in the window
        timer.videoDidLoad(in: windows[0])
        windows[0].left = 200
        XCTAssertTrue(timer.videoDidEnd(in: windows[0]), "the end of the next one stops playback")
    }

    func testClosingTheWindowOfAnEndOfVideoTimerCancelsIt() {
        let timer = makeTimer(windows: 2)
        timer.start(.endOfVideo, in: windows[0])
        timer.windowDidClose(windows[1])
        XCTAssertTrue(timer.isRunning)
        timer.windowDidClose(windows[0])
        XCTAssertFalse(timer.isRunning)
    }

    func testEndOfVideoNeedsAWindow() {
        let timer = makeTimer()
        timer.start(.endOfVideo, in: nil)
        XCTAssertFalse(timer.isRunning)
    }

    // MARK: Text

    func testClockText() {
        XCTAssertNil(SleepTimer.clockText(nil))
        XCTAssertEqual(SleepTimer.clockText(0), "0:00")
        XCTAssertEqual(SleepTimer.clockText(59), "0:59")
        XCTAssertEqual(SleepTimer.clockText(24 * 60 + 31), "24:31")
        XCTAssertEqual(SleepTimer.clockText(3600 + 4 * 60 + 9), "1:04:09")
        XCTAssertEqual(SleepTimer.clockText(-5), "0:00")
    }

    func testTheMenuTitlesNeverChangeWithTheState() throws {
        // The remaining time is its own line; the titles are fixed text in the source.
        let commands = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/App/TimingMenus.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("Toggle(\"Off\""))
        XCTAssertTrue(commands.contains("Toggle(\"\\(minutes) Minutes\""))
        XCTAssertTrue(commands.contains("Toggle(\"End of Current Video\""))
        XCTAssertTrue(commands.contains("Text(\"Time left: \\(left)\")"))
        XCTAssertEqual(SleepTimer.minuteChoices, [15, 30, 45, 60, 90])
    }
}

// MARK: - Real player models

@MainActor
final class SleepTimerModelTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func model() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.volume = 0.7
        return PlayerModel(preferences: prefs)
    }

    private func clip(_ name: String, seconds: Double = 4) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: seconds)
    }

    func testTheFadeLeavesTheVolumeSettingAloneAndPausesTheRealWindow() throws {
        let url = try clip("sleep-a.mkv", seconds: 8)
        let m = model()
        m.open(url, autoplay: true)
        spin(8) { m.isPlaying }
        XCTAssertTrue(m.isPlaying)
        let clock = ClockBox()
        let timer = SleepTimer(now: { clock.now }, targets: { [m] }, drivesItself: false)
        timer.start(.minutes(15), in: m)
        clock.now = clock.now.addingTimeInterval(15 * 60 - 5)
        timer.tick()
        XCTAssertEqual(m.volume, 0.7, "the setting itself is untouched during the fade")
        XCTAssertEqual(m.sleepFade, 0.25, accuracy: 0.03)
        XCTAssertEqual(Double(try XCTUnwrap(m.engine).volume), 0.7 * m.sleepFade, accuracy: 0.01, "the engine plays the faded volume")
        clock.now = clock.now.addingTimeInterval(5.1)
        timer.tick()
        spin(3) { !m.isPlaying }
        XCTAssertFalse(m.isPlaying, "paused")
        XCTAssertEqual(m.status, .ready, "the window and the video stay open")
        XCTAssertEqual(m.sleepFade, 1)
        XCTAssertEqual(Double(try XCTUnwrap(m.engine).volume), 0.7, accuracy: 1e-6, "volume restored")
        XCTAssertEqual(m.volume, 0.7)
        XCTAssertEqual(m.hud?.text, "Sleep timer: paused")
        m.shutdown()
    }

    func testEndOfCurrentVideoStopsARealPlaylistAfterTheFirstFileAndNormalAdvanceResumesAfter() throws {
        let a = try clip("sleep-pl-a.mkv", seconds: 2)
        let b = try clip("sleep-pl-b.mkv", seconds: 2)
        let m = model()
        m.preferences.autoAdvance = true
        m.open(a, playlist: .explicit([a, b]), autoplay: true)
        spin(8) { m.isPlaying }
        let timer = SleepTimer.shared
        timer.start(.endOfVideo, in: m)
        defer { timer.start(nil); m.shutdown() }
        spin(10) { !m.isPlaying && m.currentTime > 1.5 }
        XCTAssertEqual(m.url, a, "the next file did not start")
        XCTAssertFalse(m.isPlaying)
        XCTAssertFalse(timer.isRunning, "spent")
        // Without the timer the playlist advances as before.
        m.togglePlayPause()
        spin(10) { m.url == b }
        XCTAssertEqual(m.url, b)
    }

    func testTheTimerSurvivesAPlaylistAdvanceInMinutesMode() throws {
        let a = try clip("sleep-adv-a.mkv", seconds: 2)
        let b = try clip("sleep-adv-b.mkv", seconds: 3)
        let m = model()
        m.preferences.autoAdvance = true
        m.open(a, playlist: .explicit([a, b]), autoplay: true)
        spin(8) { m.isPlaying }
        let clock = ClockBox()
        let timer = SleepTimer(now: { clock.now }, targets: { [m] }, drivesItself: false)
        timer.start(.minutes(30), in: m)
        spin(10) { m.url == b }
        XCTAssertEqual(m.url, b, "advanced")
        XCTAssertTrue(timer.isRunning)
        XCTAssertEqual(timer.secondsLeft, 30 * 60)
        clock.now = clock.now.addingTimeInterval(30 * 60 + 1)
        timer.tick()
        spin(3) { !m.isPlaying }
        XCTAssertFalse(m.isPlaying)
        XCTAssertEqual(m.url, b, "still the same window and file")
        m.shutdown()
    }

    func testSeveralRealWindowsAllPause() throws {
        let url = try clip("sleep-multi.mkv", seconds: 8)
        let models = (0..<3).map { _ in model() }
        for m in models { m.open(url, autoplay: true) }
        spin(10) { models.allSatisfy(\.isPlaying) }
        XCTAssertTrue(models.allSatisfy(\.isPlaying))
        let clock = ClockBox()
        let timer = SleepTimer(now: { clock.now }, targets: { models }, drivesItself: false)
        timer.start(.minutes(15), in: models[0])
        clock.now = clock.now.addingTimeInterval(15 * 60 + 1)
        timer.tick()
        spin(4) { models.allSatisfy { !$0.isPlaying } }
        XCTAssertTrue(models.allSatisfy { !$0.isPlaying }, "every window paused")
        XCTAssertTrue(models.allSatisfy { $0.status == .ready })
        models.forEach { $0.shutdown() }
    }

    final class ClockBox { var now = Date(timeIntervalSince1970: 2_000_000) }
}
