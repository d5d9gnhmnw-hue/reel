import XCTest
@testable import Reel

final class HDRCaptureTests: XCTestCase {
    func testPQRoundTripAndKnownCodes() {
        // The fixture bands: 10-bit limited-range luma 573 / 723 / 855 are 203 / 1000 / 4000 nits.
        for (code, nits) in [(573.0, 203.0), (723.0, 1000.0), (855.0, 4000.0)] {
            let signal = HDRMath.limitedRange10(code)
            XCTAssertEqual(HDRMath.pqToNits(signal), nits, accuracy: nits * 0.02, "code \(code)")
            XCTAssertEqual(HDRMath.code10(fromLimited: HDRMath.nitsToPQ(nits)), code, accuracy: 1.0)
        }
        XCTAssertEqual(HDRMath.pqToNits(1), 10000, accuracy: 1)
        XCTAssertEqual(HDRMath.pqToNits(0), 0, accuracy: 0.001)
        let relative = HDRMath.expectedBandsRelative
        XCTAssertEqual(relative[0], 1.0, accuracy: 0.001)
        XCTAssertEqual(relative[1], 4.93, accuracy: 0.01)
        XCTAssertEqual(relative[2], 19.70, accuracy: 0.01)
    }

    func testBandSamplingReadsEachThird() {
        let width = 300, height = 90
        let value: (Int, Int) -> Double = { x, _ in x < 100 ? 1.0 : (x < 200 ? 4.9 : 19.7) }
        let centers = HDRMath.bandCenters(width: width, height: height)
        XCTAssertEqual(centers.map(\.x), [50, 150, 250])
        let means = centers.map { HDRMath.boxMean(centerX: $0.x, centerY: $0.y, radius: 6, width: width, height: height, value: value) }
        XCTAssertEqual(means[0], 1.0, accuracy: 1e-9)
        XCTAssertEqual(means[1], 4.9, accuracy: 1e-9)
        XCTAssertEqual(means[2], 19.7, accuracy: 1e-9)
        // A box at the corner is clamped to the image instead of crashing.
        XCTAssertEqual(HDRMath.boxMean(centerX: 0, centerY: 0, radius: 6, width: width, height: height, value: value), 1.0, accuracy: 1e-9)
    }

    func testSDRCurves() {
        XCTAssertEqual(HDRMath.extendedSRGBToLinear(1), 1, accuracy: 1e-9)
        XCTAssertEqual(HDRMath.extendedSRGBToLinear(-1), -1, accuracy: 1e-9)
        XCTAssertGreaterThan(HDRMath.extendedSRGBToLinear(1.5), 1.5)
        XCTAssertEqual(HDRMath.hlgToScene(1), 1, accuracy: 0.001)
        XCTAssertEqual(HDRMath.hlgToScene(0.5), 1.0 / 12, accuracy: 1e-9)
    }
}
