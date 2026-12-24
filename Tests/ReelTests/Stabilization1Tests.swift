import AVFoundation
import Darwin
import XCTest
@testable import Reel

/// Stabilization round 1: one display layer across files, sleep/wake and route handling, end-of-stream firing once.
/// Shared helpers for the Stabilization1 test classes (split so the parallel run spreads them over several processes).
@MainActor
class Stabilization1Case: XCTestCase {
    // MARK: - Helpers

    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// Every thread of this process, CoreMedia's "videomediaconverter" threads included (the leak this round is about).
    func totalThreads() -> (total: Int, converters: Int) {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return (0, 0) }
        var converters = 0
        for i in 0..<Int(count) {
            var name = [CChar](repeating: 0, count: 64)
            if let pt = pthread_from_mach_thread_np(list[i]) { pthread_getname_np(pt, &name, 64) }
            if String(cString: name).contains("videomediaconverter") { converters += 1 }
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return (Int(count), converters)
    }

    final class Events: PlaybackEngineDelegate {
        var ends = 0
        var endTimes: [Date] = []
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends += 1; endTimes.append(Date()) }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    @MainActor
    final class EndSpy: PlaybackEngineDelegate {
        let model: PlayerModel
        var ends: [(time: Date, url: URL?)] = []
        init(_ model: PlayerModel) { self.model = model }
        func engineDidBecomeReady(_ engine: PlaybackEngine) { model.engineDidBecomeReady(engine) }
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) { model.engine(engine, timeDidChange: time) }
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) { model.engine(engine, playbackStateDidChange: isPlaying) }
        func engineDidReachEnd(_ engine: PlaybackEngine) {
            ends.append((Date(), model.url))
            model.engineDidReachEnd(engine)
        }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { model.engine(engine, didFail: error) }
        func engineTracksDidChange(_ engine: PlaybackEngine) { model.engineTracksDidChange(engine) }
        func engine(_ engine: PlaybackEngine, hdrNotice text: String) { model.engine(engine, hdrNotice: text) }
    }

    func makePrefs() -> Preferences {
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: "ReelStab1-\(UUID().uuidString)")
        return Preferences(defaults: defaults)
    }

    func shortFile(_ name: String, seconds: Double, audio: Bool = true) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "10"]
                                 + (audio ? ["-c:a", "aac"] : ["-an"]), seconds: seconds)
    }

    /// Keeps the spy on whichever engine the model has now (auto-advance replaces it) until `done`.
    func drive(_ model: PlayerModel, spy: EndSpy, timeout: Double, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            if let engine = model.engine, !(engine.delegate === spy) { engine.delegate = spy }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func gaps(_ ends: [(time: Date, url: URL?)]) -> [Double] {
        zip(ends, ends.dropFirst()).map { $1.time.timeIntervalSince($0.time) }
    }
}

/// One display layer across files.
@MainActor
final class Stabilization1LayerTests: Stabilization1Case {
    // MARK: - 1. One display layer across files

    /// Opens a file, waits for its first frame to be on the layer, plays a moment, closes it. 100 times.
    /// Before the fix every open made a fresh display layer and each left a CoreMedia converter thread behind.
    func testHundredOpensThatShowAFrameKeepTotalThreadsBounded() throws {
        let files = ["pattern-h264-aac.mkv", "pattern-vp9-opus.webm", "pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"].map(fixture)
        func cycle(_ i: Int) throws {
            let engine = try HybridEngine(url: files[i % files.count], options: EngineOptions())
            engine.load()
            engine.play()
            spin(1.0) { engine.diagnostics.videoFrames > 2 }
            XCTAssertGreaterThan(engine.diagnostics.videoFrames, 0, "no frame was shown for open \(i)")
            engine.shutdown()
            spin(0.03)   // the app opens the next file asynchronously, never in the same turn
        }
        for i in 0..<8 { try cycle(i) }   // warm-up: lazily created system threads
        spin(0.5)
        let before = totalThreads()
        let censusBefore = ThreadProbe.census()
        for i in 0..<100 { try cycle(i) }
        spin(1)
        ThreadProbe.settle { totalThreads().total - before.total < 10 }
        let after = totalThreads()
        let censusAfter = ThreadProbe.census()
        print("STAB1 THREAD NAMES before: \(censusBefore.description) | after: \(censusAfter.description) | grew: \(ThreadProbe.growth(from: censusBefore, to: censusAfter))")
        print("STAB1 THREADS 100 opens: total \(before.total) -> \(after.total) (converters \(before.converters) -> \(after.converters)), layers created \(DisplayLayerPool.shared.created)")
        XCTAssertLessThan(after.total - before.total, 10, "threads grew by \(after.total - before.total) across 100 opens: \(ThreadProbe.growth(from: censusBefore, to: censusAfter))")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived every engine")
    }

