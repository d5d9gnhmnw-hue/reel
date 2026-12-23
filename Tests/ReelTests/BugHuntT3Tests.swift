import CoreGraphics
import ImageIO
import XCTest
@testable import Reel

/// Bug hunt T, attempts 6 to 8: a file that is stored sideways, the neutral slider text, and an address list entry typed by hand.
final class BugHuntT3Tests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    /// Attempt 6: a file with a rotation flag (a phone video) shows upright in the window, so the GIF must be upright too.
    func testAGifOfAFileStoredSidewaysIsUpright() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let sideways = Fixtures.dir.appendingPathComponent("hunt-t3-sideways.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-y", "-display_rotation", "90", "-i", root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4").path, "-map", "0:v", "-c", "copy", sideways.path]
        p.standardError = Pipe(); p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
        let info = try MediaProbe.probe(sideways)
        let v = try XCTUnwrap(info.primaryVideo)
        XCTAssertNotEqual(v.rotation, 0, "the fixture carries a rotation flag")
        let stored = (v.width, v.height)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("gift3-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: out) }
        var options = GifExporter.Options()
        options.width = 320; options.frameRate = 8; options.start = 0.2; options.end = 0.8
        _ = try GifExporter(source: sideways, destination: out, options: options).run()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // Turned a quarter: the shown picture is as tall as the stored one is wide.
        let storedIsLandscape = stored.0 >= stored.1
        XCTAssertEqual(image.height > image.width, storedIsLandscape, "stored \(stored), GIF \(image.width) x \(image.height)")
    }

    /// Attempt 7: slider text that says "no change" in words is no change (no stage, nothing slowed down).
    func testNeutralSliderTextMakesNoPicture() {
        XCTAssertNil(VideoLook.parse(adjust: "brightness=0,contrast=1,saturation=1,hue=0,gamma=1", geometry: "", deinterlace: "").activePicture)
        XCTAssertNil(VideoLook.parse(adjust: "", geometry: "", deinterlace: "").activePicture)
    }

    /// Attempt 8: an entry whose secret was never stored stays hidden and is refused by the sheet's hint, never opened with the word "hidden" as the secret.
    @MainActor
    func testAnEntryWithoutItsSecretIsNotOpenable() {
        let entry = "https://cdn.test/a.m3u8?token=hidden"
        let resolved = StreamHistory(defaults: MemoryDefaults(), secrets: MemoryTokenStore()).resolved(entry)
        XCTAssertFalse(OpenStreamSheet.hint(for: resolved).canOpen)
    }
}
