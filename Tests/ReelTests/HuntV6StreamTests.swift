import XCTest
@testable import Reel

/// A stream that is encoded again: combed pictures are deinterlaced as Convert does it, and ambisonic sound is folded to stereo.
final class HuntV6StreamTests: HuntV6Case {
    /// The share of pictures ffmpeg's detector calls combed.
    private func combed(_ url: URL) throws -> Double {
        let text = String(decoding: try output("ffmpeg", ["-hide_banner", "-i", url.path, "-vf", "idet", "-an", "-f", "null", "-"], errors: true), as: UTF8.self)
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.contains("Multi frame detection") })
        let n = line.split(separator: " ").compactMap { Int($0) }
        return Double(n[0] + n[1]) / max(Double(n.reduce(0, +)), 1)
    }

    func testAnInterlacedRecordingIsDeinterlacedWhenItIsReencoded() async throws {
        let source = X5.fixture("interlaced-mpeg2-tff.ts")
        XCTAssertGreaterThan(try combed(source), 0.5, "the fixture is combed")
        let (out, plan) = try await stream(source)
        XCTAssertFalse(plan.isCopy)
        XCTAssertLessThan(try combed(out), 0.2)
        let before = Double(try facts(source)["nb_read_frames"] ?? "") ?? 0, after = Double(try facts(out)["nb_read_frames"] ?? "") ?? 0
        XCTAssertEqual(after, before, accuracy: 2, "one picture out for each one in")
    }

    /// Field-coded HEVC is decoded on the video chip, and a turned picture goes through the picture stage as well.
    func testHardwareDecodedAndTurnedRecordingsAreDeinterlacedToo() async throws {
        let hevc = X5.fixture("interlaced-hevc.mkv")
        let decoded = try await stream(hevc, forceEncode: true).0
        XCTAssertLessThan(try combed(decoded), 0.2, "field-coded HEVC")
        let turned = try await stream(X5.fixture("interlaced-mpeg2-tff.ts"), look: .init(picture: ConvertPicture(rotationDegrees: 180))).0
        XCTAssertLessThan(try combed(turned), 0.2, "turned")
    }

    func testAProgressiveRecordingKeepsItsPicturesAsTheyAre() async throws {
        // The header says interlaced, the pictures do not: no filter touches them (the detector's own reading of them stays what it was).
        let source = X5.fixture("progressive-tagged-interlaced.mkv")
        let (out, _) = try await stream(source, forceEncode: true)
        XCTAssertEqual(try combed(out), try combed(source), accuracy: 0.15)
    }

    func testAnInterlacedRecordingThatCanBeCopiedStaysACopy() throws {
        let plan = StreamPlan.make(info: try MediaProbe.probe(X5.fixture("interlaced-h264-1080i.mkv")))
        XCTAssertEqual(plan.video, .copy)
    }

    func testAmbisonicSoundIsStreamedAsStereo() async throws {
        // The whole field and three directions, the tone from the left.
        let url = try Fixtures.make("v6-field.mkv", ["-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-af", "pan=quad|c0=c0|c1=c0|c2=0*c0|c3=0*c0", "-c:a", "libopus", "-mapping_family", "2"], seconds: 3)
        let out = try await stream(url).0
        XCTAssertEqual(try facts(out, "a:0")["channels"], "2")
        let text = String(decoding: try output("ffmpeg", ["-hide_banner", "-i", out.path, "-vn", "-af", "astats", "-f", "null", "-"], errors: true), as: UTF8.self)
        let levels = text.split(separator: "\n").filter { $0.contains("RMS level dB") }.compactMap { Double($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") }
        XCTAssertGreaterThanOrEqual(levels.count, 2)
        guard levels.count >= 2 else { return }
        XCTAssertGreaterThan(levels[0], -30, "the tone is there")
        XCTAssertGreaterThan(levels[0], levels[1] + 20, "and comes from the left")
    }
}
