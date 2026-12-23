import CoreGraphics
import QuickLookPoster
import XCTest
@testable import Reel

/// The Finder's picture of a video and Reel's own saved frame of it have the same colors.
@MainActor
final class HuntC1PosterColorTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    /// The colors at the middle of `count` vertical bands, as sRGB codes.
    private func bands(_ image: CGImage, _ count: Int) throws -> [[Int]] {
        let w = image.width, h = image.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (0..<count).map { i in
            let x = (2 * i + 1) * w / (2 * count), at = ((h / 2) * w + x) * 4
            return [Int(raw[at]), Int(raw[at + 1]), Int(raw[at + 2])]
        }
    }

    /// Red, green, blue and gray bars, encoded with the given matrix and tagged (or not) with it.
    private func bars(_ name: String, width: Int, height: Int, matrix: String, tagged: Bool, extra: [String] = []) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let each = width / 4
        let source = ["0xC02020", "0x20C020", "0x2020C0", "0x808080"].map { "color=c=\($0):s=\(each)x\(height):r=10:d=3,format=rgb24" }
        var args: [String] = ["-hide_banner"]
        for s in source { args += ["-f", "lavfi", "-i", s] }
        let tags = tagged ? ["-color_primaries", matrix == "bt709" ? "bt709" : "smpte170m", "-color_trc", "bt709", "-colorspace", matrix] : []
        args += ["-filter_complex", "hstack=inputs=4,scale=out_color_matrix=\(matrix):out_range=tv,format=yuv420p"] + extra
        args += ["-c:v", "libx264", "-preset", "ultrafast", "-qp", "0"] + tags
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-v", "error", "-y"] + args.dropFirst() + [url.path]
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build \(name)")
        return url
    }

    private func compare(_ url: URL, _ count: Int, tolerance: Int, _ label: String) async throws {
        let poster = try PosterExtractor.poster(for: url, maxDimension: 640)
        let info = try MediaProbe.probe(url)
        let frame = try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: poster.seconds, maxDimension: 640)
        let a = try bands(poster.image, count), b = try bands(frame.image, count)
        print("HuntC1Poster \(label) finder \(a) app \(b) in \(poster.elapsed) s")
        for (x, y) in zip(a, b) {
            for (p, q) in zip(x, y) { XCTAssertLessThanOrEqual(abs(p - q), tolerance, "\(label): Finder \(a), app \(b)") }
        }
    }

    func testHDVideoHasTheSameColorsAsInTheApp() async throws {
        try await compare(try bars("c1-poster-hd.mkv", width: 1280, height: 720, matrix: "bt709", tagged: true), 4, tolerance: 6, "HD tagged")
        try await compare(try bars("c1-poster-hd-untagged.mkv", width: 1280, height: 720, matrix: "bt709", tagged: false), 4, tolerance: 6, "HD untagged")
    }

    func testStandardDefinitionKeepsBT601() async throws {
        try await compare(try bars("c1-poster-sd.mkv", width: 640, height: 480, matrix: "bt601", tagged: false), 4, tolerance: 6, "SD untagged")
    }

    func testHDR10IsToneMappedAsInTheApp() async throws {
        try await compare(root.appendingPathComponent("Fixtures/bands-hdr10.mkv"), 3, tolerance: 8, "HDR10")
    }

    func testHLGIsToneMappedAsInTheApp() async throws {
        try await compare(root.appendingPathComponent("Fixtures/bands-hlg.mkv"), 3, tolerance: 8, "HLG")
    }

    func testProfileFiveGetsNoPicture() throws {
        try reelSkipUnless(FileManager.default.fileExists(atPath: root.appendingPathComponent("Fixtures/dv-p5-tagged.mkv").path), "dv fixture missing")
        XCTAssertThrowsError(try PosterExtractor.poster(for: root.appendingPathComponent("Fixtures/dv-p5-tagged.mkv")))
    }
}
