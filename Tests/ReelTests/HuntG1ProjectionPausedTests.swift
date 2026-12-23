import AppKit
import XCTest
@testable import Reel

/// Lane G1: the projection view while paused, in a real window on a real display link.
@MainActor
final class HuntG1ProjectionPausedTests: XCTestCase {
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

    /// A paused 360 view of `url` in a real window, drawn once and asleep again.
    private func shown(_ url: URL, engine mode: EngineSelector.Mode, expect: EngineKind) throws -> (model: PlayerModel, window: NSWindow, host: LayerHostView) {
        try skipIfScreenIsLocked()
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        prefs.engineMode = mode
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == expect, "did not open on the \(expect) engine")
        model.projection.choose(kind: .equirect360)
        let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        host.hostedLayer = model.engine?.layer
        host.setProjection(model.projection)
        host.layoutSubtreeIfNeeded()
        let start = ProjectionDiagnostics.shared.snapshot.draws
        spin(8) { ProjectionDiagnostics.shared.snapshot.draws > start }
        try reelSkipUnless(ProjectionDiagnostics.shared.snapshot.draws > start, "the window never got a drawable")
        spin(1.5)
        return (model, window, host)
    }

    private func ticksPerSecond() -> Int {
        let before = ProjectionDiagnostics.shared.snapshot.ticks
        spin(2)
        return (ProjectionDiagnostics.shared.snapshot.ticks - before) / 2
    }

    /// The sound goes on after the pictures end: paused out there, a seek never gets its picture. The link must still go to sleep.
    func testAPausedSeekToSoundWithoutAPictureLetsTheLinkSleep() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("g1-sound-past-picture.mkv", ["-map", "0:v", "-map", "1:a", "-vf", "trim=duration=5", "-c:v", "libx264",
                                                                 "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 40)
        let saved = ProjectionLayerView.longestSeekWait
        ProjectionLayerView.longestSeekWait = 3
        defer { ProjectionLayerView.longestSeekWait = saved }
        let (model, window, host) = try shown(url, engine: .extended, expect: .extended)
        defer { host.setProjection(nil); window.close(); model.shutdown() }
        model.seek(to: 20)
        spin(10)
        let rate = ticksPerSecond()
        XCTAssertLessThan(rate, 5, "a paused picture that will never come must not keep the display link ticking (\(rate) ticks a second)")
    }

    /// Next Frame on the last picture waits for a picture that cannot come. The next slow seek still has to be shown.
    func testASlowSeekAfterAStepOnTheLastPictureRedraws() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try Fixtures.make("g1-long-gop-sound-tail.mp4", ["-map", "0:v", "-map", "1:a", "-vf", "trim=duration=20", "-c:v", "libx264", "-preset", "ultrafast",
                                                                   "-crf", "30", "-g", "1000", "-keyint_min", "1000", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
                                                                   "-s", "3840x1920", "-c:a", "aac"], seconds: 20.3)
        let saved = ProjectionLayerView.longestSeekWait
        ProjectionLayerView.longestSeekWait = 12
        defer { ProjectionLayerView.longestSeekWait = saved }
        let (model, window, host) = try shown(url, engine: .native, expect: .native)
        defer { host.setProjection(nil); window.close(); model.shutdown() }
        let native = try XCTUnwrap(model.engine as? NativeEngine)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        model.seek(to: 19.99)
        spin(30) { !source.projectionSeekPending && native.currentTime > 19.9 }
        spin(3)
        model.stepFrame(forward: true)
        try reelSkipUnless(native.awaitingSteppedPicture, "the step was not taken for one that brings a picture")
        spin(14)
        model.seek(to: 15)
        spin(30) { !source.projectionSeekPending && abs(native.currentTime - 15) < 0.1 }
        spin(6)
        let drawn = ProjectionDiagnostics.shared.lastDrawing.serial
        let newest = try XCTUnwrap(source.projectionFrame())
        print("g1 step at the end: drawn \(drawn), newest \(newest.serial) at \(newest.time)")
        XCTAssertEqual(newest.time, 15, accuracy: 0.1)
        XCTAssertEqual(drawn, newest.serial, "the window shows the picture at the new place")
    }

    /// A 4K-wide panorama with one key picture at the start, so an exact seek near the end has to decode the whole file first (as long-GOP
    /// camera files do) and takes well over the half second the display link stays awake after it is woken.
    private func longGOPFile() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        return try Fixtures.make("g1-long-gop-360.mp4", ["-map", "0:v", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "30", "-g", "1000",
                                                         "-keyint_min", "1000", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-s", "3840x1920"], seconds: 20)
    }

    func testAPausedSeekThatTakesAWhileStillRedrawsTheProjectedPicture() throws {
        try pausedSeek(engine: .automatic, expect: .native)
    }

    func testAPausedSeekOnTheExtendedEngineAlsoRedraws() throws {
        try pausedSeek(engine: .extended, expect: .extended)
    }

    func testAPausedStepBackStillRedraws() throws {
        try pausedSeek(engine: .automatic, expect: .native, thenStepBack: true)
    }

    private func pausedSeek(engine mode: EngineSelector.Mode, expect: EngineKind, thenStepBack: Bool = false) throws {
        try skipIfScreenIsLocked()
        let url = try longGOPFile()
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.rememberTracks = false
        prefs.engineMode = mode
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == expect, "did not open on the \(expect) engine")
        model.projection.choose(kind: .equirect360)
        XCTAssertTrue(model.projection.isActive)

        let host = LayerHostView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { host.setProjection(nil); window.close() }
        host.hostedLayer = model.engine?.layer
        host.setProjection(model.projection)
        host.layoutSubtreeIfNeeded()

        let diagnostics = ProjectionDiagnostics.shared
        let drawsAtStart = diagnostics.snapshot.draws
        spin(8) { diagnostics.snapshot.draws > drawsAtStart }
        try reelSkipUnless(diagnostics.snapshot.draws > drawsAtStart, "the window never got a drawable")
        // Let the display link go to sleep on the first picture.
        var ticks = -1
        spin(6) {
            let now = diagnostics.snapshot.ticks
            if now == ticks { return true }
            ticks = now
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            return false
        }

        let started = Date()
        model.seek(to: 19.5)
        let source = try XCTUnwrap(model.engine?.projectionSource)
        spin(20) { source.projectionSeekPending == false && (model.engine?.currentTime ?? 0) > 19 }
        spin(6)
        if thenStepBack {
            let before = model.engine?.currentTime ?? 0
            let stepStarted = Date()
            model.stepFrame(forward: false)
            spin(20) { (model.engine?.currentTime ?? before) < before - 0.01 }
            print("g1 step back took \(Date().timeIntervalSince(stepStarted)) s from \(before) to \(model.engine?.currentTime ?? -1)")
            spin(3)
        }
        let drawn = diagnostics.lastDrawing.serial
        let newest = try XCTUnwrap(source.projectionFrame())
        print("g1 paused seek: took \(Date().timeIntervalSince(started)) s; drawn serial \(drawn), newest serial \(newest.serial) at \(newest.time)")
        XCTAssertGreaterThan(newest.time, thenStepBack ? 19.4 : 19, "the engine has the picture at the new place")
        XCTAssertEqual(drawn, newest.serial, "the window shows the picture at the new place, not the one from before the seek")
    }
}
