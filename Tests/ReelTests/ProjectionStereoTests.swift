import CoreVideo
import XCTest
@testable import Reel

/// 3D: which eye is drawn, anaglyph in linear light, the aspect of half and full layouts, and (on real files) the cubemap against the equirectangular path.
final class ProjectionStereoTests: XCTestCase {
    let red: ProjectionFixtures.RGB = (0.8, 0.1, 0.1)
    let blue: ProjectionFixtures.RGB = (0.1, 0.1, 0.8)

    func renderer() throws -> ProjectionRenderer { try XCTUnwrap(ProjectionRendererTests.renderer ?? (try? ProjectionRenderer()), "no Metal renderer") }

    /// Left half red, right half blue (or top/bottom).
    func pair(topBottom: Bool = false) -> CVPixelBuffer {
        topBottom ? ProjectionFixtures.makeBuffer(width: 64, height: 128) { _, y in y < 64 ? self.red : self.blue }
                  : ProjectionFixtures.makeBuffer(width: 128, height: 64) { x, _ in x < 64 ? self.red : self.blue }
    }

    func draw(_ buffer: CVPixelBuffer, _ setup: ProjectionSetup, width: Int = 64, height: Int = 32) throws -> ProjectionRenderer.Image {
        try XCTUnwrap(try renderer().renderImage(of: buffer, setup: setup, look: .home, width: width, height: height))
    }

    func testEyeSelectionForSideBySideAndTopBottom() throws {
        for topBottom in [false, true] {
            let layout: StereoLayout = topBottom ? .topBottom : .sideBySide
            let frame = pair(topBottom: topBottom)
            var setup = ProjectionSetup(kind: .flat, layout: layout, view: .leftEye)
            XCTAssertTrue(ProjectionRendererTests.close(try draw(frame, setup).pixel(x: 32, y: 16), red), "left eye of \(layout)")
            setup.view = .rightEye
            XCTAssertTrue(ProjectionRendererTests.close(try draw(frame, setup).pixel(x: 32, y: 16), blue), "right eye of \(layout)")
            // Right eye first in the file: the left eye is the other half.
            setup.view = .leftEye; setup.swapEyes = true
            XCTAssertTrue(ProjectionRendererTests.close(try draw(frame, setup).pixel(x: 32, y: 16), blue), "swapped left eye of \(layout)")
        }
    }

    func testSideBySideOutputShowsBothEyesNextToEachOther() throws {
        let image = try draw(pair(), ProjectionSetup(kind: .flat, layout: .sideBySide, view: .sideBySide), width: 128, height: 32)
        XCTAssertTrue(ProjectionRendererTests.close(image.pixel(x: 20, y: 16), red))
        XCTAssertTrue(ProjectionRendererTests.close(image.pixel(x: 108, y: 16), blue))
    }

    func testAnaglyphRedCyanKeepsRedFromTheLeftEyeAndBlueFromTheRight() throws {
        let image = try draw(pair(), ProjectionSetup(kind: .flat, layout: .sideBySide, view: .anaglyphRedCyan))
        let p = image.pixel(x: 32, y: 16)
        // Left eye red goes to the red channel (0.8 encoded is about 0.6 linear; the Dubois red row weighs it 0.44), the right eye blue to blue.
        XCTAssertGreaterThan(p.r, 0.3, "red from the left eye: \(p)")
        XCTAssertGreaterThan(p.b, 0.75, "blue from the right eye: \(p)")
        XCTAssertLessThan(p.g, 0.2, "no green: \(p)")
    }

    func testAnaglyphGreenMagentaTakesGreenFromTheLeftEye() throws {
        let green: ProjectionFixtures.RGB = (0.1, 0.8, 0.1)
        let frame = ProjectionFixtures.makeBuffer(width: 128, height: 64) { x, _ in x < 64 ? green : self.red }
        let p = try draw(frame, ProjectionSetup(kind: .flat, layout: .sideBySide, view: .anaglyphGreenMagenta)).pixel(x: 32, y: 16)
        XCTAssertGreaterThan(p.g, 0.3, "green from the left eye: \(p)")
        XCTAssertGreaterThan(p.r, 0.3, "magenta carries the right eye's red: \(p)")
    }

