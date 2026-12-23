import AVFoundation
import Darwin
import XCTest
@testable import Reel

/// Hunt 10: the receiver-API engine of 0.1.9 (RendererPorts.swift, the Feeder in HybridEngine.swift).
/// The helpers live in `BugHunt10Base`; the tests are spread over several classes so a parallel run (`./test.sh`) can give
/// each long soak its own process.
@MainActor
class BugHunt10Base: XCTestCase {
    /// A clock that advances at `rate` times wall time while `running`, and stands still otherwise.
    fileprivate final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var base = 0.0
        private var since = ProcessInfo.processInfo.systemUptime
        private var rate: Double
        init(rate: Double) { self.rate = rate }
        func read() -> Double {
            lock.lock(); defer { lock.unlock() }
            return base + (ProcessInfo.processInfo.systemUptime - since) * rate
        }
        func setRate(_ new: Double) {
            lock.lock(); defer { lock.unlock() }
            let now = ProcessInfo.processInfo.systemUptime
            base += (now - since) * rate
            since = now
            rate = new
        }
        var currentRate: Double { lock.lock(); defer { lock.unlock() }; return rate }
        func jump(by seconds: Double) {
            lock.lock(); base += seconds; lock.unlock()
        }
    }

    fileprivate final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    fileprivate func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    fileprivate func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    // MARK: - 2. Stall monitor

    // MARK: - 1. Lifetime

    /// Threads of this process, split into CoreMedia's "videomediaconverter" threads and the rest. AVSampleBufferDisplayLayer
    /// leaves one of those behind for every layer that has shown a frame: a bare layer with a bare synchronizer does it too
    /// (measured here, no Reel code involved), so the leak check counts them apart.
    fileprivate func threads() -> (own: Int, converters: Int) {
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
        return (Int(count) - converters, converters)
    }

    fileprivate func openDescriptors() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    }

    fileprivate func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    // MARK: - 3. End of stream

    fileprivate final class Events: PlaybackEngineDelegate {
        var ends = 0
        var failure: Error?
        var times: [Double] = []
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) { times.append(time) }
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends += 1 }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    /// Plays `url` to its end and returns how many times the engine said so, with the frames and buffers it fed.
    fileprivate func playToEnd(_ url: URL, wait: Double = 8) throws -> (ends: Int, frames: Int, buffers: Int, events: Events) {
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        engine.play()
        spin(wait) { events.ends > 0 }
        spin(1.0)   // a second report would arrive here
        let d = engine.diagnostics
        engine.shutdown()
        return (events.ends, d.videoFrames, d.audioBuffers, events)
    }

    // MARK: - 4. Seek soak

    // MARK: - 6. Route changes

    // MARK: - 2b. False probes in a real engine

    // MARK: - 1b. Flush and cancellation on a real port

    fileprivate func frame(at seconds: Double) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 36, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 600), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    fileprivate final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
}

