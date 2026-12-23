import Darwin
import XCTest
@testable import Reel

/// Seeking in the extended engine: the frame after a seek covers the target, a burst of requests
/// neither hangs nor leaks threads, and paused and end-of-file seeks behave.
@MainActor
final class SeekTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// 12 s of 30 fps video with a keyframe every second, plus audio.
    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("seek-clip.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                   "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"], seconds: 12)
    }

    private func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return Int(count)
    }

    private func loaded(_ url: URL, events: Events) throws -> HybridEngine {
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        return engine
    }

    func testSeekShowsTheFrameCoveringTheTarget() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        for target in [4.5, 9.37, 1.2, 6.0] {
            engine.seek(to: target)
            spin(5) { engine.firstFrameSpan != nil && engine.lastSeekFirstFrameMs != nil }
            let frame = try XCTUnwrap(engine.firstFrameSpan, "no frame arrived for a seek to \(target)")
            XCTAssertLessThanOrEqual(frame.start, target + 0.001, "the first frame must not be after the target")
            XCTAssertGreaterThan(frame.end, target + 0.0005, "the first frame must still be on screen at the target")
            XCTAssertNotNil(engine.lastSeekFirstFrameMs)
        }
        engine.shutdown()
        XCTAssertNil(events.failure)
    }

    func testSeekWhilePausedShowsTheNewFrameAndHoldsTheClock() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        XCTAssertFalse(engine.isPlaying)
        engine.seek(to: 7.25)
        spin(5) { engine.firstFrameSpan != nil }
        let frame = try XCTUnwrap(engine.firstFrameSpan)
        XCTAssertLessThanOrEqual(frame.start, 7.25 + 0.001)
        XCTAssertGreaterThan(frame.end, 7.25)
        spin(0.6)
        XCTAssertFalse(engine.isPlaying, "a seek while paused stays paused")
        XCTAssertEqual(engine.currentTime, 7.25, accuracy: 0.05, "the clock waits at the target")
        XCTAssertGreaterThan(engine.diagnostics.videoFrames, 0)
        engine.shutdown()
    }

    func testFiftyRapidRandomSeeksThenPlay() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        engine.play()
        spin(3) { engine.currentTime > 0.5 }
        let baseline = threadCount()
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            engine.seek(to: Double.random(in: 0...12, using: &generator))
            spin(Double.random(in: 0...0.03, using: &generator))
        }
        engine.seek(to: 5.0)
        spin(6) { engine.firstFrameSpan.map { $0.start <= 5.001 && $0.end > 5.001 } ?? false }
        let frame = try XCTUnwrap(engine.firstFrameSpan)
        XCTAssertLessThanOrEqual(frame.start, 5.001, "the last request is the one that wins")
        XCTAssertGreaterThan(frame.end, 5.0)
        engine.play()
        spin(4) { engine.isPlaying && engine.currentTime > 5.6 }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(engine.currentTime, 5.4, "the clock advances after the burst")
        XCTAssertLessThan(engine.currentTime, 8, "and from the last target")
        spin(0.3)
        ThreadProbe.settle { threadCount() <= baseline + 6 }
        XCTAssertLessThanOrEqual(threadCount(), baseline + 6, "sessions must not leave threads behind")
        engine.shutdown()
        XCTAssertNil(events.failure)
    }

    func testSeekToTheEndThenPlayReachesTheEndAndRestartsFromZero() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        engine.seek(to: 1_000_000)   // clamped to just before the end
        spin(5) { engine.firstFrameSpan != nil }
        XCTAssertGreaterThan(engine.currentTime, engine.duration - 1.5)
        engine.play()
        spin(6) { events.reachedEnd }
        XCTAssertTrue(events.reachedEnd, "playing from the end must finish, not hang")
        engine.seek(to: 0)
        engine.play()
        spin(4) { engine.isPlaying && engine.currentTime > 0.5 }
        XCTAssertGreaterThan(engine.currentTime, 0.4, "seeking to 0 and playing runs the clock")
        engine.shutdown()
        XCTAssertNil(events.failure)
    }
}
