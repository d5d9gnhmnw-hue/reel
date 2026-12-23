import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Importing a shortcut file: Merge or Replace, and no file may leave two commands on one key.
@MainActor
final class HuntG3ShortcutImportTests: XCTestCase {
    private var retained: [(NSMenu, ShortcutApplier)] = []

    @objc func noop(_ sender: Any?) {}

    private func editor(withPaste: Bool = false) -> ShortcutEditor {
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
        if withPaste {
            let editTop = NSMenuItem(title: "Edit", action: nil, keyEquivalent: ""), edit = NSMenu(title: "Edit")
            let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            edit.addItem(paste)
            editTop.submenu = edit
            bar.addItem(editTop)
        }
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let applier = ShortcutApplier(store: store) { bar }
        retained.append((bar, applier))
        return ShortcutEditor(store: store, applier: applier, menu: { bar })
    }

    private func id(_ editor: ShortcutEditor, _ name: String) throws -> String { try XCTUnwrap(editor.shortcuts.first { $0.id.hasSuffix(name) }?.id) }
    private func key(_ k: String) -> ShortcutBinding { ShortcutBinding(key: k, flags: [.command]) }
    private func set(_ editor: ShortcutEditor, _ name: String, _ k: String) throws {
        editor.beginRecording(try id(editor, name))
        editor.record(key(k))
        XCTAssertEqual(editor.shortcut(try id(editor, name))?.binding, key(k))
    }

    private func file(_ entries: [(String, String)]) throws -> Data {
        let file = ShortcutOverrides.File(format: ShortcutOverrides.fileFormat, version: 1,
                                          shortcuts: entries.map { .init(command: $0.0, key: $0.1, modifiers: ["command"]) })
        return try JSONEncoder().encode(file)
    }

    private func assertOneKeyEach(_ editor: ShortcutEditor, file: StaticString = #filePath, line: UInt = #line) {
        let used = editor.shortcuts.filter { !$0.binding.isNone }.map { "\($0.scope) \($0.binding.dump)" }
        XCTAssertEqual(used.count, Set(used).count, "two commands on one key: \(used.sorted())", file: file, line: line)
    }

    func testTakingTheFilesKeyWhereAnotherCommandHasItTakesItFromThatCommand() throws {
        let editor = editor()
        try set(editor, "Beta", "9")
        let beta = try id(editor, "Beta"), alpha = try id(editor, "Alpha")
        let plan = try editor.planImport(try file([(beta, "a")]))   // Alpha's key
        XCTAssertEqual(plan.conflicts.map(\.id), [beta])
        editor.applyImport(plan, choices: [beta: .useFile])
        XCTAssertEqual(editor.shortcut(beta)?.binding, key("a"))
        XCTAssertEqual(editor.shortcut(alpha)?.binding, ShortcutBinding.none)
        assertOneKeyEach(editor)
    }

    func testKeepingOneSideOfAConflictDoesNotLetTheOtherSideDoubleItsKey() throws {
        let editor = editor()
        try set(editor, "Beta", "9")
        let beta = try id(editor, "Beta"), alpha = try id(editor, "Alpha")
        // The file moves Beta off ⌘9 and gives ⌘9 to Alpha; the owner keeps their Beta.
        let plan = try editor.planImport(try file([(beta, "y"), (alpha, "9")]))
        let line = editor.applyImport(plan, choices: [:])
        XCTAssertEqual(editor.shortcut(beta)?.binding, key("9"))
        assertOneKeyEach(editor)
        XCTAssertTrue(line.contains("could not be used"), line)
    }

    /// Merge could give a fixed command's key away, and Paste was left with none.
    func testMergeLeavesALockedCommandItsKey() throws {
        let editor = editor(withPaste: true)
        try set(editor, "Beta", "9")
        let beta = try id(editor, "Beta"), alpha = try id(editor, "Alpha"), paste = try id(editor, "Paste")
        XCTAssertTrue(try XCTUnwrap(editor.shortcut(paste)).isLocked)
        let plan = try editor.planImport(try file([(beta, "v"), (alpha, "v")]))
        XCTAssertTrue(plan.changes.isEmpty, "\(plan.changes)")
        XCTAssertEqual(Set(plan.skipped), [beta, alpha])
        editor.applyImport(plan, choices: [beta: .useFile, alpha: .useFile])
        XCTAssertEqual(editor.shortcut(paste)?.binding, key("v"))
        assertOneKeyEach(editor)
    }

    func testAFileWithOneKeyTwiceGivesItToOneCommand() throws {
        let editor = editor()
        let alpha = try id(editor, "Alpha"), beta = try id(editor, "Beta")
        let plan = try editor.planImport(try file([(alpha, "u"), (beta, "u")]))
        editor.applyImport(plan, choices: [:])
        assertOneKeyEach(editor)
        XCTAssertEqual(editor.customCount, 1)
    }

    func testASwapOfTwoKeysStillImports() throws {
        let editor = editor()
        let alpha = try id(editor, "Alpha"), beta = try id(editor, "Beta")
        let plan = try editor.planImport(try file([(alpha, "b"), (beta, "a")]))
        editor.applyImport(plan, choices: [:])
        XCTAssertEqual(editor.shortcut(alpha)?.binding, key("b"))
        XCTAssertEqual(editor.shortcut(beta)?.binding, key("a"))
        assertOneKeyEach(editor)
    }

    func testReplaceSaysWhatGoesBackAndThenDoesIt() throws {
        let editor = editor()
        try set(editor, "Beta", "9")
        let beta = try id(editor, "Beta"), delta = try id(editor, "Delta")
        let data = try file([(delta, "d")])
        let plan = try editor.planImport(data), replacement = try editor.planReplacement(data)
        XCTAssertEqual(replacement.restored.map(\.id), [beta])
        XCTAssertEqual(replacement.count, 1)
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertTrue(ShortcutImportFlow.needsSheet(plan, replacement), "replacing differs from merging here, so it is asked")
        XCTAssertEqual(editor.shortcut(beta)?.binding, key("9"), "planning changes nothing")
        editor.importData(data)
        XCTAssertEqual(editor.shortcut(beta)?.binding, key("b"))
        XCTAssertEqual(editor.shortcut(delta)?.binding, key("d"))
    }

    func testNothingIsAskedWhenReplacingAndMergingComeToTheSameOrTheFileIsUnusable() throws {
        let editor = editor()
        let delta = try id(editor, "Delta")
        var data = try file([(delta, "d")])
        XCTAssertFalse(ShortcutImportFlow.needsSheet(try editor.planImport(data), try editor.planReplacement(data)))
        try set(editor, "Beta", "9")
        data = try file([("Playback ▸ Missing", "x")])
        XCTAssertFalse(ShortcutImportFlow.needsSheet(try editor.planImport(data), try editor.planReplacement(data)))
    }

    /// The sheet keeps its size in both modes, and its footer buttons stay where they are.
    func testTheSheetDoesNotChangeSizeWithTheMode() throws {
        let editor = editor()
        try set(editor, "Beta", "9")
        let data = try file([(try id(editor, "Delta"), "d")])
        let choices = ShortcutImportChoices(plan: try editor.planImport(data), replacement: try editor.planReplacement(data))
        let host = NSHostingView(rootView: ShortcutImportSheet(model: choices) { _ in })
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: ShortcutImportSheet.size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = NSView() }
        host.layoutSubtreeIfNeeded()
        let merged = host.fittingSize
        choices.mode = .replace
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize, merged)
        XCTAssertEqual(merged, ShortcutImportSheet.size)
    }
}
