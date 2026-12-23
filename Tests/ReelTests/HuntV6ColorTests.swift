import XCTest
@testable import Reel

/// Video stored as RGB, written as Y'CbCr: the values and the matrix that is named agree, at every size. A flat red of 200, 20, 20.
final class HuntV6ColorTests: HuntV6Case {
    private let red = "color=c=0xC81414:rate=25:size="
    private func animation(_ size: String = "1280x720") throws -> URL { try make("qtrle-\(size).mov", source: red + size, ["-c:v", "qtrle"]) }

    /// BT.709 codes of the red for HD, BT.601 codes for SD.
    private func check(_ out: URL, hd: Bool, _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let (y, cb, cr) = try middle(out)
        let want: (Double, Double, Double) = hd ? (66, 110, 207) : (79, 101, 207)
        XCTAssertEqual(y, want.0, accuracy: 3, "\(what): Y", file: file, line: line)
        XCTAssertEqual(cb, want.1, accuracy: 3, "\(what): Cb", file: file, line: line)
        XCTAssertEqual(cr, want.2, accuracy: 3, "\(what): Cr", file: file, line: line)
        XCTAssertEqual(try facts(out)["color_space"], hd ? "bt709" : "smpte170m", "\(what): the matrix named", file: file, line: line)
    }

    func testConvertKeepsTheColorsOfHDRGBVideo() throws {
        try check(try convert(try animation(), .appleH264), hd: true, "QuickTime Animation")
        try check(try convert(try make("png.mov", source: red + "1280x720", ["-c:v", "png"]), .appleH264), hd: true, "PNG")
    }

    func testConvertWithATurnKeepsThem() throws {
        try check(try convert(try animation(), .appleH264) { $0.picture.rotationDegrees = 180 }, hd: true, "turned")
    }

    func testSDRGBVideoStaysBT601() throws {
        try check(try convert(try animation("320x240"), .appleH264), hd: false, "SD")
    }

    func testAConvertedStreamKeepsThem() async throws {
        try check(try await stream(try animation()).0, hd: true, "stream")
        let gbr = try make("rgb.mkv", source: red + "1280x720", ["-c:v", "libx264rgb", "-preset", "ultrafast"])
        try check(try await stream(gbr, forceEncode: true).0, hd: true, "H.264 in RGB")
    }

    func testATurnedStreamKeepsThem() async throws {
        try check(try await stream(try animation(), look: .init(picture: ConvertPicture(rotationDegrees: 180))).0, hd: true, "turned stream")
    }

    func testATurnedGIFKeepsThem() throws {
        let source = try animation()
        var options = GifExporter.Options()
        options.start = 0; options.end = 1; options.width = 320
        options.picture = ConvertPicture(rotationDegrees: 180)
        let out = scratch.appendingPathComponent("red.gif")
        _ = try GifExporter(source: source, destination: out, options: options).run()
        let data = [UInt8](try output("ffmpeg", ["-v", "error", "-i", out.path, "-frames:v", "1", "-vf", "crop=2:2", "-pix_fmt", "rgb24", "-f", "rawvideo", "-"]))
        XCTAssertEqual(Double(data[0]), 200, accuracy: 5)
        XCTAssertEqual(Double(data[1]), 20, accuracy: 5)
        XCTAssertEqual(Double(data[2]), 20, accuracy: 5)
    }
}
