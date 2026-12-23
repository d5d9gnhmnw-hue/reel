import CFFmpeg
import CoreImage
import CoreVideo
import VideoToolbox
import XCTest
@testable import Reel

/// Lane G2: pictures deeper than 10 bit and pictures that are 4:2:2 or 4:4:4 keep what they are, through the converter, the Metal adjustments, the
/// projection renderer, Save Frame and Convert. Every value is compared with a reference computed here or decoded by the ffmpeg command line.
enum G2Picture {
    struct Layout { var type: OSType; var sx: Int; var sy: Int; var bits: Int; var full: Bool; var name: String }

    static let layouts: [Layout] = [
        Layout(type: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, sx: 2, sy: 1, bits: 8, full: false, name: "422v"),
        Layout(type: kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, sx: 2, sy: 1, bits: 8, full: true, name: "422f"),
        Layout(type: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, sx: 1, sy: 1, bits: 8, full: false, name: "444v"),
        Layout(type: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, sx: 1, sy: 1, bits: 8, full: true, name: "444f"),
        Layout(type: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, sx: 2, sy: 1, bits: 10, full: false, name: "x422"),
        Layout(type: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, sx: 2, sy: 1, bits: 10, full: true, name: "xf22"),
        Layout(type: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, sx: 1, sy: 1, bits: 10, full: false, name: "x444"),
        Layout(type: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, sx: 1, sy: 1, bits: 10, full: true, name: "xf44"),
        Layout(type: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, sx: 2, sy: 1, bits: 16, full: false, name: "sv22"),
        Layout(type: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, sx: 1, sy: 1, bits: 16, full: false, name: "sv44"),
    ]

    /// A buffer of `layout` whose codes are given per pixel (8-bit as they are, 10-bit in the high bits, 16-bit as they are).
    static func make(_ l: Layout, width: Int, height: Int, luma: (Int, Int) -> Int, chroma: (Int, Int) -> (Int, Int)) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, l.type, attrs as CFDictionary, &made), kCVReturnSuccess)
        let b = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(b, [])
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(b, plane) {
                for x in 0..<CVPixelBufferGetWidthOfPlane(b, plane) {
                    let values: [Int]
                    if plane == 0 { values = [luma(x, y)] } else { let c = chroma(x, y); values = [c.0, c.1] }
                    for (i, v) in values.enumerated() {
                        if l.bits == 8 { (base + y * stride).assumingMemoryBound(to: UInt8.self)[x * values.count + i] = UInt8(v) }
                        else { (base + y * stride).assumingMemoryBound(to: UInt16.self)[x * values.count + i] = UInt16(v << (l.bits == 10 ? 6 : 0)) }
                    }
                }
            }
        }
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return b
    }

    /// The codes of a buffer's plane: luma as [y][x], chroma as interleaved [y][x*2].
    static func codes(_ b: CVPixelBuffer, plane: Int, bits: Int) -> [[Int]] {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        let comps = plane == 0 ? 1 : 2
        return (0..<CVPixelBufferGetHeightOfPlane(b, plane)).map { y in
            (0..<CVPixelBufferGetWidthOfPlane(b, plane) * comps).map { x in
                bits == 8 ? Int((base + y * stride).assumingMemoryBound(to: UInt8.self)[x]) : Int((base + y * stride).assumingMemoryBound(to: UInt16.self)[x]) >> (bits == 10 ? 6 : 0)
            }
        }
    }

    /// A flat BT.709 limited-range red picture in the packed 16-bit format VideoToolbox gives for ProRes 4444 with transparency.
    static func y416Red(width: Int = 64, height: Int = 64, alpha: Int = 65535) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_4444AYpCbCr16, attrs as CFDictionary, &made), kCVReturnSuccess)
        let b = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(b, [])
        for y in 0..<height {
            let line = (CVPixelBufferGetBaseAddress(b)! + y * CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width { line[x * 4] = UInt16(alpha); line[x * 4 + 1] = 63 << 8; line[x * 4 + 2] = 102 << 8; line[x * 4 + 3] = 240 << 8 }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return b
    }
}

