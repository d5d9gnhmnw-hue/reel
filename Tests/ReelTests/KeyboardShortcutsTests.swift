import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The source tree, for the tests that read it.
enum ReelSources {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
}

/// What the launched app prints about its own menu bar (`--menus`, `--shortcuts`). One process each, shared by the tests of this file and
/// MenuOrganizationTests.
enum ReelCLI {
    struct MenuLine {
        let path: String, shortcut: String, enabled: Bool, tooltip: String
        var title: String { path.components(separatedBy: " ▸ ").last ?? path }
        var menu: String { path.components(separatedBy: " ▸ ").first ?? path }
        var depth: Int { path.components(separatedBy: " ▸ ").count }
    }

    struct ShortcutLine {
        let kind: String, group: String, action: String, dump: String, spoken: String, caps: String
    }

    nonisolated(unsafe) private static var cachedMenus: [MenuLine]?
    nonisolated(unsafe) private static var cachedShortcuts: [ShortcutLine]?

    private static func run(_ flag: String) throws -> [String] {
        let products = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
        let binary = products.appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process()
        process.executableURL = binary
        process.arguments = [flag]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    static func menus() throws -> [MenuLine] {
        if let cachedMenus { return cachedMenus }
        let lines = try run("--menus").map { line -> MenuLine in
            let p = line.components(separatedBy: "\t")
            return MenuLine(path: p[0], shortcut: p.count > 1 ? p[1] : "-", enabled: p.count > 2 && p[2] == "yes", tooltip: p.count > 3 ? p[3] : "")
        }
        XCTAssertGreaterThan(lines.count, 40, "the menu bar printed too little")
        cachedMenus = lines
        return lines
    }

    static func shortcuts() throws -> [ShortcutLine] {
        if let cachedShortcuts { return cachedShortcuts }
        let lines = try run("--shortcuts").map { line -> ShortcutLine in
            let p = line.components(separatedBy: "\t") + Array(repeating: "", count: 6)
            return ShortcutLine(kind: p[0], group: p[1], action: p[2], dump: p[3], spoken: p[4], caps: p[5])
        }
        XCTAssertGreaterThan(lines.count, 60, "the shortcut list printed too little")
        cachedShortcuts = lines
        return lines
    }

    private final class BundleToken {}
}

// MARK: - The key words

final class ShortcutKeysTests: XCTestCase {
    func testSpokenFormsNameKeysNeverGlyphs() {
        XCTAssertEqual(ShortcutKeys.spoken(key: "d", flags: [.command]), "Command D")
        XCTAssertEqual(ShortcutKeys.spoken(key: "d", flags: [.command, .shift]), "Shift Command D")
        XCTAssertEqual(ShortcutKeys.spoken(key: ShortcutKeys.right, flags: [.command, .option]), "Option Command Right Arrow")
        XCTAssertEqual(ShortcutKeys.spoken(key: " ", flags: []), "Space")
        XCTAssertEqual(ShortcutKeys.spoken(key: "[", flags: [.command]), "Command Left Bracket")
        XCTAssertEqual(ShortcutKeys.spoken(key: "\\", flags: [.option]), "Option Backslash")
        XCTAssertEqual(ShortcutKeys.spoken(key: "t", flags: [.command, .control]), "Control Command T")
        XCTAssertEqual(ShortcutKeys.spoken(key: ShortcutKeys.delete, flags: []), "Delete")
        XCTAssertEqual(ShortcutKeys.spoken(key: "/", flags: [.command]), "Command Slash")
    }

    func testCapsAndDumpUseTheOrderMacOSWrites() {
        XCTAssertEqual(ShortcutKeys.caps(key: "t", flags: [.command, .control, .option, .shift]), ["⌃", "⌥", "⇧", "⌘", "T"])
        XCTAssertEqual(ShortcutKeys.dump(key: ShortcutKeys.left, flags: [.command, .option]), "⌥⌘Left")
        XCTAssertEqual(ShortcutKeys.dump(key: "", flags: [.command]), "-")
        XCTAssertEqual(ShortcutKeys.caps(key: ShortcutKeys.pageUp, flags: []), ["Page Up"])
    }

