import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// A menu bar like SwiftUI's: a few menus, items with a target, and a way to rebuild it the way SwiftUI does (every item new, every
/// shortcut back to what the code says).
@MainActor
private final class FakeMenuBar: NSObject {
    var fired: [String] = []
    var playing = false
    let menu = NSMenu(title: "Main")

    override init() {
        super.init()
        menu.autoenablesItems = false
        rebuild()
    }

    @objc func run(_ sender: NSMenuItem) { fired.append(sender.title) }

    private func add(_ title: String, key: String, _ flags: NSEvent.ModifierFlags = [], to sub: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = flags
        item.target = self
        sub.addItem(item)
    }

    func rebuild() {
        menu.removeAllItems()
        let app = NSMenu(title: "Reel")
        add("Quit Reel", key: "q", [.command], to: app)
        let playback = NSMenu(title: "Playback")
        add(MenuTitles.title(MenuTitles.playPause, isOn: playing), key: " ", to: playback)
        add("Mute", key: "m", to: playback)
        let bookmarks = NSMenu(title: "Bookmarks")
        add("Add Bookmark", key: "d", [.command], to: bookmarks)
        add("Remove Bookmark", key: "b", [.command, .option], to: bookmarks)
        add("Export Bookmarks…", key: "", to: bookmarks)
        add("Audio Delay: 0.00 s", key: "", to: bookmarks)
        let sub = NSMenuItem(title: "Bookmarks", action: nil, keyEquivalent: "")
        sub.submenu = bookmarks
        playback.addItem(sub)
        let view = NSMenu(title: "View")
        add(MenuTitles.title(MenuTitles.playlist, isOn: playing), key: "l", [.command, .shift], to: view)
        let edit = NSMenu(title: "Edit")
        add("Copy", key: "c", [.command], to: edit)
        for (title, sub) in [("Reel", app), ("Playback", playback), ("View", view), ("Edit", edit)] {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = sub
            menu.addItem(top)
        }
    }

    func item(_ title: String) -> NSMenuItem? { ShortcutMenuWalker.leaves(of: menu).first { $0.stableName == MenuTitles.stableName(of: title) }?.item }

    /// Presses a key against the menu the way the system does.
    func press(_ key: String, _ flags: NSEvent.ModifierFlags = []) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                     characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
        return menu.performKeyEquivalent(with: event)
    }
}

private func keyEvent(_ chars: String, ignoring: String? = nil, _ flags: NSEvent.ModifierFlags = [], keyCode: UInt16 = 0) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                     characters: chars, charactersIgnoringModifiers: ignoring ?? chars, isARepeat: false, keyCode: keyCode)!
}

private func spin(_ seconds: Double = 0.15) async { try? await Task.sleep(for: .seconds(seconds)) }

// MARK: - Keys

@MainActor
final class ShortcutBindingTests: XCTestCase {
    func testRecordedEventsBecomeTheMenuForm() {
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent("d", [.command])), ShortcutBinding(key: "d", flags: [.command]))
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent("D", [.command, .shift])), ShortcutBinding(key: "d", flags: [.command, .shift]), "a letter keeps Shift as a modifier")
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent("+", [.command, .shift])), ShortcutBinding(key: "+", flags: [.command]), "a symbol Shift makes carries it in itself, like the default Command-Plus")
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent(ShortcutKeys.up, [.option, .function, .numericPad]))?.dump, "⌥Up", "the arrow keys' own flags are ignored")
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent(" "))?.dump, "Space")
        XCTAssertEqual(ShortcutBinding.from(event: keyEvent("\u{7F}", keyCode: 51))?.key, ShortcutKeys.delete)
        XCTAssertNil(ShortcutBinding.from(event: keyEvent("\u{F704}")), "function keys belong to the system")
        XCTAssertNil(ShortcutBinding.from(event: keyEvent("")))
    }

    func testReservedKeysAreRefusedWithAReason() {
        let refused: [(String, NSEvent.ModifierFlags)] = [("q", [.command]), ("h", [.command]), ("h", [.command, .option]), (" ", [.command]), (ShortcutKeys.tab, [.command]),
                                                           ("`", [.command]), (ShortcutKeys.left, [.control]), (ShortcutKeys.up, [.control]), ("3", [.command, .shift]),
                                                           (ShortcutKeys.escape, []), ("q", [.command, .control]), ("1", [.control])]
        for (key, flags) in refused {
            let binding = ShortcutBinding(key: key, flags: flags)
            let reason = ShortcutReserved.reason(for: binding)
            XCTAssertNotNil(reason, "\(binding) should be reserved")
            XCTAssertFalse(reason?.isEmpty ?? true)
        }
        let free: [(String, NSEvent.ModifierFlags)] = [("d", [.command]), ("p", []), (ShortcutKeys.left, [.command, .option]), ("j", [.shift])]
        for (key, flags) in free {
            XCTAssertNil(ShortcutReserved.reason(for: ShortcutBinding(key: key, flags: flags)), "\(key)")
        }
    }

    func testFileFormRoundTripsEveryKind() {
        let samples = [ShortcutBinding(key: "d", flags: [.command, .shift]), ShortcutBinding(key: " ", flags: []), ShortcutBinding(key: ShortcutKeys.pageDown, flags: [.option]),
                       ShortcutBinding(key: "+", flags: [.command]), ShortcutBinding.none, ShortcutBinding(key: ShortcutKeys.delete, flags: [])]
        for binding in samples {
            XCTAssertEqual(ShortcutBinding.fromFile(key: binding.fileKey, modifiers: binding.fileModifiers), binding, "\(binding)")
        }
        XCTAssertNil(ShortcutBinding.fromFile(key: "ab", modifiers: []))
        XCTAssertNil(ShortcutBinding.fromFile(key: "d", modifiers: ["hyper"]))
        XCTAssertNil(ShortcutBinding.fromFile(key: "\u{F704}", modifiers: []))
    }

    func testEveryKeyRowHasWordsForVoiceOver() {
        let binding = ShortcutBinding(key: "d", flags: [.command])
        let row = EditableShortcut(id: "x", group: "Playback", action: "Add Bookmark", kind: .menu, scope: "menu", binding: binding,
                                   defaultBinding: ShortcutBinding(key: "b", flags: [.command]), lockedReason: nil)
        XCTAssertEqual(row.accessibilityLabel, "Add Bookmark, Command D, changed from Command B")
        XCTAssertEqual(row.accessibilityHint, "Press to record a new shortcut")
        let locked = EditableShortcut(id: "y", group: "Edit", action: "Copy", kind: .menu, scope: "menu", binding: ShortcutBinding(key: "c", flags: [.command]),
                                      defaultBinding: ShortcutBinding(key: "c", flags: [.command]), lockedReason: "a standard editing command")
        XCTAssertEqual(locked.accessibilityLabel, "Copy, Command C, cannot be changed, a standard editing command")
        XCTAssertEqual(locked.accessibilityHint, "")
        XCTAssertTrue(ShortcutBinding.none.spoken.allSatisfy { $0.isASCII })
    }
}

