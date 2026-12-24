import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// Bug hunt 12: the code that shipped in 0.1.12 (display-layer pool, sleep/wake and route handlers, the video port's
/// enqueue results, the in-memory defaults the tests and debug flags use).
@MainActor
final class BugHunt12Tests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    /// Takes every spare layer out of the (process-wide) pool so a test starts from an empty one.
    private func drainPool() {
        spin(0.6)   // an earlier test's engine may still be handing its layer back
        while DisplayLayerPool.shared.freeCount > 0 { _ = DisplayLayerPool.shared.acquire() }
    }

    final class Events: PlaybackEngineDelegate {
        var ends = 0
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends += 1 }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    // MARK: - Pool and layer hosting

    /// Picture-in-picture (or a failing renderer) can taint the layer after `shutdown()` already started handing it back.
    func testLayerTaintedAfterShutdownStartedIsNotRecycled() throws {
        drainPool()
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        spin(0.3)
        engine.shutdown()
        engine.markDisplayLayerTainted()   // the PiP controller is made in the same turn
        spin(0.8)
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 0, "a layer picture-in-picture holds went back into the pool")
    }

    func testLayerTaintedAfterItWasRecycledLeavesThePool() throws {
        drainPool()
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        spin(0.3)
        engine.shutdown()
        spin(0.8)
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 1)
        engine.markDisplayLayerTainted()
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 0, "a layer that became unusable stayed in the pool")
    }

    func testAcquireNeverHandsOneLayerToTwoOwnersAndRecycleIsIdempotent() {
        drainPool()
        let a = DisplayLayerPool.shared.acquire()
        let b = DisplayLayerPool.shared.acquire()
        XCTAssertFalse(a === b)
        DisplayLayerPool.shared.recycle(a)
        DisplayLayerPool.shared.recycle(a)
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 1)
        let c = DisplayLayerPool.shared.acquire()
        XCTAssertTrue(c === a)
        XCTAssertFalse(DisplayLayerPool.shared.acquire() === c, "one layer given out twice")
    }

    func testEveryHandedOutLayerAsksForTheFullRange() {
        drainPool()
        let a = DisplayLayerPool.shared.acquire()
        XCTAssertEqual(a.preferredDynamicRange, .high)
        a.preferredDynamicRange = .standard
        DisplayLayerPool.shared.recycle(a)
        let again = DisplayLayerPool.shared.acquire()
        XCTAssertTrue(again === a)
        XCTAssertEqual(again.preferredDynamicRange, .high)
    }

    func testLoadCancelledBeforeTheFirstFrameLeavesACleanLayerAndTheNextFileWorks() throws {
        drainPool()
        let a = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        let layerA = a.displayLayer
        a.load()
        a.shutdown()   // before anything was shown
        spin(0.8)
        let b = try HybridEngine(url: fixture("pattern-vp9-opus.webm"), options: EngineOptions())
        defer { b.shutdown() }
        XCTAssertTrue(b.displayLayer === layerA || DisplayLayerPool.shared.freeCount == 0)
        b.load()
        b.play()
        spin(2) { b.diagnostics.videoFrames > 2 }
        XCTAssertGreaterThan(b.diagnostics.videoFrames, 2)
        XCTAssertEqual(b.displayLayer.preferredDynamicRange, .high)
    }

    func testTwoEnginesAtOnceHaveDifferentLayersAndOnlyOneSpareComesBack() throws {
        drainPool()
        let a = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        let b = try HybridEngine(url: fixture("pattern-vp9-opus.webm"), options: EngineOptions())
        XCTAssertFalse(a.displayLayer === b.displayLayer)
        a.load(); b.load()
        spin(0.4)
        a.shutdown(); b.shutdown()
        spin(0.8)
        XCTAssertEqual(DisplayLayerPool.shared.freeCount, 1)
    }

    /// A window that keeps the layer in its host view while the pool hands it to the next file removes it from that view
    /// (`acquire` detaches it); the same window showing the same layer again must put it back.
    func testHostViewPutsALayerBackThatWasTakenOffIt() {
        let view = LayerHostView()
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let layer = DisplayLayerPool.shared.acquire()
        view.hostedLayer = layer
        XCTAssertTrue(layer.superlayer === view.layer)
        layer.removeFromSuperlayer()   // what the pool does when it hands the layer to the next engine
        view.hostedLayer = layer       // what updateNSView does for the new engine, which has this same layer
        XCTAssertTrue(layer.superlayer === view.layer, "the video is missing from the window")
    }

    /// A closed window's view still holds the layer it hosted; once another window took it, laying out the old view
    /// must not resize it.
    func testOldHostViewDoesNotResizeALayerAnotherViewTookOver() {
        let old = LayerHostView(), new = LayerHostView()
        old.frame = NSRect(x: 0, y: 0, width: 50, height: 40)
        new.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        let layer = DisplayLayerPool.shared.acquire()
        old.hostedLayer = layer
        new.hostedLayer = layer
        XCTAssertEqual(layer.frame.size, CGSize(width: 640, height: 360))
        old.layout()
        XCTAssertEqual(layer.frame.size, CGSize(width: 640, height: 360), "the closed window's view resized the visible layer")
    }

    // MARK: - Handlers

    private func shortFile(_ name: String, seconds: Double, audio: Bool = true, video: Bool = true) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let v = video ? ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "10"] : ["-vn"]
        return try Fixtures.make(name, v + (audio ? ["-c:a", "aac"] : ["-an"]), seconds: seconds)
    }

    /// A queued notification block can run after `shutdown()`; the handlers it calls must do nothing then.
    func testHandlersAfterShutdownStartNoRun() throws {
        let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
        engine.load()
        engine.play()
        spin(2) { engine.diagnostics.videoFrames > 2 }
        engine.shutdown()
        engine.handleSystemWillSleep()
        engine.handleSystemDidWake()
        engine.handleVideoRendererRequiresFlush()
        engine.handleAudioOutputConfigurationChanged()
        engine.handleAudioRendererFlushed(at: nil)
        engine.handleScreenParametersChanged()
        spin(0.3)
        XCTAssertEqual(engine.traceLine, "no session", "a closed engine started a run (refused late starts \(engine.lateStartAttempts), last from \(engine.lastLateStart ?? "-"))")
        XCTAssertFalse(engine.isPlaying, "a closed engine says it is playing")
    }

    func testEngineIsFreedAfterShutdown() throws {
        weak var weakEngine: HybridEngine?
        try autoreleasepool {
            let engine = try HybridEngine(url: fixture("pattern-h264-aac.mkv"), options: EngineOptions())
            weakEngine = engine
            engine.load()
            engine.play()
            spin(2) { engine.diagnostics.videoFrames > 2 }
            engine.handleSystemWillSleep()
            engine.handleSystemDidWake()
            engine.shutdown()
        }
        spin(4) { weakEngine == nil }
        XCTAssertNil(weakEngine, "something still holds a shut-down engine")
    }

    /// Every handler, in a state where a restart is delicate, must leave the engine alive, unfailed and in the play
    /// state it was in (a film stands after the sleep), with at most one end report.
    private func hammer(_ engine: HybridEngine, events: Events, label: String) {
        for _ in 0..<2 {
            engine.handleAudioRendererFlushed(at: nil)
            engine.handleVideoRendererRequiresFlush()
            engine.handleAudioOutputConfigurationChanged()
            engine.handleScreenParametersChanged()
        }
        engine.handleSystemWillSleep()
        engine.handleSystemWillSleep()
        engine.handleSystemDidWake()
        engine.handleSystemDidWake()
        XCTAssertNil(events.failure, "\(label): failed")
    }

    func testHandlersWhilePausedAtTheEndOfTheFile() throws {
        let engine = try HybridEngine(url: try shortFile("bh12-end.mkv", seconds: 0.8), options: EngineOptions())
        let events = Events()
        engine.delegate = events
        defer { engine.shutdown() }
        engine.load(); engine.play()
        spin(10) { events.ends > 0 }
        XCTAssertEqual(events.ends, 1)
        hammer(engine, events: events, label: "end")
        spin(1.5)
        XCTAssertFalse(engine.isPlaying, "a handler restarted a finished file")
        XCTAssertEqual(events.ends, 1, "a handler produced a second end report")
        XCTAssertNil(events.failure)
    }

    func testHandlersOnAudioOnlyVideoOnlyAndAtDoubleSpeed() throws {
        for (name, audio, video, rate) in [("bh12-a.mka", true, false, Float(1)), ("bh12-v.mkv", false, true, Float(1)), ("bh12-2x.mkv", true, true, Float(2))] {
            let engine = try HybridEngine(url: try shortFile(name, seconds: 8, audio: audio, video: video), options: EngineOptions())
            let events = Events()
            engine.delegate = events
            engine.rate = rate
            engine.audioDelay = audio ? 0.2 : 0
            engine.load(); engine.play()
            spin(5) { engine.isPlaying && engine.currentTime > 0.5 }
            let t = engine.currentTime
            hammer(engine, events: events, label: name)
            if video {
                XCTAssertFalse(engine.isPlaying, "\(name): a film stands after a sleep")
                engine.play()
            }
            spin(5) { engine.currentTime > t + 0.5 }
            XCTAssertTrue(engine.isPlaying, "\(name): stopped playing")
            XCTAssertGreaterThan(engine.currentTime, t + 0.3, "\(name): did not continue")
            XCTAssertNil(events.failure, name)
            engine.shutdown()
        }
    }

    func testHandlersWhileSeekingAndDuringTheDolbyToPCMFallback() throws {
        let engine = try HybridEngine(url: fixture("dolby-ac3-51.mkv"), options: EngineOptions())
        let events = Events()
        engine.delegate = events
        engine.simulateSystemAudioFailure = true
        defer { engine.shutdown() }
        engine.load(); engine.play()
        spin(0.3)
        engine.seek(to: 1.0)
        hammer(engine, events: events, label: "seek+fallback")
        spin(6) { engine.systemAudioFallbackReason != nil && engine.isPlaying && engine.currentTime > 1.2 }
        XCTAssertNil(events.failure)
        XCTAssertNotNil(engine.systemAudioFallbackReason)
    }

    // MARK: - Video port

    /// The renderer reports decode failures in the enqueue result as well as through its event stream (measured with a
    /// damaged Dolby Vision file: 13 to 29 "Cannot Decode" in one result). Those must reach the engine's counter, or the
    /// fallback to libavcodec depends on which channel the system happens to use.
    func testDecodeFailuresInAnEnqueueResultReachTheEngine() {
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let layer = AVSampleBufferDisplayLayer()
        let port = VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer, onFailure: { _ in })
        let got = LockedBox<[Int]>([])
        port.onDecodeFailure = { errors in got.mutate { $0.append(errors.count) } }
        let outcome = port.outcome(.enqueuedWithDecodeFailures([NSError(domain: "t", code: 1), NSError(domain: "t", code: 2)]))
        guard case .accepted = outcome else { return XCTFail("a sample with failures is still accepted by the renderer") }
        XCTAssertEqual(got.value, [2], "decode failures in an enqueue result were not counted")
    }

    // MARK: - MemoryDefaults

    func testRegisteredDefaultsComeBackAfterRemoveObject() {
        let d = MemoryDefaults()
        d.register(defaults: ["k": 5])
        XCTAssertEqual(d.integer(forKey: "k"), 5)
        d.set(7, forKey: "k")
        XCTAssertEqual(d.integer(forKey: "k"), 7)
        d.removeObject(forKey: "k")
        XCTAssertEqual(d.integer(forKey: "k"), 5, "removing a value must reveal the registered default, like UserDefaults")
    }

    func testRegisteredDefaultNeverOverridesAValueAlreadySet() {
        let d = MemoryDefaults()
        d.set(3, forKey: "k")
        d.register(defaults: ["k": 5, "other": 1])
        XCTAssertEqual(d.integer(forKey: "k"), 3)
        XCTAssertEqual(d.integer(forKey: "other"), 1)
        XCTAssertEqual(d.dictionaryRepresentation()["other"] as? Int, 1)
    }

    /// Preferences reads `object(forKey:) as? Double`; a whole number stored through `set(_: Int)` or an untyped
    /// `set(_: Any?)` must read as a Double there, as it does from the real defaults.
    func testWholeNumbersReadBackAsDoublesThroughObjectForKey() {
        let d = MemoryDefaults()
        d.set(10, forKey: "int")
        d.set(4 as Any, forKey: "any")
        XCTAssertEqual(d.object(forKey: "int") as? Double, 10)
        XCTAssertEqual(d.object(forKey: "any") as? Double, 4)
        d.set(2.5, forKey: "double")
        d.set(true, forKey: "bool")
        XCTAssertEqual(d.object(forKey: "double") as? Double, 2.5)
        XCTAssertEqual(d.object(forKey: "bool") as? Bool, true)
    }

    func testChangesPostTheDefaultsNotificationAndFireKVO() {
        let d = MemoryDefaults()
        final class Watcher: NSObject {
            var keys: [String] = []
            override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
                if let keyPath { keys.append(keyPath) }
            }
        }
        let watcher = Watcher()
        d.addObserver(watcher, forKeyPath: "watched", options: [.new], context: nil)
        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: d, queue: nil) { _ in posted += 1 }
        defer { d.removeObserver(watcher, forKeyPath: "watched"); NotificationCenter.default.removeObserver(token) }
        d.set("a", forKey: "watched")
        d.removeObject(forKey: "watched")
        XCTAssertEqual(watcher.keys, ["watched", "watched"], "KVO did not fire")
        XCTAssertEqual(posted, 2, "UserDefaults.didChangeNotification was not posted")
    }

    func testMemoryDefaultsMatchesTheRealClassOnTheAccessorsThePreferencesUse() {
        let d = MemoryDefaults()
        d.set(["a": 1.5], forKey: "dict")
        d.set(["x", "y"], forKey: "arr")
        d.set(Data([1, 2]), forKey: "data")
        d.set(URL(string: "https://example.com/x")!, forKey: "url")
        XCTAssertEqual(d.dictionary(forKey: "dict") as? [String: Double], ["a": 1.5])
        XCTAssertEqual(d.stringArray(forKey: "arr"), ["x", "y"])
        XCTAssertEqual(d.data(forKey: "data"), Data([1, 2]))
        XCTAssertEqual(d.url(forKey: "url"), URL(string: "https://example.com/x"))
        XCTAssertEqual(d.bool(forKey: "missing"), false)
        XCTAssertNil(d.object(forKey: "missing"))
        d.set(nil, forKey: "arr")
        XCTAssertNil(d.array(forKey: "arr"))
    }
}

/// A value two threads can touch.
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}
