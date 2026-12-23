import CoreMedia
import CoreVideo
import XCTest
@testable import Reel

/// Test pictures: IOSurface-backed two-plane buffers filled from code-value functions.
enum PictureFixture {
    static func buffer(width: Int, height: Int, format: OSType, transfer: CFString? = nil,
                       luma: (Int, Int) -> Double, chroma: (Int, Int) -> (Double, Double)) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey as String: true]
        precondition(CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &out) == kCVReturnSuccess)
        let buffer = out!
        let f = PictureFormat(pixelFormat: format)!
        CVPixelBufferLockBaseAddress(buffer, [])
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for y in 0..<height {
            for x in 0..<width {
                let code = min(max(luma(x, y).rounded(), 0), f.maxCode)
                if f.bitDepth == 8 { yBase.advanced(by: y * yStride + x).storeBytes(of: UInt8(code), as: UInt8.self) }
                else { yBase.advanced(by: y * yStride + x * 2).storeBytes(of: UInt16(code) << 6, as: UInt16.self) }
            }
        }
        let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for y in 0..<(height / 2) {
            for x in 0..<(width / 2) {
                let (cb, cr) = chroma(x, y)
                let b = min(max(cb.rounded(), 0), f.maxCode), r = min(max(cr.rounded(), 0), f.maxCode)
                if f.bitDepth == 8 {
                    cBase.advanced(by: y * cStride + x * 2).storeBytes(of: UInt8(b), as: UInt8.self)
                    cBase.advanced(by: y * cStride + x * 2 + 1).storeBytes(of: UInt8(r), as: UInt8.self)
                } else {
                    cBase.advanced(by: y * cStride + x * 4).storeBytes(of: UInt16(b) << 6, as: UInt16.self)
                    cBase.advanced(by: y * cStride + x * 4 + 2).storeBytes(of: UInt16(r) << 6, as: UInt16.self)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        if let transfer { CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate) }
        return buffer
    }

    static func lumaCodes(_ buffer: CVPixelBuffer) -> [Double] {
        let f = PictureFormat(pixelFormat: CVPixelBufferGetPixelFormatType(buffer))!
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var out: [Double] = []
        for y in 0..<h { for x in 0..<w {
            out.append(f.bitDepth == 8 ? Double(base.advanced(by: y * stride + x).load(as: UInt8.self)) : Double(base.advanced(by: y * stride + x * 2).load(as: UInt16.self) >> 6))
        } }
        return out
    }

    static func chromaCodes(_ buffer: CVPixelBuffer) -> [(Double, Double)] {
        let f = PictureFormat(pixelFormat: CVPixelBufferGetPixelFormatType(buffer))!
        let w = CVPixelBufferGetWidthOfPlane(buffer, 1), h = CVPixelBufferGetHeightOfPlane(buffer, 1)
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        var out: [(Double, Double)] = []
        for y in 0..<h { for x in 0..<w {
            if f.bitDepth == 8 { out.append((Double(base.advanced(by: y * stride + x * 2).load(as: UInt8.self)), Double(base.advanced(by: y * stride + x * 2 + 1).load(as: UInt8.self)))) }
            else { out.append((Double(base.advanced(by: y * stride + x * 4).load(as: UInt16.self) >> 6), Double(base.advanced(by: y * stride + x * 4 + 2).load(as: UInt16.self) >> 6))) }
        } }
        return out
    }

    /// Eight vertical bars (white, yellow, cyan, green, magenta, red, blue, black) in the legal range of `format`, BT.709 or BT.2020 matrix.
    static func colorBars(width: Int = 256, height: Int = 64, format: OSType, matrix: (kr: Double, kb: Double) = (0.2126, 0.0722), transfer: CFString? = nil) -> CVPixelBuffer {
        let f = PictureFormat(pixelFormat: format)!
        let bars: [(Double, Double, Double)] = [(1, 1, 1), (1, 1, 0), (0, 1, 1), (0, 1, 0), (1, 0, 1), (1, 0, 0), (0, 0, 1), (0, 0, 0)].map { ($0.0 * 0.75, $0.1 * 0.75, $0.2 * 0.75) }
        func codes(_ i: Int) -> (Double, Double, Double) {
            let (r, g, b) = bars[i]
            let kg = 1 - matrix.kr - matrix.kb
            let y = matrix.kr * r + kg * g + matrix.kb * b
            let u = (b - y) / (2 * (1 - matrix.kb)), v = (r - y) / (2 * (1 - matrix.kr))
            return (f.lumaBlack + y * f.lumaRange, f.chromaMid + u * f.chromaRange, f.chromaMid + v * f.chromaRange)
        }
        return buffer(width: width, height: height, format: format, transfer: transfer,
                      luma: { x, _ in codes(x * 8 / width).0 }, chroma: { x, _ in (codes(x * 2 * 8 / width).1, codes(x * 2 * 8 / width).2) })
    }
}

