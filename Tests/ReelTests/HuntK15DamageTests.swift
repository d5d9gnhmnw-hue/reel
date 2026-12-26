import Foundation
import XCTest
@testable import Reel

/// Lane K15, damaged files: one damaged picture ended a conversion (X2) and the animated GIF (D12), damaged AC-3 sound a conversion (X4).
final class HuntK15DamageTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("k15-damage") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func film(_ name: String, rate: Int = 25, seconds: Int = 6, _ options: [String]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=\(rate):duration=\(seconds)", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p"] + options + ["-y", url.path])
        return url
    }

    /// Overwrites `count` bytes inside the stored picture `n` (inside one packet of a transport stream, so that only the picture suffers).
    private func damage(_ url: URL, pictures: [Int], count: Int = 40, as name: String) throws -> URL {
        let packets = try K15.packets(url, "v:0")
        var bytes = try Data(contentsOf: url)
        for n in pictures {
            let p = packets[n]
            XCTAssertGreaterThan(p.size, 700, "picture \(n) is large enough")
            let start = url.pathExtension == "ts" ? p.position + 188 * 2 + 30 : p.position + p.size / 2
            for i in 0..<count { bytes[start + i] = UInt8((i * 73 + 19) & 0xFF) }
        }
        let out = scratch.appendingPathComponent(name)
        try bytes.write(to: out)
        return out
    }

    private func gif(_ source: URL, from: Double = 0, to: Double, interrupt: IOInterruptToken = IOInterruptToken(), onProgress: (@Sendable (Double) -> Void)? = nil) throws -> GifExporter.Result {
        var options = GifExporter.Options()
        options.width = 320; options.frameRate = 10; options.start = from; options.end = to
        let exporter = GifExporter(source: source, destination: scratch.appendingPathComponent("\(UUID().uuidString.prefix(8)).gif"), options: options, interrupt: interrupt)
        exporter.onProgress = onProgress
        return try exporter.run()
    }

    /// One place of 40 bytes: the player plays the file, the GIF ended with "Could not decode the video".
    func testOneDamagedPictureDoesNotEndAGif() throws {
        for ext in ["ts", "mkv"] {
            let whole = try film("gif.\(ext)", ["-g", "25", "-bf", "2"])
            XCTAssertEqual(try gif(whole, to: 5).frames, 50, accuracy: 1, "the whole file")
            let hurt = try damage(whole, pictures: [57], as: "gif-hurt.\(ext)")
            XCTAssertEqual(try gif(hurt, to: 5).frames, 50, accuracy: 1, "the damaged .\(ext)")
        }
    }

    /// Everything up to the next key picture is refused after the damage: here several hundred pictures, more than were ever forgiven in a row.
    func testDamageLongBeforeTheNextKeyPictureDoesNotEndAGif() throws {
        let whole = try film("long.ts", rate: 50, seconds: 16, ["-g", "500", "-keyint_min", "500", "-sc_threshold", "0"])
        let hurt = try damage(whole, pictures: [40], as: "long-hurt.ts")
        XCTAssertEqual(try gif(hurt, to: 16).frames, 160, accuracy: 2)
    }

    /// A raw picture stream gives no times: its pictures are counted.
    func testABarePictureStreamMakesAGif() throws {
        let raw = try film("raw.h264", ["-g", "25", "-bf", "2"])
        XCTAssertEqual(try gif(raw, to: 5).frames, 50, accuracy: 1)
        XCTAssertEqual(try gif(raw, from: 4, to: 5.5).frames, 15, accuracy: 1)
    }

    /// Reel recommends a conversion for such a file. All its pictures were put within a thousandth of a second.
    func testABarePictureStreamKeepsItsLengthInAConversion() throws {
        let made = try K15.convert(try film("raw.h264", ["-g", "25", "-bf", "2"]), .appleH264, to: scratch.appendingPathComponent("raw.mp4"))
        let times = try K15.packets(made.result.url, "v:0").map(\.pts).sorted()
        XCTAssertEqual(times.count, 150)
        XCTAssertEqual(try XCTUnwrap(times.last), 5.96, accuracy: 0.05)
    }

    func testCancelEndsAGifOfADamagedFileAtOnce() throws {
        let hurt = try damage(try film("cancel.ts", ["-g", "25", "-bf", "2"]), pictures: [57], as: "cancel-hurt.ts")
        let token = IOInterruptToken()
        XCTAssertThrowsError(try gif(hurt, to: 5, interrupt: token) { if $0 > 0.25 { token.cancel() } }) { XCTAssertEqual($0 as? ConvertError, .cancelled) }
    }

    /// The same damage in a conversion: the length stays, and only the pictures up to the next key picture are missing.
    func testOneDamagedPictureDoesNotEndAConversion() throws {
        let hurt = try damage(try film("convert.ts", ["-g", "25", "-bf", "2"]), pictures: [57], as: "convert-hurt.ts")
        let made = try K15.convert(hurt, .appleH264, to: scratch.appendingPathComponent("convert.mp4"))
        XCTAssertEqual(made.failed.map { "\($0.name): \($0.detail)" }, [])
        XCTAssertGreaterThan(made.result.videoFrames, 115)
        XCTAssertLessThan(made.result.videoFrames, 150, "the hit landed in a picture")
        let times = try K15.packets(made.result.url, "v:0").map(\.pts).sorted()
        XCTAssertEqual(try XCTUnwrap(times.last), 5.96, accuracy: 0.05, "the pictures after the damage keep their times")
    }

    /// The chip makes nothing of a damaged key picture and what follows it. When it goes on like that, software does the rest, which hides the damage.
    func testSoftwareGoesOnWhenTheChipGivesUp() throws {
        let whole = try film("keys.mkv", seconds: 4, ["-g", "10", "-keyint_min", "10", "-sc_threshold", "0", "-bf", "0"])
        let keys = try K15.packets(whole, "v:0").indices.filter { $0 % 10 == 0 && $0 >= 20 }
        let hurt = try damage(whole, pictures: keys, count: 300, as: "keys-hurt.mkv")
        let made = try K15.convert(hurt, .appleH264, to: scratch.appendingPathComponent("keys.mp4"))
        XCTAssertGreaterThan(made.result.videoFrames, 50, "20 before the damage, and what software makes of the last groups (a chip that works ahead is found out later)")
        XCTAssertEqual(try MediaProbe.probe(made.result.url).duration, 4, accuracy: 0.1)
    }

    /// A film nobody can decode still fails, with a sentence.
    func testAFilmThatCannotBeDecodedStillFails() throws {
        let whole = try film("noise.mkv", seconds: 2, ["-g", "25"])
        var bytes = try Data(contentsOf: whole)
        for p in try K15.packets(whole, "v:0") { for i in (p.position + 4)..<min(bytes.count, p.position + p.size) { bytes[i] = UInt8((i * 73 + 19) & 0xFF) } }
        let hurt = scratch.appendingPathComponent("noise-hurt.mkv")
        try bytes.write(to: hurt)
        XCTAssertThrowsError(try gif(hurt, to: 2)) { XCTAssertFalse($0.localizedDescription.isEmpty); XCTAssertNotEqual($0 as? ConvertError, .cancelled) }
    }

    // MARK: Sound

    private func sound(_ codec: String, _ name: String, filter: String = "sine=440:d=8:r=48000") throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", filter, "-ac", "2", "-c:a", codec, "-b:a", "192k", "-y", url.path])
        return url
    }

    /// Eight places of 400 bytes: the decoder's own error codes for lost AC-3 frames ended the conversion.
    func testDamagedDolbySoundDoesNotEndAConversion() throws {
        for codec in ["ac3", "eac3"] {
            let whole = try sound(codec, "\(codec).ts")
            var bytes = try Data(contentsOf: whole)
            for n in 1...8 { let at = bytes.count * n / 9; for i in 0..<400 { bytes[at + i] = UInt8((i * 73 + 19) & 0xFF) } }
            let hurt = scratch.appendingPathComponent("\(codec)-hurt.ts")
            try bytes.write(to: hurt)
            let flac = try K15.convert(hurt, .audioFLAC, to: scratch.appendingPathComponent("\(codec).flac"))
            XCTAssertGreaterThan(try MediaProbe.probe(flac.result.url).duration, 7, codec)
            // What comes after a gap keeps its time.
            let aac = try K15.convert(hurt, .audioAAC, to: scratch.appendingPathComponent("\(codec).m4a"))
            let last = try XCTUnwrap(try K15.packets(aac.result.url, "a:0").last)
            XCTAssertEqual(last.pts + last.duration, 8, accuracy: 0.15, codec)
        }
    }

    /// The very first piece of sound is damaged: the rest is still converted, as with every other kind of sound.
    func testADamagedFirstDolbyFrameDoesNotEndAConversion() throws {
        let whole = try sound("ac3", "first.mkv")
        var bytes = try Data(contentsOf: whole)
        let frame = try XCTUnwrap(bytes.range(of: Data([0x0B, 0x77]))).lowerBound
        bytes[frame] = 0; bytes[frame + 1] = 0
        let hurt = scratch.appendingPathComponent("first-hurt.mkv")
        try bytes.write(to: hurt)
        let made = try K15.convert(hurt, .audioFLAC, to: scratch.appendingPathComponent("first.flac"))
        XCTAssertGreaterThan(try MediaProbe.probe(made.result.url).duration, 7.8)
    }
}
