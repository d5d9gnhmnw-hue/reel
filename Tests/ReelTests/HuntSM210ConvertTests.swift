import CFFmpeg
import ImageIO
import XCTest
@testable import Reel

/// SM210: what Convert and Export Clip keep of a film (day of filming, 360-degree mark, track names), what they leave out (the place), what they say
/// about a film that is not whole or a cut that begins early, and the first picture of a GIF. Software encoders only.
final class HuntSM210ConvertTests: XCTestCase {
    private func folder() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = Fixtures.dir.appendingPathComponent("sm210c", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func film(_ name: String, _ args: [String] = [], seconds: Double = 3) throws -> URL {
        _ = try folder()
        return try Fixtures.make("sm210c/" + name, args + ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-c:a", "aac"], seconds: seconds)
    }
    /// A phone's film: two named sound tracks, the day and time of filming, and the place.
    private func phone() throws -> URL {
        let base = try film("base.mkv")
        return try Fixtures.transcode(base, to: "sm210c/phone.mov", ["-f", "lavfi", "-i", "sine=frequency=700:duration=3", "-map", "0:v", "-map", "0:a", "-map", "1:a", "-c:v", "copy", "-c:a", "aac",
            "-movflags", "use_metadata_tags", "-metadata", "creation_time=2024-05-06T07:08:09Z", "-metadata", "com.apple.quicktime.creationdate=2024-05-06T09:08:09+0200",
            "-metadata", "com.apple.quicktime.location.ISO6709=+48.8583+002.2944+035.0/", "-metadata", "location=+48.8583+002.2944/",
            "-metadata:s:a:0", "title=Commentary", "-metadata:s:a:1", "title=Main mix"])
    }
    private func convert(_ source: URL, _ name: String, _ container: OutputContainer, preset: ConvertPreset = .keepQuality, from: Double? = nil, until: Double? = nil) throws -> (plan: ConvertPlan, result: ConvertResult, info: MediaInfo, failed: [String]) {
        let out = try folder().appendingPathComponent(name)
        try? FileManager.default.removeItem(at: out)
        let made = try CV209.convert(source, to: out, preset: preset, container: container, from: from, until: until)
        return (made.plan, made.result, try MediaProbe.forConverting(made.result.url), made.failed)
    }

    func testTheDayOfFilmingAndTheTrackNamesAreKeptAndThePlaceIsLeftOut() throws {
        let source = try phone()
        XCTAssertNotNil(try Data(contentsOf: source).range(of: Data("48.8583".utf8)), "the source says where it was filmed")
        for container in [OutputContainer.mp4, .mov, .matroska] {
            for preset in [ConvertPreset.keepQuality, .appleHEVC] {
                if container == .matroska && preset != .keepQuality { continue }
                let made = try convert(source, "phone-\(preset.cliName).\(container.fileExtension)", container, preset: preset)
                let what = "\(container) \(preset.cliName)"
                XCTAssertEqual(made.info.audioStreams.compactMap(\.title), ["Commentary", "Main mix"], what)
                XCTAssertTrue(made.info.tags["creation_time"]?.hasPrefix("2024-05-06T07:08:09") == true, "\(what): \(made.info.tags)")
                XCTAssertEqual(made.info.tags[container == .matroska ? "com.apple.quicktime.creationdate" : "date"], "2024-05-06T09:08:09+0200", what)
                XCTAssertNil(try Data(contentsOf: made.result.url).range(of: Data("48.8583".utf8)), "\(what): the place is in the file")
                XCTAssertTrue(made.plan.notes.contains { $0.hasPrefix("The place where this was filmed") }, what)
                XCTAssertEqual(made.failed, [], what)
            }
        }
        let plain = try convert(try film("base.mkv"), "plain.mp4", .mp4)
        XCTAssertFalse(plain.plan.notes.contains { $0.hasPrefix("The place") })
    }

    func testThe360MarkGoesIntoMP4AndMatroska() throws {
        _ = try folder()
        // (Ten bits: the system's decoder leaves such H.264 alone, so the software encoder that stands in here gets pictures it can take.)
        let source = try Fixtures.transcode(try ProjectionDetectionTests.fixture("proj-equirect360-sv3d.mp4"), to: "sm210c/sphere-10.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p10le", "-strict", "unofficial"])
        XCTAssertEqual(try MediaProbe.probe(source).primaryVideo?.isSpherical, true)
        for (container, preset) in [(OutputContainer.mp4, ConvertPreset.keepQuality), (.matroska, .keepQuality), (.mp4, .appleHEVC)] {
            let made = try convert(source, "sphere-\(preset.cliName).\(container.fileExtension)", container, preset: preset)
            XCTAssertEqual(made.info.primaryVideo?.isSpherical, true, "\(container) \(preset.cliName)")
        }
        let mov = try convert(source, "sphere.mov", .mov)
        // A whole sphere has a mark of Apple's own there; a cube has none, and the sheet says so.
        XCTAssertEqual(mov.info.primaryVideo?.isSpherical, true)
        XCTAssertFalse(mov.plan.notes.contains { $0.contains("360-degree") }, "\(mov.plan.notes)")
        let cube = try convert(try ProjectionDetectionTests.fixture("proj-cubemap-sv3d.mp4"), "cube.mov", .mov)
        XCTAssertNotEqual(cube.info.primaryVideo?.isSpherical, true)
        XCTAssertTrue(cube.plan.notes.contains { $0.contains("360-degree") }, "\(cube.plan.notes)")
    }

    func testAFilmThatIsNotWholeIsSaidAndIsNoFailure() throws {
        let whole = try film("long.mp4", ["-movflags", "+faststart"], seconds: 30)
        let matroska = try Fixtures.transcode(whole, to: "sm210c/long.mkv", ["-c", "copy"])
        for source in [whole, matroska] {
            let cut = try folder().appendingPathComponent("cut-" + source.lastPathComponent)
            let data = try Data(contentsOf: source)
            try data.prefix(data.count * 6 / 10).write(to: cut)
            for preset in [ConvertPreset.keepQuality, .appleHEVC, .audioAAC] {
                let container: OutputContainer = preset == .audioAAC ? .ipod : .mp4
                let made = try convert(cut, "not-whole-\(preset.cliName)-\(source.pathExtension).\(container.fileExtension)", container, preset: preset)
                let said = try XCTUnwrap(made.result.endsEarly, "\(source.pathExtension) \(preset.cliName)")
                XCTAssertEqual(said.promised, 30, accuracy: 1)
                XCTAssertEqual(said.read, 18, accuracy: 3)
                XCTAssertTrue(made.result.endsEarlyNote?.hasPrefix("The original ends early: only 0:1") == true, made.result.endsEarlyNote ?? "nil")
            }
            let full = try convert(source, "whole-\(source.pathExtension).mp4", .mp4)
            XCTAssertNil(full.result.endsEarly)
            XCTAssertNil(try convert(source, "clip-\(source.pathExtension).mp4", .mp4, from: 2, until: 9).result.endsEarly)
        }
        // A film whose sound goes on well past its picture (or the other way round) is whole.
        let uneven = try folder().appendingPathComponent("uneven.mkv")
        _ = try Fixtures.transcode(whole, to: "sm210c/uneven.mkv", ["-f", "lavfi", "-i", "sine=duration=45", "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "aac"])
        XCTAssertNil(try convert(uneven, "uneven-out.mp4", .mp4).result.endsEarly)
    }

    func testACopiedCutSaysHowMuchEarlierItBegins() async throws {
        let source = try film("keys.mp4", ["-g", "150", "-keyint_min", "150", "-sc_threshold", "0"], seconds: 12)
        let made = try convert(source, "early.mp4", .mp4, from: 7, until: 9)
        XCTAssertEqual(made.result.beganEarlier, 2, accuracy: 0.1)
        XCTAssertEqual(made.result.beganEarlierNote, "Begins 2.0 seconds earlier, at the nearest complete picture.")
        XCTAssertNil(try convert(source, "on-key.mp4", .mp4, from: 5, until: 9).result.beganEarlierNote)
        // The sheet says the figure before anything is made.
        for (from, expected) in [("0:07", "begins 2.0 seconds earlier"), ("0:05", "")] {
            let (lines, general) = await sheetNotes(source, from: from)
            XCTAssertFalse(lines.contains(general), "\(from): \(lines)")
            XCTAssertEqual(lines.contains { $0.contains("seconds earlier") }, !expected.isEmpty, "\(from): \(lines)")
            if !expected.isEmpty { XCTAssertTrue(lines.contains { $0.contains(expected) }, "\(lines)") }
        }
    }
    @MainActor private func sheetNotes(_ source: URL, from: String) async -> ([String], String) {
        let model = ConvertSheetModel(mode: .clip, source: source)
        model.fromText = from
        await model.probe()
        await model.findCutStart()
        return (model.currentPlan.map { model.notes(of: $0) } ?? ["no plan"], ConvertPlanner.keyFrameNote)
    }

    /// The first picture of the GIF is the one on screen at the start asked for.
    func testAGifBeginsWithThePictureThatWasAskedFor() throws {
        // 25 pictures a second, each with its own gray: 40 + 10 × (number mod 20).
        for name in ["steps.mp4", "steps.mkv"] {
            _ = try folder()
            let source = try Fixtures.make("sm210c/" + name, ["-vf", "fps=25,geq=lum='40+10*mod(N,20)':cb=128:cr=128", "-c:v", "libx264", "-qp", "0", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 3)
            for (start, number) in [(1.0, 25), (1.01, 25), (1.035, 25), (1.04, 26)] {
                for rate in GifExporter.frameRates {
                    let out = try folder().appendingPathComponent("first.gif")
                    try? FileManager.default.removeItem(at: out)
                    var options = GifExporter.Options()
                    options.start = start; options.end = start + 0.6; options.width = 320; options.frameRate = rate
                    let made = try GifExporter(source: source, destination: out, options: options, interrupt: IOInterruptToken()).run()
                    let expected = Double(40 + 10 * (number % 20) - 16) * 255 / 219
                    XCTAssertEqual(try gray(made.url), expected, accuracy: 5.5, "\(name) from \(start) at \(rate)")
                    XCTAssertEqual(Double(made.frames), 0.6 * Double(rate), accuracy: 1, "\(name) from \(start) at \(rate)")
                }
            }
        }
    }
    private func gray(_ gif: URL) throws -> Double {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: 16 * 16)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return Double(pixels.reduce(0) { $0 + Int($1) }) / 256
    }
}
