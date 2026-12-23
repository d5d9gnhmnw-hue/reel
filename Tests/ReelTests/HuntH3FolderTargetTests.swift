import XCTest
@testable import Reel

/// Hunt H3: a folder named as the target of an export is refused, and stays as it was.
final class HuntH3FolderTargetTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws { scratch = try X5.scratch("h3folder") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    /// A folder with a file of the owner's in it, made here.
    private func folder(_ name: String) throws -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: url.appendingPathComponent("keep.txt"))
        return url
    }
    private func assertUntouched(_ url: URL) {
        XCTAssertEqual(try? Data(contentsOf: url.appendingPathComponent("keep.txt")), Data("mine".utf8), "\(url.lastPathComponent) was replaced")
    }
    private func video() throws -> URL {
        let url = scratch.appendingPathComponent("in.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=2", "-f", "lavfi", "-i", "sine=d=2", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-y", url.path])
        return url
    }

    func testTheCommandLineRefusesAFolderAsTheTarget() throws {
        let target = try folder("My Movies")
        let request = ConvertRequest(source: try video(), destination: URL(fileURLWithPath: target.path), preset: .keepQuality)
        XCTAssertNotEqual(ConvertCLI.run(request, planOnly: false), 0)
        assertUntouched(target)
    }

    /// Export Clip and Extract Audio use the same converter; here with the permission worked out from the folder itself.
    func testAConversionNeverReplacesAFolder() throws {
        let source = try video()
        for (name, preset) in [("Clip.mp4", ConvertPreset.keepQuality), ("Sound.m4a", .audioAAC)] {
            let target = try folder(name)
            var request = ConvertRequest(source: source, destination: target, preset: preset)
            request.replaceable = .now(target)
            let info = try MediaProbe.probe(source)
            let converter = MediaConverter(request: request, info: info, plan: ConvertPlanner.plan(info: info, request: request, sourceBytes: nil))
            XCTAssertThrowsError(try converter.run(), name)
            assertUntouched(target)
        }
    }

    func testAGifNeverReplacesAFolder() throws {
        let target = try folder("Loop.gif")
        var options = GifExporter.Options()
        options.width = 160; options.start = 0; options.end = 1
        XCTAssertThrowsError(try GifExporter(source: try video(), destination: target, options: options).run())
        assertUntouched(target)
    }

    func testACaptionExportNeverReplacesAFolderAndSaysWhy() throws {
        let target = try folder("Captions.srt")
        XCTAssertThrowsError(try CaptionExport.export(url: X5.fixture("cc-h264.ts"), source: .channel(.cc(1)), to: target)) {
            XCTAssertTrue($0.localizedDescription.contains("folder"), $0.localizedDescription)
        }
        assertUntouched(target)
    }
}
