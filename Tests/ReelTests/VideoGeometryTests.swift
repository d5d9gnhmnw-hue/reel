import CoreGraphics
import XCTest
@testable import Reel

final class CropAndGeometryTests: XCTestCase {
    func testCropPresetsKeepTheWholeWidthOrHeightAndCenter() {
        let wide = CGSize(width: 1920, height: 800)    // 2.4:1
        let hd = CGSize(width: 1920, height: 1080)
        let r = CropChoice(preset: .r16x9).rect(natural: wide)
        XCTAssertEqual(r.height, 1); XCTAssertEqual(r.width, (16.0 / 9) / (1920.0 / 800), accuracy: 1e-9); XCTAssertEqual(r.x, (1 - r.width) / 2, accuracy: 1e-9)
        let square = CropChoice(preset: .square).rect(natural: hd)
        XCTAssertEqual(square.width * 1920, square.height * 1080, accuracy: 1e-6); XCTAssertEqual(square.height, 1)
        let t = CropChoice(preset: .r239).rect(natural: hd)
        XCTAssertEqual(t.width, 1); XCTAssertEqual(t.height * 1080, 1920 / 2.39, accuracy: 0.01); XCTAssertEqual(t.y, (1 - t.height) / 2, accuracy: 1e-9)
        XCTAssertTrue(CropChoice(preset: .r16x9).rect(natural: hd).isWhole, "a shape the picture already has changes nothing")
        XCTAssertTrue(CropChoice().rect(natural: hd).isWhole)
        for preset in CropChoice.Preset.allCases where preset.ratio != nil {
            let rect = CropChoice(preset: preset).rect(natural: CGSize(width: 1000, height: 700))
            XCTAssertTrue(rect.isUsable, "\(preset)")
        }
    }