final class PictureMathTests: XCTestCase {
    static let formats: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]

    func testNeutralSlidersLeaveEveryCodeValueAloneOn8And10BitRamps() {
        let neutral = PictureAdjustments()
        for pf in Self.formats {
            let f = PictureFormat(pixelFormat: pf)!
            for transfer in [PictureTransfer.sdr, .pq, .hlg] {
                for code in stride(from: 0.0, through: f.maxCode, by: 1) {
                    let y = PictureMath.luma(code, neutral, format: f, transfer: transfer)
                    // Codes outside the legal range of a video-range file come back clamped into it: that is the only change allowed.
                    let expected = min(max(code, f.lumaBlack), f.lumaBlack + f.lumaRange)
                    XCTAssertEqual(y, expected, accuracy: 1, "\(f.label) \(transfer) code \(code)")
                    let (cb, cr) = PictureMath.chroma(code, f.maxCode - code, neutral, format: f)
                    XCTAssertEqual(cb, code, accuracy: 1); XCTAssertEqual(cr, f.maxCode - code, accuracy: 1)
                }
            }
        }
    }

    func testContrastBrightnessAndGammaNeverReverseTheOrderOfTones() {
        for pf in Self.formats {
            let f = PictureFormat(pixelFormat: pf)!
            for transfer in [PictureTransfer.sdr, .pq] {
                for a in [PictureAdjustments.with { $0.contrast = 0.4 }, .with { $0.contrast = 2 }, .with { $0.gamma = 0.6 }, .with { $0.gamma = 2.4 },
                          .with { $0.brightness = 0.7 }, .with { $0.brightness = -0.9 }, .with { $0.contrast = 1.7; $0.gamma = 0.8; $0.brightness = 0.2 }] {
                    var last = -1.0
                    for code in stride(from: f.lumaBlack, through: f.lumaBlack + f.lumaRange, by: 1) {
                        let y = PictureMath.luma(code, a, format: f, transfer: transfer)
                        XCTAssertGreaterThanOrEqual(y, last, "\(f.label) \(a.summary) code \(code)")
                        last = y
                    }
                }
            }
        }
    }

    func testBlackAndWhiteStayUnderGammaAndTheDirectionsAreRight() {
        let f = PictureFormat(pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)!
        let g = PictureAdjustments.with { $0.gamma = 1.8 }
        XCTAssertEqual(PictureMath.luma(f.lumaBlack, g, format: f, transfer: .sdr), f.lumaBlack)
        XCTAssertEqual(PictureMath.luma(f.lumaBlack + f.lumaRange, g, format: f, transfer: .sdr), f.lumaBlack + f.lumaRange)
        let mid = f.lumaBlack + f.lumaRange * 0.5
        XCTAssertGreaterThan(PictureMath.luma(mid, g, format: f, transfer: .sdr), mid, "gamma above 1 lifts the middle")
        XCTAssertGreaterThan(PictureMath.luma(mid, .with { $0.brightness = 0.3 }, format: f, transfer: .sdr), mid)
        XCTAssertGreaterThan(PictureMath.luma(mid + 80, .with { $0.contrast = 1.5 }, format: f, transfer: .sdr), mid + 80, "contrast above 1 spreads away from the middle")
        XCTAssertLessThan(PictureMath.luma(mid - 80, .with { $0.contrast = 1.5 }, format: f, transfer: .sdr), mid - 80)
        // PQ pivots at the reference white code, so a code just under it gets darker with more contrast where SDR would brighten it.
        let pqPivot = f.lumaBlack + f.lumaRange * PictureTransfer.pq.pivot
        XCTAssertEqual(PictureMath.luma(pqPivot, .with { $0.contrast = 1.8 }, format: f, transfer: .pq), pqPivot, accuracy: 1)
    }

    /// Hue turns the colors and leaves every brightness exactly alone; the turn is a rotation (the chroma vector keeps its length).
    func testHueKeepsBrightnessAndTheLengthOfTheColor() {
        let f = PictureFormat(pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)!
        for degrees in stride(from: -180.0, through: 180, by: 30) {
            let a = PictureAdjustments.with { $0.hue = degrees }
            let (cb, cr) = PictureMath.chroma(f.chromaMid + 150, f.chromaMid - 90, a, format: f)
            let before = hypot(150.0, 90.0), after = hypot(cb - f.chromaMid, cr - f.chromaMid)
            XCTAssertEqual(after, before, accuracy: 1.6, "hue \(degrees)")
        }
        // Luma is not part of the chroma call at all, and the luma call ignores hue and saturation.
        let a = PictureAdjustments.with { $0.hue = 77; $0.saturation = 0.3 }
        for code in stride(from: f.lumaBlack, through: f.lumaBlack + f.lumaRange, by: 7) { XCTAssertEqual(PictureMath.luma(code, a, format: f, transfer: .sdr), code, accuracy: 1) }
    }

    /// Saturation 0 gives gray whose brightness is the weighted sum of red, green and blue of the file's own matrix.
    func testSaturationZeroIsGrayWithTheMatrixOwnLumaWeights() {
        let standards: [(String, Double, Double)] = [("BT.709", 0.2126, 0.0722), ("BT.2020", 0.2627, 0.0593)]
        let f = PictureFormat(pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)!
        for (name, kr, kb) in standards {
            let kg = 1 - kr - kb
            for (r, g, b) in [(1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0), (0.8, 0.5, 0.2)] {
                let y = kr * r + kg * g + kb * b
                let cb = f.chromaMid + (b - y) / (2 * (1 - kb)) * f.chromaRange, cr = f.chromaMid + (r - y) / (2 * (1 - kr)) * f.chromaRange
                let gray = PictureMath.chroma(cb, cr, .with { $0.saturation = 0 }, format: f)
                XCTAssertEqual(gray.cb, f.chromaMid, accuracy: 1); XCTAssertEqual(gray.cr, f.chromaMid, accuracy: 1)
                // Back to R'G'B' with the same matrix: all three equal the brightness the weights give.
                let u = (gray.cb - f.chromaMid) / f.chromaRange, v = (gray.cr - f.chromaMid) / f.chromaRange
                let rr = y + 2 * (1 - kr) * v, bb = y + 2 * (1 - kb) * u, gg = (y - kr * rr - kb * bb) / kg
                XCTAssertEqual(rr, y, accuracy: 0.003, "\(name)"); XCTAssertEqual(gg, y, accuracy: 0.003, "\(name)"); XCTAssertEqual(bb, y, accuracy: 0.003, "\(name)")
            }
        }
    }

    func testStoredValuesOutOfRangeFallBackToSafeOnes() throws {
        let json = #"{"brightness": 9, "contrast": -4, "saturation": "x", "hue": 1000, "gamma": 0, "sharpen": 7}"#
        let a = try JSONDecoder().decode(PictureAdjustments.self, from: Data(json.utf8))
        XCTAssertEqual(a.brightness, 1); XCTAssertEqual(a.contrast, 0); XCTAssertEqual(a.saturation, 1); XCTAssertEqual(a.hue, 180); XCTAssertEqual(a.gamma, 0.5); XCTAssertEqual(a.sharpen, 1)
        XCTAssertTrue(PictureAdjustments().isNeutral)
        XCTAssertNil(VideoLook().activePicture)
        var look = VideoLook(); look.picture.contrast = 1.2
        XCTAssertNotNil(look.activePicture)
        look.pictureOn = false
        XCTAssertNil(look.activePicture, "the bypass switch keeps the values but shows the file as it is")
        XCTAssertEqual(look.picture.contrast, 1.2)
    }
}