    /// Whether any layer inside the display layer holds a picture (the system keeps the frame in a private inner layer).
    private func showsPicture(_ layer: CALayer) -> Bool {
        if layer.contents != nil, !layer.isHidden { return true }
        return (layer.sublayers ?? []).contains { showsPicture($0) }
    }

    /// The layer is reused, and nothing of the previous video is left on it.
    func testReusedLayerShowsNoStaleFrame() throws {
        let a = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        let layerA = a.displayLayer
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        window.contentView?.wantsLayer = true
        layerA.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        window.contentView?.layer?.addSublayer(layerA)
        window.orderFront(nil)
        a.load()
        a.play()
        spin(1.0) { a.diagnostics.videoFrames > 5 }
        a.pause()
        spin(0.6)
        // The system keeps the frame in a private inner layer. If a future macOS stops exposing a picture in the layer
        // tree while a video plays, "no picture after shutdown" would be vacuously true: skip instead of passing.
        try reelSkipUnless(showsPicture(layerA), "No picture is visible in the display layer's tree while a video plays (the system's inner layer changed); the stale-frame check cannot be made on this macOS")
        a.shutdown()
        spin(0.5)
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 1)
        XCTAssertFalse(showsPicture(layerA), "the previous video's last frame is still on the layer")
        layerA.removeFromSuperlayer()
        window.close()
        let b = try HybridEngine(url: fixture("pattern-vp9-opus.webm"), options: EngineOptions())
        defer { b.shutdown() }
        XCTAssertTrue(b.displayLayer === layerA, "the second file should reuse the first file's layer")
        XCTAssertEqual(b.displayLayer.preferredDynamicRange, .high, "a reused layer must still ask for the full range")
        XCTAssertFalse(showsPicture(b.displayLayer))
        b.load()
        spin(1.0) { b.diagnostics.videoFrames > 0 }
        XCTAssertGreaterThan(b.diagnostics.videoFrames, 0)
    }

    /// A layer whose renderer failed is not handed to the next file.
    func testFailedLayerIsRecreatedNotReused() throws {
        let a = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        let layerA = a.displayLayer
        a.load()
        spin(0.3)
        a.markDisplayLayerTainted()
        a.shutdown()
        spin(0.5)
        let b = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        defer { b.shutdown() }
        XCTAssertFalse(b.displayLayer === layerA, "a layer that failed was reused")
    }

}

/// Sleep, wake, route and display changes.
@MainActor
final class Stabilization1HandlerTests: Stabilization1Case {
    // MARK: - 2. Sleep, wake, route and display changes

    private func longFixture() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("stab1-long.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                    "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"], seconds: 20)
    }

