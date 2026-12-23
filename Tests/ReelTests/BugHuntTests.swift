import AVFoundation
import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

final class BugHuntTests: XCTestCase {
    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
    }

    private func av1() throws -> URL {
        try Fixtures.make("av1.mkv", ["-c:v", "libsvtav1", "-preset", "12", "-crf", "40", "-pix_fmt", "yuv420p", "-svtav1-params", "lp=1", "-c:a", "libopus"])
    }

    /// Opens the AV1 fixture with a hardware-only decoder that cannot start, so the software fallback must run.
    private func failingHardwareDecoder() throws -> (Demuxer, VideoDecoder, Int) {
        let demuxer = try Demuxer(url: try av1())
        let v = try XCTUnwrap(demuxer.info.primaryVideo)
        let decoder = try VideoDecoder(parameters: demuxer.codecParameters(v.index), timeBase: demuxer.timeBase(v.index),
                                       frameRate: demuxer.averageFrameRate(v.index), startOffsetSeconds: demuxer.startOffsetSeconds,
                                       hardware: true, simulateHardwareFailure: true)
        demuxer.setActiveStreams([v.index])
        return (demuxer, decoder, v.index)
    }

    private func drain(_ decoder: VideoDecoder) -> [Double] {
        var times: [Double] = []
        while case .frame(let out) = decoder.receive() { times.append(out.presentationTime.seconds) }
        return times
    }

    /// Regression: the fallback replays the packets the failed decoder swallowed, but stopped at the
    /// software decoder's first "send again" answer, so every startup packet after the first was lost.
    func testFallbackReplaysEveryStartupPacket() throws {
        let (demuxer, decoder, index) = try failingHardwareDecoder()
        var sent = 0
        while sent < 3, case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == index else { continue }
            XCTAssertEqual(decoder.send(p), 0)
            sent += 1
        }
        _ = decoder.send(nil)
        let times = drain(decoder)
        XCTAssertEqual(decoder.decoderName, "libdav1d")
        XCTAssertEqual(times.count, 3, "three packets went in, three frames must come out: \(times)")
    }

    /// Regression: a packet the decoder refused with "send again" was recorded for replay as well as
    /// resent by the caller, so the fallback decoded it twice.
    func testRefusedPacketIsNotReplayedTwice() throws {
        let (demuxer, decoder, index) = try failingHardwareDecoder()
        var sent = 0
        var times: [Double] = []
        while sent < 6, case .packet(let p) = demuxer.readPacket() {
            guard p.streamIndex == index else { continue }
            var r = decoder.send(p)
            var attempts = 0
            while r == REEL_AVERROR_EAGAIN, attempts < 8 { times += drain(decoder); r = decoder.send(p); attempts += 1 }
            sent += 1
        }
        _ = decoder.send(nil)
        times += drain(decoder)
        XCTAssertEqual(times.count, 6, "six packets, six frames: \(times)")
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(Set(times).count, times.count, "no frame twice: \(times)")
    }

    @MainActor
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
    }

    /// Regression: seeking cleared the subtitle store and playback resumed from a keyframe, so a long
    /// cue that began before that point vanished until the next cue.
    @MainActor
    func testLongSubtitleSurvivesASeekIntoIt() throws {
        let srt = Fixtures.dir.appendingPathComponent("long.srt")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        try "1\n00:00:01,000 --> 00:00:11,000\nA long speech\n\n2\n00:00:11,500 --> 00:00:11,900\nLater\n".write(to: srt, atomically: true, encoding: .utf8)
        let url = try Fixtures.make("long-sub.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                    "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-c:a", "aac", "-c:s", "srt", "-disposition:s:0", "default"], seconds: 12)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.load()
        XCTAssertNotNil(engine.selectedSubtitleTrackID)
        spin(0.5)
        engine.seek(to: 7.2)
        spin(1.0)
        let cues = engine.embeddedSubtitles?.cues(at: 7.2) ?? []
        XCTAssertEqual(cues.first?.text, "A long speech", "the cue that spans the seek target must still be on screen")
        engine.shutdown()
    }
}

@MainActor
final class BugHuntPlayerTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
    }

    /// Regression: when AVFoundation gave up in the middle of a file, the extended engine took over
    /// at the very start instead of where the viewer was.
    func testEngineHandOverKeepsThePlaybackPosition() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("handover.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 30)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.engineKind, .native)
        model.seek(to: 12)
        spin(3) { abs(model.currentTime - 12) < 0.5 && (model.engine?.currentTime ?? 0) > 11.5 }
        let failing = try XCTUnwrap(model.engine)
        model.engine(failing, didFail: NSError(domain: "test", code: 1))
        spin(10) { model.engineKind == .extended && model.status == .ready }
        XCTAssertEqual(model.engineKind, .extended)
        spin(1) { false }
        XCTAssertEqual(model.engine?.currentTime ?? 0, 12, accuracy: 1.5, "playback must continue where it was")
        model.shutdown()
    }
}
