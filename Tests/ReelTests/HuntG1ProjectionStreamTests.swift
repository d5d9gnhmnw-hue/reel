import AppKit
import XCTest
@testable import Reel

/// Lane G1: a remembered 360 choice for a network video (nothing is detected for a stream, so the remembered choice is all there is).
@MainActor
final class HuntG1ProjectionStreamTests: XCTestCase {
    private var savedDefaults: UserDefaults!
    private var server: StubServer!

    override func setUpWithError() throws {
        savedDefaults = ProjectionMemory.defaults
        ProjectionMemory.defaults = MemoryDefaults()
        server = try StubServer()
    }

    override func tearDown() {
        server?.stop()
        ProjectionMemory.defaults = savedDefaults
    }

    private func wait(_ timeout: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
    }

    private func reopen(engine mode: EngineSelector.Mode) async throws {
        let data = try Data(contentsOf: ProjectionDetectionTests.fixture("proj-equirect360-plain.mp4"))
        server.serve("/clip.mp4", data: data)
        let url = server.base("/clip.mp4")
        ProjectionMemory.save(RememberedProjection(setup: ProjectionSetup(kind: .equirect360)), for: url)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = true
        prefs.engineMode = mode
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.volume = 0
        model.open(url, autoplay: false)
        await wait { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the stream did not open")
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertTrue(model.projection.isActive, "the remembered choice is used")
        let source = try XCTUnwrap(model.engine?.projectionSource)
        var frame: ProjectionFrame?
        await wait(8) { frame = source.projectionFrame(); return frame != nil }
        XCTAssertNotNil(frame, "the \(model.engineKind.map { "\($0)" } ?? "?") engine hands the projection view a picture (without one the window is black)")
    }

    func testARememberedProjectionOfAStreamGetsPicturesFromTheExtendedEngine() async throws { try await reopen(engine: .extended) }

    /// The native engine with a web address. AVFoundation in the test process refuses http (the model would fall back to the extended engine), so
    /// the engine plays the local copy and the controller is told the web address, which is what decides whether anything is detected.
    func testARememberedProjectionOfAStreamGetsPicturesFromTheNativeEngine() async throws {
        let file = try ProjectionDetectionTests.fixture("proj-equirect360-plain.mp4")
        let web = server.base("/clip.mp4")
        ProjectionMemory.save(RememberedProjection(setup: ProjectionSetup(kind: .equirect360)), for: web)
        let engine = NativeEngine(url: file, info: try MediaProbe.open(file, interrupt: IOInterruptToken()).info)
        defer { engine.shutdown() }
        let controller = ProjectionController()
        controller.rememberChoices = { true }
        controller.engineStarted(engine, url: web)
        engine.load()
        XCTAssertTrue(controller.isActive, "the remembered choice is used")
        let source = try XCTUnwrap(engine.projectionSource)
        var frame: ProjectionFrame?
        await wait(8) { frame = source.projectionFrame(); return frame != nil }
        XCTAssertNotNil(frame, "the native engine hands the projection view a picture (without one the window is black)")
    }
}