    /// An engine playing the long fixture, a second in.
    private func playingEngine() throws -> (HybridEngine, Events) {
        let events = Events()
        let engine = try HybridEngine(url: try longFixture(), options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(5) { engine.isPlaying && engine.currentTime > 1.0 }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(engine.currentTime, 1.0)
        return (engine, events)
    }

    /// Playing continues after `disturb`, from within 100 ms of where it was, with sound and picture starting together
    /// and (almost) no frame late or dropped.
    private func assertSurvives(_ name: String, resumesPlaying: Bool = true, file: StaticString = #filePath, line: UInt = #line,
                                _ disturb: (HybridEngine) -> Void) throws {
        let (engine, events) = try playingEngine()
        defer { engine.shutdown() }
        let lateBefore = engine.statistics().lateFrames ?? 0
        let droppedBefore = engine.statistics().droppedFrames ?? 0
        let before = engine.currentTime
        let wall = Date()
        disturb(engine)
        let right = engine.currentTime
        XCTAssertEqual(right, before + Date().timeIntervalSince(wall), accuracy: 0.1, "\(name): position right after", file: file, line: line)
        spin(5) { engine.isPlaying && engine.currentTime > right + 1.0 }
        XCTAssertEqual(engine.isPlaying, resumesPlaying, "\(name): playing", file: file, line: line)
        XCTAssertGreaterThan(engine.currentTime, right + 0.9, "\(name): playback did not continue", file: file, line: line)
        // The clock advanced about as much as the wall clock did, so nothing is frozen and nothing is racing to catch up.
        XCTAssertEqual(engine.currentTime - right, Date().timeIntervalSince(wall) - 0, accuracy: 3, file: file, line: line)
        if let audio = engine.firstAudioTimestamp, let video = engine.firstFrameSpan {
            XCTAssertEqual(audio, video.start, accuracy: 0.1, "\(name): sound and picture started apart", file: file, line: line)
        }
        let stats = engine.statistics()
        XCTAssertLessThanOrEqual((stats.lateFrames ?? 0) - lateBefore, 2, "\(name): late frames", file: file, line: line)
        // A restart begins at a keyframe at or before the clock; the renderer drops the few pre-roll frames before it (as after any seek).
        XCTAssertLessThanOrEqual((stats.droppedFrames ?? 0) - droppedBefore, 8, "\(name): dropped frames", file: file, line: line)
        XCTAssertNil(events.failure, file: file, line: line)
        XCTAssertEqual(events.ends, 0, file: file, line: line)
        fputs("STAB1 \(name): before \(String(format: "%.3f", before)) right after \(String(format: "%.3f", right)) late \((stats.lateFrames ?? 0) - lateBefore) dropped \(stats.droppedFrames ?? 0) audio-vs-picture start \(String(format: "%.1f", ((engine.firstAudioTimestamp ?? 0) - (engine.firstFrameSpan?.start ?? 0)) * 1000)) ms\n", stderr)
    }

    func testSleepAndWakeResumeInStep() throws {
        let (engine, _) = try playingEngine()
        defer { engine.shutdown() }
        engine.handleSystemWillSleep()
        XCTAssertFalse(engine.isPlaying, "the engine should pause when the Mac goes to sleep")
        let asleepAt = engine.currentTime
        spin(1.0)
        XCTAssertEqual(engine.currentTime, asleepAt, accuracy: 0.05, "the clock must stand still while asleep")
        engine.handleSystemDidWake()
        XCTAssertEqual(engine.currentTime, asleepAt, accuracy: 0.1)
        spin(1.0)
        XCTAssertFalse(engine.isPlaying, "a film stands after the wake")
        XCTAssertEqual(engine.currentTime, asleepAt, accuracy: 0.1)
        engine.play()
        spin(5) { engine.isPlaying && engine.currentTime > asleepAt + 1.0 }
        XCTAssertTrue(engine.isPlaying, "Play should go on after the wake")
        XCTAssertEqual(engine.currentTime, asleepAt + 1.0, accuracy: 0.6)
        if let audio = engine.firstAudioTimestamp, let video = engine.firstFrameSpan { XCTAssertEqual(audio, video.start, accuracy: 0.1) }
        XCTAssertLessThanOrEqual(engine.statistics().lateFrames ?? 0, 2)
        XCTAssertLessThanOrEqual(engine.statistics().droppedFrames ?? 0, 8)
    }

    func testSleepWhilePausedStaysPausedOnWake() throws {
        let (engine, _) = try playingEngine()
        defer { engine.shutdown() }
        engine.pause()
        let t = engine.currentTime
        engine.handleSystemWillSleep()
        engine.handleSystemDidWake()
        spin(1.0)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, t, accuracy: 0.1)
        engine.play()
        spin(3) { engine.currentTime > t + 0.5 }
        XCTAssertGreaterThan(engine.currentTime, t + 0.5, "a paused file must still play after a sleep")
    }

    func testSleepNotificationsReachTheEngine() throws {
        let (engine, _) = try playingEngine()
        defer { engine.shutdown() }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        spin(0.2)
        XCTAssertFalse(engine.isPlaying)
        let t = engine.currentTime
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        spin(0.5)
        XCTAssertFalse(engine.isPlaying, "a film stands after the wake")
        engine.play()
        spin(5) { engine.isPlaying && engine.currentTime > t + 0.5 }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(engine.currentTime, t + 0.4)
    }

    func testShutDownEngineIgnoresSleepNotifications() throws {
        let (engine, _) = try playingEngine()
        engine.shutdown()
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        spin(0.3)
        XCTAssertEqual(engine.traceLine, "no session", "a closed engine must not start a run when the Mac wakes")
    }

    func testAudioRendererFlushedAutomaticallyKeepsPlaying() throws {
        try assertSurvives("audio flushed") { $0.handleAudioRendererFlushed(at: $0.currentTime) }
    }

