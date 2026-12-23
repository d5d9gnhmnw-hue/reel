import AppKit
import XCTest
@testable import Reel

/// Lane Y: Import merges with a choice per conflict, export holds only the changed keys, a key can be looked up.
@MainActor
final class ShortcutMergeYTests: XCTestCase {
    private var retained: [(NSMenu, ShortcutApplier)] = []

    @objc func noop(_ sender: Any?) {}

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Playback")
        for (title, key, mods) in [("Alpha", "a", NSEvent.ModifierFlags.command), ("Beta", "b", [.command]), ("Gamma", "g", [.command, .option]), ("Delta", "", [])] as [(String, String, NSEvent.ModifierFlags)] {
            let item = NSMenuItem(title: title, action: #selector(noop(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = self
            menu.addItem(item)
        }
        top.submenu = menu
        bar.addItem(top)
        return bar
    }

    private func editor(_ defaults: UserDefaults = MemoryDefaults()) -> ShortcutEditor {
        let store = ShortcutOverrides(defaults: defaults)
        let bar = makeMenu()
        let applier = ShortcutApplier(store: store) { bar }
        retained.append((bar, applier))
        return ShortcutEditor(store: store, applier: applier, menu: { bar })
    }

    private func file(_ entries: [(String, String, [String])]) throws -> Data {
        let file = ShortcutOverrides.File(format: ShortcutOverrides.fileFormat, version: 1,
                                          shortcuts: entries.map { .init(command: $0.0, key: $0.1, modifiers: $0.2) })
        return try JSONEncoder().encode(file)
    }

    func testKeyLookupParsesChords() {
        XCTAssertEqual(ShortcutKeyLookup.parse("⌥⌘E"), ShortcutBinding(key: "e", flags: [.command, .option]))
        XCTAssertEqual(ShortcutKeyLookup.parse("cmd+opt+e"), ShortcutBinding(key: "e", flags: [.command, .option]))
        XCTAssertEqual(ShortcutKeyLookup.parse("option command E"), ShortcutBinding(key: "e", flags: [.command, .option]))
        XCTAssertEqual(ShortcutKeyLookup.parse("⌘ space"), ShortcutBinding(key: " ", flags: [.command]))
        XCTAssertEqual(ShortcutKeyLookup.parse("cmd+,"), ShortcutBinding(key: ",", flags: [.command]))
        XCTAssertNil(ShortcutKeyLookup.parse("mute"))
        XCTAssertNil(ShortcutKeyLookup.parse("cmd d e"))
        XCTAssertNil(ShortcutKeyLookup.parse("⌘"))
    }

