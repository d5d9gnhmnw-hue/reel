import CoreVideo
import XCTest
@testable import Reel

/// The GPU path: looking in direction X must show marker Y, read back from an offscreen texture.
final class ProjectionRendererTests: XCTestCase {
    static var renderer: ProjectionRenderer?

    override class func setUp() {
        renderer = try? ProjectionRenderer()
    }

    func renderer() throws -> ProjectionRenderer {
        try XCTUnwrap(Self.renderer, "no Metal renderer on this machine")
    }

    static func close(_ a: ProjectionFixtures.RGB, _ b: ProjectionFixtures.RGB, tolerance: Double = 0.07) -> Bool {
        abs(a.r - b.r) < tolerance && abs(a.g - b.g) < tolerance && abs(a.b - b.b) < tolerance
    }

    func testEquirectangularLookingInEachDirectionShowsItsMarker() throws {
        let r = try renderer()
        let frame = ProjectionFixtures.equirect(width: 512, height: 256)
        let setup = ProjectionSetup(kind: .equirect360)
        let views: [(String, Double, Double)] = [("front", 0, 0), ("right", 90, 0), ("back", 180, 0), ("left", -90, 0), ("up", 0, 80), ("down", 0, -80)]
        for (name, yaw, pitch) in views {
            var look = ProjectionLook.home
            look.turn(yaw: yaw * .pi / 180, pitch: pitch * .pi / 180)
            let image = try XCTUnwrap(r.renderImage(of: frame, setup: setup, look: look, width: 64, height: 36))
            let expected = ProjectionFixtures.markers.first { $0.name == name }!.color
            XCTAssertTrue(Self.close(image.pixel(x: 32, y: 18), expected), "looking \(name): got \(image.pixel(x: 32, y: 18)), wanted \(expected)")
        }
    }

    func testShaderAgreesWithTheCPUMappingAtManyPixels() throws {
        let r = try renderer()
        let frame = ProjectionFixtures.equirect(width: 1024, height: 512)
        let setup = ProjectionSetup(kind: .equirect360)
        var rng = SystemRandomNumberGenerator()
        var compared = 0
        for _ in 0..<12 {
            var look = ProjectionLook.home
            look.turn(yaw: Double.random(in: -3...3, using: &rng), pitch: Double.random(in: -1.2...1.2, using: &rng))
            look.zoom(by: Double.random(in: 0.5...1.4, using: &rng))
            let w = 96, h = 54
            let image = try XCTUnwrap(r.renderImage(of: frame, setup: setup, look: look, width: w, height: h))
            for _ in 0..<60 {
                let x = Int.random(in: 0..<w, using: &rng), y = Int.random(in: 0..<h, using: &rng)
                let nx = (Double(x) + 0.5) / Double(w) * 2 - 1, ny = 1 - (Double(y) + 0.5) / Double(h) * 2
                let d = look.direction(x: nx, y: ny, aspect: Double(w) / Double(h))
                let expected = ProjectionFixtures.sphereColor([d.x, d.y, d.z])
                // Skip pixels near a marker's edge, where a pixel of rounding decides.
                var near: [(x: Double, y: Double, z: Double)] = []
                for dx in [-1.5, 1.5] as [Double] {
                    for dy in [-1.5, 1.5] as [Double] {
                        let px: Double = nx + dx * 2 / Double(w)
                        let py: Double = ny + dy * 2 / Double(h)
                        near.append(look.direction(x: px, y: py, aspect: Double(w) / Double(h)))
                    }
                }
                if near.contains(where: { !Self.close(ProjectionFixtures.sphereColor([$0.x, $0.y, $0.z]), expected, tolerance: 0.01) }) { continue }
                compared += 1
                XCTAssertTrue(Self.close(image.pixel(x: x, y: y), expected, tolerance: 0.09), "pixel \(x),\(y) of a view at \(look.summary): got \(image.pixel(x: x, y: y)), wanted \(expected)")
            }
        }
        XCTAssertGreaterThan(compared, 300)
    }

    func testHalfSphereShowsBlackOutsideTheFrontHemisphere() throws {
        let r = try renderer()
        let frame = ProjectionFixtures.equirect(width: 512, height: 512, halfSphere: true)
        var look = ProjectionLook.home
        look.turn(yaw: 0, pitch: 0)
        let front = try XCTUnwrap(r.renderImage(of: frame, setup: ProjectionSetup(kind: .equirect180), look: look, width: 64, height: 36))
        XCTAssertTrue(Self.close(front.pixel(x: 32, y: 18), ProjectionFixtures.markers[0].color))
        look.turn(yaw: .pi, pitch: 0)
        let back = try XCTUnwrap(r.renderImage(of: frame, setup: ProjectionSetup(kind: .equirect180), look: look, width: 64, height: 36))
        XCTAssertTrue(Self.close(back.pixel(x: 32, y: 18), (0, 0, 0), tolerance: 0.02), "behind a 180 picture is black, got \(back.pixel(x: 32, y: 18))")
        look = .home
        look.turn(yaw: 80 * .pi / 180, pitch: 0)
        let side = try XCTUnwrap(r.renderImage(of: frame, setup: ProjectionSetup(kind: .equirect180), look: look, width: 64, height: 36))
        XCTAssertTrue(Self.close(side.pixel(x: 32, y: 18), ProjectionFixtures.markers[1].color), "the right marker sits at the right edge of a 180 picture")
    }

    func testFlatMonoLookIsTheFrameItself() throws {
        let r = try renderer()
        let frame = ProjectionFixtures.makeBuffer(width: 128, height: 64) { x, _ in x < 64 ? (0.8, 0.1, 0.1) : (0.1, 0.1, 0.8) }
        // A mono flat picture never goes through the projection path in the app; the renderer still draws it faithfully when asked.
        let image = try XCTUnwrap(r.renderImage(of: frame, setup: .flat, look: .home, width: 64, height: 32))
        XCTAssertTrue(Self.close(image.pixel(x: 8, y: 16), (0.8, 0.1, 0.1)))
        XCTAssertTrue(Self.close(image.pixel(x: 56, y: 16), (0.1, 0.1, 0.8)))
    }
}
