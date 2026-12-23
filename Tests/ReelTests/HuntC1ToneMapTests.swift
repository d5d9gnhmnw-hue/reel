import XCTest
@testable import Reel

/// Converting HDR to standard range and saving a frame of it must roughly agree about how bright ordinary white is.
@MainActor
final class HuntC1ToneMapTests: XCTestCase {
    private func levels(_ image: CGImage) throws -> [Double] {
        let w = image.width, h = image.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return [w / 6, w / 2, w * 5 / 6].map { Double(raw[((h / 2) * w + $0) * 4]) }
    }

    /// `bands-hdr10.mkv` says MaxCLL 4000; its three gray bands start at SDR white (203 nits).
    func testABrightFilmConvertedToStandardRangeMatchesItsSavedFrame() async throws {
        try reelSkipUnless(Fixtures.available)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/bands-hdr10.mkv")
        let info = try MediaProbe.probe(source)
        XCTAssertEqual(info.primaryVideo?.hdr.maxCLL, 4000)
        let folder = Fixtures.dir.appendingPathComponent("c1-tonemap-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var request = ConvertRequest(source: source, destination: folder.appendingPathComponent("sdr.mp4"), preset: .appleH264)
        request.container = .mp4
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        let saved = try await FrameExporter.render(url: source, info: info, engine: .extended, seconds: 1)
        let converted = try await FrameExporter.render(url: result.url, info: try MediaProbe.probe(result.url), engine: .extended, seconds: 1)
        XCTAssertFalse(converted.isHDR)
        let a = try levels(saved.image), b = try levels(converted.image)
        print("HuntC1ToneMap saved \(a) converted \(b)")
        // The converted file keeps detail up to 1000 nits (a saved frame up to 812), so its white is a little lower; before the cure it was 40 lower.
        for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: 13, "saved frame \(a), converted file \(b)") }
    }
}