    func testAirPlayDestinationHasADefaultKeyThatNothingElseUses() throws {
        // The default key is in the source of the menu; the shortcut list built from the real menu bar is checked in the --shortcuts run.
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Reel/AirPlay/AirPlayMenus.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(#".keyboardShortcut("a", modifiers: [.command, .option])"#), "AirPlay moved off ⌥⌘E, which the Equalizer has")
    }

    func testPlanListsAdditionsConflictsAndSkips() throws {
        let editor = editor()
        let ids = editor.shortcuts.map(\.id)
        let alpha = try XCTUnwrap(ids.first { $0.hasSuffix("Alpha") }), beta = try XCTUnwrap(ids.first { $0.hasSuffix("Beta") })
        let delta = try XCTUnwrap(ids.first { $0.hasSuffix("Delta") })
        // The owner already moved Beta to ⌘9.
        editor.beginRecording(beta); editor.record(ShortcutBinding(key: "9", flags: [.command]))
        let data = try file([(delta, "d", ["command"]),      // addition
                             (beta, "y", ["command"]),        // differs from mine
                             (alpha, "g", ["command", "option"]), // key held by Gamma
                             ("Playback ▸ Missing", "x", ["command"]),
                             (delta + "2", "z", ["command"])])
        let plan = try editor.planImport(data)
        XCTAssertEqual(plan.additions.map(\.id), [delta])
        XCTAssertEqual(Set(plan.conflicts.map(\.id)), [alpha, beta])
        XCTAssertEqual(plan.skipped.count, 2)
        XCTAssertTrue(plan.summary.contains("2 conflicts"), plan.summary)
        // Planning changes nothing.
        XCTAssertEqual(editor.customCount, 1)
    }

    func testApplyKeepsMineByDefaultAndTakesTheFilesWhenAsked() throws {
        let editor = editor()
        let ids = editor.shortcuts.map(\.id)
        let alpha = try XCTUnwrap(ids.first { $0.hasSuffix("Alpha") }), beta = try XCTUnwrap(ids.first { $0.hasSuffix("Beta") })
        let gamma = try XCTUnwrap(ids.first { $0.hasSuffix("Gamma") }), delta = try XCTUnwrap(ids.first { $0.hasSuffix("Delta") })
        editor.beginRecording(beta); editor.record(ShortcutBinding(key: "9", flags: [.command]))
        let data = try file([(delta, "d", ["command"]), (beta, "y", ["command"]), (alpha, "g", ["command", "option"])])
        let plan = try editor.planImport(data)
        let line = editor.applyImport(plan, choices: [alpha: .useFile])
        XCTAssertEqual(editor.shortcut(delta)?.binding, ShortcutBinding(key: "d", flags: [.command]))
        XCTAssertEqual(editor.shortcut(beta)?.binding, ShortcutBinding(key: "9", flags: [.command]), "kept mine")
        XCTAssertEqual(editor.shortcut(alpha)?.binding, ShortcutBinding(key: "g", flags: [.command, .option]))
        XCTAssertEqual(editor.shortcut(gamma)?.binding, ShortcutBinding.none, "the key moved away from Gamma")
        XCTAssertTrue(line.contains("Kept 1 of your own") && line.contains("lost its key"), line)
    }

    func testExportHoldsOnlyChangedKeysAndSurvivesARoundTrip() throws {
        let editor = editor()
        let id = try XCTUnwrap(editor.shortcuts.first { $0.id.hasSuffix("Delta") }?.id)
        XCTAssertEqual(editor.exportedCount, 0)
        let empty = try JSONDecoder().decode(ShortcutOverrides.File.self, from: try editor.exportData())
        XCTAssertTrue(empty.shortcuts.isEmpty)
        editor.beginRecording(id); editor.record(ShortcutBinding(key: "d", flags: [.command]))
        let exported = try JSONDecoder().decode(ShortcutOverrides.File.self, from: try editor.exportData())
        XCTAssertEqual(exported.shortcuts.map(\.command), [id])
        // Setting a key back to its default leaves the file again.
        editor.restoreDefault(id)
        XCTAssertTrue(try JSONDecoder().decode(ShortcutOverrides.File.self, from: try editor.exportData()).shortcuts.isEmpty)
    }

    func testLookupFindsTheCommandThatUsesAKey() {
        let editor = editor()
        let found = ShortcutKeyLookup.commands(using: ShortcutBinding(key: "g", flags: [.command, .option]), in: editor.shortcuts)
        XCTAssertEqual(found.map(\.action), ["Gamma"])
        XCTAssertEqual(ShortcutKeyLookup.answer(for: ShortcutBinding(key: "g", flags: [.command, .option]), in: editor.shortcuts), "⌥⌘G is used by Gamma.")
        XCTAssertTrue(ShortcutKeyLookup.answer(for: ShortcutBinding(key: "q", flags: [.command, .option]), in: editor.shortcuts).hasSuffix("is not used by any command."))
    }

    func testPointerListIsReadOnlyAndNamesEveryGesture() {
        XCTAssertGreaterThanOrEqual(ShortcutPointerList.rows.count, 10)
        XCTAssertEqual(Set(ShortcutPointerList.rows.map(\.group)), ["Mouse", "Trackpad"])
    }
}
