import CFFmpeg
import CoreImage
import CoreVideo
import XCTest
@testable import Reel

/// Lane Z, item 2: pictures from the software decoder in 4:2:2 and 4:4:4 (8 to 16 bit, with or without transparency), the old "yuvj" full-range
/// formats and planar RGB reach the display in a format that keeps what they are: chroma not thrown away, range unchanged, color tags and HDR data
/// kept, nothing tone mapped. What the screen then shows, and how it looks in HDR, only the owner can see; these tests measure the buffers and what
/// Core Image makes of them.
final class SoftwarePixelFormatTests: XCTestCase {
    private func ffmpeg(_ args: [String]) throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw reelSkip("ffmpeg could not build the fixture (\(args.joined(separator: " ")))") }
    }

    private func temp(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-swfmt-\(UUID().uuidString.prefix(8))-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: A synthetic frame

    /// A frame of `format` where every sample of plane `i` is `values[i]` (a gbrp frame: G, B, R).
    private func frame(_ format: AVPixelFormat, width: Int = 64, height: Int = 48, values: [Int], range: AVColorRange = AVCOL_RANGE_MPEG, space: AVColorSpace = AVCOL_SPC_BT709) throws -> UnsafeMutablePointer<AVFrame> {
        let f = try XCTUnwrap(av_frame_alloc())
        f.pointee.format = format.rawValue
        f.pointee.width = Int32(width); f.pointee.height = Int32(height)
        f.pointee.color_range = range
        f.pointee.colorspace = space
        XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
        let d = try XCTUnwrap(av_pix_fmt_desc_get(format))
        let bytes = (Int(d.pointee.comp.0.depth) + 7) / 8
        withUnsafeMutablePointer(to: &f.pointee.data) { dataPointer in
            dataPointer.withMemoryRebound(to: UnsafeMutablePointer<UInt8>?.self, capacity: 8) { planes in
                withUnsafePointer(to: &f.pointee.linesize) { linePointer in
                    linePointer.withMemoryRebound(to: Int32.self, capacity: 8) { lines in
                        for i in 0..<Int(d.pointee.nb_components) {
                            guard let p = planes[i] else { continue }
                            let chroma = i == 1 || i == 2 ? true : false
                            let w = chroma ? (width + (1 << Int(d.pointee.log2_chroma_w)) - 1) >> Int(d.pointee.log2_chroma_w) : width
                            let h = chroma ? (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h) : height
                            let isRGB = Int64(d.pointee.flags) & Int64(AV_PIX_FMT_FLAG_RGB) != 0
                            let (pw, ph) = isRGB ? (width, height) : (w, h)
                            for y in 0..<ph {
                                for x in 0..<pw {
                                    let v = values[min(i, values.count - 1)]
                                    if bytes == 1 { p[y * Int(lines[i]) + x] = UInt8(v) }
                                    else { p[y * Int(lines[i]) + x * 2] = UInt8(v & 0xff); p[y * Int(lines[i]) + x * 2 + 1] = UInt8(v >> 8) }
                                }
                            }
                        }
                    }
                }
            }
        }
        return f
    }

    /// Plane samples of a converted buffer as numbers (16-bit words for the deep formats).
    private func samples(_ b: CVPixelBuffer, plane: Int, x: Int, y: Int, component: Int = 0) -> Int {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(b, plane)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        let deep = CVPixelBufferGetPixelFormatType(b) >> 24 == UInt32(UInt8(ascii: "x")) || CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let comps = plane == 0 ? 1 : 2
        if deep {
            let i = y * stride + (x * comps + component) * 2
            return Int(base[i]) | Int(base[i + 1]) << 8
        }
        return Int(base[y * stride + x * comps + component])
    }

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) throws -> (CVPixelBuffer, SoftwarePictureConverter.Report) {
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        let c = SoftwarePictureConverter()
        let out = try XCTUnwrap(c.convert(f, fromHardwareDecoder: false))
        return (out, c.report)
    }

    // MARK: Chroma, bit depth and range survive

    func testFourFourFourTenBitKeepsFullChromaAndTheSampleValues() throws {
        let (b, report) = try convert(try frame(AV_PIX_FMT_YUV444P10LE, values: [500, 300, 700]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(b, 1), CVPixelBufferGetWidth(b), "chroma is kept at full size (4:4:4), not halved")
        XCTAssertEqual(CVPixelBufferGetHeightOfPlane(b, 1), CVPixelBufferGetHeight(b))
        // 10 bits sit in the top of 16.
        XCTAssertEqual(samples(b, plane: 0, x: 5, y: 7) >> 6, 500, accuracy: 1)
        XCTAssertEqual(samples(b, plane: 1, x: 5, y: 7, component: 0) >> 6, 300, accuracy: 1)
        XCTAssertEqual(samples(b, plane: 1, x: 5, y: 7, component: 1) >> 6, 700, accuracy: 1)
        XCTAssertTrue(report.line.contains("yuv444p10le") && report.line.contains("P410"), report.line)
        XCTAssertTrue(report.why.contains("4:4:4 kept"), report.why)
    }

    func testFourTwoTwoTenBitIsP210() throws {
        let (b, _) = try convert(try frame(AV_PIX_FMT_YUV422P10LE, values: [64, 512, 512]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(b, 1), CVPixelBufferGetWidth(b) / 2)
        XCTAssertEqual(CVPixelBufferGetHeightOfPlane(b, 1), CVPixelBufferGetHeight(b), "4:2:2 keeps every row of chroma")
        XCTAssertEqual(samples(b, plane: 0, x: 0, y: 0) >> 6, 64, accuracy: 1)
    }

    func testEightBitFourFourFourAndFourTwoTwoStayWhole() throws {
        let (a, _) = try convert(try frame(AV_PIX_FMT_YUV444P, values: [100, 90, 200]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(a), kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(a, 1), CVPixelBufferGetWidth(a))
        XCTAssertEqual(samples(a, plane: 0, x: 3, y: 3), 100, accuracy: 1)
        XCTAssertEqual(samples(a, plane: 1, x: 3, y: 3, component: 1), 200, accuracy: 1)
        let (b, _) = try convert(try frame(AV_PIX_FMT_YUV422P, values: [100, 90, 200]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
    }

    /// 12 and 16 bit keep every bit in a 16-bit picture (lane G2; they were cut to 10 bit before), and transparency is not shown.
    func testTwelveBitWithTransparencyKeepsItsBitsWithoutTheAlpha() throws {
        let (b, report) = try convert(try frame(AV_PIX_FMT_YUVA444P12LE, values: [2000, 2048, 2048, 4095]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange)
        XCTAssertEqual(G2Picture.codes(b, plane: 0, bits: 16)[9][9], 2000 << 4, "every bit of the 12-bit code")
        XCTAssertTrue(report.why.contains("all 12 bits kept"), report.why)
        XCTAssertTrue(report.why.contains("transparency not shown"), report.why)
        let (c, _) = try convert(try frame(AV_PIX_FMT_YUV444P16LE, values: [32000, 32768, 32768]))
        XCTAssertEqual(G2Picture.codes(c, plane: 0, bits: 16)[0][0], 32000, "the 16-bit code unchanged")
    }

    /// The old "yuvj" formats are full range by name. The range must not be changed on the way: white stays 255, black 0, and the buffer says full range.
    func testFullRangeStaysFullRange() throws {
        for (format, expect) in [(AV_PIX_FMT_YUVJ420P, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), (AV_PIX_FMT_YUVJ444P, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange),
                                 (AV_PIX_FMT_YUVJ422P, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange)] {
            let (b, _) = try convert(try frame(format, values: [255, 128, 128], range: AVCOL_RANGE_JPEG))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), expect)
            XCTAssertEqual(samples(b, plane: 0, x: 4, y: 4), 255, accuracy: 0, "\(format): white stays 255, not 235")
        }
        let (black, _) = try convert(try frame(AV_PIX_FMT_YUVJ420P, values: [0, 128, 128], range: AVCOL_RANGE_JPEG))
        XCTAssertEqual(samples(black, plane: 0, x: 0, y: 0), 0, accuracy: 0, "black stays 0, not 16")
        // A modern decoder says full range on an ordinary format.
        let (c, _) = try convert(try frame(AV_PIX_FMT_YUV444P10LE, values: [1023, 512, 512], range: AVCOL_RANGE_JPEG))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(c), kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        XCTAssertEqual(samples(c, plane: 0, x: 0, y: 0) >> 6, 1023, accuracy: 0)
    }

    func testLimitedRangeStaysLimitedRange() throws {
        let (b, _) = try convert(try frame(AV_PIX_FMT_YUV420P, values: [235, 128, 128]))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(samples(b, plane: 0, x: 4, y: 4), 235, accuracy: 0)
    }

    // MARK: RGB

    /// Planar RGB red becomes Y'CbCr with the BT.709 matrix and the buffer says BT.709 (a picture without a matrix would be read by size, which may differ).
    func testRGBSourceGetsAStatedMatrix() throws {
        // gbrp plane order: G, B, R.
        let (b, report) = try convert(try frame(AV_PIX_FMT_GBRP, width: 1280, height: 720, values: [0, 0, 255], range: AVCOL_RANGE_JPEG, space: AVCOL_SPC_RGB))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(b), kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(samples(b, plane: 0, x: 3, y: 3), 63, accuracy: 2, "BT.709 limited: Y of pure red is 16 + 219 * 0.2126")
        XCTAssertEqual(samples(b, plane: 1, x: 3, y: 3, component: 0), 102, accuracy: 2)
        XCTAssertEqual(samples(b, plane: 1, x: 3, y: 3, component: 1), 240, accuracy: 2)
        XCTAssertEqual(CVBufferCopyAttachment(b, kCVImageBufferYCbCrMatrixKey, nil) as? String, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
        XCTAssertTrue(report.why.contains("BT.709"), report.why)
        let (sd, _) = try convert(try frame(AV_PIX_FMT_GBRP, width: 640, height: 480, values: [0, 0, 255], range: AVCOL_RANGE_JPEG, space: AVCOL_SPC_RGB))
        XCTAssertEqual(samples(sd, plane: 0, x: 3, y: 3), 82, accuracy: 2, "BT.601 limited: 16 + 219 * 0.299")
        XCTAssertEqual(CVBufferCopyAttachment(sd, kCVImageBufferYCbCrMatrixKey, nil) as? String, kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    }

    // MARK: What Core Image makes of the buffer (the matrix and range the display chain would use)

    private func renderedRGB(_ b: CVPixelBuffer) throws -> (r: Int, g: Int, bl: Int) {
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        let image = CIImage(cvPixelBuffer: b, options: [.colorSpace: NSNull()])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 3, y: 3, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    func testFourFourFourTenBitDrawsTheRightColorsThroughCoreImage() throws {
        // BT.709 limited 10-bit: Y' 500, Cb 300, Cr 700. R' = Y' + 1.5748 Cr', B' = Y' + 1.8556 Cb', G' = (Y' - 0.2126 R' - 0.0722 B') / 0.7152.
        let y = (500.0 - 64) / 876, cb = (300.0 - 512) / 896, cr = (700.0 - 512) / 896
        let r = y + 1.5748 * cr, bl = y + 1.8556 * cb, g = (y - 0.2126 * r - 0.0722 * bl) / 0.7152
        func code(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        let f = try frame(AV_PIX_FMT_YUV444P10LE, values: [500, 300, 700])
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        let c = SoftwarePictureConverter()
        let out = try XCTUnwrap(c.convert(f, fromHardwareDecoder: false))
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let seen = try renderedRGB(out)
        XCTAssertEqual(seen.r, code(r), accuracy: 3); XCTAssertEqual(seen.g, code(g), accuracy: 3); XCTAssertEqual(seen.bl, code(bl), accuracy: 3)
    }

    func testFullRangeDrawsWhiteAsWhite() throws {
        let f = try frame(AV_PIX_FMT_YUVJ444P, values: [255, 128, 128], range: AVCOL_RANGE_JPEG)
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        let out = try XCTUnwrap(SoftwarePictureConverter().convert(f, fromHardwareDecoder: false))
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let seen = try renderedRGB(out)
        XCTAssertGreaterThanOrEqual(seen.r, 252); XCTAssertGreaterThanOrEqual(seen.g, 252); XCTAssertGreaterThanOrEqual(seen.bl, 252)
    }

    /// The reproduction of the old bug: the software path used to call swscale with nothing pinned. A full-range ("yuvj") picture then came out
    /// squeezed to the limited range (255 became 235) while the buffer was labeled full range, so every full-range software picture (Motion JPEG,
    /// many webcam and phone files) was shown flat. This test documents that library behavior; `testFullRangeStaysFullRange` guards the fix.
    func testPlainSwscaleSqueezesFullRangeWhichIsWhatTheOldPathDid() throws {
        let f = try frame(AV_PIX_FMT_YUVJ420P, values: [255, 128, 128], range: AVCOL_RANGE_JPEG)
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        let sws = try XCTUnwrap(sws_getContext(64, 48, AV_PIX_FMT_YUVJ420P, 64, 48, AV_PIX_FMT_NV12, Int32(SWS_BILINEAR.rawValue), nil, nil, nil))
        defer { sws_freeContext(sws) }
        var luma = [UInt8](repeating: 0, count: 64 * 48), chroma = [UInt8](repeating: 0, count: 64 * 24)
        let srcData: [UnsafePointer<UInt8>?] = [UnsafePointer(f.pointee.data.0), UnsafePointer(f.pointee.data.1), UnsafePointer(f.pointee.data.2), nil]
        let srcLines: [Int32] = [f.pointee.linesize.0, f.pointee.linesize.1, f.pointee.linesize.2, 0]
        luma.withUnsafeMutableBufferPointer { l in chroma.withUnsafeMutableBufferPointer { c in
            var dst: [UnsafeMutablePointer<UInt8>?] = [l.baseAddress, c.baseAddress, nil, nil]
            var dstLines: [Int32] = [64, 64, 0, 0]
            _ = sws_scale(sws, srcData, srcLines, 0, 48, &dst, &dstLines)
        } }
        XCTAssertEqual(Int(luma[100]), 235, "the old path: full-range white squeezed to 235 and then labeled full range")
    }
}

/// Lane Z, item 2: big pictures are converted in bands on several cores; the bands must give exactly the bytes one whole-picture conversion gives.
final class SoftwareConversionBandsTests: XCTestCase {
    func testBandsAreExactlyTheWholePictureConversion() throws {
        for (format, target) in [(AV_PIX_FMT_YUV444P10LE, AV_PIX_FMT_P410LE), (AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_P210LE), (AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_P010LE),
                                 (AV_PIX_FMT_YUV444P, AV_PIX_FMT_NV24), (AV_PIX_FMT_YUV420P, AV_PIX_FMT_NV12)] {
            let width = 2050, height = 1154                                  // odd band sizes, chroma rows that do not divide evenly
            XCTAssertGreaterThan(SoftwarePictureConverter.bands(height: height, width: width).count, 1, "this size must use bands")
            let f = try XCTUnwrap(av_frame_alloc())
            var owned: UnsafeMutablePointer<AVFrame>? = f
            defer { av_frame_free(&owned) }
            f.pointee.format = format.rawValue; f.pointee.width = Int32(width); f.pointee.height = Int32(height)
            f.pointee.color_range = AVCOL_RANGE_MPEG; f.pointee.colorspace = AVCOL_SPC_BT709
            XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
            let d = try XCTUnwrap(av_pix_fmt_desc_get(format))
            let deep = d.pointee.comp.0.depth > 8
            var seed: UInt64 = 99
            withUnsafeMutablePointer(to: &f.pointee.data) { dp in dp.withMemoryRebound(to: UnsafeMutablePointer<UInt8>?.self, capacity: 8) { planes in
                withUnsafePointer(to: &f.pointee.linesize) { lp in lp.withMemoryRebound(to: Int32.self, capacity: 8) { lines in
                    for i in 0..<3 {
                        guard let p = planes[i] else { continue }
                        let rows = i == 0 ? height : (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h)
                        for n in 0..<(Int(lines[i]) * rows) {
                            seed = seed &* 6364136223846793005 &+ 1442695040888963407
                            var v = UInt8(truncatingIfNeeded: seed >> 33)
                            if deep, n % 2 == 1 { v &= 0x03 }              // keep 10-bit samples legal
                            p[n] = v
                        }
                    }
                } }
            } }
            let c = SoftwarePictureConverter()
            let banded = try XCTUnwrap(c.convert(f, fromHardwareDecoder: false))
            // The reference: one context, one call, same flags and range handling.
            let flags = Int32(SWS_BILINEAR.rawValue | SWS_ACCURATE_RND.rawValue | SWS_FULL_CHR_H_INT.rawValue | SWS_FULL_CHR_H_INP.rawValue)
            let sws = try XCTUnwrap(sws_getContext(Int32(width), Int32(height), format, Int32(width), Int32(height), target, flags, nil, nil, nil))
            defer { sws_freeContext(sws) }
            let table = sws_getCoefficients(1)
            sws_setColorspaceDetails(sws, table, 0, table, 0, 0, 1 << 16, 1 << 16)
            let bytes = deep ? 2 : 1
            let chromaHeight = SoftwarePictureConverter.target(for: SoftwarePictureConverter.shape(of: format)).chroma == "4:2:0" ? height / 2 : height
            var y = [UInt8](repeating: 0, count: width * bytes * height), uv = [UInt8](repeating: 0, count: width * bytes * 2 * chromaHeight)
            let src: [UnsafePointer<UInt8>?] = [UnsafePointer(f.pointee.data.0), UnsafePointer(f.pointee.data.1), UnsafePointer(f.pointee.data.2), nil]
            let srcLines: [Int32] = [f.pointee.linesize.0, f.pointee.linesize.1, f.pointee.linesize.2, 0]
            y.withUnsafeMutableBufferPointer { yp in uv.withUnsafeMutableBufferPointer { uvp in
                var dst: [UnsafeMutablePointer<UInt8>?] = [yp.baseAddress, uvp.baseAddress, nil, nil]
                var dl: [Int32] = [Int32(width * bytes), Int32(width * bytes * 2 / (SoftwarePictureConverter.target(for: SoftwarePictureConverter.shape(of: format)).chroma == "4:4:4" ? 1 : 2)), 0, 0]
                _ = sws_scale(sws, src, srcLines, 0, Int32(height), &dst, &dl)
            } }
            CVPixelBufferLockBaseAddress(banded, .readOnly); defer { CVPixelBufferUnlockBaseAddress(banded, .readOnly) }
            let b0 = CVPixelBufferGetBaseAddressOfPlane(banded, 0)!.assumingMemoryBound(to: UInt8.self)
            let s0 = CVPixelBufferGetBytesPerRowOfPlane(banded, 0)
            var differences = 0
            for row in 0..<height { for x in 0..<(width * bytes) where b0[row * s0 + x] != y[row * width * bytes + x] { differences += 1 } }
            XCTAssertEqual(differences, 0, "\(format): luma bytes that differ between bands and the whole picture")
            let b1 = CVPixelBufferGetBaseAddressOfPlane(banded, 1)!.assumingMemoryBound(to: UInt8.self)
            let s1 = CVPixelBufferGetBytesPerRowOfPlane(banded, 1)
            let rowBytes = CVPixelBufferGetWidthOfPlane(banded, 1) * 2 * bytes
            var chromaDifferences = 0
            for row in 0..<CVPixelBufferGetHeightOfPlane(banded, 1) { for x in 0..<rowBytes where b1[row * s1 + x] != uv[row * rowBytes + x] { chromaDifferences += 1 } }
            XCTAssertEqual(chromaDifferences, 0, "\(format): chroma bytes that differ between bands and the whole picture")
        }
    }
}

/// Lane Z, item 2: what the conversion costs. Prints the numbers (kept in the round folder); the caps only catch something pathological.
final class SoftwareConversionCostTests: XCTestCase {
    private func cost(_ format: AVPixelFormat, width: Int, height: Int, frames: Int = 40) throws -> (msPerPicture: Double, cpuPercentAt30: Double, name: String) {
        let f = try XCTUnwrap(av_frame_alloc())
        var owned: UnsafeMutablePointer<AVFrame>? = f
        defer { av_frame_free(&owned) }
        f.pointee.format = format.rawValue; f.pointee.width = Int32(width); f.pointee.height = Int32(height)
        f.pointee.color_range = AVCOL_RANGE_MPEG; f.pointee.colorspace = AVCOL_SPC_BT709
        XCTAssertGreaterThanOrEqual(av_frame_get_buffer(f, 0), 0)
        // Noise, so nothing is a trivial fast path.
        var seed: UInt64 = 7
        withUnsafeMutablePointer(to: &f.pointee.data) { dp in dp.withMemoryRebound(to: UnsafeMutablePointer<UInt8>?.self, capacity: 8) { planes in
            withUnsafePointer(to: &f.pointee.linesize) { lp in lp.withMemoryRebound(to: Int32.self, capacity: 8) { lines in
                let d = av_pix_fmt_desc_get(format)!
                for i in 0..<3 { if let p = planes[i] {
                    let rows = i == 0 || Int64(d.pointee.flags) & Int64(AV_PIX_FMT_FLAG_RGB) != 0 ? height : (height + (1 << Int(d.pointee.log2_chroma_h)) - 1) >> Int(d.pointee.log2_chroma_h)
                    for n in 0..<(Int(lines[i]) * rows) { seed = seed &* 6364136223846793005 &+ 1442695040888963407; p[n] = UInt8(truncatingIfNeeded: seed >> 33) & 0x7f | 0x20 } } }
            } }
        } }
        let c = SoftwarePictureConverter()
        _ = c.convert(f, fromHardwareDecoder: false)       // warm up (context, pool)
        var usage0 = rusage(); getrusage(RUSAGE_SELF, &usage0)
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<frames { _ = try XCTUnwrap(c.convert(f, fromHardwareDecoder: false)) }
        let wall = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        var usage1 = rusage(); getrusage(RUSAGE_SELF, &usage1)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        let cpu = (s(usage1.ru_utime) + s(usage1.ru_stime)) - (s(usage0.ru_utime) + s(usage0.ru_stime))
        let ms = wall / Double(frames) * 1000
        print(String(format: "SWCOST %@ %dx%d: %.2f ms a picture (wall) · %.2f ms CPU a picture · at 30 pictures a second %.1f%% of one core", FFmpeg.pixelFormatName(format) ?? "?", width, height, ms, cpu / Double(frames) * 1000, cpu / Double(frames) * 30 * 100))
        return (ms, cpu / Double(frames) * 30 * 100, c.report.line)
    }

    func testTheCostOfTheConversionAt1080pAnd4K() throws {
        for (w, h) in [(1920, 1080), (3840, 2160)] {
            for format in [AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_YUV444P, AV_PIX_FMT_YUV444P10LE, AV_PIX_FMT_YUV444P12LE, AV_PIX_FMT_GBRP] {
                let r = try cost(format, width: w, height: h, frames: w > 2000 ? 15 : 40)
                XCTAssertLessThan(r.msPerPicture, w > 2000 ? 250 : 80, "\(r.name) \(w)x\(h)")
            }
        }
    }
}
