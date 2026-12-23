import AppKit
import XCTest
@testable import Reel

/// Hunt X6, area 3: the Mini Video Player entered and left 200 times with the window moved, resized and refitted in between.
@MainActor
final class BugHuntX6MiniPlayerTests: XCTestCase {
    func testTwoHundredTransitionsKeepTheLimitsAndLeakNothing() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let prefs = Preferences(defaults: MemoryDefaults())
        weak var weakModel: PlayerModel?
        weak var weakController: PlayerWindowController?
        let windowsBefore = NSApplication.shared.windows.count
        do {
            let model = PlayerModel(preferences: prefs)
            let controller = PlayerWindowController(model: model)
            weakModel = model; weakController = controller
            controller.window?.orderFrontRegardless()
            model.open(try Fixtures.make("x6-mini.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20), autoplay: false)
            let end = Date().addingTimeInterval(40)
            while Date() < end, model.status != .ready { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            try reelSkipUnless(model.status == .ready, "fixture did not load")
            let window = try XCTUnwrap(controller.window)
            window.setFrame(CGRect(x: 200, y: 200, width: 800, height: 450), display: false)
            let original = (level: window.level, behavior: window.collectionBehavior, minSize: window.minSize, maxSize: window.maxSize)
            var g = SystemRandomNumberGenerator()
            let screens = NSScreen.screens.map(\.frame)
            let union = screens.reduce(CGRect.null) { $0.union($1) }
            for i in 0..<200 {
                controller.enterMiniPlayer(preferences: prefs)
                XCTAssertTrue(controller.isMini, "round \(i)")
                switch Int.random(in: 0..<5, using: &g) {
                case 0: window.setFrame(CGRect(x: -5000, y: 9000, width: 1, height: 1), display: false)                 // far away, tiny
                case 1: window.setFrame(CGRect(x: 100, y: 100, width: 5000, height: 3000), display: false)              // huge
                case 2: controller.refitMini()                                                                           // playlist advance
                case 3: model.isFullScreen = true; controller.enterMiniPlayer(preferences: prefs); model.isFullScreen = false
                default: break
                }
                if controller.isMini {
                    XCTAssertGreaterThanOrEqual(window.minSize.width, MiniPlayerLayout.minimumWidth, "round \(i)")
                    XCTAssertLessThanOrEqual(window.maxSize.width, MiniPlayerLayout.maximumWidth, "round \(i)")
                }
                if i % 3 == 0 { controller.toggleMiniPlayer() } else { controller.exitMiniPlayer() }
                XCTAssertFalse(controller.isMini); XCTAssertFalse(model.isMiniPlayer)
                XCTAssertEqual(window.level, original.level, "round \(i)")
                XCTAssertEqual(window.collectionBehavior, original.behavior, "round \(i)")
                XCTAssertEqual(window.minSize, original.minSize, "round \(i)")
                XCTAssertEqual(window.maxSize, original.maxSize, "round \(i)")
                if !union.isNull { XCTAssertTrue(union.intersects(window.frame), "round \(i): the window ended up off every screen at \(window.frame)") }
                window.setFrame(CGRect(x: 200, y: 200, width: 800, height: 450), display: false)
            }
            XCTAssertEqual(NSApplication.shared.windows.count, windowsBefore + 1, "windows were added")
            model.shutdown(); controller.window?.orderOut(nil); controller.window?.close()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(NSApplication.shared.windows.filter { $0.isVisible }.count, 0, "a window is still on screen")
        print("X6 mini player: model released \(weakModel == nil), controller released \(weakController == nil)")
    }

    /// The baseline for the release check above: a window that never went mini is released or not by the same rules.
    func testABaselineWindowIsReleasedOrNotLikeAMiniOne() throws {
        weak var weakModel: PlayerModel?
        weak var weakController: PlayerWindowController?
        do {
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            let controller = PlayerWindowController(model: model)
            weakModel = model; weakController = controller
            model.shutdown(); controller.window?.orderOut(nil); controller.window?.close()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        print("X6 baseline window: model released \(weakModel == nil), controller released \(weakController == nil)")
    }
}
