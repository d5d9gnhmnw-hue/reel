import XCTest
@testable import Reel

/// Dolby Vision profile 5 pictures are not ordinary Y'CbCr: previews, Save Frame and posters must not read them as if they were.
/// The fixtures carry a profile 5 record over a profile 8.1 stream (no real profile 5 sample exists here): routing is proven, color is not.
@MainActor
final class HuntC1ProfileFiveTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func mkv() throws -> URL {
        let url = root.appendingPathComponent("Fixtures/dv-p5-tagged.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "dv fixture missing")
        return url
    }

    private func mp4() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return try Fixtures.transcode(try mkv(), to: "c1-dv5.mp4", ["-c", "copy", "-strict", "unofficial", "-tag:v", "dvh1"])
    }

    func testAPreviewOfProfileFiveInMP4ComesFromTheSystemWhicheverEnginePlays() throws {
        let info = try MediaProbe.probe(try mp4())
        XCTAssertEqual(info.primaryVideo?.hdr.dolbyVisionProfile, 5)
        for engine in [EngineKind.native, .extended, nil] {
            XCTAssertEqual(FrameExporter.source(info: info, engine: engine), .native, "engine \(String(describing: engine))")
        }
    }

    func testNoPictureIsMadeFromProfileFiveWhereTheSystemCannotOpenTheFile() async throws {
        let url = try mkv()
        let info = try MediaProbe.probe(url)
        XCTAssertNotEqual(FrameExporter.source(info: info, engine: .extended), .ffmpeg)
        XCTAssertNil(ThumbnailProvider(url: url, info: info, engine: .extended, duration: info.duration))
        do {
            _ = try await FrameExporter.render(url: url, info: info, engine: .extended, seconds: 0.5)
            XCTFail("a frame was made from values that are not Y'CbCr")
        } catch {
            XCTAssertTrue("\(error)\(error.localizedDescription)".contains("Dolby Vision profile 5"), "\(error)")
        }
    }
}