// MARK: - The store and its file

final class ShortcutOverridesTests: XCTestCase {
    func testChangesPersistAndComeBackInANewStore() {
        let defaults = MemoryDefaults()
        let store = ShortcutOverrides(defaults: defaults)
        store.set(ShortcutBinding(key: "p", flags: []), for: "Playback ▸ Play or Pause", default: ShortcutBinding(key: " ", flags: []))
        store.set(.none, for: "Audio ▸ Mute", default: ShortcutBinding(key: "m", flags: []))
        let again = ShortcutOverrides(defaults: defaults)
        XCTAssertEqual(again.overrides, store.overrides)
        XCTAssertEqual(again.override(for: "Playback ▸ Play or Pause")?.dump, "P")
        XCTAssertEqual(again.override(for: "Audio ▸ Mute"), ShortcutBinding.none)
    }

    func testSettingTheDefaultBackRemovesTheEntry() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let original = ShortcutBinding(key: "m", flags: [])
        store.set(ShortcutBinding(key: "n", flags: []), for: "Audio ▸ Mute", default: original)
        XCTAssertFalse(store.isEmpty)
        store.set(original, for: "Audio ▸ Mute", default: original)
        XCTAssertTrue(store.isEmpty)
    }

    func testAnEmptyStoreWritesNothingUntilSomethingChanges() {
        let defaults = MemoryDefaults()
        _ = ShortcutOverrides(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: ShortcutOverrides.defaultsKey))
    }

    private func file(_ shortcuts: [[String: Any]], format: String = ShortcutOverrides.fileFormat, version: Int = 1) -> Data {
        try! JSONSerialization.data(withJSONObject: ["format": format, "version": version, "shortcuts": shortcuts])
    }

    func testExportThenImportGivesTheSameSet() throws {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        store.set(ShortcutBinding(key: "d", flags: [.command, .shift]), for: "Playback ▸ Bookmarks ▸ Add Bookmark", default: ShortcutBinding(key: "d", flags: [.command]))
        store.set(.none, for: "Audio ▸ Mute", default: ShortcutBinding(key: "m", flags: []))
        let data = try store.exportData()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"Reel Shortcuts\""))
        XCTAssertEqual(try ShortcutOverrides.parse(data).accepted, store.overrides)
    }

    func testParseIsBounded() throws {
        XCTAssertThrowsError(try ShortcutOverrides.parse(Data(count: ShortcutOverrides.maxFileBytes + 1)))
        XCTAssertThrowsError(try ShortcutOverrides.parse(Data("not json".utf8)))
        XCTAssertThrowsError(try ShortcutOverrides.parse(file([], format: "Other")))
        XCTAssertThrowsError(try ShortcutOverrides.parse(file([], version: 2)), "a newer file is not guessed at")
        let many = (0..<(ShortcutOverrides.maxEntries + 1)).map { ["command": "c\($0)", "key": "a", "modifiers": ["command"]] as [String: Any] }
        XCTAssertThrowsError(try ShortcutOverrides.parse(file(many)))
        let result = try ShortcutOverrides.parse(file([
            ["command": "Good", "key": "g", "modifiers": ["command"]],
            ["command": "Good", "key": "h", "modifiers": ["option"]],                         // repeated command
            ["command": "Reserved", "key": "q", "modifiers": ["command"]],                    // reserved key
            ["command": "BadKey", "key": "toolong", "modifiers": []],
            ["command": "BadModifier", "key": "a", "modifiers": ["hyper"]],
            ["command": String(repeating: "x", count: ShortcutOverrides.maxCommandLength + 1), "key": "a", "modifiers": []],
            ["command": "Cleared", "key": "", "modifiers": []],
        ]))
        XCTAssertEqual(Set(result.accepted.keys), ["Good", "Cleared"])
        XCTAssertEqual(result.accepted["Good"]?.dump, "⌘G", "the first of a repeated command wins")
        XCTAssertEqual(result.skipped.count, 5)
    }

    func testADamagedStoredValueIsIgnoredNotTrusted() {
        let defaults = MemoryDefaults()
        defaults.set("{broken", forKey: ShortcutOverrides.defaultsKey)
        XCTAssertTrue(ShortcutOverrides(defaults: defaults).isEmpty)
    }
}

