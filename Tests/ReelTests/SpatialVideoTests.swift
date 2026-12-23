import AppKit
import CoreMedia
import XCTest
@testable import Reel

/// Spatial video (MV-HEVC): the file holds a left and a right view as two pictures of one frame. The generated fixture
/// (tools/make-spatial-fixture.swift) has a red-ish left eye and a blue-ish right eye, so every mode can be told apart by its colors.
@MainActor
final class SpatialVideoTests: XCTestCase {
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

    private func makeModel(engine: EngineSelector.Mode = .automatic) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = engine
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = true
        return PlayerModel(preferences: prefs)
    }

    private func fixture() throws -> URL { try ProjectionDetectionTests.fixture("spatial-mvhevc.mov") }

    private func open(_ model: PlayerModel, expect: EngineKind = .native) throws {
        let url = try fixture()
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready && model.projection.hasTwoViews }
        try reelSkipUnless(model.status == .ready, "the spatial fixture did not open")
        try reelSkipUnless(model.engineKind == expect, "the spatial fixture did not open on the \(expect) engine")
    }

    // MARK: Detection and rules

    func testTheSpatialFixtureIsDetectedAsTwoViewsAndStaysAFlatLeftEyeByDefault() throws {
        let tags = try XCTUnwrap(MP4Tags.read(try fixture()))
        XCTAssertTrue(tags.hasLayerConfig, "the sample entry has an lhvC box")
        XCTAssertTrue(tags.hasSeparateEyeLayers)
        let found = ProjectionDetector.detect(url: try fixture(), width: 640, height: 360)
        XCTAssertEqual(found.setup.layout, .multiView)
        XCTAssertEqual(found.setup.view, .leftEye)
        XCTAssertEqual(found.setup.kind, .flat)
        XCTAssertFalse(found.setup.rendersThroughProjection, "the left view alone is the ordinary picture: no renderer, no second decode")
        XCTAssertFalse(found.setup.needsSecondView)
        XCTAssertTrue(found.source?.contains("MV-HEVC") ?? false)
    }

    func testWhichSetupsNeedTheSecondView() {
        var s = ProjectionSetup(kind: .flat, layout: .multiView, view: .leftEye)
        XCTAssertFalse(s.needsSecondView)
        for view in [StereoView.rightEye, .anaglyphRedCyan, .anaglyphGreenMagenta, .sideBySide, .topBottom] {
            s.view = view
            XCTAssertTrue(s.rendersThroughProjection, "\(view)")
            XCTAssertTrue(s.needsSecondView, "\(view)")
        }
        s.view = .leftEye; s.swapEyes = true
        XCTAssertTrue(s.needsSecondView, "swapped eyes show the right view as the left")
        XCTAssertFalse(ProjectionSetup(kind: .flat, layout: .sideBySide, view: .rightEye).needsSecondView, "packed 3D has one picture")
    }

    func testTheShapeOfEachOutputMode() {
        var s = ProjectionSetup(kind: .flat, layout: .multiView, view: .rightEye)
        // One eye is the whole decoded picture; the output modes put two of them next to or over each other.
        XCTAssertEqual(s.displaySize(frameWidth: 1920, frameHeight: 1080), CGSize(width: 1920, height: 1080))
        s.view = .sideBySide
        XCTAssertEqual(s.displaySize(frameWidth: 1920, frameHeight: 1080), CGSize(width: 3840, height: 1080))
        s.view = .topBottom
        XCTAssertEqual(s.displaySize(frameWidth: 1920, frameHeight: 1080), CGSize(width: 1920, height: 2160))
        XCTAssertEqual(s.eyeAspect(frameWidth: 1080, frameHeight: 1080), 1, "a square eye is not mistaken for half of a wide frame")
        XCTAssertFalse(s.isHalfResolution(frameWidth: 1920, frameHeight: 1080))
    }

    // MARK: Both views through the native engine and the renderer

    /// Waits for the native source to hand out a pair.
    private func pair(_ model: PlayerModel) throws -> ProjectionFrame {
        var frame: ProjectionFrame?
        spin(10) {
            frame = model.engine?.projectionSource?.projectionFrame()
            return frame?.second != nil
        }
        return try XCTUnwrap(frame, "no picture arrived")
    }

    private func mean(_ image: ProjectionRenderer.Image, x: Int, y: Int) -> (r: Double, g: Double, b: Double) { image.pixel(x: x, y: y) }

    func testBothViewsArriveAsSeparatePicturesAndEveryModeDrawsTheRightOnes() throws {
        let model = makeModel(); defer { model.shutdown() }
        try open(model)
        model.projection.choose(view: .rightEye)
        let frame = try pair(model)
        let second = try XCTUnwrap(frame.second, "the right view arrived with the left one")
        XCTAssertEqual(CVPixelBufferGetWidth(second), CVPixelBufferGetWidth(frame.buffer))
        XCTAssertEqual(CVPixelBufferGetHeight(second), CVPixelBufferGetHeight(frame.buffer))
        let renderer = try ProjectionRenderer()
        func render(_ view: StereoView, swap: Bool = false, w: Int = 320, h: Int = 180) throws -> ProjectionRenderer.Image {
            var setup = ProjectionSetup(kind: .flat, layout: .multiView, view: view)
            setup.swapEyes = swap
            return try XCTUnwrap(renderer.renderImage(of: frame.buffer, second: frame.second, setup: setup, look: .home, width: w, height: h))
        }
        let left = try render(.leftEye), right = try render(.rightEye)
        let l = mean(left, x: 160, y: 90), r = mean(right, x: 160, y: 90)
        XCTAssertGreaterThan(l.r, l.b + 0.1, "the left eye is red-ish: \(l)")
        XCTAssertGreaterThan(r.b, r.r + 0.1, "the right eye is blue-ish: \(r)")
        // Swapped eyes show the other view.
        let swapped = mean(try render(.leftEye, swap: true), x: 160, y: 90)
        XCTAssertGreaterThan(swapped.b, swapped.r + 0.1, "swapped: the left slot shows the right view \(swapped)")
        // Side by side: left view in the left half, right view in the right half.
        let sbs = try render(.sideBySide, w: 640, h: 180)
        let a = mean(sbs, x: 160, y: 90), b = mean(sbs, x: 480, y: 90)
        XCTAssertGreaterThan(a.r, a.b + 0.1); XCTAssertGreaterThan(b.b, b.r + 0.1)
        // Top and bottom: left view on top, right view below.
        let tb = try render(.topBottom, w: 320, h: 360)
        let top = mean(tb, x: 160, y: 90), bottom = mean(tb, x: 160, y: 270)
        XCTAssertGreaterThan(top.r, top.b + 0.1, "top \(top)"); XCTAssertGreaterThan(bottom.b, bottom.r + 0.1, "bottom \(bottom)")
        // Anaglyph red/cyan: the left view lands in red, the right view in green and blue, so the mix has both.
        let ana = mean(try render(.anaglyphRedCyan), x: 160, y: 90)
        XCTAssertGreaterThan(ana.r, 0.08, "anaglyph has the left view in red \(ana)")
        XCTAssertGreaterThan(ana.b, 0.08, "and the right view in blue \(ana)")
    }

    func testChoosingTheRightEyeStartsTheSecondViewAndGoingBackStopsIt() throws {
        let model = makeModel(); defer { model.shutdown() }
        try open(model)
        let rows0 = model.projection.statisticsRows
        XCTAssertTrue(rows0.contains { $0.label == "Spatial video" && $0.value.contains("left view only") }, "\(rows0)")
        XCTAssertFalse(model.projection.isActive, "nothing extra runs while the left view is shown")
        model.projection.choose(view: .rightEye)
        XCTAssertTrue(model.projection.isActive)
        _ = try pair(model)
        spin(1.0)
        let rows1 = model.projection.statisticsRows
        XCTAssertTrue(rows1.contains { $0.label == "Spatial video" && $0.value.contains("pairs/s") && $0.value.contains("VideoToolbox") }, "\(rows1)")
        XCTAssertTrue(rows1.contains { $0.label == "Projection" && $0.value.contains("right eye") })
        model.projection.choose(view: .leftEye)
        XCTAssertFalse(model.projection.isActive, "back to the left view: the renderer and the second decode are off again")
        XCTAssertTrue(model.projection.statisticsRows.contains { $0.value.contains("left view only") })
    }

    func testThePairKeepsComingWhilePlayingAndAPausedPairIsNotRedrawn() throws {
        let model = makeModel(); defer { model.shutdown() }
        try open(model)
        model.projection.choose(view: .sideBySide)
        var serials = Set<Int>()
        model.play()
        spin(3) {
            if let f = model.engine?.projectionSource?.projectionFrame(), f.second != nil { serials.insert(f.serial) }
            return serials.count >= 12
        }
        XCTAssertGreaterThanOrEqual(serials.count, 12, "new pairs arrive while playing")
        model.pause()
        spin(0.6)
        let held = model.engine?.projectionSource?.projectionFrame()
        spin(0.5)
        XCTAssertEqual(model.engine?.projectionSource?.projectionFrame()?.serial, held?.serial, "paused: the same pair, no new picture number")
        let atPause = model.currentTime
        model.seek(to: max(0, atPause - 0.6))
        var moved = false
        spin(3) { moved = model.engine?.projectionSource?.projectionFrame().map { $0.serial != held?.serial && $0.second != nil } ?? false; return moved }
        XCTAssertTrue(moved, "a seek while paused brings a new pair")
    }

    func testTheChoiceIsRememberedForTheVideo() throws {
        let model = makeModel()
        try open(model)
        model.projection.choose(view: .anaglyphRedCyan)
        model.shutdown()
        let again = makeModel(); defer { again.shutdown() }
        try open(again)
        XCTAssertEqual(again.projection.setup.view, .anaglyphRedCyan)
        XCTAssertEqual(again.projection.setup.layout, .multiView)
        XCTAssertTrue(again.projection.isManual)
        again.projection.useDetected()
        XCTAssertEqual(again.projection.setup.view, .leftEye)
    }

    func testTheTwoViewLayoutIsOnlyOfferedForAFileWithTwoViews() throws {
        let model = makeModel(); defer { model.shutdown() }
        try open(model)
        XCTAssertTrue(model.projection.hasTwoViews)
        let flat = makeModel(); defer { flat.shutdown() }
        let url = try ProjectionDetectionTests.fixture("pattern-h264-aac.mp4")
        flat.open(url, autoplay: false)
        spin(10) { flat.status == .ready }
        XCTAssertFalse(flat.projection.hasTwoViews)
        XCTAssertTrue(flat.projection.statisticsRows.isEmpty)
    }

    // MARK: The Extended engine

    func testTheExtendedEngineDecodesBothViewsInSoftwareAndTheHardwarePathReturnsWhenOff() throws {
        let model = makeModel(engine: .extended); defer { model.shutdown() }
        try open(model, expect: .extended)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        XCTAssertTrue(source.providesTwoViews)
        XCTAssertTrue(model.projection.statisticsRows.contains { $0.value.contains("left view only") })
        // Wait for the first hardware picture: a switch that beats it counts only software pictures, and "hardware" then stays false for good.
        spin(12) { (model.engine as? HybridEngine)?.usesHardwareDecoding == true }
        XCTAssertEqual((model.engine as? HybridEngine)?.usesHardwareDecoding, true, "the left view starts on the hardware decoder")
        model.projection.choose(view: .rightEye)
        var frame: ProjectionFrame?
        spin(12) {
            frame = source.projectionFrame()
            return frame?.second != nil
        }
        let shown = try XCTUnwrap(frame, "no picture arrived")
        let second = try XCTUnwrap(shown.second, "the second view arrived with the first")
        let renderer = try ProjectionRenderer()
        func color(_ view: StereoView) throws -> (r: Double, g: Double, b: Double) {
            let image = try XCTUnwrap(renderer.renderImage(of: shown.buffer, second: second, setup: ProjectionSetup(kind: .flat, layout: .multiView, view: view), look: .home, width: 160, height: 90))
            return image.pixel(x: 80, y: 45)
        }
        let l = try color(.leftEye), r = try color(.rightEye)
        XCTAssertGreaterThan(l.r, l.b + 0.1, "left is red-ish \(l)")
        XCTAssertGreaterThan(r.b, r.r + 0.1, "right is blue-ish \(r)")
        spin(1.0)
        XCTAssertTrue(model.projection.statisticsRows.contains { $0.label == "Spatial video" && $0.value.contains("software") && $0.value.contains("pairs") }, "\(model.projection.statisticsRows)")
        // Changing between two-view modes keeps counting (it once started over and said it was waiting).
        model.projection.choose(view: .sideBySide)
        spin(0.5)
        XCTAssertFalse(model.projection.statisticsRows.contains { $0.value.contains("waiting for the first pair") }, "\(model.projection.statisticsRows)")
        model.projection.choose(view: .leftEye)
        spin(2.0)
        XCTAssertFalse(model.projection.isActive)
        let hardware: Bool? = (model.engine as? HybridEngine)?.usesHardwareDecoding
        XCTAssertNotEqual(hardware, false, "back on the left view the hardware decoder is used again")
    }

    func testTheExtendedEngineKeepsPlayingAndSeekingInTwoViewMode() throws {
        let model = makeModel(engine: .extended); defer { model.shutdown() }
        try open(model, expect: .extended)
        model.projection.choose(view: .sideBySide)
        model.play()
        spin(3) { model.currentTime > 0.6 }
        XCTAssertGreaterThan(model.currentTime, 0.4, "plays in two-view mode")
        let source = try XCTUnwrap(model.engine?.projectionSource)
        model.seek(to: 0.3)
        var pair: ProjectionFrame?
        spin(6) { pair = source.projectionFrame(); return pair?.second != nil && pair!.time < 1.0 }
        XCTAssertNotNil(pair?.second, "pairs come again after a seek")
    }

    // MARK: Paused cost

    /// A paused spatial video (right eye, through the renderer) costs what a paused flat video does: the display link sleeps. Run through the real
    /// binary in a real window, on both engines, so the wakeups are the process's own.
    func testAPausedSpatialVideoStaysAsleepOnBothEngines() async throws {
        try skipIfScreenIsLocked()
        let url = try fixture()
        let binary = Bundle(for: SpatialVideoTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        _ = try XCTUnwrap(FileManager.default.isExecutableFile(atPath: binary.path) ? binary : nil, "build the Reel product first")
        for engine in [[], ["--extended"]] as [[String]] {
            let label = engine.isEmpty ? "system player" : "Extended engine"
            let out: String = try await Task.detached {
                let process = Process()
                process.executableURL = binary
                process.arguments = ["--spatial-report", url.path, "1.0"] + engine
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                try process.run()
                let killer = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                killer.cancel()
                return String(decoding: data, as: UTF8.self)
            }.value
            let line = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("Right Eye, paused") }, "\(label): \(out)")
            let wake = try XCTUnwrap(line.components(separatedBy: "·").dropFirst(2).first.flatMap { Double($0.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") }, String(line))
            print("paused spatial video, \(label): \(wake) wakeups a second")
            XCTAssertLessThan(wake, 20, "\(label): a paused picture must not tick at the display's rate (\(line))")
            let drawn = try XCTUnwrap(line.components(separatedBy: "·").first { $0.contains("drawn/s") }, String(line))
            XCTAssertTrue(drawn.contains(" 0 drawn/s"), "\(label): nothing is drawn while paused (\(drawn))")
        }
    }
}
