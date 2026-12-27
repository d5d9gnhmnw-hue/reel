import AppKit
import SwiftUI
import XCTest
@testable import Reel

// Lane F3, audit findings 9, 12, 13, 14 and 20.

@MainActor
final class HuntF3HDRWindowTests: XCTestCase {
    private var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
    }

    /// Every file that makes a window or a sheet of its own gives it "Interface HDR brightness", or is named here with why not.
    func testEveryHostedWindowFollowsInterfaceHDRBrightness() throws {
        let exempt = [
            "PlayerWindowController.swift": "PlayerRootView applies it",
            "HDRWindowTitle.swift": "it is part of reelHDREnvironment(): the title gets the brightness of its window (HuntHDR1TitleTests measures it)",
            "PlexWallGrid.swift": "its play button and panel get the brightness of the page they lie on (PlexWallPictureTests measures it)",
        ]
        var checked = 0
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        for file in files where file.pathExtension == "swift" && !file.path.contains("/Debug/") {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("NSHostingController") || text.contains("NSHostingView") else { continue }
            let name = file.lastPathComponent
            if exempt[name] != nil {
                XCTAssertFalse(text.contains(".hdrWhite") || text.contains(".hdr("), "\(name) is exempt but uses the HDR styles")
                continue
            }
            checked += 1
            XCTAssertTrue(text.contains(".reelHDREnvironment()"), "\(name) hosts a window without .reelHDREnvironment()")
        }
        XCTAssertGreaterThan(checked, 8)
        let root = try String(contentsOf: sources.appendingPathComponent("Views/PlayerRootView.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains(".reelHDREnvironment()"))
    }
}

@MainActor
final class HuntF3MiniPlayerTests: XCTestCase {
    private func rig(_ name: String = "f3-mini.mkv", prefs: Preferences) throws -> (PlayerModel, PlayerWindowController) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let model = PlayerModel(preferences: prefs)
        let controller = PlayerWindowController(model: model)
        controller.window?.orderFrontRegardless()
        model.open(try Fixtures.make(name, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20), autoplay: false)
        let end = Date().addingTimeInterval(40)
        while Date() < end, model.status != .ready { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if model.status != .ready { finish(model, controller) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        controller.window?.setFrame(CGRect(x: 100, y: 100, width: 800, height: 450), display: false)
        return (model, controller)
    }

    private func finish(_ model: PlayerModel, _ controller: PlayerWindowController) {
        model.shutdown(); controller.window?.orderOut(nil); controller.window?.close()
    }

    // 12: the next video has another shape
    func testLeavingAfterAnotherShapeGivesThatShape() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig(prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        controller.enterMiniPlayer(preferences: prefs)
        model.naturalSize = CGSize(width: 320, height: 240)   // the playlist went on to a 4:3 file
        controller.fit(to: model.displayNaturalSize, allowGrow: false)
        controller.exitMiniPlayer()
        let shape = model.displayNaturalSize.width / model.displayNaturalSize.height
        XCTAssertEqual(window.contentAspectRatio.width / window.contentAspectRatio.height, shape, accuracy: 0.01)
        let content = window.contentRect(forFrameRect: window.frame).size
        XCTAssertEqual(content.width / content.height, shape, accuracy: 0.02, "no black bars")
        XCTAssertEqual(window.frame.width, 800, accuracy: 2, "the width the window had stays")
    }

    func testLeavingWhileASongPlaysDoesNotLockTheWindowToTheVideosShape() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("f3-mini-song.mkv", prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        controller.enterMiniPlayer(preferences: prefs)
        model.naturalSize = .zero   // the playlist went on to something with no picture
        controller.exitMiniPlayer()
        XCTAssertEqual(window.contentAspectRatio.width, 0, "a window without a picture can be resized freely")
    }

    // 13: ⌘0 to ⌘3
    func testSizeCommandsAreOffInTheMiniPlayer() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("f3-mini-size.mkv", prefs: prefs)
        defer { Preferences.shared.miniPlayerWidth = nil; finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        controller.enterMiniPlayer(preferences: prefs)
        let width = window.frame.width
        Preferences.shared.miniPlayerWidth = 320
        controller.setScale(2)
        XCTAssertEqual(window.frame.width, width, accuracy: 1)
        controller.fitToScreen()
        XCTAssertEqual(window.frame.width, width, accuracy: 1)
        XCTAssertEqual(Preferences.shared.miniPlayerWidth, 320, "the remembered width is not overwritten")
        XCTAssertFalse(model.canUseSizeCommands)
        controller.exitMiniPlayer()
        XCTAssertTrue(model.canUseSizeCommands)
        let commands = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Reel/App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("private var usable: Bool { model?.canUseSizeCommands ?? false }"))
        for title in ["Half Size", "Actual Size", "Double Size", "Fit to Screen"] {
            let parts = commands.components(separatedBy: "Button(\"\(title)\")")
            XCTAssertEqual(parts.count, 2, "\(title) is one command")
            let own = parts.last?.components(separatedBy: "Button(").first ?? ""
            XCTAssertTrue(own.contains(".disabled(!usable)"), "\(title) must be off in the mini player")
        }
    }

    // 20: full screen from the mini player
    func testFullScreenLeavesTheMiniPlayerFirst() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let (model, controller) = try rig("f3-mini-full.mkv", prefs: prefs)
        defer { finish(model, controller) }
        let window = try XCTUnwrap(controller.window)
        controller.enterMiniPlayer(preferences: prefs)
        var atSwitch: (mini: Bool, primary: Bool, maxWidth: CGFloat)?
        controller.performFullScreenToggle = {
            atSwitch = (controller.isMini, window.collectionBehavior.contains(.fullScreenPrimary), window.maxSize.width)
        }
        controller.toggleFullScreen()
        let state = try XCTUnwrap(atSwitch, "full screen is still asked for")
        XCTAssertFalse(state.mini)
        XCTAssertTrue(state.primary)
        XCTAssertGreaterThan(state.maxWidth, MiniPlayerLayout.maximumWidth)
        XCTAssertFalse(model.isMiniPlayer)
    }
}

@MainActor
final class HuntF3LivePictureInPictureTests: XCTestCase {
    func testALiveSourceHasNoPictureInPicture() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let backend = FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Test Camera", kind: .camera)
        model.startLive(backend: backend, request: LiveRequest(kind: .camera, title: "Test Camera"))
        defer { model.shutdown() }
        let end = Date().addingTimeInterval(20)
        while Date() < end, model.status != .ready { try await Task.sleep(for: .milliseconds(20)) }
        try reelSkipUnless(model.status == .ready, "fake camera did not start")
        XCTAssertFalse(model.canPictureInPicture)
        let overlay = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Reel/Views/ControlsOverlay.swift"), encoding: .utf8)
        XCTAssertEqual(overlay.components(separatedBy: ".disabled(!model.canPictureInPicture)").count - 1, 2, "the bar button and the More menu item")
    }
}