    func testTheDetectedRectangleIsKeptAndTheBarsPresetWithoutOneMeansNone() throws {
        let rect = NormalizedRect(x: 0, y: 0.12, width: 1, height: 0.76)
        let crop = CropChoice(preset: .blackBars, detected: rect)
        XCTAssertEqual(crop.rect(natural: CGSize(width: 1920, height: 1080)), rect)
        let data = try JSONEncoder().encode(crop)
        XCTAssertEqual(try JSONDecoder().decode(CropChoice.self, from: data), crop)
        let broken = Data(#"{"preset":"blackBars"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(CropChoice.self, from: broken).preset, .none)
        let tiny = Data(#"{"preset":"blackBars","detected":{"x":0,"y":0,"width":0.01,"height":0.01}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(CropChoice.self, from: tiny).preset, .none)
    }

    func testTurnsAndFlipsTakeCornersWhereTheyShouldGo() {
        // Corners of a unit picture centered on the origin (y down): top-left, top-right, bottom-right, bottom-left.
        let corners: [(Double, Double)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        func apply(_ g: VideoGeometry) -> [(Double, Double)] { let m = g.matrix; return corners.map { (m.a * $0.0 + m.b * $0.1, m.c * $0.0 + m.d * $0.1) } }
        func same(_ a: [(Double, Double)], _ b: [(Double, Double)]) -> Bool { zip(a, b).allSatisfy { abs($0.0 - $1.0) < 1e-9 && abs($0.1 - $1.1) < 1e-9 } }
        var g = VideoGeometry()
        XCTAssertTrue(same(apply(g), corners))
        g.turnRight()    // top-left goes to top-right
        XCTAssertTrue(same(apply(g), [(1, -1), (1, 1), (-1, 1), (-1, -1)]))
        g.turnRight(); g.turnRight()
        XCTAssertEqual(g.turns, 3)
        XCTAssertTrue(same(apply(g), [(-1, 1), (-1, -1), (1, -1), (1, 1)]), "three turns right is one turn left: top-left goes to bottom-left")
        g.turnRight()
        XCTAssertEqual(g.turns, 0); XCTAssertTrue(g.isDefault)
        g.turnLeft(); XCTAssertEqual(g.turns, 3)
        var flip = VideoGeometry(); flip.flipHorizontal = true
        XCTAssertTrue(same(apply(flip), [(1, -1), (-1, -1), (-1, 1), (1, 1)]))
        flip.flipVertical = true
        XCTAssertTrue(same(apply(flip), [(1, 1), (-1, 1), (-1, -1), (1, -1)]))
        // Flip comes before the turn: horizontal flip, then one turn right.
        var both = VideoGeometry(); both.flipHorizontal = true; both.turns = 1
        XCTAssertTrue(same(apply(both), [(1, 1), (1, -1), (-1, -1), (-1, 1)]))
        // Four turns of any combination are the identity matrix.
        for h in [false, true] { for v in [false, true] { var x = VideoGeometry(); x.flipHorizontal = h; x.flipVertical = v; let before = x.matrix; x.turns = 0; for _ in 0..<4 { x.turnRight() }; XCTAssertTrue(x.matrix == before) } }
    }

    func testTheDisplaySizeSwapsOnQuarterTurnsAndFollowsTheCrop() {
        var g = VideoGeometry()
        let natural = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(g.displaySize(natural: natural), natural)
        g.turns = 1; XCTAssertEqual(g.displaySize(natural: natural), CGSize(width: 1080, height: 1920))
        g.turns = 2; XCTAssertEqual(g.displaySize(natural: natural), natural)
        g.turns = 0; g.crop = CropChoice(preset: .square)
        XCTAssertEqual(g.displaySize(natural: natural).width, 1080, accuracy: 0.01)
        g.turns = 3
        XCTAssertEqual(g.displaySize(natural: natural).height, 1080, accuracy: 0.01)
    }

    /// The layer placement puts the crop's corners on the target's corners, whatever the turn and flips: map the cropped rectangle through the layer's own matrix.
    func testTheLayerPlacementPutsTheCropExactlyOnTheTarget() {
        let natural = CGSize(width: 1920, height: 1080)
        for preset in [CropChoice.Preset.none, .r239, .square] {
            for turns in 0..<4 { for fh in [false, true] { for fv in [false, true] {
                var g = VideoGeometry()
                g.turns = turns; g.flipHorizontal = fh; g.flipVertical = fv; g.crop = CropChoice(preset: preset)
                let display = g.displaySize(natural: natural)
                let target = CGSize(width: display.width / 4, height: display.height / 4)
                let place = g.layerPlacement(natural: natural, target: target)
                let r = g.crop.rect(natural: natural)
                // The layer in its own (pre-turn) points, y down, centered at `place.center`; the crop's corners in those points:
                let m = place.matrix
                let corners = [(r.x, r.y), (r.x + r.width, r.y), (r.x + r.width, r.y + r.height), (r.x, r.y + r.height)].map { (cx, cy) -> (Double, Double) in
                    let px = (cx - 0.5) * place.size.width, py = (cy - 0.5) * place.size.height
                    return (place.center.x + m.a * px + m.b * py, place.center.y + m.c * px + m.d * py)
                }
                let xs = corners.map(\.0), ys = corners.map(\.1)
                XCTAssertEqual(xs.min()!, 0, accuracy: 0.01, "\(preset) turns \(turns) \(fh) \(fv)"); XCTAssertEqual(xs.max()!, target.width, accuracy: 0.01)
                XCTAssertEqual(ys.min()!, 0, accuracy: 0.01); XCTAssertEqual(ys.max()!, target.height, accuracy: 0.01)
            } } }
        }
    }
}

final class BarDetectorTests: XCTestCase {
    private func picture(width: Int = 192, height: Int = 108, bars: (top: Double, bottom: Double, left: Double, right: Double) = (0, 0, 0, 0), seed: UInt64 = 1,
                         base: Int = 120, noiseInBars: Bool = true, subtitle: Bool = false) -> LumaImage {
        var rng = seed
        func next() -> Int { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Int((rng >> 33) % 100) }
        var px = [UInt8](repeating: 0, count: width * height)
        let t = Int(bars.top * Double(height)), b = height - Int(bars.bottom * Double(height)), l = Int(bars.left * Double(width)), r = width - Int(bars.right * Double(width))
        for y in 0..<height { for x in 0..<width {
            let inside = y >= t && y < b && x >= l && x < r
            px[y * width + x] = inside ? UInt8(min(255, max(30, base + next() - 50))) : UInt8(noiseInBars ? next() % 8 : 0)
        } }
        if subtitle {
            // White text over part of the bottom bar.
            let y0 = b + 2, y1 = min(height, b + 9)
            for y in y0..<y1 where y < height { for x in (width / 4)..<(3 * width / 4) where (x / 3) % 2 == 0 { px[y * width + x] = 235 } }
        }
        return LumaImage(width: width, height: height, pixels: px)
    }

    private func frames(_ count: Int = 7, _ make: (Int) -> LumaImage) -> [LumaImage] { (0..<count).map(make) }

    func testLetterboxPillarboxAndWindowbox() {
        guard case .found(let letter) = BarDetector.detect(frames { picture(bars: (0.12, 0.12, 0, 0), seed: UInt64($0 + 1)) }) else { return XCTFail("letterbox") }
        XCTAssertEqual(letter.y, 0.12, accuracy: 0.02); XCTAssertEqual(letter.height, 0.76, accuracy: 0.04); XCTAssertEqual(letter.x, 0, accuracy: 0.01); XCTAssertEqual(letter.width, 1, accuracy: 0.02)
        guard case .found(let pillar) = BarDetector.detect(frames { picture(bars: (0, 0, 0.2, 0.2), seed: UInt64($0 + 9)) }) else { return XCTFail("pillarbox") }
        XCTAssertEqual(pillar.x, 0.2, accuracy: 0.02); XCTAssertEqual(pillar.width, 0.6, accuracy: 0.04); XCTAssertEqual(pillar.height, 1, accuracy: 0.02)
        guard case .found(let window) = BarDetector.detect(frames { picture(bars: (0.1, 0.1, 0.15, 0.15), seed: UInt64($0 + 20)) }) else { return XCTFail("windowbox") }
        XCTAssertEqual(window.x, 0.15, accuracy: 0.02); XCTAssertEqual(window.y, 0.1, accuracy: 0.02)
        XCTAssertTrue(window.isUsable)
    }

    func testAPictureWithoutBarsAndPureBlackBars() {
        XCTAssertEqual(BarDetector.detect(frames { picture(seed: UInt64($0 + 40)) }), .noBars)
        // Exactly black bars with no noise at all.
        guard case .found = BarDetector.detect(frames { picture(bars: (0.1, 0.1, 0, 0), seed: UInt64($0 + 50), noiseInBars: false) }) else { return XCTFail() }
    }

    func testADarkSceneIsNeverCropped() {
        // Seven nearly black frames with a few bright dots in the middle.
        let dark = frames { i -> LumaImage in
            var px = [UInt8](repeating: 6, count: 192 * 108)
            for k in 0..<30 { px[(50 + k % 5) * 192 + 90 + k % 7] = 200 }
            return LumaImage(width: 192, height: 108, pixels: px)
        }
        guard case .unsure = BarDetector.detect(dark) else { return XCTFail("a dark scene must not give a crop: \(BarDetector.detect(dark))") }
        // Entirely black.
        guard case .unsure = BarDetector.detect(frames { _ in LumaImage(width: 192, height: 108, pixels: [UInt8](repeating: 0, count: 192 * 108)) }) else { return XCTFail() }
    }

    func testAFewDarkFramesAmongGoodOnesDoNotChangeTheAnswer() {
        let mixed = frames(9) { i in
            if i % 4 == 1 {   // two dark scenes with a small bright patch
                var px = [UInt8](repeating: 5, count: 192 * 108)
                for y in 40..<60 { for x in 80..<120 { px[y * 192 + x] = 90 } }
                return LumaImage(width: 192, height: 108, pixels: px)
            }
            return picture(bars: (0.12, 0.12, 0, 0), seed: UInt64(i + 70))
        }
        guard case .found(let rect) = BarDetector.detect(mixed) else { return XCTFail("\(BarDetector.detect(mixed))") }
        XCTAssertEqual(rect.y, 0.12, accuracy: 0.03)
    }

    func testSubtitlesInTheBarDoNotMoveTheEdge() {
        let withText = frames(8) { picture(bars: (0.12, 0.12, 0, 0), seed: UInt64($0 + 90), subtitle: $0 == 2 || $0 == 5) }
        guard case .found(let rect) = BarDetector.detect(withText) else { return XCTFail("\(BarDetector.detect(withText))") }
        XCTAssertEqual(rect.y, 0.12, accuracy: 0.02)
        XCTAssertEqual(rect.height, 0.76, accuracy: 0.04, "the bottom bar is the same size as the top one even though text sat in it twice")
    }

    /// Scaling leaves faint ripples in the bar next to a sharp edge, and capture noise leaves a single bright line at a bar's border: neither is picture.
    func testRipplesAndASingleBrightLineAtTheEdgeAreNotPicture() {
        let rippled = frames { i -> LumaImage in
            var image = picture(bars: (0.12, 0.12, 0, 0), seed: UInt64(i + 150), noiseInBars: false)
            var px = image.pixels
            let top = Int(0.12 * Double(image.height)), bottom = image.height - top
            for x in 0..<image.width where x % 3 != 0 { px[(top - 1) * image.width + x] = 30; px[(top - 2) * image.width + x] = 24; px[bottom * image.width + x] = 30; px[(bottom + 1) * image.width + x] = 24 }
            for x in 0..<image.width { px[2 * image.width + x] = 80 }     // one bright line inside the top bar
            image = LumaImage(width: image.width, height: image.height, pixels: px)
            return image
        }
        guard case .found(let rect) = BarDetector.detect(rippled) else { return XCTFail("\(BarDetector.detect(rippled))") }
        XCTAssertEqual(rect.y, 0.12, accuracy: 0.02)
        XCTAssertEqual(rect.height, 0.76, accuracy: 0.04)
    }

    func testEdgesThatChangeFromFrameToFrameAreRefused() {
        let sizes = [0.05, 0.2, 0.1, 0.25, 0.02, 0.15, 0.3]
        let unstable = frames { picture(bars: (sizes[$0], sizes[$0], 0, 0), seed: UInt64($0 + 120)) }
        guard case .unsure = BarDetector.detect(unstable) else { return XCTFail("\(BarDetector.detect(unstable))") }
        guard case .unsure = BarDetector.detect([picture(bars: (0.1, 0.1, 0, 0)), picture(bars: (0.1, 0.1, 0, 0), seed: 5)]) else { return XCTFail("two frames are not enough") }
    }

    func testAnImageIsReducedToBrightness() throws {
        let width = 64, height = 32
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 8..<24 { for x in 0..<width { for c in 0..<3 { bytes[(y * width + x) * 4 + c] = 200 }; bytes[(y * width + x) * 4 + 3] = 255 } }
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let luma = try XCTUnwrap(LumaImage(image))
        XCTAssertEqual(luma.width, 64); XCTAssertEqual(luma.pixels[0], 0); XCTAssertGreaterThan(Int(luma.pixels[16 * 64 + 5]), 150)
    }
}
