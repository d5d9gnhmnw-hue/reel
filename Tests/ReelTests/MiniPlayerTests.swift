import AppKit
import XCTest
@testable import Reel

// Lane U: View ▸ Mini Player. The arithmetic is tested without a window; the mode itself with a real window and player on a generated fixture
// (the window is ordered front but nothing is read from the screen, so it runs with the screen locked too).

@MainActor
final class MiniPlayerLayoutTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 25, width: 1920, height: 1055)

    func testParksInEachCornerWithTheMargin() {
        let aspect = CGSize(width: 16, height: 9)
        let margin = MiniPlayerLayout.margin
        let br = MiniPlayerLayout.frame(width: nil, aspect: aspect, corner: .bottomRight, in: screen)
        XCTAssertEqual(br.width, 320); XCTAssertEqual(br.height, 180)
        XCTAssertEqual(br.maxX, screen.maxX - margin); XCTAssertEqual(br.minY, screen.minY + margin)
        let tl = MiniPlayerLayout.frame(width: nil, aspect: aspect, corner: .topLeft, in: screen)
        XCTAssertEqual(tl.minX, screen.minX + margin); XCTAssertEqual(tl.maxY, screen.maxY - margin)
        let tr = MiniPlayerLayout.frame(width: nil, aspect: aspect, corner: .topRight, in: screen)
        XCTAssertEqual(tr.maxX, screen.maxX - margin); XCTAssertEqual(tr.maxY, screen.maxY - margin)
        let bl = MiniPlayerLayout.frame(width: nil, aspect: aspect, corner: .bottomLeft, in: screen)
        XCTAssertEqual(bl.minX, screen.minX + margin); XCTAssertEqual(bl.minY, screen.minY + margin)
        for frame in [br, tl, tr, bl] { XCTAssertTrue(screen.contains(frame)) }
    }

    func testWidthIsKeptBetweenTheLeastAndMost() {
        let aspect = CGSize(width: 16, height: 9)
        XCTAssertEqual(MiniPlayerLayout.width(requested: 10, aspect: aspect, in: screen), MiniPlayerLayout.minimumWidth)
        XCTAssertEqual(MiniPlayerLayout.width(requested: 5000, aspect: aspect, in: screen), MiniPlayerLayout.maximumWidth)
        for bad in [CGFloat.nan, .infinity, -.infinity, -5, 0] {
            XCTAssertEqual(MiniPlayerLayout.width(requested: bad, aspect: aspect, in: screen), MiniPlayerLayout.defaultWidth, "\(bad)")
        }
        XCTAssertEqual(MiniPlayerLayout.width(requested: nil, aspect: aspect, in: screen), MiniPlayerLayout.defaultWidth)
    }

    func testAnyShapeAndAnyScreenGivesAFrameThatIsOnTheScreen() {
        let shapes: [CGSize] = [CGSize(width: 16, height: 9), CGSize(width: 9, height: 16), CGSize(width: 1, height: 1), CGSize(width: 21, height: 9),
                                CGSize(width: 0, height: 0), CGSize(width: -3, height: 4), CGSize(width: CGFloat.nan, height: 5), CGSize(width: 1000, height: 1),
                                CGSize(width: 1, height: 1000), CGSize(width: CGFloat.infinity, height: 1)]
        let screens = [screen, CGRect(x: -1440, y: 0, width: 1440, height: 875), CGRect(x: 0, y: 0, width: 800, height: 600), CGRect(x: 2000, y: -300, width: 640, height: 480)]
        for shape in shapes {
            for scr in screens {
                for corner in MiniCorner.allCases {
                    let frame = MiniPlayerLayout.frame(width: 320, aspect: shape, corner: corner, in: scr)
                    XCTAssertTrue(scr.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(shape) \(scr) \(corner) -> \(frame)")
                    XCTAssertTrue(frame.width.isFinite && frame.height.isFinite && frame.height > 0)
                }
            }
        }
    }

    func testATallVideoStaysWithinHalfTheScreenHeight() {
        let frame = MiniPlayerLayout.frame(width: 640, aspect: CGSize(width: 9, height: 16), corner: .bottomRight, in: screen)
        XCTAssertLessThanOrEqual(frame.height, screen.height * MiniPlayerLayout.screenShare + 1)
    }

    func testTheNearestCornerFollowsTheWindowCenter() {
        let box = CGRect(x: 0, y: 0, width: 1000, height: 800)
        XCTAssertEqual(MiniPlayerLayout.corner(of: CGRect(x: 10, y: 10, width: 100, height: 60), in: box), .bottomLeft)
        XCTAssertEqual(MiniPlayerLayout.corner(of: CGRect(x: 850, y: 10, width: 100, height: 60), in: box), .bottomRight)
        XCTAssertEqual(MiniPlayerLayout.corner(of: CGRect(x: 10, y: 700, width: 100, height: 60), in: box), .topLeft)
        XCTAssertEqual(MiniPlayerLayout.corner(of: CGRect(x: 850, y: 700, width: 100, height: 60), in: box), .topRight)
    }

    func testTheScreenWithMostOfTheWindowWins() {
        let a = CGRect(x: 0, y: 0, width: 1000, height: 800), b = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        XCTAssertEqual(MiniPlayerLayout.screen(for: CGRect(x: 1100, y: 100, width: 300, height: 200), among: [a, b], main: a), b)
        XCTAssertEqual(MiniPlayerLayout.screen(for: CGRect(x: 5000, y: 5000, width: 300, height: 200), among: [a, b], main: a), a)
        XCTAssertEqual(MiniPlayerLayout.screen(for: .zero, among: [], main: a), a)
    }

    /// The control bar keeps play, the two skips and full screen at the least width, so the small window is still operable and nothing is clipped.
    func testTheBarKeepsTheEssentialsAtTheLeastWidth() {
        let inner = ControlBarLayout.innerWidth(container: MiniPlayerLayout.minimumWidth)
        let plan = ControlBarLayout.plan(innerWidth: inner, hasTracks: true)
        for item in [ControlBarLayout.Item.playPause, .skipBack, .skipForward] { XCTAssertTrue(plan.visible.contains(item), "\(item) must stay on the bar at \(MiniPlayerLayout.minimumWidth) pt") }
        XCTAssertFalse(plan.showsTitle)
        // The plan is a function of the width only: asking again after any click gives the same answer.
        XCTAssertEqual(plan, ControlBarLayout.plan(innerWidth: inner, hasTracks: true))
    }

    func testStoredPlaceSurvivesWrongTypes() {
        let defaults = MemoryDefaults()
        let prefs = Preferences(defaults: defaults)
        XCTAssertNil(prefs.miniPlayerWidth)
        XCTAssertEqual(prefs.miniPlayerCorner, .bottomRight)
        prefs.miniPlayerWidth = 400; prefs.miniPlayerCorner = .topLeft
        let again = Preferences(defaults: defaults)
        XCTAssertEqual(again.miniPlayerWidth, 400); XCTAssertEqual(again.miniPlayerCorner, .topLeft)
        defaults.set("wide", forKey: "miniPlayerWidth"); defaults.set(7, forKey: "miniPlayerCorner")
        let hostile = Preferences(defaults: defaults)
        XCTAssertNil(hostile.miniPlayerWidth)
        XCTAssertEqual(hostile.miniPlayerCorner, .bottomRight)
    }
}

