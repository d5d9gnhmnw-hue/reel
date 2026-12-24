import CFFmpeg
import XCTest
@testable import Reel

/// Following a file that is still being written. The writer is a real ffmpeg process encoding in real time into the file (`-re`), so the file really
/// grows while Reel reads it: partly written packets at the end, a Matroska file without its final index, fragmented MP4.
@MainActor
final class GrowingFileTests: XCTestCase {
    private var scratch: URL!
    private var writers: [Process] = []
    private var savedQuiet = 0.0

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-growing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        savedQuiet = GrowthFollower.quietSeconds
        GrowthFollower.quietSeconds = 1.5
    }

    override func tearDown() {
        GrowthFollower.quietSeconds = savedQuiet
        for w in writers where w.isRunning { w.terminate() }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// Starts a real-time encoder writing `seconds` of test pattern into `name`; returns once the file has some bytes.
    @discardableResult
    private func startWriter(_ name: String, seconds: Int, extra: [String], minBytes: Int = 30_000) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                       "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "64k", "-t", "\(seconds)", "-flush_packets", "1"] + extra + [url.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run()
        writers.append(p)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size >= minBytes { return url }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw reelSkip("the writer produced no data")
    }

    private func fileSize(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }

    /// Reads to the end; returns the furthest media time seen (seconds), the packet count and whether the end was clean.
    private func readAll(_ demuxer: Demuxer, limit: Double = 40) -> (maxTime: Double, packets: Int, cleanEnd: Bool, took: Double) {
        let started = Date()
        var maxTime = 0.0, packets = 0
        while Date().timeIntervalSince(started) < limit {
            switch demuxer.readPacket() {
            case .packet(let p):
                packets += 1
                if let t = FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)) { maxTime = max(maxTime, t - demuxer.startOffsetSeconds) }
            case .endOfStream: return (maxTime, packets, true, Date().timeIntervalSince(started))
            case .failure(let code): if code != REEL_AVERROR_EAGAIN { return (maxTime, packets, false, Date().timeIntervalSince(started)) }
            }
        }
        return (maxTime, packets, false, Date().timeIntervalSince(started))
    }

    private func checkFollows(_ name: String, extra: [String], seconds: Int = 9) throws {
        let url = try startWriter(name, seconds: seconds, extra: extra)
        let sizeAtOpen = fileSize(url)
        let demuxer = try Demuxer(url: url, follow: true)
        let growth = try XCTUnwrap(demuxer.growth, "a file being written is followed")
        let result = readAll(demuxer)
        XCTAssertTrue(result.cleanEnd, "ends cleanly when the writer stops")
        XCTAssertGreaterThan(result.maxTime, Double(seconds) - 1.6, "plays past the length known at open (wrote \(seconds) s, file was \(sizeAtOpen) bytes at open, final \(fileSize(url)))")
        XCTAssertGreaterThan(fileSize(url), sizeAtOpen * 2)
        XCTAssertEqual(growth.source.ending, .quiet)
        XCTAssertGreaterThan(growth.source.waits, 0, "it did catch up with the writer and wait")
        let timeline = try XCTUnwrap(demuxer.liveTimeline)
        XCTAssertTrue(timeline.isFinished)
        XCTAssertEqual(timeline.end, result.maxTime, accuracy: 1.0, "the end of the timeline is what was read once the file stopped growing")
        XCTAssertTrue(growth.summary(playhead: 0).contains("stopped growing"))
    }

    func testFollowsAnMPEGTransportStreamBeingWritten() throws { try checkFollows("grow.ts", extra: ["-f", "mpegts"]) }
    func testFollowsAMatroskaFileBeingWritten() throws { try checkFollows("grow.mkv", extra: ["-f", "matroska"]) }
    func testFollowsAFragmentedMP4BeingWritten() throws { try checkFollows("grow.mp4", extra: ["-f", "mp4", "-movflags", "frag_keyframe+empty_moov+default_base_moof"]) }

    func testAFileThatIsNotBeingWrittenIsNeverFollowed() throws {
        let file = try Fixtures.make("not-growing.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], seconds: 2)
        let copy = scratch.appendingPathComponent("old.mp4")
        try FileManager.default.copyItem(at: file, to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: copy.path)
        XCTAssertFalse(GrowthFollower.looksActive(copy))
        let demuxer = try Demuxer(url: copy, follow: true)
        XCTAssertNil(demuxer.growth)
        XCTAssertNil(demuxer.liveTimeline)
        let result = readAll(demuxer)
        XCTAssertTrue(result.cleanEnd)
        XCTAssertLessThan(result.took, 1.0, "the ordinary path: no waiting at the end")
    }

    func testAFinishedFileWithAFreshDateOpensAsAnOrdinaryFileAfterAShortLook() throws {
        let file = try Fixtures.make("fresh-finished.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-f", "mpegts"], seconds: 2)
        let copy = scratch.appendingPathComponent("fresh.ts")
        try FileManager.default.copyItem(at: file, to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
        let started = Date()
        let demuxer = try Demuxer(url: copy, follow: true)
        XCTAssertNil(demuxer.growth, "a file that does not grow while it is watched is not followed")
        let result = readAll(demuxer)
        let total = Date().timeIntervalSince(started)
        XCTAssertTrue(result.cleanEnd)
        XCTAssertLessThan(total, 3, "the end comes at once (the only wait is the short look at the start)")
        XCTAssertEqual(result.maxTime, 2, accuracy: 0.6)
    }

    /// Found by the full run: every file written in the last 15 s (a fresh download or export) was followed as if still growing, so its
    /// timeline came from what had been read so far instead of the container's own length, and seeks near the end were clamped.
    func testAFreshFinishedFileKeepsItsRealLengthUntilItReallyGrows() throws {
        let file = try Fixtures.make("fresh-finished-long.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20)
        let copy = scratch.appendingPathComponent("fresh-long.mkv")
        try FileManager.default.copyItem(at: file, to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy.path)
        let opened = try MediaProbe.open(copy, follow: true)
        XCTAssertNil(opened.demuxer.liveTimeline, "a file that has not grown since it was opened keeps its own timeline")
        XCTAssertEqual(opened.info.duration, 20, accuracy: 0.3)
    }

    func testAFileCutShorterWhileFollowedEndsAtOnceAndSaysSo() throws {
        let url = try startWriter("cut.ts", seconds: 12, extra: ["-f", "mpegts"], minBytes: 60_000)
        let demuxer = try Demuxer(url: url, follow: true)
        let growth = try XCTUnwrap(demuxer.growth)
        for _ in 0..<50 { _ = demuxer.readPacket() }
        writers.forEach { if $0.isRunning { $0.terminate() } }
        Thread.sleep(forTimeInterval: 0.3)
        let size = fileSize(url)
        XCTAssertEqual(truncate(url.path, off_t(size / 4)), 0)
        let result = readAll(demuxer, limit: 15)
        XCTAssertTrue(result.cleanEnd)
        XCTAssertLessThan(result.took, 1.2, "no waiting for a file that shrank")
        XCTAssertEqual(growth.source.ending, .truncated)
        XCTAssertTrue(growth.summary(playhead: 0).contains("cut shorter"))
    }

    func testAFileReplacedWhileFollowedEndsAndTheNewFileIsNotMixedIn() throws {
        let url = try startWriter("swap.ts", seconds: 12, extra: ["-f", "mpegts"], minBytes: 60_000)
        let demuxer = try Demuxer(url: url, follow: true)
        let growth = try XCTUnwrap(demuxer.growth)
        for _ in 0..<50 { _ = demuxer.readPacket() }
        writers.forEach { if $0.isRunning { $0.terminate() } }
        Thread.sleep(forTimeInterval: 0.3)
        let other = scratch.appendingPathComponent("other.ts")
        try Data(repeating: 0x47, count: 188 * 100).write(to: other)
        XCTAssertEqual(rename(other.path, url.path), 0)
        let result = readAll(demuxer, limit: 20)
        XCTAssertTrue(result.cleanEnd)
        XCTAssertEqual(growth.source.ending, .replaced)
    }

    func testTheEndKeepsMovingInThePlayerAndGoToEndFollowsIt() throws {
        let url = try startWriter("player.ts", seconds: 14, extra: ["-f", "mpegts"], minBytes: 120_000)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.resumePlayback = false
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, autoplay: true)
        func spin(_ s: Double, until: () -> Bool = { false }) { let end = Date().addingTimeInterval(s); while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        spin(30) { model.status == .ready && model.liveTimeline != nil && model.displayTime > 0.5 }
        XCTAssertEqual(model.status, .ready)
        let first = try XCTUnwrap(model.liveTimeline)
        XCTAssertEqual(first.kind, .growingFile)
        XCTAssertEqual(model.goToLiveTitle, "Go to End")
        spin(5)
        let later = try XCTUnwrap(model.liveTimeline)
        XCTAssertGreaterThan(later.end, first.end + 2, "the length keeps growing with the file")
        XCTAssertEqual(model.duration, later.end, accuracy: 3, "the player's length follows")
        // The row may say "no new data lately" while the writer has its turn to wait: then the next data is waited for. ("Stopped growing" counts only if it
        // says so at once, as before; waiting for it would pass whatever the row says while the file grows. "Cut shorter" stays, and fails here: that is what
        // this test met on a busy Mac, see HuntT9OvertakenTests.)
        func row() -> String { model.engine?.sourceStatisticsRows.first?.value ?? "no row" }
        let atOnce = row()
        if !atOnce.contains("growing") { spin(10) { row().contains("still growing") } }
        XCTAssertTrue(atOnce.contains("growing") || row().contains("still growing"), "\(atOnce), then \(row())")
        model.goToLive()
        spin(5)
        XCTAssertGreaterThan(model.displayTime, (model.liveTimeline?.end ?? 0) - 6, "Go to End lands near the end of what is written")
        spin(25) { model.liveTimeline?.isFinished == true }
        XCTAssertEqual(model.liveTimeline?.isFinished, true, "once the file stops growing the player knows it is final")
        model.shutdown()
    }
}
