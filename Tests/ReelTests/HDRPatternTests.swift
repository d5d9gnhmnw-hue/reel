import CoreVideo
import XCTest
@testable import Reel

final class HDRPatternTests: XCTestCase {
    func testVerdictForTheThreeSituations() {
        XCTAssertEqual(HDRVerdict.choose(isHDRCapable: true, currentHeadroom: 4.0, secondsWithoutHeadroom: 0), .working(headroom: 4.0))
        XCTAssertTrue(HDRVerdict.working(headroom: 4).text.contains("highlights up to 4.0× white"))
        XCTAssertEqual(HDRVerdict.choose(isHDRCapable: true, currentHeadroom: 1.0, secondsWithoutHeadroom: 1), .checking)
        XCTAssertEqual(HDRVerdict.choose(isHDRCapable: true, currentHeadroom: 1.0, secondsWithoutHeadroom: 3.5), .notRaised)
        XCTAssertTrue(HDRVerdict.notRaised.text.hasPrefix("This display can do HDR but is not raising its brightness for Reel."))
        XCTAssertEqual(HDRVerdict.choose(isHDRCapable: false, currentHeadroom: 1.0, secondsWithoutHeadroom: 10), .displayIsSDR)
        XCTAssertTrue(HDRVerdict.displayIsSDR.text.hasPrefix("macOS reports this display as SDR."))
    }

    func testReportText() {
        var input = HDRReportInput(appVersion: "1.2.3", build: "45", osVersion: "Version 27.3", modelIdentifier: "Mac15,9",
                                   layerRequest: "high", eligibleForHDRPlayback: true, lowPowerMode: false, thermalState: "nominal")
        input.screens = [.init(name: "Studio Display XDR", width: 3008, height: 1692, scale: 2, refreshRate: 120,
                               potentialHeadroom: 16, currentHeadroom: 1, referenceHeadroom: 4, holdsPattern: true)]
        input.video = .init(fileName: "a.mkv", engine: "Extended", hdrFormat: "HDR10 (PQ)", dynamicRange: "full HDR")
        let text = HDRReport.text(input)
        for part in ["Reel: 1.2.3 (build 45)", "Mac: Mac15,9", "Studio Display XDR", "120 Hz", "potential 16.00×", "current 1.00×",
                     "reference 4.00×", "holds the test pattern window", "eligibleForHDRPlayback: yes", "Low Power Mode: off",
                     "Thermal state: nominal", "Playing: a.mkv", "HDR format: HDR10 (PQ)", "Dynamic range: full HDR"] {
            XCTAssertTrue(text.contains(part), part)
        }
        input.video = nil
        XCTAssertTrue(HDRReport.text(input).contains("Playing: nothing"))
    }

    func testPixelBufferCarriesPQTagsAndBandCodes() throws {
        let buffer = try XCTUnwrap(HDRPattern.makePixelBuffer())
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        XCTAssertEqual(tag(kCVImageBufferTransferFunctionKey), kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(tag(kCVImageBufferColorPrimariesKey), kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(tag(kCVImageBufferYCbCrMatrixKey), kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        for (i, code) in HDRPattern.bandCodes.enumerated() {
            XCTAssertEqual(HDRPattern.lumaCode(in: buffer, x: w * (2 * i + 1) / 8, y: h / 2), code, "band \(i)")
        }
        XCTAssertEqual(HDRPattern.bandCodes, [509, 573, 723, 855])
        XCTAssertNotNil(HDRPattern.makeSampleBuffer(from: buffer))
    }
}