// MARK: - The live menu bar

@MainActor
final class ShortcutApplierTests: XCTestCase {
    private func make(_ overrides: [String: ShortcutBinding] = [:]) -> (bar: FakeMenuBar, store: ShortcutOverrides, applier: ShortcutApplier) {
        let bar = FakeMenuBar()
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        for (id, binding) in overrides {
            let original = ShortcutMenuWalker.leaves(of: bar.menu).first { $0.id == id }.map { ShortcutBinding(item: $0.item) } ?? .none
            store.set(binding, for: id, default: original)
        }
        let applier = ShortcutApplier(store: store) { bar.menu }
        return (bar, store, applier)
    }

    func testAChangedShortcutReallyFiresTheCommand() {
        let (bar, _, applier) = make(["Playback ▸ Play or Pause": ShortcutBinding(key: "p", flags: [])])
        XCTAssertTrue(bar.press(" "), "before: Space plays")
        bar.fired = []
        applier.applyNow()
        XCTAssertFalse(bar.press(" "), "after: Space is free")
        XCTAssertTrue(bar.press("p"))
        XCTAssertEqual(bar.fired, ["Play"])
    }

    func testAShortcutWithModifiersAndNoShortcutWork() {
        let (bar, _, applier) = make(["Playback ▸ Bookmarks ▸ Add Bookmark": ShortcutBinding(key: "j", flags: [.command, .shift]),
                                      "Playback ▸ Mute": .none])
        applier.applyNow()
        XCTAssertTrue(bar.press("j", [.command, .shift]))
        XCTAssertFalse(bar.press("d", [.command]))
        XCTAssertFalse(bar.press("m"), "Mute has no shortcut")
        XCTAssertEqual(bar.fired, ["Add Bookmark"])
    }

    func testChangedShortcutsSurviveARebuildAndATitleFlip() async {
        let (bar, _, applier) = make(["Playback ▸ Play or Pause": ShortcutBinding(key: "p", flags: []),
                                      "View ▸ Show or Hide Playlist": ShortcutBinding(key: "y", flags: [.command])])
        applier.install()
        defer { applier.uninstall() }
        XCTAssertEqual(bar.item("Play")?.keyEquivalent, "p")
        // SwiftUI rebuilds the menus (new items, the code's own shortcuts) and the titles flip while playing.
        bar.playing = true
        bar.rebuild()
        XCTAssertEqual(bar.item("Pause")?.keyEquivalent, " ", "the rebuild put the original back")
        await spin()
        XCTAssertEqual(bar.item("Pause")?.keyEquivalent, "p", "the change is applied again after the rebuild")
        XCTAssertEqual(bar.item("Hide Playlist")?.keyEquivalent, "y")
        XCTAssertEqual(bar.item("Hide Playlist")?.keyEquivalentModifierMask, [.command])
        bar.fired = []
        XCTAssertTrue(bar.press("p"))
        XCTAssertEqual(bar.fired, ["Pause"])
        // And back again.
        bar.playing = false
        bar.rebuild()
        await spin()
        XCTAssertEqual(bar.item("Play")?.keyEquivalent, "p")
    }

    func testTheRebuildOfASingleItemIsCaughtToo() async {
        let (bar, _, applier) = make(["Playback ▸ Play or Pause": ShortcutBinding(key: "p", flags: [])])
        applier.install()
        defer { applier.uninstall() }
        // SwiftUI also updates an item in place: title and shortcut set again.
        let item = bar.item("Play")!
        item.title = "Pause"
        item.keyEquivalent = " "
        await spin()
        XCTAssertEqual(item.keyEquivalent, "p")
    }

    func testRestoringTheDefaultPutsTheOriginalBack() async {
        let (bar, store, applier) = make(["Playback ▸ Play or Pause": ShortcutBinding(key: "p", flags: [])])
        applier.install()
        defer { applier.uninstall() }
        XCTAssertEqual(bar.item("Play")?.keyEquivalent, "p")
        store.remove("Playback ▸ Play or Pause")
        await spin()
        XCTAssertEqual(bar.item("Play")?.keyEquivalent, " ")
        XCTAssertTrue(bar.press(" "))
    }