final class HuntG2ConverterTests: XCTestCase {
    /// A planar frame with every sample given by `value(plane, x, y)`.
    private func frame(_ format: AVPixelFormat, width: Int, height: Int, range: AVColorRange = AVCOL_RANGE_MPEG, value: (Int, Int, Int) -> Int) throws -> UnsafeMutablePointer<AVFrame> {
        let f = try XCTUnwrap(av_frame_alloc())
        f.pointee.format = format.rawValue
        f.pointee.width = Int32(width); f.pointee.height = Int32(height)
        f.pointee.color_range = range
        f.pointee.colorspace = AVCOL_SPC_BT709
        XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
        let d = try XCTUnwrap(av_pix_fmt_desc_get(format))
        let deep = d.pointee.comp.0.depth > 8
        let rgb = Int64(d.pointee.flags) & Int64(AV_PIX_FMT_FLAG_RGB) != 0
        withUnsafeMutablePointer(to: &f.pointee.data) { dp in dp.withMemoryRebound(to: UnsafeMutablePointer<UInt8>?.self, capacity: 8) { planes in
            withUnsafePointer(to: &f.pointee.linesize) { lp in lp.withMemoryRebound(to: Int32.self, capacity: 8) { lines in
                for i in 0..<3 {
                    guard let p = planes[i] else { continue }
                    let chroma = i > 0 && !rgb
                    let w = chroma ? (width + (1 << Int(d.pointee.log2_chroma_w)) - 1) >> Int(d.pointee.log2_chroma_w) : width
                    let h = chroma ? (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h) : height
                    for y in 0..<h {
                        for x in 0..<w {
                            let v = value(i, x, y)
                            if deep { UnsafeMutableRawPointer(p + y * Int(lines[i]) + x * 2).storeBytes(of: UInt16(v), as: UInt16.self) }
                            else { p[y * Int(lines[i]) + x] = UInt8(v) }
                        }
                    }
                }
            } }
        } }
        return f
    }

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) throws -> (CVPixelBuffer, SoftwarePictureConverter.Report) {
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        let c = SoftwarePictureConverter()
        let out = try XCTUnwrap(c.convert(f, fromHardwareDecoder: false))
        return (out, c.report)
    }

    /// 12, 14 and 16 bit 4:2:2 and 4:4:4 go into 16-bit two-plane pictures with every code kept, odd sizes and band joins included.
    func testDeeperThanTenBitsKeepsEveryBit() throws {
        let cases: [(AVPixelFormat, Int, OSType, Int)] = [
            (AV_PIX_FMT_YUV422P12LE, 12, kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, 2),
            (AV_PIX_FMT_YUV444P12LE, 12, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 1),
            (AV_PIX_FMT_YUV444P14LE, 14, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 1),
            (AV_PIX_FMT_YUV444P16LE, 16, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 1),
            (AV_PIX_FMT_YUVA444P12LE, 12, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 1),
        ]
        for (format, bits, expected, sx) in cases {
            for (w, h) in [(33, 17), (2050, 1154)] {
                let mask = (1 << bits) - 1
                func value(_ p: Int, _ x: Int, _ y: Int) -> Int { (x * 7 + y * 13 + p * 101 + 1) & mask }
                let (b, report) = try convert(try frame(format, width: w, height: h, value: value))
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), expected, "\(format) \(w)")
                let shift = 16 - bits
                let y = G2Picture.codes(b, plane: 0, bits: 16), c = G2Picture.codes(b, plane: 1, bits: 16)
                var bad = 0
                for row in 0..<h { for x in 0..<w where y[row][x] != value(0, x, row) << shift { bad += 1 } }
                XCTAssertEqual(bad, 0, "\(format) \(w)x\(h): luma codes changed")
                let cw = (w + sx - 1) / sx
                for row in 0..<c.count { for x in 0..<min(cw, c[row].count / 2) where c[row][x * 2] != value(1, x, row) << shift || c[row][x * 2 + 1] != value(2, x, row) << shift { bad += 1 } }
                XCTAssertEqual(bad, 0, "\(format) \(w)x\(h): chroma codes changed")
                XCTAssertFalse(report.why.contains("shown at 10-bit"), report.why)
                XCTAssertTrue(report.line.contains(sx == 1 ? "P416" : "P216"), report.line)
            }
        }
    }

    /// The exact shifting path and libswscale agree byte for byte where both are lossless (10 bit), including odd sizes.
    func testTenBitKeepsItsCodesAtOddSizes() throws {
        for (format, sx) in [(AV_PIX_FMT_YUV422P10LE, 2), (AV_PIX_FMT_YUV444P10LE, 1)] {
            let w = 33, h = 17
            func value(_ p: Int, _ x: Int, _ y: Int) -> Int { (x * 31 + y * 5 + p * 211) % 1024 }
            let (b, _) = try convert(try frame(format, width: w, height: h, value: value))
            let y = G2Picture.codes(b, plane: 0, bits: 10), c = G2Picture.codes(b, plane: 1, bits: 10)
            var bad = 0
            for row in 0..<h { for x in 0..<w where y[row][x] != value(0, x, row) { bad += 1 } }
            for row in 0..<h { for x in 0..<((w + sx - 1) / sx) where c[row][x * 2] != value(1, x, row) || c[row][x * 2 + 1] != value(2, x, row) { bad += 1 } }
            XCTAssertEqual(bad, 0, "\(format)")
        }
    }

    /// Full-range pictures deeper than 10 bit have no 16-bit full-range format: they stay 10-bit full range, and the report says so.
    func testFullRangeDeepPictureStaysTenBitFullRange() throws {
        let (b, report) = try convert(try frame(AV_PIX_FMT_YUV444P12LE, width: 32, height: 16, range: AVCOL_RANGE_JPEG) { p, _, _ in p == 0 ? 4095 : 2048 })
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertEqual(G2Picture.codes(b, plane: 0, bits: 10)[3][3], 1023)
        XCTAssertTrue(report.why.contains("12-bit is shown at 10-bit"), report.why)
    }

    /// Deep planar RGB becomes 16-bit 4:4:4 with the stated matrix.
    func testDeepRGBBecomesSixteenBitFourFourFour() throws {
        // gbrp plane order: G, B, R. Pure red at 12 bit full.
        let (b, report) = try convert(try frame(AV_PIX_FMT_GBRP12LE, width: 1280, height: 720) { p, _, _ in p == 2 ? 4095 : 0 })
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
        let y = G2Picture.codes(b, plane: 0, bits: 16)[3][3], c = G2Picture.codes(b, plane: 1, bits: 16)[3]
        XCTAssertEqual(Double(y), 4096 + 56064 * 0.2126, accuracy: 1)
        XCTAssertEqual(Double(c[6]), 32768 - 57344 * 0.2126 / 1.8556, accuracy: 1)
        XCTAssertEqual(Double(c[7]), 32768 + 57344 * 0.5, accuracy: 1)
        XCTAssertEqual(CVBufferCopyAttachment(b, kCVImageBufferYCbCrMatrixKey, nil) as? String, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertTrue(report.line.contains("P416"), report.line)
    }

    /// Every matrix and depth of deep planar RGB, many colors and an odd width, against the arithmetic done here in double precision.
    func testDeepRGBIsRoundedOnceFromTheSourceCodes() throws {
        for (format, bits, target) in [(AV_PIX_FMT_GBRP10LE, 10, 10), (AV_PIX_FMT_GBRP12LE, 12, 16), (AV_PIX_FMT_GBRP16LE, 16, 16)] {
            for (space, kr, kb) in [(AVCOL_SPC_BT709, 0.2126, 0.0722), (AVCOL_SPC_SMPTE170M, 0.299, 0.114), (AVCOL_SPC_BT2020_NCL, 0.2627, 0.0593)] {
                let w = 29, h = 7, top = (1 << bits) - 1
                func value(_ p: Int, _ x: Int, _ y: Int) -> Int { (x * 1237 + y * 911 + p * 433) * 7 % (top + 1) }
                let f = try frame(format, width: w, height: h, value: value)
                f.pointee.colorspace = space
                let (b, _) = try convert(f)
                let y = G2Picture.codes(b, plane: 0, bits: target), c = G2Picture.codes(b, plane: 1, bits: target)
                let unit = Double(1 << (target - 8))
                var worst = 0.0
                for row in 0..<h {
                    for x in 0..<w {
                        let g = Double(value(0, x, row)) / Double(top), bl = Double(value(1, x, row)) / Double(top), r = Double(value(2, x, row)) / Double(top)
                        let luma = kr * r + (1 - kr - kb) * g + kb * bl
                        worst = max(worst, abs(Double(y[row][x]) - (16 + 219 * luma) * unit),
                                    abs(Double(c[row][x * 2]) - (128 + 224 * (bl - luma) / (2 * (1 - kb))) * unit),
                                    abs(Double(c[row][x * 2 + 1]) - (128 + 224 * (r - luma) / (2 * (1 - kr))) * unit))
                    }
                }
                XCTAssertLessThanOrEqual(worst, 0.6, "\(format) matrix \(space)")
            }
        }
    }

    func testStatisticsNameEveryPictureFormat() {
        for (code, needle) in [("422v", "4:2:2"), ("444v", "4:4:4"), ("422f", "4:2:2"), ("444f", "4:4:4"), ("x422", "4:2:2"), ("xf22", "4:2:2"),
                               ("x444", "4:4:4"), ("xf44", "4:4:4"), ("sv22", "16-bit"), ("sv44", "16-bit"), ("y416", "transparency")] {
            XCTAssertTrue(StatisticsOverlay.pixelFormatName(code).contains(needle), "\(code): \(StatisticsOverlay.pixelFormatName(code))")
        }
    }
}

