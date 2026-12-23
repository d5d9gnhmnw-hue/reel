import XCTest
@testable import Reel

/// Lane Z, item 3: the encoder lines, and the plan for a video with a long wait between key pictures.
final class KeyPictureGapAndEncoderReportTests: XCTestCase {
    private func make(gop: Int, seconds: Int = 40) throws -> URL {
        try reelSkipUnless(Fixtures.available, "no ffmpeg")
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-gap-\(UUID().uuidString.prefix(8)).mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(seconds)", "-c:v", "libx264", "-g", "\(gop)", "-keyint_min", "\(gop)", "-sc_threshold", "0",
                       "-pix_fmt", "yuv420p", "-an", url.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return url
    }

    func testTheGapIsMeasuredFromThePacketFlags() throws {
        let long = try make(gop: 500)       // key pictures every 20 s
        let short = try make(gop: 50)       // every 2 s
        let a = try XCTUnwrap(KeyPictureGap.measure(url: long))
        let b = try XCTUnwrap(KeyPictureGap.measure(url: short))
        XCTAssertEqual(a.longestGap, 20, accuracy: 0.2)
        XCTAssertEqual(b.longestGap, 2, accuracy: 0.2)
        XCTAssertEqual(KeyPictureGap.cached(long), a)
    }

    func testALongGapMakesTheStreamReEncodeAndSaysWhy() throws {
        let long = try make(gop: 500)
        let short = try make(gop: 50)
        let longInfo = try Demuxer(url: long).info, shortInfo = try Demuxer(url: short).info
        // Without the measurement a copy is still planned; with it, the long gap decides.
        XCTAssertEqual(StreamPlan.make(info: longInfo).video, .copy)
        let plan = StreamPlan.make(info: longInfo, keyGap: KeyPictureGap.measure(url: long))
        guard case .encode(_, let reason) = plan.video else { return XCTFail("expected a re-encode, got \(plan.video)") }
        XCTAssertTrue(reason.contains("key picture only every 20 s"), reason)
        XCTAssertTrue(reason.contains("every 2 s"), reason)
        XCTAssertEqual(StreamPlan.make(info: shortInfo, keyGap: KeyPictureGap.measure(url: short)).video, .copy)
    }

    func testEncoderLines() throws {
        XCTAssertEqual(EncoderReport.video(encoder: "h264_videotoolbox"), "H.264 on the media engine (hardware only, no CPU fallback)")
        XCTAssertTrue(EncoderReport.video(encoder: "gif").contains("CPU"))
        XCTAssertTrue(EncoderReport.video(encoder: nil).contains("copied"))
        XCTAssertTrue(EncoderReport.audio(encoder: "aac").contains("CPU"))
        let copy = StreamPlan(video: .copy, audio: .copy, videoStreamIndex: 0, audioStreamIndex: 1)
        XCTAssertEqual(EncoderReport.forStream(plan: copy, live: false, opened: ""), "video copied, nothing is encoded · sound copied")
        let enc = StreamPlan(video: .encode(codec: .hevc, reason: "x"), audio: .encode(reason: "y"), videoStreamIndex: 0, audioStreamIndex: 1)
        XCTAssertTrue(EncoderReport.forStream(plan: enc, live: false, opened: "").hasPrefix("HEVC on the media engine"))
        // No secret can be in these lines: they are built from encoder names only.
        XCTAssertFalse(EncoderReport.forStream(plan: enc, live: true, opened: "").contains("http"))
    }
}
