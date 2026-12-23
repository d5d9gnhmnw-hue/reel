import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Menu lines and menu targets: the reason the sound switches do nothing, and which window Load Subtitle File works on.
@MainActor
final class HuntU1CheckMenuTests: XCTestCase {
    private var realChooser: ((@escaping @MainActor (URL) -> Void) -> Void)!

    override func setUp() async throws { realChooser = WindowManager.shared.chooseSubtitleFile }
    override func tearDown() async throws { WindowManager.shared.chooseSubtitleFile = realChooser }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func model(_ fixture: String) throws -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        model.open(root.appendingPathComponent("Fixtures/\(fixture)"), autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        return model
    }

    /// The items as a right-click menu, read from a window of their own.
    private func withMenu<Items: View>(_ items: Items, _ body: (NSMenu) throws -> Void) throws {
        let host = NSHostingView(rootView: Color.clear.contentShape(Rectangle()).contextMenu { items })
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        spin(0.5)
        let point = NSPoint(x: 150, y: 100)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let view = try XCTUnwrap(try XCTUnwrap(window.contentView?.superview).hitTest(point))
        let menu = try XCTUnwrap(view.menu(for: event))
        menu.update()
        try body(menu)
    }

    func testTheAudioMenuSaysOnceWhyTheSoundToolsDoNothing() throws {
        let silent = try model("fp-none-h264.mp4")
        defer { silent.shutdown() }
        let reason = "This file has no sound"
        XCTAssertEqual(silent.audioEnhancementUnavailableReason, reason)
        for nightMode in [false, true] {
            silent.preferences.nightMode = nightMode
            let items = Group {
                AudioEnhancementMenuItems(model: silent, keysFree: true)
                AudioStageMenuItems(model: silent, keysFree: true)
            }
            try withMenu(items) { menu in
                XCTAssertEqual(menu.items.filter { $0.title == reason }.count, 1, "Night Mode \(nightMode): \(menu.items.map(\.title))")
            }
        }
    }

    func testLoadSubtitleFileWorksOnTheWindowOfItsMenu() throws {
        let back = try model("pattern-h264-aac.mp4"), front = try model("pattern-h264-aac.mp4")
        let before = WindowManager.shared.current
        WindowManager.shared.current = front
        defer { WindowManager.shared.current = before; back.shutdown(); front.shutdown() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("u1-\(UUID().uuidString).srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nhello\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        var asked = 0
        WindowManager.shared.chooseSubtitleFile = { asked += 1; $0(file) }
        let backCount = back.subtitleTracks.count, frontCount = front.subtitleTracks.count
        try withMenu(LoadSubtitleMenuItem(model: back)) { menu in
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "Load Subtitle File…" })
            menu.performActionForItem(at: index)
        }
        spin(5) { back.subtitleTracks.count > backCount || front.subtitleTracks.count > frontCount }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(back.subtitleTracks.count, backCount + 1, "the window whose menu was used")
        XCTAssertEqual(front.subtitleTracks.count, frontCount, "not the front window")
    }
}
