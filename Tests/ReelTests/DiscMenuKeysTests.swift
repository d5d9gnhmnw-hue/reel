import AppKit
import XCTest
@testable import Reel

/// While a DVD menu with buttons shows, the arrows and Return belong to the disc. They must not be taken from a text field, a focused list,
/// a sheet or the transcript search, and every key is the player's again once the menu is gone.
@MainActor
final class DiscMenuKeysTests: XCTestCase {
    private func menuDisc() throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/disc/dvd-menu")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "the menu disc fixture is missing")
        return url
    }

    private func key(_ code: UInt16, window: NSWindow? = nil) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: (123...126).contains(code) ? [.numericPad, .function] : [], timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    private func until(_ seconds: Double, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testTheMenuKeysYieldToEveryTextFieldListAndSheetAndComeBack() throws {
        DiscGuard.helperExecutable = nil
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let controller = PlayerWindowController(model: model)
        defer { model.shutdown(); controller.window?.close() }
        model.open(DiscSelection.menuURL(try menuDisc(), .title))
        until(30) { model.discMenu.interactive }
        try reelSkipUnless(model.discMenu.interactive, "the disc menu did not show")
        let down = key(125), space = key(49), ret = key(36)
        XCTAssertFalse(model.handleDiscMenuKey(space), "keys that are not arrows or Return are never the disc's")

        model.transcript.searchHasFocus = true
        XCTAssertFalse(model.handleDiscMenuKey(down), "the transcript search keeps its arrows")
        model.transcript.searchHasFocus = false
        model.listPanel.listHasFocus = true
        XCTAssertFalse(model.handleDiscMenuKey(ret), "a focused playlist keeps Return (it plays the selected file)")
        model.listPanel.listHasFocus = false
        model.transcript.listHasFocus = true
        XCTAssertFalse(model.handleDiscMenuKey(down))
        model.transcript.listHasFocus = false
        model.isPresentingSheet = true
        XCTAssertFalse(model.handleDiscMenuKey(down), "a sheet (Go to Time, Convert, Generate…) keeps its keys")
        model.isPresentingSheet = false

        // A text field with the keyboard in the player window (the playlist's search field): its arrows and Return are its own.
        let window = try XCTUnwrap(controller.window)
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        field.isEditable = true
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(model.handleDiscMenuKey(down), "an editable text field keeps the arrows")
        XCTAssertFalse(model.handleDiscMenuKey(ret))
        XCTAssertTrue(window.makeFirstResponder(nil))
        field.removeFromSuperview()

        XCTAssertTrue(model.handleDiscMenuKey(down), "with nothing else holding the keyboard the disc gets the arrow")
    }

    func testEveryKeyIsThePlayersOnceTheMenuIsGone() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        XCTAssertFalse(model.discMenu.interactive)
        for code: UInt16 in [123, 124, 125, 126, 36, 76, 49] { XCTAssertFalse(model.handleDiscMenuKey(key(code)), "key \(code) with no menu on screen") }
    }
}