    func testNothingIsWalkedWhileNothingIsChanged() async {
        let (bar, _, applier) = make()
        applier.install()
        defer { applier.uninstall() }
        bar.rebuild()
        bar.playing = true
        bar.rebuild()
        await spin()
        XCTAssertEqual(applier.passes, 0, "with no changed shortcuts the menu bar is never walked")
    }

    func testOnlyTheMainMenuIsWatched() async {
        let (_, store, applier) = make(["Playback ▸ Mute": ShortcutBinding(key: "n", flags: [])])
        applier.install()
        defer { applier.uninstall() }
        let before = applier.passes
        _ = store
        let context = NSMenu(title: "Context")
        context.addItem(NSMenuItem(title: "One", action: nil, keyEquivalent: ""))
        await spin()
        XCTAssertEqual(applier.passes, before, "a context menu changing is none of this")
    }

    func testIdentitiesAreStablePaths() {
        let bar = FakeMenuBar()
        let ids = ShortcutMenuWalker.leaves(of: bar.menu).map(\.id)
        XCTAssertTrue(ids.contains("Playback ▸ Play or Pause"))
        XCTAssertTrue(ids.contains("Playback ▸ Bookmarks ▸ Add Bookmark"))
        XCTAssertTrue(ids.contains("View ▸ Show or Hide Playlist"))
        XCTAssertEqual(Set(ids).count, ids.count)
        bar.playing = true
        bar.rebuild()
        XCTAssertEqual(ShortcutMenuWalker.leaves(of: bar.menu).map(\.id), ids, "flipped titles keep their identity")
    }

    func testABareKeyGoesToTheTextFieldNotTheMenu() throws {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        store.set(ShortcutBinding(key: "x", flags: []), for: "Playback ▸ Mute", default: ShortcutBinding(key: "m", flags: []))
        XCTAssertTrue(store.hasPlainKeys)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView = text
        window.makeFirstResponder(text)
        defer { window.close() }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
        XCTAssertTrue(ShortcutApplier.sendBareKeyToTextField(event, store: store), "the field takes the key")
        // A Command combination is a menu key even in a field; a key nobody assigned is left alone; no field, no interference.
        let command = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                       characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
        XCTAssertFalse(ShortcutApplier.sendBareKeyToTextField(command, store: store))
        let other = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6)!
        XCTAssertFalse(ShortcutApplier.sendBareKeyToTextField(other, store: store))
        window.makeFirstResponder(nil)
        XCTAssertFalse(ShortcutApplier.sendBareKeyToTextField(event, store: store))
        let empty = ShortcutOverrides(defaults: MemoryDefaults())
        window.makeFirstResponder(text)
        XCTAssertFalse(ShortcutApplier.sendBareKeyToTextField(event, store: empty), "with no changed bare keys the monitor does nothing")
    }
}

// MARK: - The editor

@MainActor
final class ShortcutEditorTests: XCTestCase {
    private func make() -> (editor: ShortcutEditor, bar: FakeMenuBar, store: ShortcutOverrides, applier: ShortcutApplier) {
        let bar = FakeMenuBar()
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let applier = ShortcutApplier(store: store) { bar.menu }
        let editor = ShortcutEditor(store: store, applier: applier) { bar.menu }
        return (editor, bar, store, applier)
    }

    private func record(_ editor: ShortcutEditor, _ id: String, _ key: String, _ flags: NSEvent.ModifierFlags = []) {
        editor.beginRecording(id)
        editor.record(ShortcutBinding(key: key, flags: flags))
    }