final class HuntG2StageTests: XCTestCase {
    private func requireGPU() throws { try reelSkipUnless(PictureProcessor.isAvailable, "no Metal device") }

    /// The Video Adjustments reach 4:2:2 and 4:4:4 pictures (8, 10 and 16 bit) and agree with the reference arithmetic on every sample.
    func testAdjustmentsWorkOnEveryChromaLayout() throws {
        try requireGPU()
        var a = PictureAdjustments()
        a.brightness = 0.1; a.contrast = 1.25; a.gamma = 1.3; a.saturation = 1.4; a.hue = 25
        for l in G2Picture.layouts {
            let s = 1 << (l.bits - 8)
            let input = try G2Picture.make(l, width: 34, height: 18, luma: { x, y in (20 + x * 5 + y * 3) * s }, chroma: { x, y in ((60 + x * 4 + y) * s, (200 - y * 3 - x * 2) * s) })
            let processor = PictureProcessor()
            let out = processor.process(input, a)
            XCTAssertNotNil(out, "\(l.name): not applied (\(processor.report.lastNote))")
            guard let out else { continue }
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(out), l.type, l.name)
            let f = try XCTUnwrap(PictureFormat(pixelFormat: l.type), l.name)
            let tolerance = l.bits == 16 ? 2.0 : 1.01
            let y0 = G2Picture.codes(input, plane: 0, bits: l.bits), y1 = G2Picture.codes(out, plane: 0, bits: l.bits)
            var worstY = 0.0
            for r in 0..<y0.count { for x in 0..<y0[r].count { worstY = max(worstY, abs(PictureMath.luma(Double(y0[r][x]), a, format: f, transfer: .sdr) - Double(y1[r][x]))) } }
            XCTAssertLessThanOrEqual(worstY, tolerance, "\(l.name) luma")
            let c0 = G2Picture.codes(input, plane: 1, bits: l.bits), c1 = G2Picture.codes(out, plane: 1, bits: l.bits)
            var worstC = 0.0
            for r in 0..<c0.count { for x in 0..<c0[r].count / 2 {
                let e = PictureMath.chroma(Double(c0[r][x * 2]), Double(c0[r][x * 2 + 1]), a, format: f)
                worstC = max(worstC, abs(e.cb - Double(c1[r][x * 2])), abs(e.cr - Double(c1[r][x * 2 + 1])))
            } }
            XCTAssertLessThanOrEqual(worstC, tolerance, "\(l.name) chroma")
        }
    }

    /// The packed 16-bit picture with transparency (ProRes 4444) is adjusted too, as a 16-bit 4:4:4 picture.
    func testAdjustmentsWorkOnTheSixteenBitPictureWithTransparency() throws {
        try requireGPU()
        var a = PictureAdjustments()
        a.brightness = 0.1
        let processor = PictureProcessor()
        let out = try XCTUnwrap(processor.process(try G2Picture.y416Red(), a), processor.report.lastNote)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(out), kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
        let f = try XCTUnwrap(PictureFormat(pixelFormat: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange))
        let expected = PictureMath.luma(63 * 256, a, format: f, transfer: .sdr)
        XCTAssertEqual(Double(G2Picture.codes(out, plane: 0, bits: 16)[5][5]), expected, accuracy: 4)
    }

    /// The 360/180 view draws every format the pictures can be in, with the right color.
    func testProjectionDrawsEveryPictureFormat() throws {
        let renderer = try XCTUnwrap(try? ProjectionRenderer(), "no Metal renderer on this machine")
        var buffers: [(String, CVPixelBuffer)] = []
        for l in G2Picture.layouts {
            let s = l.bits == 8 ? 1 : (l.bits == 10 ? 4 : 256)
            // BT.709 red. Full range: Y 54, Cb 99, Cr 255 (8 bit).
            let (y, cb, cr) = l.full ? (54, 99, 255) : (63, 102, 240)
            buffers.append((l.name, try G2Picture.make(l, width: 64, height: 32, luma: { _, _ in y * s }, chroma: { _, _ in (cb * s, cr * s) })))
        }
        buffers.append(("y416", try G2Picture.y416Red(width: 64, height: 32)))
        for (name, buffer) in buffers {
            XCTAssertNotNil(ProjectionFrameFormat.describe(buffer), "\(name) cannot be projected")
            guard let image = renderer.renderImage(of: buffer, setup: .flat, look: .home, width: 64, height: 32) else { XCTFail("\(name) was not drawn"); continue }
            let p = image.pixel(x: 32, y: 16)
            XCTAssertEqual(p.r, 1, accuracy: 0.03, "\(name) red \(p)")
            XCTAssertEqual(p.g, 0, accuracy: 0.03, "\(name) green \(p)")
            XCTAssertEqual(p.b, 0, accuracy: 0.03, "\(name) blue \(p)")
        }
    }

    /// Save Frame and the timeline pictures read the packed 16-bit format (Core Image does not).
    func testSaveFrameReadsTheSixteenBitPictureWithTransparency() throws {
        let frame = try XCTUnwrap(FrameImaging.render(try G2Picture.y416Red(), rotation: 0, flipped: false, pixelAspect: 1, request: FrameRequest(seconds: 0, maxDimension: nil, exact: true, wantsHDRData: false), time: 0))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(frame.image, in: CGRect(x: -32, y: -32, width: 64, height: 64))
        XCTAssertGreaterThan(pixel[0], 200, "red, not black: \(pixel)")
        XCTAssertLessThan(pixel[1], 60, "\(pixel)")
    }
}

