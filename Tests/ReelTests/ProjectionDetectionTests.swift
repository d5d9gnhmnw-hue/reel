import XCTest
@testable import Reel

/// Detection from container tags, on files made by tools/make-projection-fixtures.py (Fixtures/proj-*, stereo-*).
final class ProjectionDetectionTests: XCTestCase {
    static func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "Fixtures/\(name) is missing; run tools/make-projection-fixtures.py")
        return url
    }

    func detect(_ name: String, width: Int, height: Int) throws -> ProjectionDetection {
        ProjectionDetector.detect(url: try Self.fixture(name), width: width, height: height)
    }

    func testSphericalVideoV2Equirectangular() throws {
        let d = try detect("proj-equirect360-sv3d.mp4", width: 1024, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect360)
        XCTAssertEqual(d.setup.layout, .mono)
        XCTAssertTrue(d.source?.contains("sv3d") == true, d.source ?? "nil")
    }

    func testSphericalVideoV1XML() throws {
        let d = try detect("proj-equirect360-v1.mp4", width: 1024, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect360)
        XCTAssertEqual(d.source, "Spherical Video V1")
    }

    func testHalfSphereFromTheEquirectangularBounds() throws {
        let d = try detect("proj-equirect180-sv3d.mp4", width: 512, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect180)
    }

    func testAppleProjectedMediaHalfEquirectangular() throws {
        let d = try detect("proj-equirect180-apple.mov", width: 512, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect180)
        XCTAssertTrue(d.source?.contains("Apple") == true, d.source ?? "nil")
    }

    func testCubemapBox() throws {
        let d = try detect("proj-cubemap-sv3d.mp4", width: 768, height: 512)
        XCTAssertEqual(d.setup.kind, .cubemap)
    }

    func testMatroskaProjectionThroughFFmpeg() throws {
        let d = try detect("proj-equirect360.mkv", width: 1024, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect360)
        XCTAssertTrue(d.source?.contains("Matroska") == true, d.source ?? "nil")
    }

    func testMatroska360WithTopBottomStereo() throws {
        let d = try detect("proj-equirect360-tb.mkv", width: 512, height: 512)
        XCTAssertEqual(d.setup.kind, .equirect360)
        XCTAssertEqual(d.setup.layout, .topBottom)
    }

    func testStereoBoxesInMP4() throws {
        XCTAssertEqual(try detect("stereo-sbs-full-st3d.mp4", width: 1280, height: 360).setup.layout, .sideBySide)
        XCTAssertEqual(try detect("stereo-tb-full-st3d.mp4", width: 640, height: 720).setup.layout, .topBottom)
        XCTAssertEqual(try detect("stereo-sbs-half-st3d.mp4", width: 640, height: 360).setup.kind, .flat)
    }

    func testMatroskaStereoModeIncludingRightEyeFirst() throws {
        let sbs = try detect("stereo-sbs-full.mkv", width: 1280, height: 360)
        XCTAssertEqual(sbs.setup.layout, .sideBySide)
        XCTAssertFalse(sbs.setup.swapEyes)
        let tb = try detect("stereo-tb-righteyefirst.mkv", width: 640, height: 720)
        XCTAssertEqual(tb.setup.layout, .topBottom)
        XCTAssertTrue(tb.setup.swapEyes, "bottom_top puts the right eye first")
    }

    func testAPlainFileIsFlatEvenWhenItsShapeLooksLikeASphere() throws {
        // 2:1 and named like a sphere would still need a tag or a name that says so: this file has neither.
        XCTAssertFalse(try detect("proj-equirect360-plain.mp4", width: 1024, height: 512).found)
        // The container of the untagged side-by-side file says nothing (its name does, which is the weaker hint).
        let untagged = try Self.fixture("stereo-sbs-untagged.mp4")
        XCTAssertNil(MP4Tags.read(untagged).flatMap { $0.detection(width: 1280, height: 360).found ? $0 : nil })
        XCTAssertNil(ProjectionDetector.ffmpegTags(url: untagged, width: 1280, height: 360))
        XCTAssertFalse(try detect("pattern-h264-aac.mp4", width: 1280, height: 720).found)
    }

    func testFileNameHintsNeedTheMatchingShape() {
        func hint(_ name: String, _ w: Int, _ h: Int) -> ProjectionSetup? { ProjectionDetector.fileNameHint(url: URL(fileURLWithPath: "/tmp/\(name)"), width: w, height: h)?.setup }
        XCTAssertEqual(hint("Trip_360.mp4", 3840, 1920)?.kind, .equirect360)
        XCTAssertNil(hint("Trip_360.mp4", 1920, 1080), "a 16:9 picture is not an equirectangular sphere, whatever it is called")
        XCTAssertEqual(hint("Trip_360_TB.mp4", 3840, 3840)?.layout, .topBottom)
        XCTAssertEqual(hint("Dive_180_LR.mp4", 5760, 2880)?.kind, .equirect180)
        XCTAssertEqual(hint("Dive_180_LR.mp4", 5760, 2880)?.layout, .sideBySide)
        XCTAssertEqual(hint("Film.3D.HSBS.mkv", 1920, 1080)?.layout, .sideBySide)
        XCTAssertNil(hint("Lr Band Live.mkv", 1920, 1080), "one loose word such as LR is not enough on a 16:9 picture")
        XCTAssertNil(hint("Holiday 1980.mp4", 1920, 1080))
    }

    func testMP4ParserHandlesAFileWithoutVideoOrBoxes() {
        XCTAssertNil(MP4Tags.parse(moov: Data()))
        XCTAssertNil(MP4Tags.parse(moov: Data(repeating: 0, count: 64)))
    }
}