    func testTheListHasEveryCommandAndNoInfoRowsOrStandardExtras() {
        let (editor, _, _, _) = make()
        let ids = editor.shortcuts.map(\.id)
        XCTAssertTrue(ids.contains("Playback ▸ Bookmarks ▸ Export Bookmarks…"), "a command with no shortcut can be given one")
        XCTAssertFalse(ids.contains { $0.contains("Audio Delay") }, "a line that shows a value is no command")
        XCTAssertEqual(editor.shortcut("Edit ▸ Copy")?.lockedReason, "a standard editing command")
        XCTAssertEqual(editor.shortcut("Reel ▸ Quit Reel")?.lockedReason, nil, "the fake Quit has no standard action")
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding.dump, "M")
        for action in PlayerKeyAction.allCases { XCTAssertNotNil(editor.shortcut(action.id), action.action) }
    }

    func testRecordingAFreeKeyChangesTheMenuAndSurvivesARebuild() async {
        let (editor, bar, store, applier) = make()
        applier.install()
        defer { applier.uninstall() }
        record(editor, "Playback ▸ Mute", "n")
        XCTAssertNil(editor.recordingID)
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding.dump, "N")
        XCTAssertTrue(editor.shortcut("Playback ▸ Mute")?.isCustom ?? false)
        XCTAssertEqual(store.override(for: "Playback ▸ Mute")?.dump, "N")
        XCTAssertTrue(bar.press("n"))
        bar.rebuild()
        await spin()
        XCTAssertEqual(bar.item("Mute")?.keyEquivalent, "n")
        XCTAssertEqual(editor.message, "Mute is N.")
    }

    func testAConflictAsksAndReplaceTakesTheKeyAway() {
        let (editor, bar, store, _) = make()
        record(editor, "Playback ▸ Mute", "d", [.command])    // ⌘D belongs to Add Bookmark
        XCTAssertEqual(editor.pending?.other.action, "Add Bookmark")
        XCTAssertEqual(editor.pending?.message, "⌘D is already used by Add Bookmark.")
        XCTAssertEqual(store.override(for: "Playback ▸ Mute"), nil, "nothing changed yet")
        editor.resolve(replace: true)
        XCTAssertNil(editor.pending)
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding.dump, "⌘D")
        XCTAssertEqual(editor.shortcut("Playback ▸ Bookmarks ▸ Add Bookmark")?.binding, ShortcutBinding.none)
        XCTAssertEqual(bar.item("Add Bookmark")?.keyEquivalent, "")
        XCTAssertEqual(editor.message, "Mute is ⌘D. Add Bookmark has no shortcut now.")
        // Exactly one command answers to the key.
        let holders = editor.shortcuts.filter { $0.scope == "menu" && $0.binding == ShortcutBinding(key: "d", flags: [.command]) }
        XCTAssertEqual(holders.map(\.action), ["Mute"])
    }

    func testCancelLeavesEverythingAsItWas() {
        let (editor, _, store, _) = make()
        record(editor, "Playback ▸ Mute", "d", [.command])
        editor.resolve(replace: false)
        XCTAssertNil(editor.pending)
        XCTAssertTrue(store.isEmpty)
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding.dump, "M")
        XCTAssertEqual(editor.shortcut("Playback ▸ Bookmarks ▸ Add Bookmark")?.binding.dump, "⌘D")
    }

    func testReservedAndLockedKeysAreRefusedWithAReason() {
        let (editor, _, store, _) = make()
        editor.beginRecording("Playback ▸ Mute")
        editor.record(ShortcutBinding(key: "q", flags: [.command]))
        XCTAssertEqual(editor.message, "⌘Q quits Reel.")
        XCTAssertEqual(editor.recordingID, "Playback ▸ Mute", "the row keeps recording so another key can be tried")
        editor.record(ShortcutBinding(key: ShortcutKeys.left, flags: [.control]))
        XCTAssertTrue(editor.message.contains("Mission Control"))
        editor.record(ShortcutBinding(key: "c", flags: [.command]))      // Copy is a standard command
        XCTAssertTrue(editor.message.contains("Copy"), editor.message)
        XCTAssertNotNil(editor.recordingID)
        XCTAssertTrue(store.isEmpty)
        editor.cancelRecording()
        editor.beginRecording("Edit ▸ Copy")
        XCTAssertNil(editor.recordingID, "a standard command cannot be recorded")
        XCTAssertTrue(editor.message.contains("cannot be changed"))
        editor.beginRecording(PlayerKeyAction.closePanel.id)
        XCTAssertNil(editor.recordingID, "Escape is fixed")
    }

    func testDeleteRemovesAShortcut() {
        let (editor, bar, _, _) = make()
        editor.beginRecording("Playback ▸ Mute")
        editor.clearRecording()
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding, ShortcutBinding.none)
        XCTAssertEqual(bar.item("Mute")?.keyEquivalent, "")
        XCTAssertEqual(editor.message, "Mute has no shortcut now.")
    }

    func testRestoreDefaultAndRestoreAll() {
        let (editor, bar, store, _) = make()
        record(editor, "Playback ▸ Mute", "n")
        record(editor, "Playback ▸ Bookmarks ▸ Export Bookmarks…", "e", [.command, .option])
        XCTAssertEqual(editor.customCount, 2)
        editor.restoreDefault("Playback ▸ Mute")
        XCTAssertEqual(bar.item("Mute")?.keyEquivalent, "m")
        XCTAssertEqual(editor.customCount, 1)
        XCTAssertEqual(editor.message, "Mute is M again.")
        editor.restoreAllDefaults()
        XCTAssertEqual(editor.customCount, 0)
        XCTAssertTrue(store.isEmpty)
        XCTAssertEqual(bar.item("Export Bookmarks…")?.keyEquivalent, "")
        XCTAssertEqual(editor.message, "All shortcuts are back to their defaults.")
    }

    func testChangesPersistToANewEditor() {
        let (editor, bar, store, _) = make()
        record(editor, "Playback ▸ Mute", "n")
        let reopened = ShortcutEditor(store: store, applier: ShortcutApplier(store: store) { bar.menu }) { bar.menu }
        XCTAssertEqual(reopened.shortcut("Playback ▸ Mute")?.binding.dump, "N")
        XCTAssertEqual(reopened.shortcut("Playback ▸ Mute")?.defaultBinding.dump, "M")
    }

    func testTheTitleFlipsDoNotSplitACommand() {
        let (editor, bar, _, _) = make()
        record(editor, "Playback ▸ Play or Pause", "p")
        bar.playing = true
        bar.rebuild()
        let reopened = ShortcutEditor(store: ShortcutOverrides.shared, applier: nil, menu: { bar.menu })
        XCTAssertNotNil(reopened.shortcut("Playback ▸ Play or Pause"))
        XCTAssertEqual(editor.shortcuts.filter { $0.action == "Play or Pause" }.count, 1)
    }

    func testSearchFindsRowsByActionAndKey() {
        let (editor, _, _, _) = make()
        let rows = editor.shortcuts.map(ShortcutEditorList.row(for:))
        XCTAssertEqual(ShortcutCatalog.filter(rows, query: "bookmark").map(\.commandID).contains("Playback ▸ Bookmarks ▸ Add Bookmark"), true)
        XCTAssertEqual(ShortcutCatalog.filter(rows, query: "cmd d").map(\.action), ["Bookmarks ▸ Add Bookmark"], "a command in a submenu is named with its submenu")
    }

    func testExportThenImportIntoAFreshSetKeepsTheChanges() throws {
        let (editor, bar, store, _) = make()
        record(editor, "Playback ▸ Mute", "n")
        record(editor, "Playback ▸ Bookmarks ▸ Export Bookmarks…", "e", [.command, .option])
        let data = try editor.exportData()
        editor.restoreAllDefaults()
        XCTAssertTrue(store.isEmpty)
        editor.importData(data)
        XCTAssertEqual(editor.shortcut("Playback ▸ Mute")?.binding.dump, "N")
        XCTAssertEqual(bar.item("Export Bookmarks…")?.keyEquivalent, "e")
        XCTAssertEqual(editor.message, "Imported 2 shortcuts.")
    }

    func testImportDropsCollisionsReservedKeysAndGarbage() throws {
        let (editor, _, store, _) = make()
        let file: [String: Any] = ["format": "Reel Shortcuts", "version": 1, "shortcuts": [
            ["command": "Playback ▸ Mute", "key": "d", "modifiers": ["command"]],                        // collides with Add Bookmark's default
            ["command": "Playback ▸ Bookmarks ▸ Export Bookmarks…", "key": "q", "modifiers": ["command"]], // reserved
            ["command": "Edit ▸ Copy", "key": "k", "modifiers": ["command"]],                           // locked
            ["command": "Playback ▸ Bookmarks ▸ Remove Bookmark", "key": "r", "modifiers": ["command"]],  // fine
        ]]
        editor.importData(try JSONSerialization.data(withJSONObject: file))
        XCTAssertEqual(store.overrides.keys.sorted(), ["Playback ▸ Bookmarks ▸ Remove Bookmark"])
        XCTAssertTrue(editor.message.hasPrefix("Imported 1 shortcuts."), editor.message)
        XCTAssertTrue(editor.message.contains("3 could not be used"), editor.message)
        editor.importData(Data("garbage".utf8))
        XCTAssertEqual(editor.message, "This is not a Reel shortcut file.")
        XCTAssertEqual(store.overrides.count, 1, "a bad file changes nothing")
    }

    func testASwapImportsCleanly() throws {
        let (editor, bar, _, _) = make()
        let file: [String: Any] = ["format": "Reel Shortcuts", "version": 1, "shortcuts": [
            ["command": "Playback ▸ Bookmarks ▸ Add Bookmark", "key": "b", "modifiers": ["command", "option"]],
            ["command": "Playback ▸ Bookmarks ▸ Remove Bookmark", "key": "d", "modifiers": ["command"]],
        ]]
        editor.importData(try JSONSerialization.data(withJSONObject: file))
        XCTAssertEqual(bar.item("Add Bookmark")?.keyEquivalent, "b")
        XCTAssertEqual(bar.item("Remove Bookmark")?.keyEquivalent, "d")
        XCTAssertEqual(editor.message, "Imported 2 shortcuts.")
    }

    func testRowsKeepTheirSizeWhileRecording() {
        let (editor, _, _, _) = make()
        func size(_ recording: Bool) -> CGSize {
            if recording { editor.beginRecording("Playback ▸ Mute") } else { editor.cancelRecording() }
            let entry = editor.shortcut("Playback ▸ Mute")!
            let host = NSHostingView(rootView: ShortcutEditorRow(editor: editor, entry: entry).frame(width: 560, height: KeyboardShortcutsView.rowHeight).reelHDREnvironment())
            host.frame = NSRect(x: 0, y: 0, width: 560, height: KeyboardShortcutsView.rowHeight)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let idle = size(false), recording = size(true)
        XCTAssertEqual(idle, recording, "recording a key does not change the row")
        XCTAssertEqual(ShortcutEditorStrip.height, 40)
    }
}