    func testAnaglyphOfTheSameGrayInBothEyesStaysThatGray() throws {
        // Each Dubois row sums to 1 across both eyes, so a gray that is identical in both eyes must come out the same gray: this is the linear-light check.
        for level in [0.2, 0.5, 0.8] {
            let frame = ProjectionFixtures.makeBuffer(width: 128, height: 64) { _, _ in (level, level, level) }
            for view in [StereoView.anaglyphRedCyan, .anaglyphGreenMagenta] {
                let p = try draw(frame, ProjectionSetup(kind: .flat, layout: .sideBySide, view: view)).pixel(x: 32, y: 16)
                for channel in [p.r, p.g, p.b] { XCTAssertEqual(channel, level, accuracy: 0.045, "\(view) at \(level): \(p)") }
            }
        }
    }

    func testAnaglyphDoesNotTouchPQOrHLGEncodingOfGray() throws {
        for kind in [ProjectionFixtures.HDRKind.pq, .hlg] {
            let frame = ProjectionFixtures.makeBuffer(width: 128, height: 64, format: "x420", hdr: kind) { _, _ in (0.5, 0.5, 0.5) }
            let image = try XCTUnwrap(try renderer().renderImage(of: frame, setup: ProjectionSetup(kind: .flat, layout: .sideBySide, view: .anaglyphRedCyan), look: .home, width: 32, height: 16))
            XCTAssertTrue(image.isHDR, "\(kind) stays a high dynamic range picture")
            let p = image.pixel(x: 16, y: 8)
            for channel in [p.r, p.g, p.b] { XCTAssertEqual(channel, 0.5, accuracy: 0.03, "\(kind): encoded gray carried through linear light unchanged: \(p)") }
        }
    }

    func testHDRPassesThroughWithTheEncodedValuesAndTheRightLayerColorSpace() throws {
        for (kind, name) in [(ProjectionFixtures.HDRKind.pq, CGColorSpace.itur_2100_PQ), (.hlg, CGColorSpace.itur_2100_HLG)] {
            let frame = ProjectionFixtures.makeBuffer(width: 64, height: 32, format: "x420", hdr: kind) { _, _ in (0.7, 0.3, 0.2) }
            let format = try XCTUnwrap(ProjectionFrameFormat.describe(frame))
            XCTAssertEqual(format.layerColorSpace.name as String?, name as String)
            XCTAssertEqual(format.outputPixelFormat, .rgba16Float)
            let p = try XCTUnwrap(try renderer().renderImage(of: frame, setup: ProjectionSetup(kind: .flat, layout: .sideBySide, view: .leftEye), look: .home, width: 16, height: 8)).pixel(x: 8, y: 4)
            XCTAssertEqual(p.r, 0.7, accuracy: 0.03); XCTAssertEqual(p.g, 0.3, accuracy: 0.03); XCTAssertEqual(p.b, 0.2, accuracy: 0.03)
        }
    }

    func testEightBitSDRStaysEightBitAndTenBitSDRDoesNotBecomeHDR() throws {
        let sdr = ProjectionFixtures.makeBuffer(width: 64, height: 32) { _, _ in (0.5, 0.5, 0.5) }
        XCTAssertEqual(try XCTUnwrap(ProjectionFrameFormat.describe(sdr)).outputPixelFormat, .bgra8Unorm)
        let ten = ProjectionFixtures.makeBuffer(width: 64, height: 32, format: "x420") { _, _ in (0.5, 0.5, 0.5) }
        XCTAssertFalse(try XCTUnwrap(ProjectionFrameFormat.describe(ten)).isHDR, "an untagged 10-bit picture is not forced to HDR")
    }

