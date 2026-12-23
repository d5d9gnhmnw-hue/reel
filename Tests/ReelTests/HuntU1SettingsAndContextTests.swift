import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The Settings window as the menu opens it.
@MainActor
final class HuntU1SettingsWindowTests: XCTestCase {
    private func settle(_ seconds: Double = 0.4) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    private func open(_ pane: SettingsView.Pane) throws -> NSWindow {
        SettingsWindow.close()
        SettingsWindow.lastPane = pane
        SettingsWindow.show()
        settle()
        return try XCTUnwrap(SettingsWindow.window)
    }

    override func tearDown() async throws {
        SettingsWindow.close()
        SettingsWindow.lastPane = .playback
    }

    func testTheWindowIsLikeSystemSettings() throws {
        let window = try open(.audio)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView), "the sidebar runs the full height, window buttons in it")
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertNotEqual(window.toolbarStyle, .preference, "no empty band with a centered title")
        XCTAssertEqual(window.toolbarStyle, .unified)
        let items = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
        XCTAssertFalse(items.contains { $0.localizedCaseInsensitiveContains("toggleSidebar") }, "\(items)")
        XCTAssertEqual(window.title, "Audio", "the pane's title is the window's")
        XCTAssertLessThanOrEqual(window.frame.height - window.contentLayoutRect.height, 60, "a normal-height toolbar")
        SettingsWindow.show()
        XCTAssertTrue(SettingsWindow.window === window, "one window only")
        window.cancelOperation(nil)
        settle(0.2)
        XCTAssertNil(SettingsWindow.window, "Esc closes it")
    }

    func testEveryPaneFitsWithoutScrolling() throws {
        for pane in SettingsView.Pane.allCases {
            let window = try open(pane)
            var scrollViews: [NSScrollView] = []
            func walk(_ view: NSView) {
                if let scroll = view as? NSScrollView, !(scroll.documentView is NSTableView) { scrollViews.append(scroll) }
                view.subviews.forEach(walk)
            }
            walk(try XCTUnwrap(window.contentView))
            XCTAssertFalse(scrollViews.isEmpty, "\(pane): found no form to measure")
            for scroll in scrollViews {
                let content = scroll.documentView?.frame.height ?? 0
                let visible = scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom
                XCTAssertLessThanOrEqual(content, visible + 1, "\(pane) scrolls")
            }
        }
    }

}

/// The right-click menu on the picture, read from the player's own view as a right-click there gets it.
@MainActor
final class HuntU1PictureClickTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func menu(at point: NSPoint, in window: NSWindow) throws -> NSMenu? {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let frame = try XCTUnwrap(window.contentView?.superview)
        let view = try XCTUnwrap(frame.hitTest(point))
        let menu = view.menu(for: event)
        menu?.update()
        return menu
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "---" : $0.title } }

    func testARightClickOnThePictureOffersTheShortMenu() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4"), autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        let host = NSHostingView(rootView: PlayerRootView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 560)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        spin(0.8)
        let menu = try XCTUnwrap(try menu(at: NSPoint(x: 450, y: 320), in: window), "no menu on the picture")
        XCTAssertEqual(titles(menu), ["Play", "---", "Audio Track", "Subtitles", "Speed", "Aspect Ratio", "---", "Enter Full Screen", "Picture in Picture", "Float on Top", "---",
                                      "Save Current Frame As…", "Copy Current Frame", "---", "Show Playlist", "Show Playback Statistics", "Media Info", "Show in Finder"])
        XCTAssertTrue(menu.items.allSatisfy { $0.keyEquivalent.isEmpty }, "a context menu shows no keys")
        XCTAssertEqual(menu.items.first?.isEnabled, true)
    }
}
