import CFFmpeg
import XCTest
@testable import Reel

/// Lane W bug hunt over the rewind buffer through the real demuxer: a stream that drops, stalls, changes picture size and takes the disk away.
/// Everything is served by the loopback stub on 127.0.0.1.
@MainActor
final class BugHuntWTests: XCTestCase {
    // Finding while writing these: a live HTTP stream that is closed cleanly is reconnected by FFmpeg (reconnect_streamed), with or without the rewind buffer,
    // so only a server that stays away ends it. The buffer's own end handling is covered by TimeShiftStoreTests.
    private var server: StubServer!
    private var base: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-huntw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        TimeShiftFolders.baseOverride = base
    }

    override func tearDown() {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let base {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
            try? FileManager.default.removeItem(at: base)
        }
    }

    private func serve(_ data: Data, bytesPerSecond: Double, speed: Double = 4, _ tweak: ((inout StubServer.FileBehavior) -> Void)? = nil) throws -> URL {
        server = try StubServer()
        var b = StubServer.FileBehavior(ranges: false, contentType: "video/mp2t")
        b.unknownLength = true
        b.chunk = 9400
        b.pace = 9400 / (bytesPerSecond * speed)
        tweak?(&b)
        server.serve("/live.ts", data: data, b)
        return server.base("/live.ts")
    }

    private func wait(_ seconds: Double, until: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { Thread.sleep(forTimeInterval: 0.02) }
    }

    private func drain(_ demuxer: Demuxer, limit: Int = 4000, within seconds: Double = 20) -> (packets: Int, ended: Bool) {
        let start = Date()
        var packets = 0
        while packets < limit, Date().timeIntervalSince(start) < seconds {
            switch demuxer.readPacket() {
            case .packet: packets += 1
            case .endOfStream: return (packets, true)
            case .failure(let code): if code != -EAGAIN { return (packets, true) }
            }
        }
        return (packets, false)
    }

    func testAConnectionThatDropsOnceMidStreamNeverHangsReadingOrRewinding() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 16)
        let data = try Data(contentsOf: file.url)
        let url = try serve(data, bytesPerSecond: file.bytesPerSecond, speed: 4) { $0.dropAfter = data.count / 2; $0.dropConnections = 1 }
        let demuxer = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        // (FFmpeg reconnects a dropped or closed live connection by itself, so the stream never "ends" while the server answers; take the server away.)
        wait(20) { (demuxer.liveTimeline?.end ?? 0) > 6 }
        server.stop()
        XCTAssertGreaterThan(try XCTUnwrap(demuxer.liveTimeline).end, 6)
        var longest: TimeInterval = 0
        for target in [0.0, 3, 1, 6, 2] {
            let t = Date()
            try? demuxer.seek(to: target)
            for _ in 0..<20 { _ = demuxer.readPacket() }
            longest = max(longest, Date().timeIntervalSince(t))
        }
        XCTAssertLessThan(longest, 2, "seeking and reading a buffer whose connection dropped never waits for the network (\(longest) s)")
    }

    func testAStallAtTheEdgeWaitsWithoutBlockingAndResumes() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 16)
        let data = try Data(contentsOf: file.url)
        let url = try serve(data, bytesPerSecond: file.bytesPerSecond, speed: 4) { $0.stallAfter = data.count / 3; $0.stall = 4 }
        let demuxer = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        // Read at the edge during the stall: every call returns within a moment (the Session sleeps and retries on EAGAIN), never blocks for the whole stall.
        var longest: TimeInterval = 0
        let start = Date()
        // The stub's stream ends and is connected to again every few seconds, which starts the buffer over: wait for it to pass 10 s, do not look once.
        var reached = 0.0
        while Date().timeIntervalSince(start) < 14 || (reached <= 10 && Date().timeIntervalSince(start) < 30) {
            let t = Date()
            _ = demuxer.readPacket()
            longest = max(longest, Date().timeIntervalSince(t))
            reached = max(reached, demuxer.liveTimeline?.end ?? 0)
        }
        XCTAssertLessThan(longest, 1.0, "one read never blocks for long (\(longest) s)")
        XCTAssertGreaterThan(reached, 10, "after the stall the stream went on and the buffer grew past it (\(reached) s)")
    }

    func testTheBufferSurvivesAnUnwritableFolderInMemory() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path) }
        let file = try TimeShiftStreamTests.liveFile(seconds: 12)
        let url = try serve(try Data(contentsOf: file.url), bytesPerSecond: file.bytesPerSecond, speed: 4)
        let demuxer = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift, "no disk means a memory-only buffer, not no buffer")
        wait(20) { (demuxer.liveTimeline?.end ?? 0) > 8 }
        XCTAssertGreaterThan(try XCTUnwrap(demuxer.liveTimeline).end, 8)
        XCTAssertEqual(shift.store.readout().diskBytes, 0)
        try demuxer.seek(to: 1)
        XCTAssertGreaterThan(drain(demuxer, limit: 100, within: 10).packets, 50)
    }

    func testAPictureSizeChangeAndTimeJumpMidStreamDoNotBreakTheBuffer() throws {
        let a = try Fixtures.make("hunt-a.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k", "-f", "mpegts"], seconds: 8)
        let b = try Fixtures.make("hunt-b.ts", ["-vf", "scale=160:90", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k", "-output_ts_offset", "500", "-f", "mpegts"], seconds: 8)
        let data = try Data(contentsOf: a) + (try Data(contentsOf: b))
        let url = try serve(data, bytesPerSecond: Double(data.count) / 16, speed: 4)
        let demuxer = try Demuxer(url: url, shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        let shift = try XCTUnwrap(demuxer.shift)
        // The stub closes cleanly and FFmpeg reconnects (see the note at the top), so the stream never ends and the buffer keeps restarting from the
        // jump; sampling at a fixed time (the old wait for `ended`, which only ever timed out) read a moment just after a restart under load (0.3 s, 1.6 s).
        // Wait for the usable stretch to appear instead; the thresholds are the same.
        wait(30) { shift.store.ended || ((demuxer.liveTimeline).map { $0.end - $0.start } ?? 0) > 3 }
        let timeline = try XCTUnwrap(demuxer.liveTimeline)
        XCTAssertGreaterThan(timeline.end - timeline.start, 3, "the buffer holds a usable stretch after the jump (\(timeline.start)…\(timeline.end))")
        XCTAssertLessThan(timeline.end - timeline.start, 40, "a 500 second jump does not become a 500 second timeline")
        try demuxer.seek(to: timeline.start + 0.5)
        XCTAssertGreaterThan(drain(demuxer, limit: 300, within: 10).packets, 50)
    }

    func testASeekStormAtASmallCapWhileTheStreamKeepsArriving() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 30)
        let url = try serve(try Data(contentsOf: file.url), bytesPerSecond: file.bytesPerSecond, speed: 3)
        let policy = ShiftPolicy(maxSeconds: 6, maxBytes: Int64(file.bytesPerSecond * 4), hotSeconds: 1, segmentBytes: 32 << 10)
        let demuxer = try Demuxer(url: url, shift: policy)
        let shift = try XCTUnwrap(demuxer.shift)
        wait(15) { (demuxer.liveTimeline?.end ?? 0) > 6 }
        var rng = SeededGenerator(seed: 77)
        var landings = 0
        let deadline = Date().addingTimeInterval(40)
        while landings < 150, Date() < deadline {
            let t = demuxer.liveTimeline ?? LiveTimeline(kind: .timeShift, start: 0, end: 10, isFinished: false)
            let target = t.start - 3 + Double(rng.next() % 1000) / 1000 * (t.end - t.start + 6)     // some targets fall off either end
            try? demuxer.seek(to: target)
            for _ in 0..<5 { if case .packet = demuxer.readPacket() { break } }
            landings += 1
            XCTAssertLessThanOrEqual(shift.store.readout().diskBytes + shift.store.readout().memoryBytes, Int64(file.bytesPerSecond * 4) + (2 << 20), "the cap holds during the storm")
        }
        XCTAssertGreaterThanOrEqual(landings, 150)
        _ = shift.takeCursorLost()
        XCTAssertGreaterThan(drain(demuxer, limit: 50, within: 10).packets, 10, "after the storm reading still works")
    }
}