extension PictureAdjustments {
    static func with(_ edit: (inout PictureAdjustments) -> Void) -> PictureAdjustments { var a = PictureAdjustments(); edit(&a); return a }
}

final class PictureProcessorTests: XCTestCase {
    private func requireGPU() throws { try reelSkipUnless(PictureProcessor.isAvailable, "no Metal device") }

    private func maxDifference(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }

    /// The kernel with every slider neutral and a filter-free pass (flags 0) hands every code value back: within one code on a ramp.
    func testTheGPUStageIsTheIdentityAtNeutralOnRamps() throws {
        try requireGPU()
        let processor = PictureProcessor()
        for pf in PictureMathTests.formats {
            let f = PictureFormat(pixelFormat: pf)!
            let buffer = PictureFixture.buffer(width: 512, height: 32, format: pf, luma: { x, _ in f.lumaBlack + Double(x) / 511 * f.lumaRange },
                                               chroma: { x, y in (f.chromaMid + Double(x % 64) - 32, f.chromaMid - Double(y)) })
            let out = try XCTUnwrap(processor.process(buffer, PictureAdjustments()))
            XCTAssertLessThanOrEqual(maxDifference(PictureFixture.lumaCodes(buffer), PictureFixture.lumaCodes(out)), 1, f.label)
            let c0 = PictureFixture.chromaCodes(buffer), c1 = PictureFixture.chromaCodes(out)
            XCTAssertLessThanOrEqual(zip(c0, c1).map { max(abs($0.0 - $1.0), abs($0.1 - $1.1)) }.max() ?? 0, 1, f.label)
        }
    }

