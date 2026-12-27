import AppKit
import XCTest
@testable import Reel

/// Lane PX-HOUSE: the keys of the real window (design 4.3), sent the real way, past a menu bar that has them too.
final class PlexKeysHouseTests: PlexHouseCase {
    private final class Counter: NSObject {
        var fired: [String] = []
        @objc func act(_ sender: NSMenuItem) { fired.append(sender.title) }
    }

    private let counter = Counter()
    private var applier: ShortcutApplier!
    private var oldMenu: NSMenu?

    override func setUp() async throws {
        try await super.setUp()
        oldMenu = NSApp.mainMenu
        let bar = NSMenu(), playback = NSMenu(title: "Playback")
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        top.submenu = playback
        bar.addItem(top)
        for (key, flags) in [("m", NSEvent.ModifierFlags()), ("f", []), ("f", .command), ("[", .command), ("]", .command), ("1", .command)] {
            let item = NSMenuItem(title: (flags.contains(.command) ? "Command-" : "") + key, action: #selector(Counter.act), keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = counter
            playback.addItem(item)
        }
        NSApp.mainMenu = bar
        applier = ShortcutApplier(store: ShortcutOverrides(defaults: MemoryDefaults())) { bar }
        applier.install()
    }

    override func tearDown() async throws {
        applier.uninstall()
        NSApp.mainMenu = oldMenu
        try await super.tearDown()
    }

    private func press(_ key: String, _ flags: NSEvent.ModifierFlags = [], code: UInt16 = 0, in window: NSWindow) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                         characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
    }

    func testTheKeysOfTheWindow() async throws {
        let window = try await open()
        window.navigation.go(to: .library("1"))
        window.makeFirstResponder(nil)
        press("m", in: window)
        press("f", in: window)
        XCTAssertEqual(counter.fired, [], "a letter is no command for a film in another window")

        press("1", .command, in: window)
        XCTAssertTrue(window.showsStatistics)
        press("1", .command, in: window)
        XCTAssertFalse(window.showsStatistics)

        press("[", .command, in: window)
        XCTAssertEqual(window.navigation.place, .watch)
        press("]", .command, in: window)
        XCTAssertEqual(window.navigation.place, .library("1"))

        let shut = window.sidebar.isCollapsed
        press("s", [.command, .control], in: window)
        await wait({ window.sidebar.isCollapsed != shut }, "the sidebar")
        press("s", [.command, .control], in: window)
        await wait({ window.sidebar.isCollapsed == shut }, "the sidebar again")

        XCTAssertEqual(counter.fired, [])
    }

    func testEscapeGoesBack() async throws {
        let window = try await open()
        window.navigation.go(to: .library("1"))
        await pause()
        window.makeFirstResponder(nil)
        press("\u{1b}", code: 53, in: window)
        await wait({ window.navigation.place == .watch }, "Back", seconds: 2)
    }

    func testCommandFPutsTheTypingIntoTheSearchField() async throws {
        let window = try await open(.library("1"))
        window.navigation.go(to: .library("1"))
        window.makeKeyAndOrderFront(nil)
        press("f", .command, in: window)
        let field = try XCTUnwrap(window.bar.search?.searchField)
        await wait({ field.currentEditor() != nil && window.firstResponder === field.currentEditor() }, "the field")
        press("m", in: window)
        await wait({ window.navigation.searchText == "m" }, "the text, was \(window.navigation.searchText)")
        XCTAssertEqual(counter.fired, [])
    }
}
