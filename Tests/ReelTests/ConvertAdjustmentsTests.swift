import CoreVideo
import XCTest
@testable import Reel

/// Video Adjustments in the new file: Convert runs the player's own Metal stage (`PictureProcessor`) on the decoded picture, so the file carries what
/// the window shows. The proof is pixel by pixel: the same source frame goes through the stage directly (what the window would draw) and through a
/// real conversion to ProRes (10 bit, almost lossless), and the two are compared in the file's own Y'CbCr codes.
final class ConvertAdjustmentsTests: XCTestCase {
    /// Stated tolerance, in 10-bit codes (1,023 = full scale): Convert passes the stage's output through Core Image (to RGB and back to Y'CbCr) and
    /// a 4:2:2 encode, which the window does not. Measured on this Mac the mean luma error is under 1 code and the mean chroma error under 2.
    static let lumaMean = 1.0, lumaMax = 4.0, chromaMean = 2.0
    /// When the picture is also turned (so it goes through Core Image: to RGB and back, which clips colors the sliders pushed out of the RGB cube).
    static let turnedLumaMean = 4.0, turnedChromaMean = 6.0

    private func ffmpeg(_ args: [String], capture: Bool = false) throws -> Data {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw reelSkip("ffmpeg could not run: \(args.joined(separator: " ").prefix(120))") }
        return data
    }

    /// A smooth, colorful 10-bit picture (no hard edges: a chroma-subsampled edge differs between any two converters and says nothing about the stage).
    private func source(_ name: String, hevc: Bool, trc: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var filter = "format=yuv420p10le"
        if let trc { filter += ",setparams=color_trc=\(trc):colorspace=bt2020nc:color_primaries=bt2020" }
        let codec = hevc ? ["-c:v", "libx265", "-crf", "6", "-x265-params", "log-level=none", "-tag:v", "hvc1"] : ["-c:v", "ffv1"]
        _ = try ffmpeg(["-f", "lavfi", "-i", "nullsrc=size=320x180:rate=24:duration=1,format=yuv420p10le,geq=lum=\'100+X*1.6+Y*1.2+60*sin(X/23)*sin(Y/17)\':cb=\'512+(X-160)*0.35+25*sin(Y/11)\':cr=\'512+(Y-90)*0.4+25*cos(X/13)\'", "-vf", filter, "-pix_fmt", "yuv420p10le"] + codec + [url.path])
        return url
    }

    struct Planes { var w: Int; var h: Int; var y: [Double]; var cb: [Double]; var cr: [Double] }

    /// The first picture of a file as 10-bit 4:2:0 codes.
    private func planes(_ url: URL) throws -> Planes {
        let info = try MediaProbe.probe(url)
        let v = try XCTUnwrap(info.primaryVideo)
        let w = v.width, h = v.height
        let raw = try ffmpeg(["-i", url.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv420p10le", "-"])
        XCTAssertEqual(raw.count, w * h * 3, "one 10-bit 4:2:0 picture")
        func read(_ offset: Int, _ count: Int) -> [Double] { (0..<count).map { i in Double(UInt16(raw[offset + 2 * i]) | UInt16(raw[offset + 2 * i + 1]) << 8) } }
        return Planes(w: w, h: h, y: read(0, w * h), cb: read(w * h * 2, w * h / 4), cr: read(w * h * 2 + w * h / 2, w * h / 4))
    }

    /// What the window's stage draws for the source picture: the planes go into a P010 pixel buffer tagged like the file, through `PictureProcessor`.
    private func throughTheStage(_ src: Planes, _ a: PictureAdjustments, transfer: CFString) throws -> Planes {
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, src.w, src.h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &made), kCVReturnSuccess)
        let buffer = try XCTUnwrap(made)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        func fill(_ plane: Int, _ values: [Double], interleaved: [Double]? = nil) {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let rows = CVPixelBufferGetHeightOfPlane(buffer, plane), cols = CVPixelBufferGetWidthOfPlane(buffer, plane)
            for r in 0..<rows {
                let row = base.advanced(by: r * stride).assumingMemoryBound(to: UInt16.self)
                for c in 0..<cols {
                    if let cr = interleaved {
                        row[c * 2] = UInt16(values[r * cols + c]) << 6
                        row[c * 2 + 1] = UInt16(cr[r * cols + c]) << 6
                    } else {
                        row[c] = UInt16(values[r * cols + c]) << 6
                    }
                }
            }
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        fill(0, src.y)
        fill(1, src.cb, interleaved: src.cr)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let out = try XCTUnwrap(PictureProcessor().process(buffer, a), "the stage processed the frame")
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        func read(_ plane: Int, component: Int, of count: Int) -> [Double] {
            let base = CVPixelBufferGetBaseAddressOfPlane(out, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            let rows = CVPixelBufferGetHeightOfPlane(out, plane), cols = CVPixelBufferGetWidthOfPlane(out, plane)
            var result: [Double] = []
            for r in 0..<rows {
                let row = base.advanced(by: r * stride).assumingMemoryBound(to: UInt16.self)
                for c in 0..<cols { result.append(Double(row[c * count + component] >> 6)) }
            }
            return result
        }
        return Planes(w: src.w, h: src.h, y: read(0, component: 0, of: 1), cb: read(1, component: 0, of: 2), cr: read(1, component: 1, of: 2))
    }

    private func convert(_ source: URL, _ a: PictureAdjustments?, picture: ConvertPicture = .neutral) throws -> (url: URL, result: ConvertResult, plan: ConvertPlan) {
        let out = Fixtures.dir.appendingPathComponent("adj-\(UUID().uuidString.prefix(6)).mov")
        var request = ConvertRequest(source: source, destination: out, preset: .editing)
        request.container = .mov
        request.adjustments = a
        request.picture = picture
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker, plan.blocker ?? "")
        let result = try MediaConverter(request: request, info: info, plan: plan).run()
        return (out, result, plan)
    }

    private func error(_ a: [Double], _ b: [Double]) -> (mean: Double, max: Double) {
        XCTAssertEqual(a.count, b.count)
        var sum = 0.0, worst = 0.0
        for (x, y) in zip(a, b) { let d = abs(x - y); sum += d; worst = max(worst, d) }
        return (sum / Double(max(a.count, 1)), worst)
    }

    private func rotated180(_ p: Planes) -> Planes {
        Planes(w: p.w, h: p.h, y: Array(p.y.reversed()), cb: Array(p.cb.reversed()), cr: Array(p.cr.reversed()))
    }

    /// `turned`: the picture is also turned half a turn, so it goes through Core Image after the stage (looser tolerance).
    private func assertMatches(_ file: String, hevc: Bool, trc: String? = nil, transfer: CFString = kCVImageBufferTransferFunction_ITU_R_709_2, turned: Bool = false,
                               _ a: PictureAdjustments, line: UInt = #line) throws {
        let src = try source(file, hevc: hevc, trc: trc)
        let before = try planes(src)
        var expected = try throughTheStage(before, a, transfer: transfer)
        var turn = ConvertPicture.neutral
        if turned { turn.rotationDegrees = 180; expected = rotated180(expected) }
        let made = try convert(src, a, picture: turn)
        let got = try planes(made.url)
        let luma = error(expected.y, got.y)
        let cb = error(expected.cb, got.cb), cr = error(expected.cr, got.cr)
        print("ADJ \(file)\(turned ? " turned" : "") \(a.activeNames): luma mean \(String(format: "%.2f", luma.mean)) max \(luma.max) · cb mean \(String(format: "%.2f", cb.mean)) · cr mean \(String(format: "%.2f", cr.mean)) · \(made.result.pathDescription)")
        // It really changed something (so a matching pair is not two untouched pictures).
        let reference = turned ? rotated180(before) : before
        let untouched = error(reference.y, got.y), untouchedC = error(reference.cb, got.cb).mean + error(reference.cr, got.cr).mean
        XCTAssertGreaterThan(untouched.mean + untouchedC, 1.0, "the adjustment is visible in the file", line: line)
        XCTAssertLessThanOrEqual(luma.mean, turned ? Self.turnedLumaMean : Self.lumaMean, "luma mean error in 10-bit codes", line: line)
        if !turned { XCTAssertLessThanOrEqual(luma.max, Self.lumaMax, "luma worst error", line: line) }
        XCTAssertLessThanOrEqual(cb.mean, turned ? Self.turnedChromaMean : Self.chromaMean, line: line)
        XCTAssertLessThanOrEqual(cr.mean, turned ? Self.turnedChromaMean : Self.chromaMean, line: line)
        XCTAssertTrue(made.result.pathDescription.contains("Video Adjustments"), made.result.pathDescription, line: line)
        XCTAssertEqual(made.result.pathDescription.contains("straight to the encoder"), !turned, made.result.pathDescription, line: line)
    }

    /// With a turn as well: the same colors, the picture turned after them.
    func testAdjustmentsAndATurnMatchTheStageThenTheTurn() throws {
        var a = PictureAdjustments(); a.brightness = 0.05; a.contrast = 1.1; a.saturation = 1.15
        try assertMatches("adj-sw.mkv", hevc: false, turned: true, a)
    }

    func testEveryColorSliderMatchesTheWindowsStage() throws {
        var a = PictureAdjustments(); a.brightness = 0.12
        try assertMatches("adj-sw.mkv", hevc: false, a)
        a = PictureAdjustments(); a.contrast = 1.3
        try assertMatches("adj-sw.mkv", hevc: false, a)
        a = PictureAdjustments(); a.saturation = 1.5
        try assertMatches("adj-sw.mkv", hevc: false, a)
        a = PictureAdjustments(); a.hue = 40
        try assertMatches("adj-sw.mkv", hevc: false, a)
        a = PictureAdjustments(); a.gamma = 1.4
        try assertMatches("adj-sw.mkv", hevc: false, a)
    }

    func testTheFiltersMatchTheWindowsStageToo() throws {
        var a = PictureAdjustments(); a.sharpen = 0.8; a.denoise = 0.5; a.deband = 0.5
        try assertMatches("adj-sw.mkv", hevc: false, a)
    }

    /// The hardware decoder's frames (no copy into memory) go through the stage as they are.
    func testAHardwareDecodedFileMatchesToo() throws {
        var a = PictureAdjustments(); a.contrast = 1.2; a.saturation = 1.3; a.brightness = -0.05
        try assertMatches("adj-hw.mp4", hevc: true, a)
    }

    /// An HDR (PQ) file: the contrast pivots on the reference white code, the file stays 10-bit with its HDR tags.
    func testAnHDRFileKeepsItsTagsAndMatchesTheStage() throws {
        var a = PictureAdjustments(); a.contrast = 1.25; a.saturation = 1.2
        try assertMatches("adj-pq.mkv", hevc: false, trc: "smpte2084", transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, a)
        let made = try convert(try source("adj-pq.mkv", hevc: false, trc: "smpte2084"), a)
        let info = try MediaProbe.probe(made.url)
        let v = try XCTUnwrap(info.primaryVideo)
        XCTAssertEqual(v.bitDepth, 10)
        XCTAssertTrue(v.hdr.format.isHDR, "still HDR after the adjustments: \(v.hdr.format)")
    }

    /// Nothing set: the stage is not created, the picture path and its note are exactly what they were.
    func testNeutralAdjustmentsLeaveThePathAlone() throws {
        let src = try source("adj-hw.mp4", hevc: true)
        let off = try convert(src, nil)
        let neutral = try convert(src, PictureAdjustments())
        XCTAssertEqual(off.result.pathDescription, neutral.result.pathDescription)
        XCTAssertFalse(off.result.pathDescription.contains("Video Adjustments"))
        XCTAssertFalse(off.result.pathDescription.contains("Core Image"), "no stage when nothing changes the picture: \(off.result.pathDescription)")
        XCTAssertTrue(off.result.zeroCopy || off.result.hardwareDecode == false)
        XCTAssertFalse(off.plan.notes.contains { $0.contains("Video Adjustments") })
    }

    /// Adjustments and a turn together: the colors are adjusted on the stored picture, then the picture is turned (the window's order).
    func testAdjustmentsAndATurnTogether() throws {
        let src = try source("adj-sw.mkv", hevc: false)
        var a = PictureAdjustments(); a.brightness = 0.1
        var turn = ConvertPicture(); turn.rotationDegrees = 90
        let made = try convert(src, a, picture: turn)
        let v = try XCTUnwrap(try MediaProbe.probe(made.url).primaryVideo)
        XCTAssertEqual(v.width, 180); XCTAssertEqual(v.height, 320)
        XCTAssertTrue(made.result.pathDescription.contains("Video Adjustments"))
    }

    func testTheSheetPlanSaysWhetherTheAdjustmentsAreInTheNewFile() throws {
        let src = try source("adj-hw.mp4", hevc: true)
        let info = try MediaProbe.probe(src)
        var a = PictureAdjustments(); a.hue = 20
        var r = ConvertRequest(source: src, destination: src.deletingLastPathComponent().appendingPathComponent("x.mp4"), preset: .appleHEVC)
        r.adjustments = a
        XCTAssertTrue(ConvertPlanner.plan(info: info, request: r, sourceBytes: nil).notes.contains { $0.contains("Video Adjustments (hue) are applied") })
        r.preset = .keepQuality
        let kept = ConvertPlanner.plan(info: info, request: r, sourceBytes: nil)
        XCTAssertTrue(kept.notes.contains { $0.contains("They are not applied here") }, "\(kept.notes)")
    }

    func testTheCommandLineTakesTheSameSliders() throws {
        let look = VideoLook.parse(adjust: "contrast=1.2,hue=15", geometry: nil)
        XCTAssertEqual(look.picture.contrast, 1.2); XCTAssertEqual(look.picture.hue, 15)
    }
}