    func testAspectOfHalfAndFullLayouts() {
        let sbs = ProjectionSetup(kind: .flat, layout: .sideBySide)
        XCTAssertEqual(sbs.eyeAspect(frameWidth: 3840, frameHeight: 1080), 16.0 / 9, accuracy: 0.01, "full side by side: two 16:9 eyes")
        XCTAssertEqual(sbs.eyeAspect(frameWidth: 1920, frameHeight: 1080), 16.0 / 9, accuracy: 0.01, "half-width side by side is stretched back to 16:9")
        XCTAssertTrue(sbs.isHalfResolution(frameWidth: 1920, frameHeight: 1080))
        XCTAssertFalse(sbs.isHalfResolution(frameWidth: 3840, frameHeight: 1080))
        let tb = ProjectionSetup(kind: .flat, layout: .topBottom)
        XCTAssertEqual(tb.eyeAspect(frameWidth: 1920, frameHeight: 2160), 16.0 / 9, accuracy: 0.01, "full top and bottom")
        XCTAssertEqual(tb.eyeAspect(frameWidth: 1920, frameHeight: 1080), 16.0 / 9, accuracy: 0.01, "half-height top and bottom")
        XCTAssertTrue(tb.isHalfResolution(frameWidth: 1920, frameHeight: 1080))
        XCTAssertEqual(sbs.displaySize(frameWidth: 1920, frameHeight: 1080)?.width ?? 0, 1920, accuracy: 1)
        var both = sbs; both.view = .sideBySide
        XCTAssertEqual(both.displaySize(frameWidth: 1920, frameHeight: 1080)?.width ?? 0, 3840, accuracy: 1, "both eyes next to each other are twice as wide")
        XCTAssertNil(ProjectionSetup(kind: .equirect360).displaySize(frameWidth: 1920, frameHeight: 1080))
    }

    // MARK: Real files

    func firstPicture(_ name: String) async throws -> CVPixelBuffer {
        let url = try ProjectionDetectionTests.fixture(name)
        let reader = try await ProjectionDebug.Reader(url: url, wide: false)
        let picture = await reader.next()
        return try XCTUnwrap(picture?.buffer)
    }

    /// The cube made by ffmpeg's v360 from the same marker picture must look the same as the equirectangular picture from any direction.
    func testCubemapMatchesTheEquirectangularPictureFromManyDirections() async throws {
        for name in ["proj-cubemap-plain.mp4", "proj-cubemap6x1-plain.mp4", "proj-cubemap1x6-plain.mp4"] { try await compareCubemap(name) }
    }

    /// The same check for a cube laid out as 3x2, a row of six and a column of six (each made by v360 from the same picture).
    private func compareCubemap(_ name: String) async throws {
        let r = try renderer()
        let equirect = try await firstPicture("proj-equirect360-plain.mp4")
        let cube = try await firstPicture(name)
        var worst = 0.0, compared = 0
        for yaw in stride(from: -150.0, through: 150.0, by: 50.0) {
            for pitch in [-60.0, -25.0, 0, 25, 60] {
                var look = ProjectionLook.home
                look.turn(yaw: yaw * .pi / 180, pitch: pitch * .pi / 180)
                let a = try XCTUnwrap(r.renderImage(of: equirect, setup: ProjectionSetup(kind: .equirect360), look: look, width: 64, height: 36))
                let b = try XCTUnwrap(r.renderImage(of: cube, setup: ProjectionSetup(kind: .cubemap), look: look, width: 64, height: 36))
                var total = 0.0
                for y in stride(from: 2, to: 36, by: 4) { for x in stride(from: 2, to: 64, by: 4) {
                    let p = a.pixel(x: x, y: y), q = b.pixel(x: x, y: y)
                    total += (abs(p.r - q.r) + abs(p.g - q.g) + abs(p.b - q.b)) / 3
                    compared += 1
                } }
                worst = max(worst, total / Double(9 * 16))
            }
        }
        XCTAssertGreaterThan(compared, 1000, name)
        XCTAssertLessThan(worst, 0.02, "\(name): mean difference per view between the cube and equirect renders (worst view)")
    }

    /// The little planet looks straight down at its center, and turning the view spins it.
    func testLittlePlanetShowsTheGroundAtTheCenterAndSpinsWhenTurned() async throws {
        let r = try renderer()
        let equirect = try await firstPicture("proj-equirect360-plain.mp4")
        let planet = try XCTUnwrap(r.renderImage(of: equirect, setup: ProjectionSetup(kind: .littlePlanet), look: .home, width: 96, height: 96))
        var down = ProjectionLook.home
        down.turn(yaw: 0, pitch: -89 * .pi / 180)
        let ground = try XCTUnwrap(r.renderImage(of: equirect, setup: ProjectionSetup(kind: .equirect360), look: down, width: 96, height: 96))
        func close(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Bool { abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) < 0.45 }
        XCTAssertTrue(close(planet.pixel(x: 48, y: 48), ground.pixel(x: 48, y: 48)), "the center of the planet is what lies straight below")
        var turned = ProjectionLook.home
        turned.turn(yaw: 90 * .pi / 180, pitch: 0)
        let spun = try XCTUnwrap(r.renderImage(of: equirect, setup: ProjectionSetup(kind: .littlePlanet), look: turned, width: 96, height: 96))
        XCTAssertNotEqual(spun.bytes, planet.bytes, "turning the view spins the planet")
        XCTAssertTrue(ProjectionKind.littlePlanet.looksAround)
        XCTAssertEqual(ProjectionKind.littlePlanet.title, "Little Planet")
    }