@MainActor
final class MiniPlayerWindowTests: XCTestCase {
    private func rig(_ name: String = "mini.mkv", prefs: Preferences? = nil) throws -> (PlayerModel, PlayerWindowController) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let preferences = prefs ?? Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: preferences)
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        model.open(try Fixtures.make(name, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20), autoplay: false)
        let end = Date().addingTimeInterval(40)
        while Date() < end, model.status != .ready { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if model.status != .ready { finish(model, controller) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return (model, controller)
    }

    private func finish(_ model: PlayerModel, _ controller: PlayerWindowController) {
        model.shutdown(); controller.window?.orderOut(nil); controller.window?.close()
    }

    func testNothingOpenCannotEnter() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        defer { controller.window?.close() }
        XCTAssertFalse(controller.canToggleMini)
        controller.enterMiniPlayer(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertFalse(controller.isMini)
        XCTAssertFalse(model.isMiniPlayer)
        controller.exitMiniPlayer()   // leaving when not in it is harmless
        XCTAssertFalse(controller.isMini)
    }

    func testEnteringShrinksFloatsAndLeavingRestoresEverything() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig(prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        window.setFrame(CGRect(x: 200, y: 200, width: 800, height: 450), display: false)
        let before = (frame: window.frame, level: window.level, behavior: window.collectionBehavior, minSize: window.minSize, aspect: window.contentAspectRatio)
        controller.enterMiniPlayer(preferences: prefs)
        XCTAssertTrue(controller.isMini); XCTAssertTrue(model.isMiniPlayer)
        XCTAssertEqual(window.level, .floating)
        XCTAssertEqual(window.frame.width, 320, accuracy: 1)
        XCTAssertEqual(window.frame.width / window.frame.height, 16.0 / 9.0, accuracy: 0.02, "the video's shape")
        XCTAssertTrue(window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(window.minSize.width, MiniPlayerLayout.minimumWidth)
        controller.toggleMiniPlayer()
        XCTAssertFalse(controller.isMini); XCTAssertFalse(model.isMiniPlayer)
        XCTAssertEqual(window.level, before.level)
        XCTAssertEqual(window.collectionBehavior, before.behavior)
        XCTAssertEqual(window.minSize, before.minSize)
        XCTAssertEqual(window.contentAspectRatio.width / window.contentAspectRatio.height, before.aspect.width / before.aspect.height, accuracy: 0.01)
        XCTAssertEqual(window.frame.width, before.frame.width, accuracy: 2, "the window is the size it was")
    }

    func testFloatOnTopStaysOnAfterLeavingWhenItWasOn() throws {
        let (model, controller) = try rig("mini-float.mkv")
        defer { Preferences.shared.floatOnTop = false; controller.applyFloatOnTop(); finish(model, controller) }
        Preferences.shared.floatOnTop = true
        controller.applyFloatOnTop()
        controller.enterMiniPlayer(preferences: Preferences(defaults: MemoryDefaults()))
        controller.exitMiniPlayer()
        XCTAssertEqual(controller.window?.level, .floating, "Float on Top is the window's own setting and survives the mini player")
    }

    func testWidthAndCornerAreRememberedAndUsedNextTime() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("mini-mem.mkv", prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        controller.enterMiniPlayer(preferences: prefs)
        let screen = try XCTUnwrap((window.screen ?? NSScreen.main)?.visibleFrame)
        // The user drags it to the top left and makes it wider.
        window.setFrame(MiniPlayerLayout.frame(width: 480, aspect: CGSize(width: 16, height: 9), corner: .topLeft, in: screen), display: false)
        controller.rememberMiniPlace(preferences: prefs)
        XCTAssertEqual(prefs.miniPlayerCorner, .topLeft)
        XCTAssertEqual(try XCTUnwrap(prefs.miniPlayerWidth), 480, accuracy: 1)
        controller.exitMiniPlayer()
        controller.enterMiniPlayer(preferences: prefs)
        XCTAssertEqual(window.frame.width, 480, accuracy: 1)
        XCTAssertEqual(window.frame.minX, screen.minX + MiniPlayerLayout.margin, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, screen.maxY - MiniPlayerLayout.margin, accuracy: 1)
    }

    func testEnteringTwiceAndFullScreenAreRefused() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("mini-twice.mkv", prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        window.setFrame(CGRect(x: 200, y: 200, width: 800, height: 450), display: false)
        controller.enterMiniPlayer(preferences: prefs)
        let frame = window.frame
        controller.enterMiniPlayer(preferences: prefs)   // a second entry must not overwrite what to restore
        XCTAssertEqual(window.frame, frame)
        controller.exitMiniPlayer()
        XCTAssertEqual(window.frame.width, 800, accuracy: 2, "the restore point was the original window, not the mini one")
        model.isFullScreen = true
        XCTAssertFalse(controller.canToggleMini)
        model.isFullScreen = false
    }

    func testTheWindowSavedForNextLaunchIsNeverTheMiniOne() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("mini-save.mkv", prefs: prefs)
        defer { Preferences.shared.savedWindowFrame = nil; finish(model, controller) }
        Preferences.shared.savedWindowFrame = nil
        controller.enterMiniPlayer(preferences: prefs)
        controller.window?.setFrame(CGRect(x: 100, y: 100, width: 300, height: 170), display: false)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertNil(Preferences.shared.savedWindowFrame, "closing from the mini player must not make the next window tiny")
    }
}