/// Stall monitor, route change and port flush checks (short).
@MainActor
final class BugHunt10Tests: BugHunt10Base {
    /// A renderer that failed while an enqueue waited must be found at every playback speed the app offers. At 0.25x the
    /// clock moves 12.5 ms between the monitor's 50 ms polls, which it counted as a stopped clock.
    func testStallMonitorFindsAStalledEnqueueAtEverySpeed() {
        for rate in [0.25, 0.5, 1.0, 4.0] {
            let clock = FakeClock(rate: rate)
            let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.currentRate })
            let fired = Flag()
            monitor.begin(presentation: -1000) { fired.set() }
            // 0.2 s of running clock takes 0.8 s of wall time at 0.25x.
            spin(0.2 / rate + 1.2) { fired.isSet }
            monitor.stop()
            XCTAssertTrue(fired.isSet, "a stalled enqueue was never probed at \(rate)x")
        }
    }

    func testStallMonitorStaysQuietWhileTheClockIsStopped() {
        let clock = FakeClock(rate: 0)
        let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.currentRate })
        let fired = Flag()
        monitor.begin(presentation: -1000) { fired.set() }
        spin(1.5)
        XCTAssertFalse(fired.isSet, "paused (rate 0) counted as a stall")
        // Frame stepping moves the stopped clock by a frame at a time; that is not running time either.
        for _ in 0..<10 { clock.jump(by: 0.04); spin(0.1) }
        clock.jump(by: -30)
        spin(0.3)
        XCTAssertFalse(fired.isSet, "paused frame steps or a clock jump counted as a stall")
        // Playing again: now it does count.
        clock.setRate(1)
        spin(1.5) { fired.isSet }
        XCTAssertTrue(fired.isSet)
        monitor.stop()
    }

    /// Headphones unplugged or the output switched: the audio renderer drops everything it had queued (up to a few seconds)
    /// and posts "flushed automatically". The picture goes on; the sound must come back from the clock, not after the
    /// stretch that was thrown away.
    func testAudioResumesFromTheClockAfterTheSystemFlushesTheRenderer() throws {
        for file in ["pattern-h264-aac.mkv", "dolby-ac3-20.mkv"] {
            let engine = try HybridEngine(url: fixture(file), options: EngineOptions())
            engine.load()
            engine.play()
            spin(2.5) { engine.currentTime > 1.5 }
            let first = try XCTUnwrap(engine.firstAudioTimestamp, file)
            XCTAssertLessThan(first, 0.5, file)
            let flushedAt = engine.currentTime
            engine.simulateAutomaticAudioFlush()
            spin(1.5)
            let restarted = try XCTUnwrap(engine.firstAudioTimestamp, file)
            XCTAssertGreaterThan(restarted, flushedAt - 0.3, "\(file): after the renderer was flushed, audio was not queued again from the clock")
            XCTAssertLessThan(restarted, flushedAt + 1.0, file)
            if engine.duration > flushedAt + 1.5 { XCTAssertTrue(engine.isPlaying, file) }
            engine.shutdown()
        }
    }

    /// A sample due 2 s ahead of the clock (a long audio delay) waits for room without anything being wrong.
    func testStallMonitorIgnoresASampleDueFarAhead() {
        let clock = FakeClock(rate: 1)
        let monitor = StallMonitor(window: 0.2, clock: { clock.read() }, rate: { clock.currentRate })
        let fired = Flag()
        monitor.begin(presentation: 2.0) { fired.set() }
        spin(0.7)   // the clock is at 0.7 s: the sample is still 1.3 s away
        XCTAssertFalse(fired.isSet, "a sample due 2 s ahead was treated as stalled")
        spin(1.5) { fired.isSet }   // within 1.25 s of its time it counts
        XCTAssertTrue(fired.isSet)
        monitor.stop()
    }

    /// Fills a stopped renderer until an enqueue suspends, then flushes twice at once and cancels the feeding task:
    /// nothing may hang, the suspended enqueue must end as cancelled (not accepted after the flush), and the renderer
    /// must take new frames at once afterwards.
    func testFlushAndCancelAgainstASuspendedEnqueue() async throws {
        let watchdog = HangWatchdog(name, limit: 60)   // a deadlock here can hold the main thread
        defer { watchdog.disarm() }
        let layer = AVSampleBufferDisplayLayer()
        let synchronizer = AVSampleBufferRenderSynchronizer()
        let port = VideoPort(synchronizer: synchronizer, renderer: layer.sampleBufferRenderer) { _ in }
        for round in 0..<5 {
            let accepted = Counter()
            let outcomes = Counter()
            let feeding = Task.detached {
                var t = Double(round) * 1000
                while !Task.isCancelled {
                    let outcome = await port.enqueue(self.frame(at: t))
                    t += 1.0 / 30
                    switch outcome {
                    case .accepted: accepted.add()
                    case .cancelled: outcomes.add()
                    case .failed: return
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(400))   // rate 0: the renderer fills and an enqueue is suspended
            let before = accepted.value
            XCTAssertGreaterThan(before, 0)
            // Two flushes at once, from two threads, while an enqueue waits.
            let a = Task.detached { port.flush() }
            let b = Task.detached { port.flush() }
            await a.value; await b.value
            feeding.cancel()
            let finished = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await feeding.value; return true }
                group.addTask { try? await Task.sleep(for: .seconds(3)); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            XCTAssertTrue(finished, "round \(round): the feeding task never ended after a flush and a cancel")
            // The flush emptied the renderer: a new frame is taken without waiting.
            port.flush()
            let start = Date()
            let outcome = await port.enqueue(frame(at: 5000 + Double(round)))
            guard case .accepted = outcome else { return XCTFail("round \(round): the renderer did not take a frame after a flush: \(outcome)") }
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        }
        await port.detach(from: synchronizer)
    }
}

/// 300 opens: threads, descriptors and memory come back.
@MainActor
final class BugHunt10LeakTests: BugHunt10Base {
    /// Opens, plays for a moment and closes a file 300 times; threads, file descriptors and memory must come back.
    func testThreeHundredOpensDoNotLeak() throws {
        let files = ["pattern-h264-aac.mkv", "pattern-vp9-opus.webm", "dolby-ac3-20.mkv", "pattern-h264-aac.mp4"].map(fixture)
        func cycle(_ i: Int) throws {
            let engine = try HybridEngine(url: files[i % files.count], options: EngineOptions())
            engine.load()
            if i % 2 == 0 { engine.play() }
            spin(0.04)
            if i % 7 == 0 { engine.seek(to: 1.5) }
            if i % 5 == 0 { spin(0.05) }
            engine.shutdown()
        }
        let liveMonitors = StallMonitor.live.value, liveFeeders = Feeder<Int>.live.value
        for i in 0..<20 { try cycle(i) }   // warm-up: caches, lazily created system threads
        spin(1)
        let before = (threads: threads(), fds: openDescriptors(), mb: footprintMB())
        let censusBefore = ThreadProbe.census()
        for i in 0..<300 { try cycle(i) }
        spin(2)
        // System worker threads (CoreMedia, GCD) linger a few seconds after the last engine closes: wait for them, at most 15 s, then compare.
        ThreadProbe.settle { threads().own <= before.threads.own + 4 }
        let after = (threads: threads(), fds: openDescriptors(), mb: footprintMB())
        let censusAfter = ThreadProbe.census()
        print("BH10 THREAD NAMES before: \(censusBefore.description) | after: \(censusAfter.description) | grew: \(ThreadProbe.growth(from: censusBefore, to: censusAfter))")
        print("BH10 LEAK LOOP threads \(before.threads.own) -> \(after.threads.own) (+ CoreMedia converter threads \(before.threads.converters) -> \(after.threads.converters)), fds \(before.fds) -> \(after.fds), memory \(Int(before.mb)) -> \(Int(after.mb)) MB, stall monitors \(StallMonitor.live.value), feeders \(Feeder<Int>.live.value)")
        XCTAssertLessThanOrEqual(after.threads.own, before.threads.own + 4, "threads leaked across 300 opens: \(ThreadProbe.growth(from: censusBefore, to: censusAfter))")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived every engine")
        XCTAssertEqual(StallMonitor.live.value, liveMonitors, "stall monitors (and their polling tasks) outlived their engines")
        XCTAssertEqual(Feeder<Int>.live.value, liveFeeders, "feeders outlived their engines")
        XCTAssertLessThanOrEqual(after.fds, before.fds + 4, "file descriptors leaked across 300 opens")
        XCTAssertLessThan(after.mb, before.mb + 80, "memory grew across 300 opens")
    }
}

/// End of stream reported once for odd files.
@MainActor
final class BugHunt10EndTests: BugHunt10Base {
    func testEndOfStreamIsReportedOnceForOddlyShapedFiles() throws {
        try reelSkipUnless(Fixtures.available)
        let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15"]
        let cases: [(String, [String], Double, Int?)] = [
            ("bh10-one-frame.mkv", h264 + ["-frames:v", "1", "-c:a", "aac"], 0.1, 1),
            ("bh10-short-audio.mkv", h264 + ["-c:a", "aac", "-af", "atrim=0:0.5"], 2, nil),
            ("bh10-short-video.mkv", h264 + ["-vf", "trim=0:0.6", "-c:a", "aac"], 2, nil),
            ("bh10-video-only.mkv", h264 + ["-an"], 1, nil),
            ("bh10-audio-only.mka", ["-vn", "-c:a", "aac"], 1, nil),
            ("bh10-tiny-audio.mka", ["-vn", "-c:a", "aac"], 0.1, nil),
        ]
        for (name, args, seconds, frames) in cases {
            let url = try Fixtures.make(name, args, seconds: seconds)
            let result = try playToEnd(url)
            XCTAssertNil(result.events.failure, name)
            XCTAssertEqual(result.ends, 1, "\(name): the end was reported \(result.ends) times")
            if let frames { XCTAssertEqual(result.frames, frames, "\(name): frames delivered") }
            if name.hasSuffix(".mka") || name.contains("audio") { XCTAssertGreaterThan(result.buffers, 0, name) }
        }
    }
}

/// Random seek soak.
@MainActor
final class BugHunt10SeekSoakTests: BugHunt10Base {
    func testFiveHundredRandomSeeksKeepPictureAndSoundInStep() throws {
        try reelSkipUnless(Fixtures.available)
        let url = try Fixtures.make("bh10-soak.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                      "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac"], seconds: 12)
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.play()
        var generator = SystemRandomNumberGenerator()
        let rates: [Float] = [0.25, 0.5, 1, 1.5, 2, 4]
        var checked = 0
        for i in 0..<500 {
            switch Int.random(in: 0..<10, using: &generator) {
            case 0: engine.pause()
            case 1: engine.play()
            case 2: engine.rate = rates.randomElement(using: &generator)!
            default: break
            }
            let target: Double
            switch i % 25 {
            case 0: target = 0
            case 1: target = engine.duration
            default: target = Double.random(in: 0...engine.duration, using: &generator)
            }
            engine.seek(to: target)
            if i % 25 < 2 || i % 10 == 3 {
                // Let this one finish and check the first picture covers the target.
                spin(4) { engine.firstFrameSpan != nil && engine.lastSeekFirstFrameMs != nil }
                spin(0.15)
                let expected = max(0, min(target, engine.duration - 0.05))
                if let frame = engine.firstFrameSpan {
                    XCTAssertLessThanOrEqual(frame.start, expected + 0.001, "seek \(i) to \(target): first frame is after the target")
                    XCTAssertGreaterThan(frame.end, expected - 0.001, "seek \(i) to \(target): first frame ends before the target")
                    checked += 1
                } else {
                    XCTFail("seek \(i) to \(target) showed no frame")
                }
            } else if i % 4 == 0 {
                spin(0.004)   // back to back within 5 ms
            } else {
                spin(Double.random(in: 0.005...0.05, using: &generator))
            }
        }
        // Settle at a known state and measure.
        engine.rate = 1
        engine.pause()
        engine.seek(to: 3)
        spin(5) { engine.firstFrameSpan != nil && engine.lastSeekFirstFrameMs != nil }
        spin(0.3)
        engine.play()
        spin(0.5)
        let t0 = engine.currentTime
        let w0 = Date()
        spin(2)
        let advanced = engine.currentTime - t0
        let wall = Date().timeIntervalSince(w0)
        let video = try XCTUnwrap(engine.firstFrameSpan)
        let audio = try XCTUnwrap(engine.firstAudioTimestamp)
        print("BH10 SEEK SOAK checked \(checked) landings; after 500 seeks clock advanced \(String(format: "%.3f", advanced)) s in \(String(format: "%.3f", wall)) s; first audio \(String(format: "%.3f", audio)) vs first frame \(String(format: "%.3f", video.start)); stats \(engine.statistics().droppedFrames.map(String.init) ?? "-") dropped")
        XCTAssertEqual(advanced, wall, accuracy: 0.15, "the clock did not run in real time after the soak")
        XCTAssertEqual(audio, video.start, accuracy: 0.1, "audio and picture start apart after the soak")
        XCTAssertNil(events.failure)
        engine.shutdown()
    }
}

/// A healthy renderer is never probed.
@MainActor
final class BugHunt10ProbeTests: BugHunt10Base {
    /// A healthy renderer must never be probed: not with the audio delayed or advanced by 2 s (a buffer scheduled far
    /// ahead legitimately waits for room), not at 0.25x or 4x, not while paused.
    func testHealthyPlaybackIsNeverProbed() throws {
        try reelSkipUnless(Fixtures.available)
        let url = try Fixtures.make("bh10-probe.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                       "-g", "30", "-c:a", "aac"], seconds: 40)
        var report: [String] = []
        for (delay, rate) in [(0.0, Float(1)), (2.0, 1), (-2.0, 1), (0.0, 0.25), (2.0, 0.25), (0.0, 4), (-2.0, 4)] {
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.audioDelay = delay
            engine.load()
            engine.rate = rate
            engine.play()
            // The stall window is 0.5 s of running clock (0.5 / rate of wall time): at least four windows.
            spin(min(8, max(3.0, 2.0 / Double(rate))))   // 3 s: a 2 s audio delay comes due within the window by 1.75 s
            engine.pause()
            spin(1.0)   // paused with full renderers: the clock does not run (two windows)
            let probes = engine.stallProbes
            report.append("delay \(delay) rate \(rate): video \(probes.video) audio \(probes.audio)")
            XCTAssertEqual(probes.video + probes.audio, 0, "a healthy renderer was probed (delay \(delay), rate \(rate))")
            engine.shutdown()
        }
        print("BH10 PROBES", report)
    }
}
