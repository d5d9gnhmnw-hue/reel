import AppKit
import XCTest
@testable import Reel

/// Restore Default, the ratio commands and an unreadable shortcut file.
@MainActor
final class HuntG15ShortcutTests: XCTestCase {
    private final class Bar: NSObject {
        let menu = NSMenu(title: "Main")
        @MainActor override init() {
            super.init()
            menu.autoenablesItems = false
            for (name, items) in [("Reel", [("Settings…", ",")]), ("Playback", [("Mute", "m"), ("Export Bookmarks…", "")])] {
                let sub = NSMenu(title: name)
                for (title, key) in items {
                    let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: key)
                    item.keyEquivalentModifierMask = key == "," ? [.command] : []
                    item.target = self
                    sub.addItem(item)
                }
                let top = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                top.submenu = sub
                menu.addItem(top)
            }
        }
        @objc func run() {}
    }

    private let mute = "Playback ▸ Mute", export = "Playback ▸ Export Bookmarks…", settings = "Reel ▸ Settings…"

    private func make() -> (ShortcutEditor, Bar, ShortcutOverrides) {
        let bar = Bar()
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let applier = ShortcutApplier(store: store) { bar.menu }
        return (ShortcutEditor(store: store, applier: applier) { bar.menu }, bar, store)
    }

    private func record(_ editor: ShortcutEditor, _ id: String, _ key: String, _ flags: NSEvent.ModifierFlags = []) {
        editor.beginRecording(id)
        editor.record(ShortcutBinding(key: key, flags: flags))
    }

    private func holders(_ editor: ShortcutEditor, _ key: String) -> Int {
        editor.shortcuts.filter { $0.kind == .menu && $0.binding.dump == key }.count
    }

    func testRestoreDefaultAsksWhenAnotherCommandHasTheKey() {
        let (editor, _, store) = make()
        record(editor, mute, "n")
        record(editor, export, "m")
        editor.restoreDefault(mute)
        XCTAssertEqual(editor.pending?.other.action, "Export Bookmarks…")
        XCTAssertEqual(store.override(for: mute)?.dump, "N")
        XCTAssertEqual(holders(editor, "M"), 1)
        editor.resolve(replace: true)
        XCTAssertEqual(editor.shortcut(mute)?.binding.dump, "M")
        XCTAssertNil(store.override(for: mute))
        XCTAssertEqual(editor.shortcut(export)?.binding, ShortcutBinding.none)
        XCTAssertEqual(holders(editor, "M"), 1)
    }

    func testRestoreDefaultCanBeCanceled() {
        let (editor, _, _) = make()
        record(editor, mute, "n")
        record(editor, export, "m")
        editor.restoreDefault(mute)
        editor.resolve(replace: false)
        XCTAssertEqual(editor.shortcut(mute)?.binding.dump, "N")
        XCTAssertEqual(editor.shortcut(export)?.binding.dump, "M")
    }

    func testSettingsGetsItsReservedKeyBack() {
        let (editor, _, _) = make()
        record(editor, settings, "9", [.command])
        editor.restoreDefault(settings)
        XCTAssertNil(editor.pending)
        XCTAssertEqual(editor.shortcut(settings)?.binding.dump, "⌘,")
    }

    func testRatiosAreCommandsAndValuesAreNot() {
        for title in ["16:9", "4:3", "2.39:1", "1.85:1", "1:1"] { XCTAssertFalse(ShortcutEditing.isInfoRow(title), title) }
        for title in ["Audio Delay: 0.00 s", "Time left: 12:34", "0:42:10", "0:42:10 — Name"] { XCTAssertTrue(ShortcutEditing.isInfoRow(title), title) }
    }

    func testAnUnreadableFileIsNotCalledTooLarge() throws {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("g15-\(UUID().uuidString).json")
        do {
            _ = try ShortcutOverrides.parse(try ShortcutEditorButtons.shortcutFile(at: missing))
            XCTFail("a missing file was read")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("too large"), error.localizedDescription)
        }
        let big = missing.appendingPathExtension("big")
        try Data(count: ShortcutOverrides.maxFileBytes + 1).write(to: big)
        defer { try? FileManager.default.removeItem(at: big) }
        XCTAssertThrowsError(try ShortcutOverrides.parse(try ShortcutEditorButtons.shortcutFile(at: big))) {
            XCTAssertTrue($0.localizedDescription.contains("too large"), $0.localizedDescription)
        }
    }
}
