import CoreGraphics
import CoreVideo
import XCTest
@testable import Reel

/// The 360 and 3D view hands the picture's values to the system untouched, so the layer's color space has to name the picture's own primaries.
final class HuntC1ProjectionP3Tests: XCTestCase {
    private func buffer(primaries: CFString, transfer: CFString = kCVImageBufferTransferFunction_ITU_R_709_2) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made), kCVReturnSuccess)
        let b = try XCTUnwrap(made)
        CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return b
    }

    /// Where a full red of the layer's space lands in linear sRGB; this tells the primaries apart.
    private func red(_ space: CGColorSpace) throws -> [Double] {
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let color = try XCTUnwrap(CGColor(colorSpace: space, components: [1, 0, 0, 1]))
        let out = try XCTUnwrap(color.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components)
        return out.prefix(3).map(Double.init)
    }

    func testP3VideoKeepsItsPrimaries() throws {
        let format = try XCTUnwrap(ProjectionFrameFormat.describe(try buffer(primaries: kCVImageBufferColorPrimaries_P3_D65)))
        XCTAssertFalse(format.isHDR, "an SDR file is not turned into HDR")
        let r = try red(format.layerColorSpace)
        // Display P3 red in linear sRGB is (1.2249, -0.0421, -0.0196); BT.2020 red would be (1.66, -0.12, -0.02).
        for (got, want) in zip(r, [1.2249, -0.0421, -0.0196]) { XCTAssertEqual(got, want, accuracy: 0.02, "\(r)") }
    }

    func testBT2020AndBT709AreAsBefore() throws {
        let wide = try XCTUnwrap(ProjectionFrameFormat.describe(try buffer(primaries: kCVImageBufferColorPrimaries_ITU_R_2020)))
        XCTAssertEqual(wide.layerColorSpace.name as String?, CGColorSpace.itur_2020 as String)
        let plain = try XCTUnwrap(ProjectionFrameFormat.describe(try buffer(primaries: kCVImageBufferColorPrimaries_ITU_R_709_2)))
        XCTAssertEqual(plain.layerColorSpace.name as String?, CGColorSpace.itur_709 as String)
    }

    func testHDRWithP3PrimariesKeepsThemToo() throws {
        for (transfer, name) in [(kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, CGColorSpace.displayP3_PQ), (kCVImageBufferTransferFunction_ITU_R_2100_HLG, CGColorSpace.displayP3_HLG)] {
            let format = try XCTUnwrap(ProjectionFrameFormat.describe(try buffer(primaries: kCVImageBufferColorPrimaries_P3_D65, transfer: transfer)))
            XCTAssertTrue(format.isHDR)
            XCTAssertEqual(format.layerColorSpace.name as String?, name as String)
        }
    }
}