    /// A cube map tagged in a layout the viewer cannot show (a 4:3 cross) must not be drawn as if it were a 3x2 sheet: it plays flat, and says why.
    func testACubeMapInAnUnsupportedLayoutPlaysFlatAndSaysWhy() throws {
        let url = try ProjectionDetectionTests.fixture("proj-cubemap-sv3d.mp4")
        for (w, h) in [(768, 512), (3000, 2000), (3072, 512), (512, 3072)] {
            XCTAssertEqual(ProjectionDetector.detect(url: url, width: w, height: h).setup.kind, .cubemap, "\(w)x\(h) is a 3x2 sheet, a row of six or a column of six")
        }
        for (w, h) in [(1024, 768), (800, 600), (1920, 1080)] {
            let found = ProjectionDetector.detect(url: url, width: w, height: h)
            XCTAssertEqual(found.setup.kind, .flat, "\(w)x\(h) is not a layout the viewer knows")
            XCTAssertTrue(found.source?.contains("cannot show") ?? false, "\(String(describing: found.source))")
        }
    }

    /// Stereo VR180 (two half-spheres side by side) shows one eye, full height, by default; the other eye on request.
    func testStereoVR180ShowsOneEyeByDefaultAndTheOtherOnRequest() async throws {
        let url = try ProjectionDetectionTests.fixture("vr180-sbs.mp4")
        let detected = ProjectionDetector.detect(url: url, width: 1024, height: 512)
        XCTAssertEqual(detected.setup.kind, .equirect180)
        XCTAssertEqual(detected.setup.layout, .sideBySide)
        XCTAssertEqual(detected.setup.view, .leftEye, "one eye by default")
        let r = try renderer()
        let frame = try await firstPicture("vr180-sbs.mp4")
        var setup = detected.setup
        let left = try XCTUnwrap(r.renderImage(of: frame, setup: setup, look: .home, width: 64, height: 36)).pixel(x: 32, y: 18)
        setup.view = .rightEye
        let right = try XCTUnwrap(r.renderImage(of: frame, setup: setup, look: .home, width: 64, height: 36)).pixel(x: 32, y: 18)
        XCTAssertGreaterThan(left.r, left.b + 0.1, "the left half is red: \(left)")
        XCTAssertGreaterThan(right.b, right.r + 0.1, "the right half is blue: \(right)")
        setup.view = .leftEye; setup.swapEyes = true
        let swapped = try XCTUnwrap(r.renderImage(of: frame, setup: setup, look: .home, width: 64, height: 36)).pixel(x: 32, y: 18)
        XCTAssertGreaterThan(swapped.b, swapped.r + 0.1, "swapped eyes: the first eye is now the right half: \(swapped)")
    }

    func testRealStereoFileShowsTheLeftEyeThenTheRightEye() async throws {
        let r = try renderer()
        let frame = try await firstPicture("stereo-sbs-full-st3d.mp4")
        let left = try XCTUnwrap(r.renderImage(of: frame, setup: ProjectionSetup(kind: .flat, layout: .sideBySide, view: .leftEye), look: .home, width: 64, height: 36))
        let right = try XCTUnwrap(r.renderImage(of: frame, setup: ProjectionSetup(kind: .flat, layout: .sideBySide, view: .rightEye), look: .home, width: 64, height: 36))
        let l = left.pixel(x: 60, y: 4), rr = right.pixel(x: 60, y: 4)
        XCTAssertGreaterThan(l.r, l.b + 0.4, "left eye is red: \(l)")
        XCTAssertGreaterThan(rr.b, rr.r + 0.4, "right eye is blue: \(rr)")
    }
}
