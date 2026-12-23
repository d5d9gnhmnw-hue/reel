import AppKit
import XCTest
@testable import Reel

/// Hunt H2: a closed player window lets go of its model, controller, window and engine (mini or not, with a file or empty).
@MainActor
final class HuntH2WindowLeakTests: XCTestCase {
    private final class Refs {
        weak var model: PlayerModel?
        weak var controller: PlayerWindowController?
        weak var window: NSWindow?
        weak var engine: AnyObject?
    }

    private func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func openAndClose(_ file: URL?, mini: Bool, play: Bool) throws -> Refs {
        let refs = Refs()
        let prefs = Preferences(defaults: MemoryDefaults())
        try autoreleasepool {
            let model = PlayerModel(preferences: prefs)
            let controller = PlayerWindowController(model: model)
            refs.model = model; refs.controller = controller; refs.window = controller.window
            controller.window?.orderFrontRegardless()
            if let file {
                model.isMuted = true
                model.open(file, autoplay: play)
                let end = Date().addingTimeInterval(40)
                while Date() < end, model.status != .ready { spin(0.05) }
                try reelSkipUnless(model.status == .ready, "fixture did not load")
                refs.engine = model.engine
                if play { spin(0.5) }
            }
            if mini { controller.enterMiniPlayer(preferences: prefs); spin(0.2); controller.exitMiniPlayer() }
            spin(0.2)
            controller.window?.close()
        }
        let end = Date().addingTimeInterval(8)
        while Date() < end, refs.model != nil || refs.controller != nil || refs.window != nil || refs.engine != nil { autoreleasepool { spin(0.1) } }
        return refs
    }

    private func check(_ refs: Refs, _ what: String) {
        XCTAssertNil(refs.controller, "\(what): the window controller is still alive")
        XCTAssertNil(refs.model, "\(what): the player model is still alive")
        XCTAssertNil(refs.window, "\(what): the window is still alive")
        XCTAssertNil(refs.engine, "\(what): the engine is still alive")
    }

    private func video(_ name: String, _ args: [String]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, args, seconds: 6)
    }

    func testAnEmptyWindowIsReleased() throws {
        check(try openAndClose(nil, mini: false, play: false), "empty")
    }

    func testAnEmptyWindowThatWentMiniIsReleased() throws {
        check(try openAndClose(nil, mini: true, play: false), "empty mini")
    }

    func testAWindowWithAProjectedVideoFreesItsProjectionViewAndDisplayLink() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/proj-equirect360.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: file.path), "projection fixture missing")
        let before = ProjectionDiagnostics.shared.snapshot
        check(try openAndClose(file, mini: false, play: true), "360")
        let after = ProjectionDiagnostics.shared.snapshot
        XCTAssertGreaterThan(after.viewsCreated, before.viewsCreated, "the window never drew a projection, so this proves nothing")
        XCTAssertEqual(after.viewsFreed - before.viewsFreed, after.viewsCreated - before.viewsCreated, "projection views are still alive")
        XCTAssertEqual(after.linksInvalidated - before.linksInvalidated, after.linksStarted - before.linksStarted, "display links are still running")
    }

    /// The AirPlay button's route detection (costly for power) is counted by the control bar's appear and disappear.
    func testClosedWindowsStopWatchingForAirPlayRoutes() throws {
        let before = AirPlayRoutes.shared.watcherCount
        let file = try video("h2-routes.mkv", ["-c:v", "mpeg4", "-c:a", "aac"])
        for _ in 0..<4 { check(try openAndClose(file, mini: false, play: true), "routes") }
        XCTAssertEqual(AirPlayRoutes.shared.watcherCount, before, "closed windows still count as watching")
    }

    func testAWindowWithAnExtendedEngineFileIsReleased() throws {
        check(try openAndClose(video("h2-leak.mkv", ["-c:v", "mpeg4", "-c:a", "aac"]), mini: false, play: true), "mkv")
    }

    func testAWindowWithANativeEngineFileThatWentMiniIsReleased() throws {
        check(try openAndClose(video("h2-leak.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"]), mini: true, play: true), "mp4 mini")
    }
}