    func testAudioOutputConfigurationChangeKeepsPlaying() throws {
        try assertSurvives("audio output changed") { $0.handleAudioOutputConfigurationChanged() }
    }

    func testVideoRendererRequiringFlushKeepsPlaying() throws {
        try assertSurvives("video requires flush") { $0.handleVideoRendererRequiresFlush() }
    }

    func testScreenParameterChangeKeepsPlayingAndNeverLowersTheRange() throws {
        try assertSurvives("screen change") { engine in
            engine.handleScreenParametersChanged()
            XCTAssertEqual(engine.displayLayer.preferredDynamicRange, .high)
        }
        let (engine, _) = try playingEngine()
        defer { engine.shutdown() }
        engine.displayLayer.preferredDynamicRange = .standard   // something outside asked for less
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        spin(0.2)
        XCTAssertEqual(engine.displayLayer.preferredDynamicRange, .high, "a display change must restore the full-range request")
        XCTAssertTrue(engine.hdrStatus.requestsFullRange)
    }

    func testSleepWakeThenRouteChangeThenSleepAgain() throws {
        let (engine, _) = try playingEngine()
        defer { engine.shutdown() }
        for round in 0..<3 {
            let t = engine.currentTime
            engine.handleSystemWillSleep()
            engine.handleSystemWillSleep()   // a second will-sleep must not overwrite the saved position
            spin(0.3)
            engine.handleSystemDidWake()
            XCTAssertFalse(engine.isPlaying, "round \(round): a film stands after the wake")
            engine.play()
            spin(5) { engine.isPlaying && engine.currentTime > t + 0.7 }
            XCTAssertTrue(engine.isPlaying, "round \(round)")
            XCTAssertGreaterThan(engine.currentTime, t + 0.6, "round \(round)")
            engine.handleAudioOutputConfigurationChanged()
            spin(0.4)
        }
    }

}

/// End of stream fires exactly once per end of file: repeat-one and loop.
@MainActor
final class Stabilization1RepeatTests: Stabilization1Case {
    func testRepeatOneFiresOncePerEndOver20Plays() throws {
        let url = try shortFile("stab1-short-a.mkv", seconds: 0.8)
        let model = PlayerModel(preferences: makePrefs())
        defer { model.shutdown() }
        let spy = EndSpy(model)
        model.open(url, autoplay: true)
        model.playlist.repeatMode = .one   // (a given playlist's repeat mode is replaced by the window's own)
        drive(model, spy: spy, timeout: 60) { spy.ends.count >= 20 }
        XCTAssertEqual(spy.ends.count, 20, "repeat-one: \(spy.ends.count) ends in 60 s (a missed end stops the loop)")
        let g = gaps(spy.ends)
        fputs("STAB1 repeat-one gaps (s): min \(String(format: "%.2f", g.min() ?? 0)) max \(String(format: "%.2f", g.max() ?? 0))\n", stderr)
        XCTAssertGreaterThan(g.min() ?? 0, 0.6, "two ends fired within one play of the file")
        XCTAssertLessThan(g.max() ?? 0, 2.5, "an end was missed")
    }

    func testRepeatOneVideoOnlyAndAudioOnlyFireOncePerEnd() throws {
        try reelSkipUnless(Fixtures.available)
        let video = try shortFile("stab1-short-v.mkv", seconds: 0.8, audio: false)
        let audio = try Fixtures.make("stab1-short.mka", ["-vn", "-c:a", "aac"], seconds: 0.8)
        for url in [video, audio] {
            let model = PlayerModel(preferences: makePrefs())
            let spy = EndSpy(model)
            model.open(url, autoplay: true)
            model.playlist.repeatMode = .one
            drive(model, spy: spy, timeout: 40) { spy.ends.count >= 10 }
            model.shutdown()
            XCTAssertEqual(spy.ends.count, 10, url.lastPathComponent)
            XCTAssertGreaterThan(gaps(spy.ends).min() ?? 0, 0.6, "\(url.lastPathComponent): two ends within one play")
            XCTAssertLessThan(gaps(spy.ends).max() ?? 0, 2.5, "\(url.lastPathComponent): an end was missed")
        }
    }

