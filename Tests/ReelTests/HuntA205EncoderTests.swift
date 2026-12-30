import AVFoundation
import XCTest
@testable import Reel

/// Lane A205: one clip through the chip itself (one short encode): decoded on the chip, a subtitle drawn in, a cut that begins and ends while the screen stands still.
/// Two pictures a second, so that the length of the last picture is set on the chip encoder's own packets too.
final class HuntA205EncoderTests: XCTestCase {
    func testAClipOfAStillScreenThroughTheChipsEncoder() async throws {
        let scratch = try X5.scratch("a205chip")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let srt = scratch.appendingPathComponent("s.srt")
        try "1\n00:00:02,500 --> 00:00:09,000\nA LINE ON THE STILL SCREEN\n".write(to: srt, atomically: true, encoding: .utf8)
        let source = scratch.appendingPathComponent("source.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=2:duration=10", "-f", "lavfi", "-i", "sine=d=10", "-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s",
                       "-vf", "select='lt(t,2)+between(t,6,7)'", "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", "-g", "10", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "srt", "-y", source.path])
        let out = scratch.appendingPathComponent("clip.mp4")
        var r = ConvertRequest(source: source, destination: out, preset: .appleHEVC)
        r.from = 3; r.to = 8; r.isClip = true
        let info = try MediaProbe.probe(source)
        r.burnSubtitle = info.streams.first { $0.kind == .subtitle }?.index
        let plan = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        let result = try MediaConverter(request: r, info: info, plan: plan).run()
        let failed = ConvertVerify.verify(plan: plan, source: info, request: r, output: result.url, measuredSeconds: result.mediaSeconds).filter { !$0.passed }.map { "\($0.name): \($0.detail)" }
        let asset = AVURLAsset(url: result.url)
        let length = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var shown: [Double] = []
        for t in [0.05, 1.5, 2.9, 3.5, 4.8] { shown.append(try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).actualTime.seconds) }
        print("A205 chip: \(result.pathDescription); length \(length), pictures shown at \(shown), pictures \(result.videoFrames), checks failed \(failed)")
        XCTAssertEqual(length, 5, accuracy: 0.11)
        XCTAssertEqual(shown[0], 0, accuracy: 0.05)
        XCTAssertEqual(failed, [])
        XCTAssertEqual(result.hardwareEncode, true)
        XCTAssertEqual(try MediaProbe.probe(result.url).primaryVideo?.width, 640)
    }
}
