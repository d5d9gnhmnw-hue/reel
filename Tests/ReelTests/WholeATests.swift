import AppKit
import XCTest
@testable import Reel

/// 2.0 for somebody who comes from 1.1.1 and never signs in to a media server.
@MainActor
final class WholeAKeyTests: XCTestCase {
    override func setUp() async throws { PlexFeature.forced = true }
    override func tearDown() async throws { PlexFeature.forced = nil }

    private final class Target: NSObject {
        var fired: [String] = []
        @objc func run(_ sender: NSMenuItem) { fired.append(sender.title) }
    }

    /// The part of the menu bar with the keys of 2.0, in its order, as it is while no window of the feature is open.
    private func menuBar(_ target: Target) -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [(String, String, NSEvent.ModifierFlags, Bool)]) {
            let menu = NSMenu(title: title)
            menu.autoenablesItems = false
            for (name, key, flags, isOn) in items {
                let item = menu.addItem(withTitle: name, action: #selector(Target.run(_:)), keyEquivalent: key)
                item.keyEquivalentModifierMask = flags
                item.target = target
                item.isEnabled = isOn
            }
            let top = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            top.submenu = menu
        }
        add("View", [("Show Sidebar", "s", [.command, .control], false)])
        add("Subtitles", [("Larger", "=", [.option], true)])
        add(PlexFeature.shortName, [("Load Again", "r", [.command], false)])
        add("Window", [(PlexFeature.name, "p", [.command, .shift], true), ("Library", "", [], true), ("Conversions", "", [], true)])
        return bar
    }

    private func event(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        // (As the keyboard sends it: AppKit does not know a made-up ⇧⌘P.)
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: true))
        cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    private static let mine: [(id: String, title: String, key: String, code: UInt16, flags: NSEvent.ModifierFlags)] = [
        ("Subtitles ▸ Larger", "Larger", "s", 1, [.command, .control]),
        ("Window ▸ Library", "Library", "r", 15, [.command]),
        ("Window ▸ Conversions", "Conversions", "p", 35, [.command, .shift]),
    ]

    /// What 1.1.1 stored: three commands on keys that were free in it.
    private func stored() -> MemoryDefaults {
        let defaults = MemoryDefaults(), old = ShortcutOverrides(defaults: defaults)
        for one in Self.mine { old.set(ShortcutBinding(key: one.key, flags: one.flags), for: one.id, default: .none) }
        return defaults
    }

    func testKeysChosenIn111GoOnWorking() throws {
        _ = NSApplication.shared
        let defaults = stored(), target = Target(), bar = menuBar(target)
        ShortcutApplier(store: ShortcutOverrides(defaults: defaults)) { bar }.applyNow()
        for one in Self.mine {
            target.fired = []
            _ = bar.performKeyEquivalent(with: try event(one.code, one.flags))
            XCTAssertEqual(target.fired, [one.title], one.id)
        }
    }

    /// The same three from a file that 1.1.1 exported, put in place of the shortcuts in use.
    func testAFileOf111LosesNoKey() throws {
        _ = NSApplication.shared
        let file = try ShortcutOverrides(defaults: stored()).exportData()
        let store = ShortcutOverrides(defaults: MemoryDefaults()), target = Target(), bar = menuBar(target)
        let applier = ShortcutApplier(store: store) { bar }
        let editor = ShortcutEditor(store: store, applier: applier, menu: { bar })
        _ = editor.importData(file)
        for one in Self.mine { XCTAssertEqual(store.override(for: one.id), ShortcutBinding(key: one.key, flags: one.flags), "\(one.id): \(editor.message)") }
    }

    /// The command that gave its key up has none, also while its title is the other one.
    func testTheNewCommandsGiveTheirKeysUp() {
        let store = ShortcutOverrides(defaults: stored())
        for id in ["View ▸ Show or Hide Sidebar", "\(PlexFeature.shortName) ▸ Load Again", "Window ▸ \(PlexFeature.name)"] {
            XCTAssertEqual(store.override(for: id), ShortcutBinding.none, id)
        }
        XCTAssertEqual(MenuTitles.stableName(of: "Show Sidebar"), MenuTitles.stableName(of: "Hide Sidebar"))
    }

    /// The names under which they give them up are the ones the menu bar has.
    func testTheNewCommandsAreInTheMenuBarUnderTheseNames() throws {
        let binary = Bundle(for: WholeAKeyTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Reel")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "no Reel binary next to the tests")
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = ["--menus"]
        process.environment = ProcessInfo.processInfo.environment.merging(["REEL_SHOWS_XELP": "1"]) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let lines = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map { $0.components(separatedBy: "\t") }
        process.waitUntilExit()
        var owners: [String: [String]] = [:]
        for line in lines where line.count > 1 && line[1] != "-" { owners[line[1], default: []].append(line[0]) }
        XCTAssertEqual(owners["⌃⌘S"], ["View ▸ Show Sidebar"])
        XCTAssertEqual(owners["⌘R"], ["\(PlexFeature.shortName) ▸ Load Again"])
        XCTAssertEqual(owners["⇧⌘P"], ["Window ▸ \(PlexFeature.name)"])
        for (key, commands) in owners { XCTAssertEqual(commands.count, 1, "\(key): \(commands)") }
    }

    /// Without keys of one's own nothing changes: the new commands have theirs.
    func testTheNewKeysStandWhereNobodyUsesThem() {
        XCTAssertTrue(ShortcutOverrides(defaults: MemoryDefaults()).isEmpty)
    }
}