    func testLoopEnabledFiresOncePerEnd() throws {
        let url = try shortFile("stab1-short-a.mkv", seconds: 0.8)
        let model = PlayerModel(preferences: makePrefs())
        defer { model.shutdown() }
        let spy = EndSpy(model)
        model.open(url, autoplay: true)
        model.loopEnabled = true
        drive(model, spy: spy, timeout: 60) { spy.ends.count >= 20 }
        XCTAssertEqual(spy.ends.count, 20)
        XCTAssertGreaterThan(gaps(spy.ends).min() ?? 0, 0.6)
        XCTAssertLessThan(gaps(spy.ends).max() ?? 0, 2.5)
    }

}

/// End of stream and A-B loop wraps.
@MainActor
final class Stabilization1ABLoopTests: Stabilization1Case {
    /// B at the end of the file: each wrap is one end report, and the jump back to A happens once.
    func testABLoopToEndOfFileWrapsOncePerEndOver20Loops() throws {
        let url = try shortFile("stab1-short-a.mkv", seconds: 0.8)
        let model = PlayerModel(preferences: makePrefs())
        defer { model.shutdown() }
        let spy = EndSpy(model)
        model.open(url, autoplay: true)
        drive(model, spy: spy, timeout: 10) { model.status == .ready && model.engine != nil }
        try reelSkipUnless(model.status == .ready)
        model.abLoop.a = 0.3
        model.abLoop.b = model.duration
        let start = Date()
        drive(model, spy: spy, timeout: 60) { spy.ends.count >= 20 }
        XCTAssertEqual(spy.ends.count, 20, "A-B loop to the end: \(spy.ends.count) wraps in \(Int(Date().timeIntervalSince(start))) s")
        XCTAssertGreaterThan(gaps(spy.ends).min() ?? 0, 0.3, "two ends within one pass through the loop")
        XCTAssertLessThan(gaps(spy.ends).max() ?? 0, 2.5, "a wrap was missed")
        XCTAssertTrue(model.isPlaying, "the loop stopped")
    }

    /// B inside the file: the wrap comes from the clock, and the end of the file never fires.
    func testABLoopInsideTheFileWrapsOncePerPassAndNeverReportsAnEnd() throws {
        let url = try shortFile("stab1-medium.mkv", seconds: 6)
        let model = PlayerModel(preferences: makePrefs())
        defer { model.shutdown() }
        let spy = EndSpy(model)
        model.open(url, autoplay: true)
        drive(model, spy: spy, timeout: 10) { model.status == .ready && model.engine != nil }
        try reelSkipUnless(model.status == .ready)
        model.abLoop.a = 1.0
        model.abLoop.b = 1.8
        var wraps = 0
        var last = model.abLoop.lastJump
        var stamps: [Date] = []
        drive(model, spy: spy, timeout: 60) {
            if model.abLoop.lastJump != last { last = model.abLoop.lastJump; wraps += 1; stamps.append(Date()) }
            return wraps >= 20
        }
        XCTAssertEqual(wraps, 20)
        XCTAssertEqual(spy.ends.count, 0, "the file's end must not fire inside an A-B loop")
        let g = zip(stamps, stamps.dropFirst()).map { $1.timeIntervalSince($0) }
        XCTAssertGreaterThan(g.min() ?? 0, 0.5, "a wrap fired twice for one pass")
        XCTAssertLessThan(g.max() ?? 0, 2.0, "a wrap was missed")
    }

}

/// Auto-advance fires once per file.
@MainActor
final class Stabilization1AdvanceTests: Stabilization1Case {
    func testAutoAdvanceFiresOncePerFileOver20Files() throws {
        var urls: [URL] = []
        for i in 0..<20 { urls.append(try shortFile(String(format: "stab1-adv-%02d.mkv", i), seconds: 0.5)) }
        let model = PlayerModel(preferences: makePrefs())
        defer { model.shutdown() }
        let spy = EndSpy(model)
        model.open(urls[0], playlist: .explicit(urls), autoplay: true)
        drive(model, spy: spy, timeout: 90) { spy.ends.count >= 20 && model.status == .ready }
        spin(1.5)   // a stray second report would arrive here
        drive(model, spy: spy, timeout: 0.1) { false }
        XCTAssertEqual(spy.ends.count, 20, "auto-advance: \(spy.ends.count) end reports for 20 files")
        XCTAssertEqual(spy.ends.map(\.url), urls, "each file must report its end once, in order")
        XCTAssertFalse(model.isPlaying, "after the last file nothing should play")
        XCTAssertEqual(model.url, urls.last)
    }
}