    /// The kernel agrees with the reference arithmetic (PictureMath) on color bars: SDR 8-bit BT.709 and PQ 10-bit BT.2020.
    func testTheGPUStageMatchesTheReferenceMathOnColorBars() throws {
        try requireGPU()
        let processor = PictureProcessor()
        let a = PictureAdjustments.with { $0.brightness = 0.1; $0.contrast = 1.25; $0.gamma = 1.3; $0.saturation = 1.4; $0.hue = 25 }
        let cases: [(OSType, (Double, Double), CFString?, PictureTransfer)] = [
            (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (0.2126, 0.0722), kCVImageBufferTransferFunction_ITU_R_709_2, .sdr),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, (0.2627, 0.0593), kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .pq),
            (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, (0.2627, 0.0593), kCVImageBufferTransferFunction_ITU_R_2100_HLG, .hlg),
        ]
        for (pf, matrix, tf, transfer) in cases {
            let f = PictureFormat(pixelFormat: pf)!
            let input = PictureFixture.colorBars(format: pf, matrix: matrix, transfer: tf)
            let out = try XCTUnwrap(processor.process(input, a))
            let expectedY = PictureFixture.lumaCodes(input).map { PictureMath.luma($0, a, format: f, transfer: transfer) }
            XCTAssertLessThanOrEqual(maxDifference(expectedY, PictureFixture.lumaCodes(out)), 1.01, "luma \(f.label) \(transfer)")
            let expectedC = PictureFixture.chromaCodes(input).map { PictureMath.chroma($0.0, $0.1, a, format: f) }
            let got = PictureFixture.chromaCodes(out)
            XCTAssertLessThanOrEqual(zip(expectedC, got).map { max(abs($0.cb - $1.0), abs($0.cr - $1.1)) }.max() ?? 0, 1.01, "chroma \(f.label) \(transfer)")
        }
    }

    func testHueAndSaturationOnTheGPULeaveEveryLumaCodeAlone() throws {
        try requireGPU()
        let input = PictureFixture.colorBars(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let out = try XCTUnwrap(PictureProcessor().process(input, .with { $0.hue = 100; $0.saturation = 0.2 }))
        XCTAssertEqual(PictureFixture.lumaCodes(input), PictureFixture.lumaCodes(out))
        let gray = try XCTUnwrap(PictureProcessor().process(input, .with { $0.saturation = 0 }))
        let f = PictureFormat(pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)!
        XCTAssertTrue(PictureFixture.chromaCodes(gray).allSatisfy { abs($0.0 - f.chromaMid) <= 1 && abs($0.1 - f.chromaMid) <= 1 })
    }

    func testTheColorTagsAndHDRAttachmentsTravelWithThePicture() throws {
        try requireGPU()
        let input = PictureFixture.colorBars(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
        CVBufferSetAttachment(input, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(input, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        let mastering = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24])
        CVBufferSetAttachment(input, kCVImageBufferMasteringDisplayColorVolumeKey, mastering as CFData, .shouldPropagate)
        CVBufferSetAttachment(input, kCVImageBufferContentLightLevelInfoKey, Data([0x03, 0xE8, 0x01, 0x90]) as CFData, .shouldPropagate)
        let out = try XCTUnwrap(PictureProcessor().process(input, .with { $0.contrast = 1.3 }))
        for key in [kCVImageBufferTransferFunctionKey, kCVImageBufferColorPrimariesKey, kCVImageBufferYCbCrMatrixKey, kCVImageBufferMasteringDisplayColorVolumeKey, kCVImageBufferContentLightLevelInfoKey] {
            XCTAssertEqual(CVBufferCopyAttachment(out, key, nil) as? NSObject, CVBufferCopyAttachment(input, key, nil) as? NSObject, "\(key)")
        }
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(out), CVPixelBufferGetPixelFormatType(input), "still 10-bit two-plane")
        XCTAssertNotNil(CVPixelBufferGetIOSurface(out), "still in GPU memory")
    }

    func testASampleBufferKeepsItsTimingAndAFrameItCannotProcessComesBackAsItWas() throws {
        try requireGPU()
        let processor = PictureProcessor()
        let image = PictureFixture.colorBars(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: CMTime(value: 7, timescale: 60), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: description!, sampleTiming: &timing, sampleBufferOut: &sample)
        let made = processor.process(try XCTUnwrap(sample), .with { $0.contrast = 1.2 })
        XCTAssertFalse(made === sample)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(made), CMTime(value: 7, timescale: 60))
        XCTAssertEqual(CMSampleBufferGetDuration(made), CMTime(value: 1, timescale: 60))
        // BGRA is not a picture this stage handles: the very same sample comes back and the report says why.
        var bgra: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary, &bgra)
        var d2: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: bgra!, formatDescriptionOut: &d2)
        var s2: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: bgra!, formatDescription: d2!, sampleTiming: &timing, sampleBufferOut: &s2)
        XCTAssertTrue(processor.process(try XCTUnwrap(s2), .with { $0.contrast = 1.2 }) === s2)
        XCTAssertTrue(processor.report.lastNote.contains("not supported"), processor.report.lastNote)
        XCTAssertEqual(processor.report.skippedFrames, 1)
    }

    // MARK: Filters

    func testSharpenRaisesTheContrastOfAnEdgeAndDenoiseCalmsNoiseAndDebandSmoothsSteps() throws {
        try requireGPU()
        let pf = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let f = PictureFormat(pixelFormat: pf)!
        let processor = PictureProcessor()
        let mid = f.lumaBlack + f.lumaRange * 0.5
        // A soft edge: sharpen makes the step steeper (more spread between the two sides next to it) and stays inside the allowed overshoot.
        let edge = PictureFixture.buffer(width: 128, height: 32, format: pf, luma: { x, _ in x < 64 ? mid - 100 : mid + 100 }, chroma: { _, _ in (f.chromaMid, f.chromaMid) })
        let sharp = PictureFixture.lumaCodes(try XCTUnwrap(processor.process(edge, .with { $0.sharpen = 0.8 })))
        let row = Array(sharp[(5 * 128)..<(6 * 128)])
        XCTAssertGreaterThan(row[63] - row[64] == 0 ? 0 : abs(row[64] - row[63]), 0)
        XCTAssertLessThan(row[63], mid - 100, "the dark side next to the edge gets darker")
        XCTAssertGreaterThan(row[64], mid + 100, "the light side next to the edge gets lighter")
        XCTAssertEqual(row[10], mid - 100, accuracy: 1, "flat areas stay as they are")
        // Noise on a flat gray: denoise lowers the spread.
        var seed: UInt64 = 12345
        func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double((seed >> 33) % 21) - 10 }
        let noisy = PictureFixture.buffer(width: 128, height: 64, format: pf, luma: { _, _ in mid + noise() }, chroma: { _, _ in (f.chromaMid, f.chromaMid) })
        func spread(_ v: [Double]) -> Double { let m = v.reduce(0, +) / Double(v.count); return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot() }
        let before = spread(PictureFixture.lumaCodes(noisy))
        let after = spread(PictureFixture.lumaCodes(try XCTUnwrap(processor.process(noisy, .with { $0.denoise = 0.8 }))))
        XCTAssertLessThan(after, before * 0.6, "noise spread \(before) -> \(after)")
        // Bands: a ramp made of steps four codes wide (10-bit made from 8-bit): deband leaves fewer distinct jumps.
        let banded = PictureFixture.buffer(width: 256, height: 32, format: pf, luma: { x, _ in f.lumaBlack + Double((x / 16) * 4) + 100 }, chroma: { _, _ in (f.chromaMid, f.chromaMid) })
        func jumps(_ v: [Double]) -> Int { let r = Array(v[(8 * 256)..<(9 * 256)]); return zip(r, r.dropFirst()).filter { abs($0 - $1) >= 3 }.count }
        let jumpsBefore = jumps(PictureFixture.lumaCodes(banded))
        let debanded = PictureFixture.lumaCodes(try XCTUnwrap(processor.process(banded, .with { $0.deband = 0.8 })))
        XCTAssertLessThan(jumps(debanded), jumpsBefore, "\(jumpsBefore) jumps before, \(jumps(debanded)) after")
        XCTAssertEqual(debanded.reduce(0, +) / Double(debanded.count), PictureFixture.lumaCodes(banded).reduce(0, +) / Double(debanded.count), accuracy: 3, "the overall brightness is kept")
    }
}