// MARK: - The player's own keys

@MainActor
final class PlayerKeyActionTests: XCTestCase {
    func testDefaultsAreExactlyTheKeysTheListAlwaysShowed() {
        XCTAssertEqual(PlayerKeyAction.allCases.count, NonMenuShortcuts.keys.count)
        for (action, entry) in zip(PlayerKeyAction.allCases, NonMenuShortcuts.keys) {
            XCTAssertEqual(action.action, entry.action)
            XCTAssertEqual(action.defaultBinding, ShortcutBinding(key: entry.key, flags: entry.flags), entry.action)
            XCTAssertEqual(action.id, "\(entry.group) ▸ \(entry.action)")
        }
    }

    func testTranscriptKeysResolveByDefaultAndShiftExtends() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let down = ShortcutBinding(key: ShortcutKeys.down, flags: [])
        XCTAssertEqual(PlayerKeyAction.transcriptHit(for: down, in: store)?.action, .transcriptNext)
        XCTAssertEqual(PlayerKeyAction.transcriptHit(for: down, in: store)?.extending, false)
        let shiftDown = PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: ShortcutKeys.down, flags: [.shift]), in: store)
        XCTAssertEqual(shiftDown?.action, .transcriptNext)
        XCTAssertEqual(shiftDown?.extending, true)
        XCTAssertEqual(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: "a", flags: [.command]), in: store)?.action, .transcriptSelectAll)
        XCTAssertNil(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: "j", flags: []), in: store), "an unassigned key is left to everything else")
        XCTAssertNil(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: ShortcutKeys.down, flags: [.command]), in: store))
    }

    func testAChangedTranscriptKeyMovesTheAction() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        store.set(ShortcutBinding(key: "j", flags: []), for: PlayerKeyAction.transcriptNext.id, default: PlayerKeyAction.transcriptNext.defaultBinding)
        XCTAssertEqual(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: "j", flags: []), in: store)?.action, .transcriptNext)
        XCTAssertNil(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: ShortcutKeys.down, flags: []), in: store), "the old key no longer does it")
        XCTAssertEqual(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: "j", flags: [.shift]), in: store)?.extending, true)
        store.set(.none, for: PlayerKeyAction.transcriptPrevious.id, default: PlayerKeyAction.transcriptPrevious.defaultBinding)
        XCTAssertNil(PlayerKeyAction.transcriptHit(for: ShortcutBinding(key: ShortcutKeys.up, flags: []), in: store))
    }

    func testFixedKeysCannotBeChangedByAFile() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        store.set(ShortcutBinding(key: "x", flags: []), for: PlayerKeyAction.closePanel.id, default: PlayerKeyAction.closePanel.defaultBinding)
        XCTAssertEqual(PlayerKeyAction.closePanel.binding(in: store), PlayerKeyAction.closePanel.defaultBinding)
        XCTAssertEqual(PlayerKeyAction.playlistPlay.binding(in: store), PlayerKeyAction.playlistPlay.defaultBinding)
    }

    func testPlaylistRemoveFollowsTheStore() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        XCTAssertTrue(PlayerKeyAction.playlistRemoveIsDefault(in: store))
        XCTAssertTrue(PlayerKeyAction.removesPlaylistFiles(ShortcutBinding(key: ShortcutKeys.delete, flags: []), in: store))
        store.set(ShortcutBinding(key: "x", flags: [.command]), for: PlayerKeyAction.playlistRemove.id, default: PlayerKeyAction.playlistRemove.defaultBinding)
        XCTAssertFalse(PlayerKeyAction.playlistRemoveIsDefault(in: store))
        XCTAssertTrue(PlayerKeyAction.removesPlaylistFiles(ShortcutBinding(key: "x", flags: [.command]), in: store))
        XCTAssertFalse(PlayerKeyAction.removesPlaylistFiles(ShortcutBinding(key: ShortcutKeys.delete, flags: []), in: store))
    }

    func testKeyRowsOfTheListShowTheChangedKey() {
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        store.set(ShortcutBinding(key: "j", flags: []), for: PlayerKeyAction.transcriptNext.id, default: PlayerKeyAction.transcriptNext.defaultBinding)
        let row = ShortcutCatalog.keyRows(store: store).first { $0.action == "Transcript: Next Line" }
        XCTAssertEqual(row?.dump, "J")
        XCTAssertEqual(row?.accessibilityLabel, "Transcript: Next Line, J")
        XCTAssertEqual(ShortcutCatalog.keyRows(store: store).count, NonMenuShortcuts.keys.count)
    }

    func testEveryKeyOfTheTranscriptHandlerIsRoutedThroughTheStore() throws {
        // The view must not keep its own key table: a key handled there that is not an action here could never be changed.
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/TranscriptPanelView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("PlayerKeyAction.transcriptHit"))
        XCTAssertFalse(source.contains("case .upArrow:"))
    }
}

