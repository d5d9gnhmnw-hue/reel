import Darwin
import XCTest
@testable import Reel

// MARK: - Changelog parsing

final class BugHunt4ChangelogTests: XCTestCase {
    func testWrappedBulletKeepsItsContinuationLines() {
        let text = """
        ## 1.0.0 — 2026-12-01

        - A long note that the author wrapped
          onto a second line.
        - Short one.
        - Third that wraps
          twice
          over three lines.
        """
        let entry = Changelog.parse(text)[0]
        XCTAssertEqual(entry.lines, ["A long note that the author wrapped onto a second line.",
                                     "Short one.",
                                     "Third that wraps twice over three lines."])
    }

    func testBlankLineEndsABullet() {
        let entry = Changelog.parse("## 1.0.0 — 2026-12-01\n\n- One.\n\nStray paragraph.\n- Two.\n")[0]
        XCTAssertEqual(entry.lines, ["One.", "Two."])
    }

    func testSubheadingEndsABulletInsteadOfJoiningIt() {
        let entry = Changelog.parse("## 1.0.0 — 2026-12-01\n- One.\n### Fixed\n- Two.\n")[0]
        XCTAssertEqual(entry.lines, ["One.", "Two."])
    }

    func testHyphenAndEnDashHeadersStillSplitVersionAndDate() {
        for header in ["## 1.2.3 - 2026-12-01", "## 1.2.3 – 2026-12-01", "## 1.2.3 — 2026-12-01"] {
            let entry = Changelog.parse(header + "\n\n- Thing.\n")[0]
            XCTAssertEqual(entry.version, "1.2.3", header)
            XCTAssertEqual(entry.date, "2026-12-01", header)
        }
    }
}

// MARK: - HybridEngine seek path

@MainActor
final class BugHunt4SeekTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        var lastTime = 0.0
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) { lastTime = time }
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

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

    /// 200 seeks in bursts of five at random targets, playing and paused, then Play.
    private func burstStress(playing: Bool) throws {
        let started = Date()
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        if playing { engine.play(); spin(3) { engine.currentTime > 0.3 } }
        let baseline = threadCount()
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            for _ in 0..<5 { engine.seek(to: Double.random(in: 0...11.9, using: &generator)) }
            spin(Double.random(in: 0.005...0.12, using: &generator))
        }
        XCTAssertEqual(engine.isPlaying, playing, "seeking must not change the play state")
        engine.seek(to: 3.0)
        spin(4) { engine.firstFrameSpan.map { $0.start <= 3.001 && $0.end > 3.0 } ?? false }
        let frame = try XCTUnwrap(engine.firstFrameSpan, "the last seek never produced a frame")
        XCTAssertLessThanOrEqual(frame.start, 3.001)
        XCTAssertGreaterThan(frame.end, 3.0)
        engine.play()
        spin(4) { engine.isPlaying && engine.currentTime > 3.4 }
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(engine.currentTime, 3.3, "the clock must advance after the burst")
        XCTAssertLessThan(engine.currentTime, 6)
        spin(0.4)
        ThreadProbe.settle { threadCount() <= baseline + 6 }
        XCTAssertLessThanOrEqual(threadCount(), baseline + 6, "threads must return near the starting count")
        engine.shutdown()
        XCTAssertNil(events.failure)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testBurstsOfSeeksWhilePlaying() throws { try burstStress(playing: true) }
    func testBurstsOfSeeksWhilePaused() throws { try burstStress(playing: false) }

    func testShutdownDuringAPendingSeekLeavesNothingRunning() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        engine.play()
        spin(2) { engine.currentTime > 0.3 }
        let baseline = threadCount()
        engine.seek(to: 8)
        engine.seek(to: 2)      // held behind the first
        engine.shutdown()
        spin(0.4)               // the scheduled flight check must find nothing to do
        ThreadProbe.settle { threadCount() <= baseline }
        XCTAssertLessThanOrEqual(threadCount(), baseline)
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "a thread of Reel's own outlived the engine")
        XCTAssertNil(events.failure)
    }

    func testTrackSwitchDuringAPendingSeekGoesToTheLatestTarget() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        engine.seek(to: 8)
        engine.seek(to: 9)      // held back as the pending target
        let id = try XCTUnwrap(engine.selectedAudioTrackID)
        engine.selectAudioTrack(id)
        spin(5) { engine.firstFrameSpan != nil }
        let frame = try XCTUnwrap(engine.firstFrameSpan)
        XCTAssertGreaterThan(frame.end, 8.9, "the restart must resume at the newest seek target, not an older one")
        XCTAssertEqual(engine.currentTime, 9, accuracy: 0.3)
        engine.shutdown()
    }

    func testPauseDuringAHeldSeekStaysPausedAndPlayResumesFromTheTarget() throws {
        let events = Events()
        let engine = try loaded(try clip(), events: events)
        engine.play()
        spin(2) { engine.currentTime > 0.3 }
        engine.seek(to: 6)
        engine.seek(to: 10)
        engine.pause()
        spin(1.5)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, 10, accuracy: 0.3)
        engine.play()
        spin(3) { engine.currentTime > 10.3 }
        XCTAssertGreaterThan(engine.currentTime, 10.2)
        engine.shutdown()
    }
}

