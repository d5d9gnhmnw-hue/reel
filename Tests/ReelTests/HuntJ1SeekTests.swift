import CFFmpeg
import XCTest
@testable import Reel

/// A jump in a recording without an index (.ts, .m2ts, .mpg) starts at the key picture shortly before the target, not at the top of the file.
@MainActor
final class HuntJ1SeekTests: XCTestCase {
    private func recording(_ name: String, _ codec: [String], gop: Int, format: String = "mpegts") throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, codec + ["-pix_fmt", "yuv420p", "-s", "320x180", "-r", "25", "-g", "\(gop)", "-bf", "2", "-c:a", "mp2", "-f", format], seconds: 60)
    }

    /// The first picture handed out after a seek: its time on the player's timeline, and whether decoding can start there.
    private func landing(_ demuxer: Demuxer, _ target: Double) throws -> (time: Double, key: Bool) {
        let video = try XCTUnwrap(demuxer.info.primaryVideo).index
        try demuxer.seek(to: target)
        for _ in 0..<4000 {
            guard case .packet(let p) = demuxer.readPacket() else { break }
            guard p.streamIndex == video else { continue }
            let time = try XCTUnwrap(FFmpeg.seconds(p.pts != Int64.min ? p.pts : p.dts, demuxer.timeBase(video)))
            return (time - demuxer.startOffsetSeconds, p.isKeyframe)
        }
        throw FFmpegError(-1, "no picture after \(target)")
    }

    private func check(_ url: URL, gop: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let demuxer = try Demuxer(url: url)
        for target in [7.3, 21.0, 33.37, 48.9, 12.5, 57.2] {
            let got = try landing(demuxer, target)
            XCTAssertTrue(got.key, "\(url.lastPathComponent): a jump to \(target) began with a picture that cannot be decoded", file: file, line: line)
            XCTAssertLessThanOrEqual(got.time, target + 0.001, "\(url.lastPathComponent): a jump to \(target) landed after it", file: file, line: line)
            XCTAssertGreaterThan(got.time, target - 2 * gop - 2, "\(url.lastPathComponent): a jump to \(target) landed at \(got.time)", file: file, line: line)
        }
    }

    private let h264 = ["-c:v", "libx264", "-preset", "ultrafast", "-sc_threshold", "0"]

    func testAJumpInATransportStreamLandsNearTheTarget() throws { try check(recording("j1-h264.ts", h264, gop: 25), gop: 1) }
    func testAJumpInAnHEVCTransportStreamLandsNearTheTarget() throws {
        try check(recording("j1-hevc.ts", ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=error:scenecut=0"], gop: 50), gop: 2)
    }
    func testAJumpInAProgramStreamLandsNearTheTarget() throws { try check(recording("j1-mpeg2.mpg", ["-c:v", "mpeg2video", "-b:v", "1M"], gop: 12, format: "vob"), gop: 0.5) }
    func testAJumpWithTenSecondsBetweenKeyPicturesLandsBeforeTheTarget() throws { try check(recording("j1-long.ts", h264, gop: 250), gop: 10) }

    /// Before the first key picture after a jump only sound may come, and all pictures after it do come.
    func testNothingIsLostAfterTheKeyPicture() throws {
        let demuxer = try Demuxer(url: recording("j1-h264.ts", h264, gop: 25))
        let video = try XCTUnwrap(demuxer.info.primaryVideo).index
        let start = try landing(demuxer, 30.5).time
        var pictures = 1
        while case .packet(let p) = demuxer.readPacket() { if p.streamIndex == video { pictures += 1 } }
        XCTAssertEqual(Double(pictures), (60 - start) * 25, accuracy: 3)
        try demuxer.rewind()
        pictures = 0
        while case .packet(let p) = demuxer.readPacket() { if p.streamIndex == video { pictures += 1 } }
        XCTAssertEqual(pictures, 1500, "a rewind after a jump begins with every picture")
    }
}