/// Convert, end to end.
final class HuntG2ConvertTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-g2-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: scratch) }

    @discardableResult
    private func ffmpeg(_ args: [String]) throws -> Data {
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

    /// 4:2:2 10 bit with the chroma changing on every row: a 4:2:0 step anywhere flattens it.
    private func stripes() throws -> URL {
        let w = 320, h = 180
        var frame = Data()
        func row(_ v: Int, _ n: Int) -> Data { var d = Data(); for _ in 0..<n { d.append(UInt8(v & 0xff)); d.append(UInt8(v >> 8)) }; return d }
        for _ in 0..<h { frame += row(500, w) }
        for r in 0..<h { frame += row(r % 2 == 1 ? 400 : 620, w / 2) }
        for r in 0..<h { frame += row(r % 2 == 1 ? 620 : 400, w / 2) }
        let raw = scratch.appendingPathComponent("stripes.raw")
        try Data((0..<5).flatMap { _ in [UInt8](frame) }).write(to: raw)
        let out = scratch.appendingPathComponent("stripes.mkv")
        try ffmpeg(["-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-s", "\(w)x\(h)", "-r", "5", "-i", raw.path, "-c:v", "ffv1", out.path])
        return out
    }

    private func convert(_ source: URL, _ preset: ConvertPreset, ext: String, tweak: (inout ConvertRequest) -> Void = { _ in }) throws -> URL {
        var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("out-\(UUID().uuidString.prefix(6)).\(ext)"), preset: preset)
        tweak(&request)
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        _ = try MediaConverter(request: request, info: info, plan: plan).run()
        return request.destination
    }

    /// The Cb codes down one column of the first picture of a file.
    private func chromaColumn(_ url: URL, width: Int, height: Int) throws -> [Int] {
        let raw = try ffmpeg(["-i", url.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-"])
        XCTAssertEqual(raw.count, width * height * 4)
        let base = width * height * 2
        return (0..<8).map { r in let i = base + (r * (width / 2) + 20) * 2; return Int(raw[i]) | Int(raw[i + 1]) << 8 }
    }

    func testProResFromASoftwareDecodedFourTwoTwoPictureKeepsEveryChromaRow() throws {
        let source = try stripes()
        for crop in [nil, CGRect(x: 0, y: 0, width: 1, height: 0.9)] as [CGRect?] {
            let out = try convert(source, .editing, ext: "mov") { if let crop { $0.picture.crop = crop } }
            let column = try chromaColumn(out, width: 320, height: crop == nil ? 180 : 162)
            for (row, value) in column.enumerated() {
                XCTAssertEqual(Double(value), row % 2 == 1 ? 400 : 620, accuracy: 24, "crop \(String(describing: crop)), row \(row): \(column)")
            }
        }
    }

    /// A flat gray ProRes 4444 picture (the media engine hands out 16-bit pictures) through Convert's Core Image path comes out as the same 10-bit codes, with neutral color.
    func testConvertOfAProRes4444GrayWithCropKeepsItNeutral() throws {
        let w = 320, h = 180
        var frame = Data()
        func plane(_ v: Int) { for _ in 0..<(w * h) { frame.append(UInt8(v & 0xff)); frame.append(UInt8(v >> 8)) } }
        plane(725); plane(512); plane(512)
        let raw = scratch.appendingPathComponent("gray.raw")
        try Data((0..<5).flatMap { _ in [UInt8](frame) }).write(to: raw)
        let source = scratch.appendingPathComponent("gray.mkv")
        try ffmpeg(["-f", "rawvideo", "-pix_fmt", "yuv444p10le", "-s", "\(w)x\(h)", "-r", "5", "-i", raw.path, "-c:v", "prores_ks", "-profile:v", "4444", source.path])
        let out = try convert(source, .editing, ext: "mov") { $0.picture.crop = CGRect(x: 0, y: 0, width: 1, height: 0.9) }
        let data = try ffmpeg(["-i", out.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-"])
        func code(_ i: Int) -> Double { Double(Int(data[i * 2]) | Int(data[i * 2 + 1]) << 8) }
        let ow = 320, oh = 162, middle = 80 * ow + 160
        XCTAssertEqual(data.count, ow * oh * 4)
        XCTAssertEqual(code(middle), 725, accuracy: 0.6, "luma")
        XCTAssertEqual(code(ow * oh + 80 * ow / 2 + 80), 512, accuracy: 0.6, "Cb")
        XCTAssertEqual(code(ow * oh * 3 / 2 + 80 * ow / 2 + 80), 512, accuracy: 0.6, "Cr")
    }

    /// Through the real decoder: premultiplied gray, opaque on the left, half transparent in the middle (its color already halved), clear on the right.
    /// A crop must not multiply it a second time: the same codes as a plain Convert, which is what the window draws.
    func testConvertWithCropKeepsHalfTransparentPartsAsAPlainConvertDoes() throws {
        let source = scratch.appendingPathComponent("premultiplied.mkv")
        try ffmpeg(["-f", "lavfi", "-i", "color=c=gray:s=384x192:r=5:d=1", "-vf",
                    "format=yuva444p10le,geq=lum='if(lt(X,128),765,if(lt(X,256),414,64))':cb=512:cr=512:a='if(lt(X,128),1023,if(lt(X,256),512,0))',"
                        + "setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709",
                    "-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", source.path])
        for crop in [nil, CGRect(x: 0, y: 0, width: 1, height: 0.9)] as [CGRect?] {
            let out = try convert(source, .editing, ext: "mov") { if let crop { $0.picture.crop = crop } }
            let data = try ffmpeg(["-i", out.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-"])
            for (x, want) in [(64, 765.0), (192, 414), (320, 64)] {
                let i = (80 * 384 + x) * 2
                XCTAssertEqual(Double(Int(data[i]) | Int(data[i + 1]) << 8), want, accuracy: 1.5, "x \(x), crop \(String(describing: crop))")
            }
        }
    }

    /// Crop and Video Adjustments on ProRes 4444 with transparency in a Matroska file (the media engine hands out packed 16-bit pictures).
    func testConvertWithCropAndAdjustmentsOfProResWithTransparency() throws {
        let source = scratch.appendingPathComponent("a.mkv")
        try ffmpeg(["-f", "lavfi", "-i", "color=c=red:size=320x180:rate=10:duration=1,format=yuva444p10le", "-c:v", "prores_ks", "-profile:v", "4444", source.path])
        var a = PictureAdjustments()
        a.contrast = 1.1
        for (crop, adjust) in [(CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8), false), (CGRect(x: 0, y: 0, width: 1, height: 1), true)] {
            let out = try convert(source, .appleHEVC, ext: "mp4") { $0.picture.crop = crop; if adjust { $0.adjustments = a } }
            let rgb = try ffmpeg(["-i", out.path, "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
            let mid = rgb.count / 2 - (rgb.count / 2) % 3
            XCTAssertGreaterThan(rgb[mid], 180, "red, adjust \(adjust)")
            XCTAssertLessThan(rgb[mid + 1], 90, "adjust \(adjust)")
        }
    }
}

/// The step from the packed 16-bit picture to two planes changes no code.
final class HuntG2DeepPictureTests: XCTestCase {
    /// Transparent parts too: these pictures carry no alpha mode, so the display layer draws the stored colors over black unchanged.
    func testTheTwoPlaneCopyKeepsEveryCodeAtEveryAlphaAndTheTags() throws {
        for alpha in [65535, 32768, 0] {
            let out = DeepPicture.readable(try G2Picture.y416Red(width: 34, height: 18, alpha: alpha))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(out), kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
            let y = G2Picture.codes(out, plane: 0, bits: 16), c = G2Picture.codes(out, plane: 1, bits: 16)
            XCTAssertTrue(y.allSatisfy { $0.allSatisfy { abs($0 - 63 * 256) <= 1 } }, "alpha \(alpha): \(y[0][0])")
            XCTAssertTrue(c.allSatisfy { row in stride(from: 0, to: row.count, by: 2).allSatisfy { abs(row[$0] - 102 * 256) <= 1 && abs(row[$0 + 1] - 240 * 256) <= 1 } },
                          "alpha \(alpha): \(c[0][0]) \(c[0][1])")
            XCTAssertEqual(CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) as? String, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
            XCTAssertEqual(CVBufferCopyAttachment(out, kCVImageBufferTransferFunctionKey, nil) as? String, kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        }
    }

    private func gray(_ l: G2Picture.Layout, code16: Int) throws -> CVPixelBuffer {
        let shift = 16 - l.bits
        return try G2Picture.make(l, width: 16, height: 16, luma: { _, _ in (code16 + (1 << shift) / 2) >> shift }, chroma: { _, _ in (32768 >> shift, 32768 >> shift) })
    }

    /// Core Image reads the 16-bit two-plane formats with black and the color center a little high, so it is given 10 bits instead.
    func testCoreImageGetsAnExactNeutralGray() throws {
        let layout = { (name: String) in G2Picture.layouts.first { $0.name == name }! }
        func read(_ b: CVPixelBuffer) throws -> [Double] {
            var px = [UInt16](repeating: 0, count: 4)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_709))
            FrameImaging.context.render(CIImage(cvPixelBuffer: b), toBitmap: &px, rowBytes: 8, bounds: CGRect(x: 8, y: 8, width: 1, height: 1), format: .RGBA16, colorSpace: space)
            return px[..<3].map { Double($0) / 257 }
        }
        for code16 in [4096 + 56064 / 4, 4096 + 56064 / 2, 4096 + 56064 * 3 / 4] {
            // The same gray in 10 bits.
            let want = try read(try gray(layout("x444"), code16: code16))
            for name in ["sv22", "sv44"] {
                let got = try read(DeepPicture.forCoreImage(try gray(layout(name), code16: code16)))
                for i in 0..<3 { XCTAssertEqual(got[i], want[i], accuracy: 0.1, "\(name) \(code16): \(got) want \(want)") }
            }
        }
    }

    /// The same through Save Frame: every gray of a ramp comes out as it does from a 10-bit picture.
    func testSaveFrameGraysMatchTheTenBitPicture() throws {
        let layout = { (name: String) in G2Picture.layouts.first { $0.name == name }! }
        func pixel(_ b: CVPixelBuffer) throws -> [UInt8] {
            let frame = try XCTUnwrap(FrameImaging.render(b, rotation: 0, pixelAspect: 1, request: FrameRequest(seconds: 0, exact: true), time: nil))
            let image = frame.image
            var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let context = try XCTUnwrap(CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                  space: image.colorSpace!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return Array(px[..<3])
        }
        var wrong: [String: Int] = [:]
        for level in 0..<200 {
            let code16 = (64 + level * 4) * 64    // a 10-bit code held in 16 bits
            let want = try pixel(try gray(layout("x444"), code16: code16))
            for name in ["sv22", "sv44"] where try pixel(try gray(layout(name), code16: code16)) != want { wrong[name, default: 0] += 1 }
        }
        XCTAssertEqual(wrong, [:], "grays that differ from the 10-bit picture")
    }

    func testBuffersAreLetGoWhenTheyAreNotUsed() throws {
        let deep = DeepPicture(idleSeconds: 0.2)
        XCTAssertNotNil(deep.twoPlanes(try G2Picture.y416Red()))
        XCTAssertTrue(deep.holdsBuffers)
        for _ in 0..<4 {    // in use: nothing is let go
            Thread.sleep(forTimeInterval: 0.08)
            XCTAssertNotNil(deep.twoPlanes(try G2Picture.y416Red()))
            XCTAssertTrue(deep.holdsBuffers)
        }
        let end = Date().addingTimeInterval(5)
        while deep.holdsBuffers, Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(deep.holdsBuffers)
        XCTAssertNotNil(deep.twoPlanes(try G2Picture.y416Red()), "it starts again")
    }
}