// MARK: - The launched app

final class ShortcutCLITests: XCTestCase {
    private func run(_ arguments: [String], timeout: TimeInterval = 40) throws -> [String] {
        let binary = Bundle(for: ShortcutCLITests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    func testTheRealMenuBarShowsChangedShortcutsAndTheirDefaults() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-shortcut-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("set.json")
        let json: [String: Any] = ["format": "Reel Shortcuts", "version": 1, "shortcuts": [
            ["command": "Playback ▸ Play or Pause", "key": "p", "modifiers": []],
            ["command": "Playback ▸ Bookmarks ▸ Add Bookmark", "key": "b", "modifiers": ["command"]],
            ["command": "Audio ▸ Mute", "key": "", "modifiers": []],
        ]]
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let lines = try run(["--shortcuts", "--shortcut-overrides", file.path]).map { $0.components(separatedBy: "\t") }
        XCTAssertGreaterThan(lines.count, 60)
        let play = try XCTUnwrap(lines.first { $0.count > 7 && $0[2] == "Play or Pause" })
        XCTAssertEqual(play[3], "P")
        XCTAssertEqual(play[6], "Space", "the default is still shown")
        XCTAssertEqual(play[7], "custom")
        let bookmark = try XCTUnwrap(lines.first { $0.count > 7 && $0[2] == "Add Bookmark" })
        XCTAssertEqual(bookmark[3], "⌘B")
        XCTAssertEqual(bookmark[6], "⌘D")
        XCTAssertNil(lines.first { $0.count > 2 && $0[2] == "Mute" }, "a command with no shortcut is not listed")
        // Nothing else changed.
        let untouched = lines.filter { $0.count > 7 && $0[7] == "custom" }.map { $0[2] }
        XCTAssertEqual(Set(untouched), ["Play or Pause", "Add Bookmark"])
    }

    func testWithoutAFileNothingIsCustom() throws {
        let lines = try run(["--shortcuts"]).map { $0.components(separatedBy: "\t") }
        XCTAssertGreaterThan(lines.count, 60)
        XCTAssertTrue(lines.allSatisfy { $0.count < 8 || $0[7] != "custom" })
        for line in lines where line.count > 7 && line[0] == "menu" { XCTAssertEqual(line[3], line[6], line[2]) }
    }
}

// MARK: - Hunt "Round 48"

@MainActor
final class ShortcutRound48Tests: XCTestCase {
    private func make() -> (editor: ShortcutEditor, bar: FakeMenuBar, store: ShortcutOverrides) {
        let bar = FakeMenuBar()
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let editor = ShortcutEditor(store: store, applier: ShortcutApplier(store: store) { bar.menu }) { bar.menu }
        return (editor, bar, store)
    }

