import CFFmpeg
import XCTest
@testable import Reel

/// Pause and rewind on a live stream served by the loopback stub (127.0.0.1 only): the buffer fills while nothing is playing, going back and
/// going live move the cursor, and the folder is gone when the stream closes.
@MainActor
final class TimeShiftStreamTests: XCTestCase {
    private var server: StubServer!
    private var base: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-shift-stream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }

    override func tearDown() {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    static func liveFile(seconds: Double = 40) throws -> (url: URL, bytesPerSecond: Double) {
        let url = try Fixtures.make("live-shift-\(Int(seconds)).ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
                                                                    "-c:a", "aac", "-b:a", "64k", "-f", "mpegts"], seconds: seconds)
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 1
        return (url, Double(size) / seconds)
    }

    /// Serves the file with no length, at `speed` times real time.
    @discardableResult
    func serveLive(_ file: (url: URL, bytesPerSecond: Double), speed: Double = 1, behavior: ((inout StubServer.FileBehavior) -> Void)? = nil) throws -> URL {
        server = try StubServer()
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 9400
        b.pace = 9400 / (file.bytesPerSecond * speed)
        behavior?(&b)
        server.serve("/live.ts", data: try Data(contentsOf: file.url), b)
        return server.base("/live.ts")
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func wait(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    }

    func testALiveStreamIsBufferedWhetherOrNotAnyoneReadsAndSeeksBackAndGoesLive() throws {
        let url = try serveLive(try Self.liveFile(), speed: 4)       // 40 s of stream arrive in about 10 s
        let demuxer = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift, "a stream with no length is buffered")
        wait(20) { demuxer.liveTimeline.map { $0.end > 8 } ?? false }
        let early = try XCTUnwrap(demuxer.liveTimeline)
        XCTAssertGreaterThan(early.end, 8, "the pump read ahead although nothing was reading")
        XCTAssertGreaterThan(shift.store.readout().diskBytes, 0, "older packets are on disk")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 1, "one private folder per stream")

        // Read from the start: the first packet is at the buffer's first picture.
        guard case .packet(let first) = demuxer.readPacket() else { return XCTFail("no packet") }
        XCTAssertGreaterThan(first.pointer.pointee.size, 0)
        // Back to 5 s: the next video packet is a key picture at or before 5 s (+ offset).
        wait(20) { (demuxer.liveTimeline?.end ?? 0) > 12 }
        try demuxer.seek(to: 5)
        var landed: Double?
        for _ in 0..<400 {
            guard case .packet(let p) = demuxer.readPacket() else { continue }
            if p.streamIndex == shift.anchorStreamIndex {
                XCTAssertTrue(p.isKeyframe)
                landed = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)).map { $0 - demuxer.startOffsetSeconds }
                break
            }
        }
        XCTAssertEqual(try XCTUnwrap(landed), 5, accuracy: 1.05, "lands on the key picture at or before 5 s (one-second groups)")
        XCTAssertLessThanOrEqual(try XCTUnwrap(landed), 5.001)
        // Go live: the newest key picture.
        XCTAssertTrue(shift.goLive())
        let edge = try XCTUnwrap(demuxer.liveTimeline).end
        for _ in 0..<400 {
            guard case .packet(let p) = demuxer.readPacket(), p.streamIndex == shift.anchorStreamIndex else { continue }
            let t = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)).map { $0 - demuxer.startOffsetSeconds } ?? 0
            XCTAssertGreaterThan(t, edge - 3.5, "Go to Live is within one group of the newest picture")
            break
        }
        let folder = try FileManager.default.contentsOfDirectory(atPath: base.path)
        XCTAssertEqual(folder.count, 1)
        shift.stop()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0, "closing removes the folder")
    }

    func testTheFolderIsGoneWhenTheDemuxerIsReleased() throws {
        let openBefore = TimeShiftFolders.openFolderCount      // (TimeShiftStoreTests makes folders that only the end of the process removes)
        let url = try serveLive(try Self.liveFile(seconds: 10), speed: 2)
        var demuxer: Demuxer? = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30))
        XCTAssertNotNil(demuxer?.shift)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 1)
        demuxer = nil
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0)
        XCTAssertEqual(TimeShiftFolders.openFolderCount, openBefore)
    }

    func testAFileWithALengthIsNeverBuffered() throws {
        let file = try Fixtures.make("shift-finite.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], seconds: 3)
        server = try StubServer()
        server.serve("/finite.mp4", data: try Data(contentsOf: file), .init(ranges: true, contentType: "video/mp4"))
        let demuxer = try Demuxer(url: server.base("/finite.mp4"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30))
        XCTAssertNil(demuxer.shift)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0)
        // The player's own interrupt still works on it (the gate passes the token on).
        demuxer.interrupt.cancel()
        XCTAssertTrue(demuxer.interrupt.isCancelled)
    }

    func testPausePlayGoBackAndGoLiveInThePlayer() throws {
        try pausePlayGoBackAndGoLive(speed: 1)
    }

    /// The same walk-through with a stream that arrives at 85 % of real time (a loaded machine delivers like this). With the old fixed four-second
    /// pause the player was only 3.3 to 3.7 s behind (inside the 4 s "live" window) here, which was the flake.
    func testPausePlayGoBackAndGoLiveInThePlayerWithASlowStream() throws {
        try pausePlayGoBackAndGoLive(speed: 0.85)
    }

    private func pausePlayGoBackAndGoLive(speed: Double) throws {
        let url = try serveLive(try Self.liveFile(), speed: speed)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, autoplay: true)
        spin(40) { model.status == .ready && model.displayTime > 3 }
        XCTAssertEqual(model.status, .ready)
        let timeline = try XCTUnwrap(model.liveTimeline, "the player shows a timeline for a buffered stream")
        XCTAssertEqual(timeline.kind, .timeShift)
        XCTAssertTrue(model.canGoToLive)
        spin(2)
        let stats = try XCTUnwrap(model.engine?.statistics())
        _ = stats
        XCTAssertTrue(model.engine?.sourceStatisticsRows.first?.value.contains("held") == true)

        // Pause: the picture stops, the buffer keeps filling.
        model.pause()
        spin(0.5)
        let pausedAt = model.displayTime
        let endAtPause = try XCTUnwrap(model.liveTimeline).end
        spin(4)
        // The buffer grows at the stream's own pace, which is below real time on a loaded machine: wait for it to be clearly outside the
        // "live" window instead of assuming four seconds of pause are four seconds of stream.
        spin(30) { model.secondsBehindLive > LiveTimeline.liveTolerance + 0.5 }
        XCTAssertEqual(model.displayTime, pausedAt, accuracy: 0.2, "paused means paused")
        XCTAssertGreaterThan(try XCTUnwrap(model.liveTimeline).end, endAtPause + 2.5, "the buffer keeps growing while paused")
        XCTAssertGreaterThan(model.secondsBehindLive, 3)
        XCTAssertFalse(model.isAtLiveEdge, "pausedAt \(pausedAt) endAtPause \(endAtPause) end now \(model.liveTimeline?.end ?? -1) displayTime \(model.displayTime) behind \(model.secondsBehindLive)")

        // Play: continues from where it stopped, still behind.
        model.play()
        spin(3) { model.displayTime > pausedAt + 1.5 }
        XCTAssertGreaterThan(model.displayTime, pausedAt + 1, "resumes at the paused place")
        XCTAssertGreaterThan(model.secondsBehindLive, 2.5)

        // Back 2 s, then Go to Live.
        let before = model.displayTime
        model.seek(by: -2)
        spin(3) { model.displayTime < before - 1 }
        XCTAssertLessThan(model.displayTime, before - 0.5)
        model.goToLive()
        spin(8) { model.isAtLiveEdge }
        XCTAssertTrue(model.isAtLiveEdge, "back at the newest picture (behind by \(model.secondsBehindLive) s)")
        model.shutdown()
        spin(1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path).count, 0, "no buffer folder left after the window closes")
    }
}