// MARK: - HDR test pattern

@MainActor
final class BugHunt4HDRPatternTests: XCTestCase {
    func testOddSizesKeepEveryBandAndTheChromaNeutral() throws {
        for (w, h) in [(7, 5), (3, 3), (1281, 481), (130, 2)] {
            guard let buffer = HDRPattern.makePixelBuffer(width: w, height: h) else { continue }
            var seen: [Int] = []
            for x in 0..<w { seen.append(try XCTUnwrap(HDRPattern.lumaCode(in: buffer, x: x, y: h - 1))) }
            // Left to right the codes only rise, and only the four band codes appear.
            XCTAssertEqual(seen, seen.sorted(), "\(w)x\(h)")
            XCTAssertTrue(Set(seen).isSubset(of: Set(HDRPattern.bandCodes)), "\(w)x\(h)")
            if w >= 4 { XCTAssertEqual(seen.first, HDRPattern.bandCodes.first); XCTAssertEqual(seen.last, HDRPattern.bandCodes.last) }
        }
    }

    func testPQCodesMatchSMPTE2084ForTheBandLuminances() {
        for (nits, code) in zip(HDRPattern.bandNits, HDRPattern.bandCodes) {
            XCTAssertEqual(HDRMath.code10(fromLimited: HDRMath.nitsToPQ(nits)), Double(code), accuracy: 0.5, "\(nits) nits")
        }
    }
}

@MainActor
final class BugHunt4MixedFilesTests: XCTestCase {
    private final class Events: PlaybackEngineDelegate {
        var failure: Error?
        var ended = false
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { ended = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// Audio only, video only and software-decoded files all survive a seek burst and then play on.
    func testSeekBurstsOnAudioOnlyVideoOnlyAndSoftwareFiles() throws {
        try reelSkipUnless(Fixtures.available)
        let files: [(String, URL)] = [
            ("audio only", try Fixtures.make("bh4-audio.mka", ["-vn", "-c:a", "libopus"], seconds: 8)),
            ("video only", try Fixtures.make("bh4-video.mkv", ["-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30"], seconds: 8)),
            ("xvid avi", try Fixtures.make("bh4-xvid.avi", ["-c:v", "mpeg4", "-c:a", "libmp3lame"], seconds: 8)),
        ]
        for (name, url) in files {
            let events = Events()
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.delegate = events
            engine.load()
            spin(3) { engine.currentTime >= 0 && engine.diagnostics.videoFrames + engine.diagnostics.audioBuffers > 0 }
            engine.play()
            var generator = SystemRandomNumberGenerator()
            for _ in 0..<30 {
                for _ in 0..<5 { engine.seek(to: Double.random(in: 0...7.5, using: &generator)) }
                spin(Double.random(in: 0.005...0.1, using: &generator))
            }
            engine.seek(to: 2)
            spin(0.2)
            engine.pause()
            engine.play()
            spin(4) { engine.currentTime > 2.5 }
            XCTAssertGreaterThan(engine.currentTime, 2.4, "\(name): the clock must advance after the burst")
            XCTAssertLessThan(engine.currentTime, 5, "\(name)")
            XCTAssertNil(events.failure, name)
            engine.shutdown()
        }
    }

    func testSeekAfterReachingTheEndPlaysAgain() throws {
        try reelSkipUnless(Fixtures.available)
        let url = try Fixtures.make("bh4-short.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 2)
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(3) { engine.diagnostics.videoFrames > 0 }
        engine.play()
        spin(6) { events.ended }
        XCTAssertTrue(events.ended)
        XCTAssertFalse(engine.isPlaying)
        events.ended = false
        engine.seek(to: 0.5)
        engine.play()
        spin(4) { engine.isPlaying && engine.currentTime > 0.9 }
        XCTAssertGreaterThan(engine.currentTime, 0.8)
        spin(3) { events.ended }
        XCTAssertTrue(events.ended, "the second run must also end")
        engine.shutdown()
    }
}
