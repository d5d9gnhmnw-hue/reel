import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The Settings window on screens of different heights, where it was left, and Esc.
@MainActor
final class HuntU1SettingsRoomTests: XCTestCase {
    private var realFrames: (() -> (all: [CGRect], main: CGRect))!
    /// 1920×1080 (all panes fit), and a 14-inch MacBook Pro set to larger text: 1352×878 and 1147×745, less a menu bar and a Dock. They stand on this
    /// Mac's own Dock, because AppKit keeps a window that is shown above it.
    private let large = CGRect(x: 0, y: HuntU1SettingsRoomTests.dock, width: 1920, height: 960)
    private let medium = CGRect(x: 0, y: HuntU1SettingsRoomTests.dock, width: 1352, height: 774)
    private let small = CGRect(x: 0, y: HuntU1SettingsRoomTests.dock, width: 1147, height: 652)
    private static let dock = ceil(NSScreen.main?.visibleFrame.minY ?? 0) + 4

    override func setUp() async throws {
        realFrames = SettingsWindow.visibleFrames
        StateIsolation.defaults.removeObject(forKey: "settingsWindowFrame")
        SettingsWindow.close()
    }

    override func tearDown() async throws {
        SettingsWindow.close()
        SettingsWindow.visibleFrames = realFrames
        SettingsWindow.lastPane = .playback
        StateIsolation.defaults.removeObject(forKey: "settingsWindowFrame")
    }

    private func settle(_ seconds: Double = 0.3) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    private func open(on screen: CGRect, _ pane: SettingsView.Pane = .audio) throws -> NSWindow {
        SettingsWindow.visibleFrames = { ([screen], screen) }
        SettingsWindow.lastPane = pane
        SettingsWindow.show()
        settle()
        return try XCTUnwrap(SettingsWindow.window)
    }

    private func form(_ window: NSWindow) throws -> NSScrollView {
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView, !(scroll.documentView is NSTableView) { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(try XCTUnwrap(window.contentView))
        return try XCTUnwrap(found.first)
    }

    func testTheHeightFollowsTheRoomOfTheScreen() {
        let start = CGRect(x: 100, y: 100, width: SettingsView.width, height: 400)
        for (screen, height) in [(large, SettingsWindow.fullHeight), (medium, 774), (small, 652)] {
            let fit = SettingsWindow.fitted(start, screens: ([screen], screen))
            XCTAssertEqual(fit.height, height)
            XCTAssertEqual(fit.width, SettingsView.width)
            XCTAssertTrue(screen.contains(fit), "\(fit) in \(screen)")
        }
    }

    func testOnALargeScreenTheWindowIsAsTallAsEveryPaneNeeds() throws {
        let window = try open(on: large)
        XCTAssertEqual(window.frame.size, CGSize(width: SettingsView.width, height: SettingsWindow.fullHeight))
        XCTAssertEqual(window.frame.height - window.contentLayoutRect.height, SettingsWindow.toolbarHeight, accuracy: 0.5)
    }

    func testOnASmallScreenTheWindowIsShorterAndThePaneScrolls() throws {
        let window = try open(on: small)
        XCTAssertEqual(window.frame.height, small.height)
        XCTAssertTrue(small.contains(window.frame), "\(window.frame)")
        let scroll = try form(window)
        let room = scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, room, "the Audio pane is longer than the room, so it scrolls")
        XCTAssertLessThanOrEqual(room, small.height, "the form ends inside the window")
    }

    func testANewResolutionWhileItIsOpen() throws {
        let window = try open(on: large)
        for screen in [medium, small, large] {
            SettingsWindow.visibleFrames = { ([screen], screen) }
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            settle(0.1)
            XCTAssertEqual(window.frame.height, min(SettingsWindow.fullHeight, screen.height))
            XCTAssertTrue(screen.contains(window.frame), "\(window.frame) in \(screen)")
        }
    }

    /// The system posts the same notice whenever the HDR headroom of a screen changes (a video starts, the brightness moves).
    func testANewHDRHeadroomLeavesTheWindowWhereItIs() throws {
        let window = try open(on: large)
        // Pushed partly over the left edge to see the video behind it.
        window.setFrameOrigin(NSPoint(x: -300, y: large.minY + 20))
        let place = window.frame
        XCTAssertEqual(place.minX, -300)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        settle(0.1)
        XCTAssertEqual(window.frame, place)
        // A new resolution still brings all of it back.
        SettingsWindow.visibleFrames = { [medium] in ([medium], medium) }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        settle(0.1)
        XCTAssertTrue(medium.contains(window.frame), "\(window.frame)")
    }

    func testDraggedToASmallerScreenItStaysUnderThePointer() throws {
        let window = try open(on: large)
        let second = CGRect(x: 1920, y: 55, width: 1147, height: 652)
        SettingsWindow.visibleFrames = { [large] in ([large, second], large) }
        // Halfway through the drag: most of the window is on the second screen.
        window.setFrameOrigin(NSPoint(x: 2000, y: 40))
        let corner = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        settle(0.1)
        XCTAssertEqual(window.frame.height, 652)
        XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), corner)
    }

    func testItOpensWhereItWasClosed() throws {
        let window = try open(on: large)
        window.setFrameOrigin(NSPoint(x: 321, y: large.minY + 20))
        SettingsWindow.close()
        settle(0.1)
        XCTAssertEqual(try open(on: large).frame.origin, NSPoint(x: 321, y: large.minY + 20))
        // Closed on the large screen, opened on the small one: all of it is on the screen.
        SettingsWindow.close()
        settle(0.1)
        XCTAssertTrue(small.contains(try open(on: small).frame))
    }

    func testEscInAFieldKeepsTheWindow() throws {
        let window = try open(on: large, .online)
        let field = try XCTUnwrap({ () -> NSTextField? in
            @MainActor func walk(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for sub in view.subviews { if let found = walk(sub) { return found } }
                return nil
            }
            return walk(window.contentView!)
        }())
        XCTAssertTrue(window.makeFirstResponder(field))
        window.cancelOperation(nil)
        settle(0.1)
        XCTAssertNotNil(SettingsWindow.window, "the first Esc only leaves the field")
        window.cancelOperation(nil)
        settle(0.1)
        XCTAssertNil(SettingsWindow.window)
    }

    func testEscClosesAPopoverAlone() throws {
        let window = try open(on: large)
        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: Text("Effects").padding())
        let anchor = try XCTUnwrap(window.contentView)
        popover.show(relativeTo: CGRect(x: 400, y: 300, width: 10, height: 10), of: anchor, preferredEdge: .minY)
        settle()
        XCTAssertTrue(popover.isShown)
        window.cancelOperation(nil)
        settle()
        XCTAssertFalse(popover.isShown)
        XCTAssertNotNil(SettingsWindow.window)
    }
}

/// The right-click menu and what lies under it.
@MainActor
final class HuntU1MenuOverLyricsTests: XCTestCase {
    /// A layer for the right-click menu over a song's window takes the clicks on the lyrics (a click on a line goes there).
    func testTheMenuLayerIsNotOverASong() throws {
        let source = try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/Reel/Views/PlayerRootView.swift"), encoding: .utf8)
        let layer = try XCTUnwrap(source.range(of: "PlayerContextMenuArea(model: model)"))
        XCTAssertTrue(source[..<layer.lowerBound].suffix(160).contains("!model.isAudioOnly"))
        let art = try XCTUnwrap(source.range(of: "AudioArtwork(model: model)"))
        XCTAssertTrue(source[art.upperBound...].prefix(200).contains("PlayerContextMenuItems(model: model)"), "a song has the menu too")
    }
}