    func testEverySpokenFormIsPlainAsciiWords() {
        let keys = ["a", "0", "[", "]", "\\", ",", ".", "/", "+", "-", " ", "\r", ShortcutKeys.up, ShortcutKeys.down, ShortcutKeys.left, ShortcutKeys.right,
                    ShortcutKeys.home, ShortcutKeys.end, ShortcutKeys.pageUp, ShortcutKeys.pageDown, ShortcutKeys.escape, ShortcutKeys.delete, "?"]
        for key in keys {
            let spoken = ShortcutKeys.spoken(key: key, flags: [.command, .option, .shift, .control])
            XCTAssertTrue(spoken.allSatisfy { $0.isASCII }, "\"\(spoken)\" has a symbol VoiceOver would read by its glyph name")
            XCTAssertFalse(spoken.contains("\\"), spoken)
        }
    }
}

// MARK: - The list

final class ShortcutListTests: XCTestCase {
    private func rows() -> [ShortcutRow] {
        [ShortcutRow(kind: .menu, group: "Playback", action: "Add Bookmark", caps: ["⌘", "D"], spoken: "Command D", dump: "⌘D"),
         ShortcutRow(kind: .menu, group: "Audio", action: "Mute", caps: ["M"], spoken: "M", dump: "M"),
         ShortcutRow(kind: .menu, group: "Playback", action: "Go to Time…", caps: ["⌘", "J"], spoken: "Command J", dump: "⌘J"),
         ShortcutRow(kind: .gesture, group: "Trackpad and Mouse", action: "Zoom the Picture", caps: ["Pinch with two fingers"], spoken: "Pinch with two fingers", dump: "", note: "Off in Settings")]
    }

    func testSearchIgnoresCaseAndAccentsAndFindsByKeyOrName() {
        let all = rows()
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "").count, 4)
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "BOOKMARK").map(\.action), ["Add Bookmark"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "command d").map(\.action), ["Add Bookmark"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "CMD J").map(\.action), ["Go to Time…"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "audio").map(\.action), ["Mute"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "  pinch  ").map(\.action), ["Zoom the Picture"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "off in settings").map(\.action), ["Zoom the Picture"])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "zzz"), [])
        XCTAssertEqual(ShortcutCatalog.filter(all, query: "ADD bóokmark").map(\.action), ["Add Bookmark"], "accents do not matter")
    }

    func testGroupsKeepTheirOrderOfFirstAppearance() {
        let grouped = ShortcutCatalog.grouped(rows())
        XCTAssertEqual(grouped.map(\.group), ["Playback", "Audio", "Trackpad and Mouse"])
        XCTAssertEqual(grouped[0].rows.map(\.action), ["Add Bookmark", "Go to Time…"])
    }

    func testEachRowIsReadAsActionThenShortcut() {
        let r = rows()
        XCTAssertEqual(r[0].accessibilityLabel, "Add Bookmark, Command D")
        XCTAssertEqual(r[3].accessibilityLabel, "Zoom the Picture, Pinch with two fingers, Off in Settings")
    }

    func testNonMenuKeysAreListedOnceEach() {
        let rows = ShortcutCatalog.keyRows()
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "a key row appears twice")
        XCTAssertEqual(rows.count, NonMenuShortcuts.keys.count)
        for entry in NonMenuShortcuts.keys {
            XCTAssertEqual(rows.filter { $0.action == entry.action }.count, 1, entry.action)
        }
        // The keys of the transcript list and Escape are the ones the key handlers use.
        let actions = rows.map(\.action)
        for needed in ["Close the Playlist or Transcript Panel", "Transcript: Go to the Selected Line", "Playlist: Remove the Selected Files"] { XCTAssertTrue(actions.contains(needed), needed) }
    }

    @MainActor
    func testEveryGestureAppearsOnceAndOffOnesSaySo() {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.gestureSeek = false
        let rows = ShortcutCatalog.gestureRows(prefs: prefs)
        XCTAssertEqual(rows.count, NonMenuShortcuts.Gesture.allCases.count + NonMenuShortcuts.mouse.count)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(rows.first { $0.action == "Seek" }?.note, "Off in Settings")
        XCTAssertEqual(rows.first { $0.action == "Zoom the Picture" }?.note, "")
        XCTAssertEqual(rows.first { $0.action == "Next or Previous in Playlist" }?.note, "Off in Settings", "the three-finger swipe is off by default")
    }

    func testFlippingTitlesShareOneStableName() {
        for flip in MenuTitles.flips {
            XCTAssertNotEqual(flip.off, flip.on)
            XCTAssertEqual(MenuTitles.stableName(of: flip.off), flip.stable)
            XCTAssertEqual(MenuTitles.stableName(of: flip.on), flip.stable)
        }
        XCTAssertEqual(MenuTitles.stableName(of: MenuTitles.skipBack(10)), "Skip Back")
        XCTAssertEqual(MenuTitles.stableName(of: MenuTitles.skipForward(30)), "Skip Forward")
        XCTAssertEqual(MenuTitles.stableName(of: "Skip Back 1 Minute"), "Skip Back 1 Minute", "a different command keeps its name")
        XCTAssertEqual(MenuTitles.stableName(of: "Mute"), "Mute")
    }
}

