import CoreGraphics
import ImageIO
import XCTest
@testable import Reel

/// Animated GIF with the window's look: rotate, flip and crop, the Video Adjustments sliders, and the chosen and second subtitles drawn in.
final class GifPictureTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func fixture(_ name: String) -> URL { root.appendingPathComponent("Fixtures/\(name)") }

    private func make(_ name: String, from: Double = 0.5, to: Double = 1.5, _ edit: (inout GifExporter.Options) -> Void = { _ in }) throws -> (GifExporter, GifExporter.Result, URL) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("gifp-\(UUID().uuidString).gif")
        var options = GifExporter.Options()
        options.width = 320; options.frameRate = 10; options.start = from; options.end = to
        edit(&options)
        let exporter = GifExporter(source: fixture(name), destination: out, options: options)
        return (exporter, try exporter.run(), out)
    }

    /// The pixels (RGBA) of one frame of a GIF.
    private func pixels(_ url: URL, frame: Int = 0) throws -> (w: Int, h: Int, data: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frame, nil))
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = try XCTUnwrap(CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, data)
    }

    private func meanLuma(_ p: (w: Int, h: Int, data: [UInt8]), rows: Range<Int>? = nil) -> Double {
        let range = rows ?? 0..<p.h
        var sum = 0.0
        for y in range { for x in 0..<p.w { let i = (y * p.w + x) * 4; sum += 0.2126 * Double(p.data[i]) + 0.7152 * Double(p.data[i + 1]) + 0.0722 * Double(p.data[i + 2]) } }
        return sum / Double(range.count * p.w)
    }

    /// How far two pictures are apart in the mean of 16 x 16 blocks (a GIF's palette and ordered dither move single pixels by a few codes, never a block).
    private func meanDifference(_ a: (w: Int, h: Int, data: [UInt8]), _ b: (w: Int, h: Int, data: [UInt8]), rows: Range<Int>) -> Double {
        var sum = 0.0, count = 0.0
        var by = rows.lowerBound
        while by + 16 <= rows.upperBound {
            var bx = 0
            while bx + 16 <= a.w {
                for channel in 0..<3 {
                    var ma = 0.0, mb = 0.0
                    for y in by..<(by + 16) { for x in bx..<(bx + 16) { let i = (y * a.w + x) * 4 + channel; ma += Double(a.data[i]); mb += Double(b.data[i]) } }
                    sum += abs(ma - mb) / 256; count += 1
                }
                bx += 16
            }
            by += 16
        }
        return count > 0 ? sum / count : 0
    }

    // MARK: Rotation, mirror, crop

    func testAQuarterTurnMakesATallGIF() throws {
        let (_, result, url) = try make("pattern-h264-aac.mp4") { $0.picture = ConvertPicture(rotationDegrees: 90) }
        defer { try? FileManager.default.removeItem(at: url) }
        let facts = try XCTUnwrap(GifCheck.read(url))
        XCTAssertEqual(facts.width, 320)
        XCTAssertEqual(facts.height, 568, "the 16:9 picture turned, at the chosen width")
        XCTAssertEqual(result.height, 568)
    }

    func testACropMakesTheGIFTheShapeOfTheCrop() throws {
        // The left half: 640 x 720 of 1280 x 720 is 8:9.
        let (_, _, url) = try make("subs-movtext.mp4") { $0.picture = ConvertPicture(rotationDegrees: 0, flipHorizontal: false, flipVertical: false, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1)) }
        defer { try? FileManager.default.removeItem(at: url) }
        let facts = try XCTUnwrap(GifCheck.read(url))
        XCTAssertEqual(facts.width, 320)
        XCTAssertEqual(facts.height, 360)
    }

    func testAMirrorFlipsThePictureAndTheSizeStays() throws {
        let (_, _, plain) = try make("pattern-h264-aac.mp4")
        let (_, _, flipped) = try make("pattern-h264-aac.mp4") { $0.picture = ConvertPicture(rotationDegrees: 0, flipHorizontal: true, flipVertical: false, crop: nil) }
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: flipped) }
        let a = try pixels(plain), b = try pixels(flipped)
        XCTAssertEqual(a.w, b.w); XCTAssertEqual(a.h, b.h)
        // The mirror image of the plain picture is the flipped one: compare a column with the opposite column.
        var diff = 0.0, same = 0.0
        for y in stride(from: 0, to: a.h, by: 7) {
            for x in stride(from: 0, to: a.w, by: 5) {
                let i = (y * a.w + x) * 4, j = (y * a.w + (a.w - 1 - x)) * 4
                diff += abs(Double(a.data[i + 1]) - Double(b.data[j + 1])); same += abs(Double(a.data[i + 1]) - Double(b.data[i + 1]))
            }
        }
        XCTAssertLessThan(diff, same, "the flipped picture matches the mirror of the plain one better than the plain one itself")
    }

    func testTheSizeOfTheGIFFollowsTheCropAndTheTurn() {
        XCTAssertEqual(OutputPictureStage.outputSize(sourceWidth: 1280, sourceHeight: 720, picture: .neutral, width: 480).1, 270)
        var turned = ConvertPicture(); turned.rotationDegrees = 270
        XCTAssertEqual(OutputPictureStage.outputSize(sourceWidth: 1280, sourceHeight: 720, picture: turned, width: 320).1, 568)
        let cropped = ConvertPicture(rotationDegrees: 90, flipHorizontal: false, flipVertical: false, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(OutputPictureStage.outputSize(sourceWidth: 1280, sourceHeight: 720, picture: cropped, width: 320).1, 284)
    }

    // MARK: Adjustments

    func testTheSlidersChangeTheGIFAsTheWindowWouldAndNeutralChangesNothing() throws {
        let (_, _, plain) = try make("pattern-h264-aac.mp4")
        var bright = PictureAdjustments(); bright.brightness = 0.5
        let (exporter, _, lit) = try make("pattern-h264-aac.mp4") { $0.adjustments = bright }
        var gray = PictureAdjustments(); gray.saturation = 0
        let (_, _, mono) = try make("pattern-h264-aac.mp4") { $0.adjustments = gray }
        let (neutralExporter, _, same) = try make("pattern-h264-aac.mp4") { $0.adjustments = PictureAdjustments() }
        defer { for u in [plain, lit, mono, same] { try? FileManager.default.removeItem(at: u) } }
        let a = try pixels(plain), b = try pixels(lit), c = try pixels(mono), d = try pixels(same)
        print("GIF-ADJ mean luma plain \(meanLuma(a)) brighter \(meanLuma(b)) · \(exporter.pictureSummary)")
        XCTAssertGreaterThan(meanLuma(b), meanLuma(a) + 15, "brightness +0.5 lifts the picture")
        XCTAssertTrue(exporter.pictureSummary.contains("Video Adjustments (brightness)"), exporter.pictureSummary)
        // Saturation 0: every pixel is a gray (within the palette's rounding).
        var worst = 0
        for i in stride(from: 0, to: c.data.count, by: 4 * 11) { worst = max(worst, Int(c.data[i]) - Int(c.data[i + 1]) | 0, abs(Int(c.data[i]) - Int(c.data[i + 1])), abs(Int(c.data[i + 2]) - Int(c.data[i + 1]))) }
        XCTAssertLessThanOrEqual(worst, 12, "no color left")
        XCTAssertEqual(neutralExporter.pictureSummary, "", "neutral sliders: no stage at all")
        XCTAssertEqual(meanDifference(a, d, rows: 0..<a.h), 0, accuracy: 0.001, "and the same pictures")
    }

    // MARK: Colors

    /// An untagged HD picture is BT.709 for the player and for the GPU stage; the plain filter path (no change to the picture) must read it the same
    /// way, or a GIF changes color just because a slider moved a hair.
    func testAnUntaggedHDPictureHasTheSameColorsWithAndWithoutTheStage() throws {
        let (_, _, plain) = try make("subs-movtext.mp4", from: 0.5, to: 1.5)
        var hair = PictureAdjustments(); hair.contrast = 1.0001
        let (exporter, _, staged) = try make("subs-movtext.mp4", from: 0.5, to: 1.5) { $0.adjustments = hair }
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: staged) }
        XCTAssertFalse(exporter.pictureSummary.isEmpty, "the stage ran")
        let a = try pixels(plain), b = try pixels(staged)
        let difference = meanDifference(a, b, rows: 0..<a.h)
        XCTAssertLessThan(difference, 2.5, "mean block difference in 8-bit codes")
    }

    // MARK: Subtitles

    func testTheChosenSubtitleIsDrawnAtItsOwnTimeInTheFileNotTheClip() throws {
        // The cue "Second line" shows 3.0 to 5.5 s. A GIF of 3.2 to 3.8 starts inside it: the first picture must carry it.
        let (_, _, plain) = try make("subs-movtext.mp4", from: 3.2, to: 3.8)
        let (_, _, burned) = try make("subs-movtext.mp4", from: 3.2, to: 3.8) { $0.burnStreams = [3] }
        // And one between the cues (2.5 to 3.0 nothing is shown) has nothing drawn.
        let (_, _, gapPlain) = try make("subs-movtext.mp4", from: 2.55, to: 2.95)
        let (_, _, gapBurned) = try make("subs-movtext.mp4", from: 2.55, to: 2.95) { $0.burnStreams = [3] }
        defer { for u in [plain, burned, gapPlain, gapBurned] { try? FileManager.default.removeItem(at: u) } }
        let a = try pixels(plain), b = try pixels(burned)
        let bottom = meanDifference(a, b, rows: (a.h * 2 / 3)..<a.h), top = meanDifference(a, b, rows: 0..<(a.h / 3))
        let g = try pixels(gapPlain), h = try pixels(gapBurned)
        let gap = meanDifference(g, h, rows: 0..<g.h)
        print("GIF-BURN block difference: text rows \(bottom), top rows \(top), no-cue GIF \(gap)")
        // The palette and dither of two GIFs move a block mean by about one code; text moves it several.
        XCTAssertGreaterThan(bottom, top * 2 + 1, "text in the lower third")
        XCTAssertLessThan(top, 2.0, "nothing at the top")
        XCTAssertLessThan(gap, 2.0, "no cue at that time, no text")
    }

    func testTheSecondSubtitleGoesAtTheTop() throws {
        let (_, _, one) = try make("subs-movtext.mp4", from: 3.2, to: 3.8) { $0.burnStreams = [3] }
        let (_, _, both) = try make("subs-movtext.mp4", from: 3.2, to: 3.8) { $0.burnStreams = [3, 4] }
        defer { try? FileManager.default.removeItem(at: one); try? FileManager.default.removeItem(at: both) }
        let a = try pixels(one), b = try pixels(both)
        XCTAssertGreaterThan(meanDifference(a, b, rows: 0..<(a.h / 3)), 0.5, "the second track is drawn above")
    }

    func testAMissingSubtitleStreamFailsPlainly() {
        XCTAssertThrowsError(try make("subs-movtext.mp4") { $0.burnStreams = [99] }) { error in
            XCTAssertTrue(error.localizedDescription.contains("not in this file"), "\(error)")
        }
    }

    func testTheCommandLineFlagsAreIsolatedAndListed() {
        for flag in ["--export-gif"] { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag) }
    }

    func testAllThreeTogetherTurnedAdjustedAndSubtitled() throws {
        var a = PictureAdjustments(); a.contrast = 1.2
        let (exporter, result, url) = try make("subs-movtext.mp4", from: 3.2, to: 3.8) {
            $0.picture = ConvertPicture(rotationDegrees: 90); $0.adjustments = a; $0.burnStreams = [3]
        }
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(result.width, 320)
        XCTAssertEqual(result.height, 568)
        XCTAssertTrue(exporter.pictureSummary.contains("contrast"), exporter.pictureSummary)
        XCTAssertGreaterThan(result.frames, 3)
    }
}