    /// A bare key given to a transcript or playlist key while a menu command owns the same bare key: the menu is asked first, so the list would never
    /// see the key. The editor has to say so (Up and Down are the designed exception: the volume commands step aside while a list has the keyboard).
    func testABareKeyOfTheListCannotShadowAMenuCommand() {
        let (editor, _, store) = make()
        editor.beginRecording(PlayerKeyAction.transcriptNext.id)
        editor.record(ShortcutBinding(key: "m", flags: []))           // Mute is "m" in the fake menu bar
        XCTAssertEqual(editor.pending?.other.action, "Mute", "the key belongs to a menu command that would swallow it")
        XCTAssertNil(store.override(for: PlayerKeyAction.transcriptNext.id))
    }

    func testABareMenuKeyCannotTakeAKeyOfTheTranscriptList() {
        let (editor, _, _) = make()
        editor.beginRecording("Playback ▸ Mute")
        editor.record(ShortcutBinding(key: ShortcutKeys.pageDown, flags: []))     // the transcript's Page Down
        XCTAssertEqual(editor.pending?.other.action, "Transcript: Page Down")
    }

    func testArrowsStayAnAllowedOverlapBecauseTheVolumeCommandsStepAside() {
        XCTAssertTrue(ShortcutEditing.listOwnedMenuCommands.contains("Audio ▸ Volume Up"))
        let all = [EditableShortcut(id: "Audio ▸ Volume Up", group: "Audio", action: "Volume Up", kind: .menu, scope: "menu", binding: ShortcutBinding(key: ShortcutKeys.up, flags: []),
                                    defaultBinding: ShortcutBinding(key: ShortcutKeys.up, flags: []), lockedReason: nil),
                   EditableShortcut(id: PlayerKeyAction.transcriptPrevious.id, group: "Other Keys", action: "Transcript: Previous Line", kind: .key, scope: "transcript",
                                    binding: ShortcutBinding(key: ShortcutKeys.up, flags: []), defaultBinding: ShortcutBinding(key: ShortcutKeys.up, flags: []), lockedReason: nil)]
        XCTAssertEqual(ShortcutEditing.evaluate(ShortcutBinding(key: ShortcutKeys.up, flags: []), for: all[1].withBinding(.none), among: all), .assigned)
    }

    func testAKeyWithCommandIsNotAConflictAcrossScopes() {
        let (editor, _, _) = make()
        editor.beginRecording(PlayerKeyAction.transcriptNext.id)
        editor.record(ShortcutBinding(key: "d", flags: [.command]))   // ⌘D is Add Bookmark's: a menu key, the list never sees it anyway
        XCTAssertNil(editor.pending, "a Command key is for the menu bar and the list cannot get it")
    }
}

private extension EditableShortcut {
    func withBinding(_ binding: ShortcutBinding) -> EditableShortcut {
        var copy = self
        copy.binding = binding
        return copy
    }
}