// MARK: - The launched app's real list against its real menu bar

final class ShortcutListAgainstTheMenuBarTests: XCTestCase {
    func testEveryMenuShortcutIsListedExactlyOnce() throws {
        let menus = try ReelCLI.menus().filter { $0.shortcut != "-" && $0.title != "Emoji & Symbols" }
        let listed = try ReelCLI.shortcuts().filter { $0.kind == "menu" }
        for line in menus {
            let found = listed.filter { $0.group == line.menu && $0.dump == line.shortcut && $0.action == (ShortcutCatalog.fullNames[line.path] ?? MenuTitles.stableName(of: line.title, in: line.menu)) }
            XCTAssertEqual(found.count, 1, "\(line.path) \(line.shortcut) is listed \(found.count) times")
        }
        XCTAssertEqual(listed.count, menus.count, "the list has rows that are not in the menu bar, or lacks some")
    }

    func testNothingIsListedTwiceAndNoMenuShortcutIsAlsoAKeyRow() throws {
        let all = try ReelCLI.shortcuts()
        var seen = Set<String>()
        for line in all {
            let id = "\(line.group)|\(line.action)|\(line.dump.isEmpty ? line.spoken : line.dump)"
            XCTAssertTrue(seen.insert(id).inserted, "\(id) is listed twice")
        }
        // A key row never repeats the key and action of a menu row.
        let menuKeys = Set(all.filter { $0.kind == "menu" }.map { "\($0.dump)|\($0.action)" })
        for key in all.filter({ $0.kind == "key" }) { XCTAssertFalse(menuKeys.contains("\(key.dump)|\(key.action)"), key.action) }
    }

    func testEveryNonMenuKeyAndGestureIsInTheLiveList() throws {
        let all = try ReelCLI.shortcuts()
        for entry in NonMenuShortcuts.keys {
            XCTAssertEqual(all.filter { $0.kind == "key" && $0.action == entry.action }.count, 1, entry.action)
        }
        for gesture in NonMenuShortcuts.Gesture.allCases {
            XCTAssertEqual(all.filter { $0.kind == "gesture" && $0.action == gesture.action && $0.spoken == gesture.how }.count, 1, gesture.action)
        }
        for mouse in NonMenuShortcuts.mouse {
            XCTAssertEqual(all.filter { $0.kind == "gesture" && $0.action == mouse.action && $0.spoken == mouse.how }.count, 1, mouse.action)
        }
    }

    func testPlainKeysOfThePlayerAreListedByTheirStableNames() throws {
        let all = try ReelCLI.shortcuts()
        func has(_ action: String, _ dump: String) -> Bool { all.contains { $0.action == action && $0.dump == dump } }
        XCTAssertTrue(has("Play or Pause", "Space"))
        XCTAssertTrue(has("Skip Back", "Left"))
        XCTAssertTrue(has("Skip Forward", "Right"))
        XCTAssertTrue(has("Volume Up", "Up"))
        XCTAssertTrue(has("Skip Intro, Recap or Credits", "K"))
        XCTAssertTrue(has("Show or Hide Playback Statistics", "⌘1"))
        XCTAssertTrue(has("Enter or Exit Full Screen", "F"))
        XCTAssertTrue(has("Keyboard Shortcuts", "⌘/"))
        XCTAssertFalse(all.contains { $0.action == "Play" || $0.action == "Pause" || $0.action.hasPrefix("Skip Back 1") && $0.dump == "Left" }, "a flipping title leaked into the list")
    }

