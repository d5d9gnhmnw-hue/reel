import AppKit
import CoreMedia
import XCTest
@testable import Reel

/// The projection controller with real engines on generated files: detection, the menu choices, looking around, memory, the frame sources of both engines.
@MainActor
final class ProjectionControllerTests: XCTestCase {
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

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func makeModel(remember: Bool = true) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = remember
        return PlayerModel(preferences: prefs)
    }

    private func open(_ model: PlayerModel, _ name: String, expect: EngineKind? = nil) throws {
        let url = try ProjectionDetectionTests.fixture(name)
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && !(model.projection.detection.source == nil && model.projection.detection.setup == .flat && model.projection.url == nil) }
        try reelSkipUnless(model.status == .ready, "\(name) did not open")
        if let expect { try reelSkipUnless(model.engineKind == expect, "\(name) did not open on the \(expect) engine") }
        spin(1.5) { model.projection.detection.setup.rendersThroughProjection }
    }

    func testAFileWithSphericalTagsStartsProjectedAndAFlatFileDoesNot() throws {
        let model = makeModel(); defer { model.shutdown() }
        try open(model, "proj-equirect360-sv3d.mp4")
        XCTAssertEqual(model.projection.setup.kind, .equirect360)
        XCTAssertTrue(model.projection.looksAround)
        XCTAssertTrue(model.projection.statisticsRows.contains { $0.label == "Projection" && $0.value.contains("360°") })
        model.shutdown()
        let flat = makeModel(); defer { flat.shutdown() }
        try open(flat, "pattern-h264-aac.mp4")
        XCTAssertFalse(flat.projection.isActive)
        XCTAssertTrue(flat.projection.statisticsRows.isEmpty, "a flat video adds no statistics row")
    }

    func testDraggingTurnsTheViewTheWayThePointerMovesAndStopsAtThePoles() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "proj-equirect360-sv3d.mp4")
        let p = model.projection
        XCTAssertTrue(p.looksAround)
        let before = p.look
        p.drag(dx: 100, dy: 0, viewHeight: 720)
        XCTAssertLessThan(p.look.yaw, before.yaw, "dragging right brings what was on the left into view")
        p.drag(dx: 0, dy: 100, viewHeight: 720)
        XCTAssertLessThan(p.look.pitch, before.pitch, "dragging up shows what was below")
        p.drag(dx: 0, dy: -100_000, viewHeight: 720)
        XCTAssertLessThanOrEqual(abs(p.look.pitch), .pi / 2 + 1e-9, "never past straight up")
        p.resetView()
        XCTAssertTrue(p.look.isHome)
    }

    func testPinchScrollAndArrowKeysChangeTheFieldOfViewAndDirectionWithinLimits() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "proj-equirect360-sv3d.mp4")
        let p = model.projection
        let start = p.look.fov
        p.magnify(0.5)
        XCTAssertLessThan(p.look.fov, start, "spreading the fingers narrows the view")
        for _ in 0..<50 { p.magnify(1) }
        XCTAssertGreaterThanOrEqual(p.look.fov, ProjectionLook.minFOV - 1e-9)
        for _ in 0..<80 { p.scroll(deltaY: -40, precise: true) }
        XCTAssertLessThanOrEqual(p.look.fov, ProjectionLook.maxFOV + 1e-9)
        let yaw = p.look.yaw
        p.key(.right)
        XCTAssertGreaterThan(p.look.yaw, yaw)
        p.key(.left); p.key(.left)
        XCTAssertLessThan(p.look.yaw, yaw)
    }

    func testReleasedDragGlidesUnlessReduceMotionIsOn() throws {
        for reduce in [false, true] {
            let model = makeModel(remember: false); defer { model.shutdown() }
            try open(model, "proj-equirect360-sv3d.mp4")
            let p = model.projection
            p.reduceMotion = { reduce }
            var t = 100.0
            for _ in 0..<6 { p.drag(dx: 20, dy: 0, viewHeight: 720, at: t); t += 0.016 }
            p.endDrag(at: t)
            XCTAssertEqual(p.isGliding, !reduce, reduce ? "no inertia under Reduce Motion" : "the view keeps turning after a quick drag")
            if !reduce {
                var steps = 0
                while p.glide(by: 0.016), steps < 600 { steps += 1 }
                XCTAssertLessThan(steps, 600, "the glide dies out")
            }
        }
    }

    func testMenuChoicesChangeTheSetupAndGoBackToTheDetectedOne() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "stereo-sbs-full-st3d.mp4")
        let p = model.projection
        XCTAssertEqual(p.setup.layout, .sideBySide)
        XCTAssertEqual(p.setup.view, .leftEye, "left eye only is the default")
        XCTAssertFalse(p.isManual)
        p.choose(view: .anaglyphRedCyan)
        XCTAssertEqual(p.setup.view, .anaglyphRedCyan)
        XCTAssertTrue(p.isManual)
        p.choose(kind: .equirect180)
        XCTAssertTrue(p.looksAround)
        p.useDetected()
        XCTAssertEqual(p.setup.layout, .sideBySide)
        XCTAssertEqual(p.setup.kind, .flat)
        XCTAssertFalse(p.isManual)
        p.choose(layout: .mono)
        XCTAssertFalse(p.isActive, "turning 3D off on a flat video puts it back on the plain path")
    }

    func testChangingTheModeWhilePausedAsksForANewDraw() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "stereo-sbs-full-st3d.mp4")
        var redraws = 0
        model.projection.onLookChange = { redraws += 1 }
        model.projection.choose(view: .anaglyphRedCyan)
        model.projection.choose(view: .rightEye)
        model.projection.toggleSwapEyes()
        XCTAssertEqual(redraws, 3, "each menu choice makes the picture draw again even though no new frame arrived")
    }

    func testChoiceAndViewAreRememberedPerVideoAndForgottenWhenTheSwitchIsOff() throws {
        let name = "proj-equirect360-sv3d.mp4"
        let first = makeModel(); 
        try open(first, name)
        first.projection.choose(kind: .equirect180)
        first.projection.key(.right)
        first.projection.remember()
        let seenYaw = first.projection.look.yaw
        first.shutdown()
        let again = makeModel(); defer { again.shutdown() }
        try open(again, name)
        XCTAssertEqual(again.projection.setup.kind, .equirect180, "the chosen projection comes back")
        XCTAssertEqual(again.projection.look.yaw, seenYaw, accuracy: 1e-6, "and where the viewer was looking")
        again.shutdown()
        let off = makeModel(remember: false); defer { off.shutdown() }
        try open(off, name)
        XCTAssertEqual(off.projection.setup.kind, .equirect360, "with remembering off the file's own tags rule")
    }

    func testNativeEngineHandsOverPicturesOnlyWhileProjected() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "proj-equirect360-sv3d.mp4", expect: .native)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        model.play()
        var frame: ProjectionFrame?
        spin(6) { frame = source.projectionFrame(); return frame != nil }
        let picture = try XCTUnwrap(frame, "the native engine delivered no picture")
        XCTAssertEqual(CVPixelBufferGetWidth(picture.buffer), 1024)
        XCTAssertNotNil(ProjectionFrameFormat.describe(picture.buffer))
    }

    func testExtendedEngineHandsOverPicturesFromTheRing() throws {
        let model = makeModel(remember: false); defer { model.shutdown() }
        try open(model, "proj-equirect360.mkv", expect: .extended)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        XCTAssertNotNil(source)
        model.play()
        var frame: ProjectionFrame?
        spin(6) { frame = source.projectionFrame(); return frame != nil }
        let picture = try XCTUnwrap(frame, "the extended engine delivered no picture")
        XCTAssertNotNil(ProjectionFrameFormat.describe(picture.buffer))
        XCTAssertNil(source.projectionUnavailableReason)
    }

    static func sample(time: Double) throws -> CMSampleBuffer {
        let buffer = ProjectionFixtures.makeBuffer(width: 16, height: 16) { _, _ in (0.5, 0.5, 0.5) }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10), presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1000), decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &out)
        return try XCTUnwrap(out)
    }

    func testRingKeepsTheNewestPictureNotAfterTheClockAndLetsGoOfOlderOnes() throws {
        let ring = ProjectionFrameRing()
        XCTAssertNil(ring.frame(at: 1), "off until asked")
        ring.setEnabled(true)
        for t in stride(from: 0.0, through: 1.0, by: 0.1) {
            ring.note(try Self.sample(time: t))
        }
        let a = try XCTUnwrap(ring.frame(at: 0.55))
        XCTAssertEqual(a.time, 0.5, accuracy: 1e-9)
        let b = try XCTUnwrap(ring.frame(at: 0.95))
        XCTAssertEqual(b.time, 0.9, accuracy: 1e-9)
        XCTAssertGreaterThan(b.serial, a.serial)
        ring.setEnabled(false)
        XCTAssertNil(ring.frame(at: 1))
    }
}
