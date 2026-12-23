import AppKit
import CoreVideo
import XCTest
@testable import Reel

/// Lane G1: spatial video (MV-HEVC) in HDR, both engines. The two fixtures are 10-bit BT.2020 PQ and HLG with a red-ish left eye and a
/// blue-ish right one (made with VideoToolbox, the colors of tools/make-spatial-fixture.swift).
@MainActor
final class HuntG1SpatialHDRTests: XCTestCase {
    private var savedDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedDefaults = ProjectionMemory.defaults
        ProjectionMemory.defaults = MemoryDefaults()
    }

    override func tearDown() {
        ProjectionMemory.defaults = savedDefaults
        super.tearDown()
    }

    private func wait(_ seconds: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func check(_ name: String, transfer: UInt32, engine mode: EngineSelector.Mode, expect: EngineKind) async throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        prefs.engineMode = mode
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.volume = 0
        model.open(try ProjectionDetectionTests.fixture(name), autoplay: false)
        await wait(20) { model.status == .ready && model.projection.hasTwoViews }
        try reelSkipUnless(model.status == .ready && model.engineKind == expect, "\(name) did not open on the \(expect) engine")
        XCTAssertTrue(model.projection.hasTwoViews)
        model.projection.choose(view: .rightEye)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        var frame: ProjectionFrame?
        await wait(12) { frame = source.projectionFrame(); return frame?.second != nil }
        let shown = try XCTUnwrap(frame, "no picture arrived")
        let second = try XCTUnwrap(shown.second, "no right view")
        for (label, buffer) in [("left", shown.buffer), ("right", second)] {
            let format = try XCTUnwrap(ProjectionFrameFormat.describe(buffer), "\(label)")
            XCTAssertEqual(format.bits, 10, "\(label) \(format.fourCC): 10-bit is kept")
            XCTAssertEqual(format.transfer, transfer, "\(label): the transfer function is carried")
            XCTAssertEqual(format.matrix, 2, "\(label): BT.2020 matrix")
            XCTAssertTrue(format.widePrimaries, "\(label): BT.2020 primaries")
        }
        let renderer = try ProjectionRenderer()
        func color(_ view: StereoView) throws -> (r: Double, g: Double, b: Double) {
            let image = try XCTUnwrap(renderer.renderImage(of: shown.buffer, second: second, setup: ProjectionSetup(kind: .flat, layout: .multiView, view: view), look: .home, width: 160, height: 90))
            XCTAssertTrue(image.isHDR, "drawn into a float target")
            return image.pixel(x: 20, y: 45)
        }
        let l = try color(.leftEye), r = try color(.rightEye)
        XCTAssertGreaterThan(l.r, l.b + 0.05, "left is red-ish \(l)")
        XCTAssertGreaterThan(r.b, r.r + 0.05, "right is blue-ish \(r)")
    }

    func testPQOnTheNativeEngine() async throws { try await check("spatial-mvhevc-pq.mov", transfer: 1, engine: .automatic, expect: .native) }
    func testHLGOnTheNativeEngine() async throws { try await check("spatial-mvhevc-hlg.mov", transfer: 2, engine: .automatic, expect: .native) }
    func testPQOnTheExtendedEngine() async throws { try await check("spatial-mvhevc-pq.mov", transfer: 1, engine: .extended, expect: .extended) }
    func testHLGOnTheExtendedEngine() async throws { try await check("spatial-mvhevc-hlg.mov", transfer: 2, engine: .extended, expect: .extended) }
}