    func testSpokenFormsOfTheLiveListAreWords() throws {
        for line in try ReelCLI.shortcuts() where line.kind != "gesture" {
            XCTAssertTrue(line.spoken.allSatisfy { $0.isASCII }, "\(line.action): \(line.spoken)")
            XCTAssertFalse(line.spoken.isEmpty)
        }
    }
}

// MARK: - The window

@MainActor
final class KeyboardShortcutsWindowTests: XCTestCase {
    private let sampleRows: [ShortcutRow] = (0..<90).map { i in
        ShortcutRow(kind: .menu, group: "Group \(i / 10)", action: "Action \(i)", caps: ["⌘", "\(i % 10)"], spoken: "Command \(i % 10)", dump: "⌘\(i % 10)")
    }

    private func measure(rows: [ShortcutRow], query: String) -> CGSize {
        let host = NSHostingView(rootView: KeyboardShortcutsView(rows: rows, initialQuery: query))
        host.frame = NSRect(origin: .zero, size: KeyboardShortcutsView.size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        window.close()
        return size
    }

    func testNothingResizesWhileFiltering() {
        let base = measure(rows: sampleRows, query: "")
        XCTAssertEqual(base, KeyboardShortcutsView.size)
        for query in ["action 1", "ACTION 77", "group 3", "nothing matches this"] {
            XCTAssertEqual(measure(rows: sampleRows, query: query), base, "the window changed size for the query \"\(query)\"")
        }
        XCTAssertEqual(measure(rows: [], query: ""), base)
    }

    func testOneFixedSizeSingleWindowThatCloses() {
        KeyboardShortcutsWindow.show()
        defer { KeyboardShortcutsWindow.close() }
        XCTAssertTrue(KeyboardShortcutsWindow.isOpen)
        let first = NSApp.windows.filter { $0.title == "Keyboard Shortcuts" }
        XCTAssertEqual(first.count, 1)
        KeyboardShortcutsWindow.show()
        let second = NSApp.windows.filter { $0.title == "Keyboard Shortcuts" }
        XCTAssertEqual(second.count, 1, "showing it again must not open a second window")
        XCTAssertTrue(first.first === second.first)
        let window = try! XCTUnwrap(second.first)
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.contentMinSize, KeyboardShortcutsView.size)
        XCTAssertEqual(window.contentMaxSize, KeyboardShortcutsView.size)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, KeyboardShortcutsView.size)
        KeyboardShortcutsWindow.close()
        XCTAssertFalse(KeyboardShortcutsWindow.isOpen)
        XCTAssertTrue(NSApp.windows.filter { $0.title == "Keyboard Shortcuts" && $0.isVisible }.isEmpty)
    }

    func testTheViewIsBuiltFromTheHDRStylesAndTheCatalogOnly() throws {
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/KeyboardShortcutsView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".reelHDREnvironment()"))
        XCTAssertTrue(source.contains(".hdrWhite("), "key caps are drawn with the HDR styles")
        XCTAssertTrue(source.contains("ShortcutCatalog.liveRows()"), "the list comes from the live menu bar")
        XCTAssertTrue(source.contains(".onExitCommand"), "Escape closes the window")
        XCTAssertTrue(source.contains(".accessibilityLabel(row.accessibilityLabel)"))
    }

    func testSettingsTitlesTheGestureSwitchesFromTheSameTable() throws {
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("Views/SettingsView.swift"), encoding: .utf8)
        for gesture in ["seek", "volume", "pinchZoom", "smartMagnify", "swipePlaylist"] {
            XCTAssertTrue(source.contains("NonMenuShortcuts.Gesture.\(gesture).settingsTitle"), "Settings does not take the \(gesture) title from the shortcut table")
        }
    }

    func testHelpMenuOpensItFromTheCommands() throws {
        let source = try String(contentsOf: ReelSources.folder.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(#"Button("Keyboard Shortcuts") { KeyboardShortcutsWindow.show() }"#))
    }
}
