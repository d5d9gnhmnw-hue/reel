import XCTest
@testable import Reel

/// Hunt X6, area 4: picture geometry at extremes. Every output size is even, inside the encoder's limits, and keeps the picture's shape.
final class BugHuntX6GeometryTests: XCTestCase {
    private let sides = [1, 2, 3, 5, 63, 64, 65, 641, 1919, 1920, 3840, 4095, 8191, 8192, 15360, 16384]
    private let turns = [-450, -90, 0, 90, 180, 270, 360, 450, 1_000_000_000_090]
    private func crops() -> [CGRect?] {
        var g = SystemRandomNumberGenerator()
        var list: [CGRect?] = [nil, CGRect(x: 0, y: 0, width: 1, height: 1), CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5), CGRect(x: 0, y: 0, width: 0.0001, height: 0.0001),
                               CGRect(x: 0.999, y: 0.999, width: 0.5, height: 0.5), CGRect(x: -3, y: -3, width: 9, height: 9), CGRect(x: Double.nan, y: 0, width: 1, height: 1),
                               CGRect(x: 0, y: 0, width: Double.infinity, height: 1), CGRect(x: 0.5, y: 0.5, width: -0.4, height: -0.4), CGRect(x: 1e300, y: 1e300, width: 1e300, height: 1e300),
                               CGRect(x: 0, y: 0, width: 0.0005, height: 1), CGRect(x: 0, y: 0, width: 1, height: 0.0005)]
        for _ in 0..<12 { list.append(CGRect(x: Double.random(in: -0.2...1.2, using: &g), y: Double.random(in: -0.2...1.2, using: &g), width: Double.random(in: -0.2...1.5, using: &g), height: Double.random(in: -0.2...1.5, using: &g))) }
        return list
    }

    func testEveryCombinationGivesEvenInRangeSizesThatKeepTheShape() {
        var count = 0
        for w in sides { for h in sides { for turn in turns { for flipH in [false, true] { for crop in crops() { for aspect in [1.0, 0.5, 1.5, 10, 0.01, 1e9, Double.nan, -2, Double.infinity] {
            let picture = ConvertPicture(rotationDegrees: turn, flipHorizontal: flipH, flipVertical: !flipH, crop: crop)
            let kept = PictureGeometry.cropPixels(width: w, height: h, crop: crop)
            XCTAssertTrue(kept.minX >= 0 && kept.minY >= 0 && kept.maxX <= Double(w) && kept.maxY <= Double(h) && kept.width >= Double(min(w, 2)) && kept.height >= Double(min(h, 2)), "crop \(kept) outside \(w)x\(h)")
            let e = OutputPictureStage.shownSize(sourceWidth: w, sourceHeight: h, sampleAspect: aspect, picture: picture)
            XCTAssertTrue(e.0 % 2 == 0 && e.1 % 2 == 0 && e.0 >= PictureGeometry.minimumEncodedSide && e.1 >= PictureGeometry.minimumEncodedSide, "uneven or too small \(e) for \(w)x\(h)")
            // Shape: within one pixel step of the exact shown shape, unless the floor raised a side.
            let s = PictureGeometry.shownSize(width: w, height: h, sampleAspect: aspect, picture: picture)
            if s.width >= 66, s.height >= 66 {
                XCTAssertEqual(Double(e.0), s.width, accuracy: 2.01, "width \(e) vs \(s)")
                XCTAssertEqual(Double(e.1), s.height, accuracy: 2.01, "height \(e) vs \(s)")
            }
            count += 1
        } } } } } }
        print("X6 geometry combinations: \(count)")
    }

    /// The GIF's size follows the chosen width; a thin crop must not ask for a picture of millions of pixels in height.
    func testAGifOfAThinCropStaysInsideTheEncoderLimits() {
        for (w, h, crop) in [(8192, 8192, CGRect(x: 0, y: 0, width: 0.0001, height: 1)), (16384, 16384, CGRect(x: 0, y: 0, width: 0.00001, height: 1)), (1920, 1080, CGRect(x: 0.5, y: 0, width: 0.001, height: 1))] {
            let size = OutputPictureStage.outputSize(sourceWidth: w, sourceHeight: h, picture: ConvertPicture(crop: crop), width: 1000)
            XCTAssertLessThanOrEqual(size.1, 16384, "a GIF \(size.0) wide asked for \(size.1) pixels in height (source \(w)x\(h), crop \(crop))")
            XCTAssertEqual(size.0 % 2, 0); XCTAssertEqual(size.1 % 2, 0)
        }
    }

    /// The stream's bit rate for the biggest pictures a stream can be asked for (an anamorphic 16K source) must not overflow.
    func testTheStreamBitRateOfAHugePictureDoesNotOverflow() {
        let rate = FileStreamProducer.targetBitRate(width: 163_840, height: 16_384, framesPerSecond: 60, hevc: true)
        XCTAssertEqual(rate, 40_000_000)
        XCTAssertEqual(FileStreamProducer.targetBitRate(width: 64, height: 64, framesPerSecond: 30, hevc: false), 1_500_000)
    }
}
