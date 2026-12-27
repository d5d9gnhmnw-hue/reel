import AppKit
import XCTest
@testable import Reel

/// Lane PX-SEAM, row 18: the menu bar takes a bare key before the window in front does, even while its command is off, and its commands go to the last player window.
/// A window that says so gets its keys first. Keys go the real way: `NSApp.sendEvent`, past a main menu that has every one of them.
@MainActor
final class PlexKeysSeamTests: XCTestCase {
    private final class Counter: NSObject {
        var fired: [String] = []
        @objc func act(_ sender: NSMenuItem) { fired.append(sender.title) }
    }

    /// Writes down what reaches it, like the Plex window.
    private final class PlexLike: NSWindow, WantsKeysBeforeMenu {
        var got: [String] = []
        override var canBecomeKey: Bool { true }
        override func keyDown(with event: NSEvent) { got.append(PlexKeysSeamTests.name(event)) }
    }
    /// A page of it on which nothing has a use for the key.
    private final class PlexLikeWithoutUse: NSWindow, WantsKeysBeforeMenu {
        override var canBecomeKey: Bool { true }
        override func noResponder(for eventSelector: Selector) {}   // (no beeps from the tests)
    }
    private final class Ordinary: NSWindow {
        override var canBecomeKey: Bool { true }
        override func noResponder(for eventSelector: Selector) {}
    }

    nonisolated private static func name(_ event: NSEvent) -> String {
        let flags = event.modifierFlags
        return (flags.contains(.control) ? "Control-" : "") + (flags.contains(.option) ? "Option-" : "") + (flags.contains(.shift) ? "Shift-" : "") + (flags.contains(.command) ? "Command-" : "")
            + (event.charactersIgnoringModifiers ?? "?")
    }

    private static let bare = Array("abcdefghijklmnopqrstuvwxyz0123456789,./;'[]\\-=` ").map(String.init)
    private static let withCommand = ["f", "[", "]", "+", "=", "-", "1"]
    private static let staysWithTheMenu = ["w", "q", ",", "o", "i", "c", "v", "2"]

    private let counter = Counter()
    private var applier: ShortcutApplier!
    private var oldMenu: NSMenu?
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        oldMenu = NSApp.mainMenu
        let bar = NSMenu(), playback = NSMenu(title: "Playback")
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        top.submenu = playback
        bar.addItem(top)
        func add(_ key: String, _ flags: NSEvent.ModifierFlags, _ title: String) {
            let item = NSMenuItem(title: title, action: #selector(Counter.act), keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = counter
            playback.addItem(item)
        }
        for key in Self.bare { add(key, [], key); add(key, [.shift], "Shift-" + key) }
        for key in Self.withCommand + Self.staysWithTheMenu { add(key, [.command], "Command-" + key) }
        NSApp.mainMenu = bar
        applier = ShortcutApplier(store: ShortcutOverrides(defaults: MemoryDefaults())) { bar }
        applier.install()
    }

    override func tearDown() async throws {
        applier.uninstall()
        NSApp.mainMenu = oldMenu
        windows.forEach { $0.orderOut(nil) }
        windows = []
    }

    private func show<W: NSWindow>(_ type: W.Type) -> W {
        let window = type.init(contentRect: NSRect(x: 100, y: 100, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        windows.append(window)
        return window
    }

    private func press(_ key: String, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                         characters: flags.contains(.shift) ? key.uppercased() : key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!)
    }

    /// A letter jumps to a title. Before the route: M muted the film in the other window, F made it full screen, Shift-R recorded it.
    func testEveryBareKeyWithAndWithoutShiftGoesToTheWindowThatWantsIt() {
        let window = show(PlexLike.self)
        for key in Self.bare { press(key, in: window); press(key, [.shift], in: window) }
        XCTAssertEqual(counter.fired, [], "the menu bar acted on a film in another window")
        XCTAssertEqual(window.got, Self.bare.flatMap { [$0, "Shift-" + $0] })
    }

    /// A key nobody uses in that window is lost, and not the player's.
    func testAKeyTheWindowHasNoUseForDoesNothing() {
        let window = show(PlexLikeWithoutUse.self)
        for key in Self.bare { press(key, in: window); press(key, [.shift], in: window) }
        for key in Self.withCommand { press(key, [.command], in: window) }
        XCTAssertEqual(counter.fired, [], "the menu bar acted on a film in another window")
        // And the menu has its keys back.
        let ordinary = show(Ordinary.self)
        press("m", in: ordinary)
        press("f", [.command], in: ordinary)
        XCTAssertEqual(counter.fired, ["m", "Command-f"])
    }

    func testTheSixCommandKeysGoToTheWindowAndTheOthersStayWithTheMenu() {
        let window = show(PlexLike.self)
        for key in Self.withCommand { press(key, [.command], in: window) }
        XCTAssertEqual(counter.fired, [])
        XCTAssertEqual(window.got, Self.withCommand.map { "Command-" + $0 })
        for key in Self.staysWithTheMenu { press(key, [.command], in: window) }
        XCTAssertEqual(counter.fired, Self.staysWithTheMenu.map { "Command-" + $0 }, "Close, Quit, Settings, Copy and Paste work as in every window")
        XCTAssertEqual(window.got.count, Self.withCommand.count)
    }

    func testATextFieldInTheWindowKeepsItsLetters() throws {
        let window = show(PlexLike.self)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        for key in ["m", "f", "r", " ", "1", "k"] { press(key, in: window) }
        XCTAssertEqual(field.currentEditor()?.string, "mfr 1k")
        XCTAssertEqual(counter.fired, [])
        XCTAssertEqual(window.got, [], "a letter typed into the search is no jump to a title")
    }

    /// A question over the Plex window: its keys are no keys for the film either.
    func testASheetOverTheWindowKeepsTheKeysAwayFromTheMenuToo() {
        let window = show(PlexLike.self)
        let sheet = Ordinary(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        defer { window.endSheet(sheet) }
        press("m", in: sheet)
        press("r", [.shift], in: sheet)
        XCTAssertEqual(counter.fired, [])
    }

    /// Nothing changed for every other window: the player, the Library, Settings.
    func testAnOrdinaryWindowLeavesTheKeysToTheMenuAsBefore() {
        let window = show(Ordinary.self)
        for key in Self.bare { press(key, in: window); press(key, [.shift], in: window) }
        for key in Self.withCommand { press(key, [.command], in: window) }
        // (The system itself gives a made-up Shift key to the item without Shift.)
        XCTAssertEqual(counter.fired, Self.bare.flatMap { [$0, $0] } + Self.withCommand.map { "Command-" + $0 })
    }

    /// The real window says what the plan says.
    func testWhatThePlexWindowWants() {
        func wants(_ key: String, _ flags: NSEvent.ModifierFlags) -> Bool {
            KeysBeforeMenu.areWanted(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                                                      isARepeat: false, keyCode: 0)!)
        }
        XCTAssertTrue(wants("m", []) && wants("m", [.shift]) && wants(" ", []) && wants("+", [.command, .shift]) && wants("1", [.command]))
        XCTAssertFalse(wants("m", [.command]) || wants("m", [.control]) || wants("m", [.option]) || wants("f", [.command, .control]) || wants("f", [.command, .option]))
    }
}
