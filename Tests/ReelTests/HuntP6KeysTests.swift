import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The menu bar is offered a bare arrow before the window: Reel's own lists must still get it. Keys are sent with `NSApp.sendEvent`, past a
/// main menu that has the bare arrows, as the real one does.
@MainActor
final class HuntP6KeysTests: XCTestCase {
    private final class Counter: NSObject {
        var fired: [UInt16] = []
        @objc func act(_ sender: NSMenuItem) { fired.append(UInt16(sender.tag)) }
    }

    private let counter = Counter()
    private var applier: ShortcutApplier!
    private var oldMenu: NSMenu?

    override func setUp() async throws {
        _ = NSApplication.shared
        oldMenu = NSApp.mainMenu
        let bar = NSMenu(), playback = NSMenu(title: "Playback")
        let top = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
        top.submenu = playback
        bar.addItem(top)
        for (code, scalar) in [(123, NSLeftArrowFunctionKey), (124, NSRightArrowFunctionKey), (125, NSDownArrowFunctionKey), (126, NSUpArrowFunctionKey)] {
            let item = NSMenuItem(title: "Arrow \(code)", action: #selector(Counter.act), keyEquivalent: PlaylistHarness.function(scalar))
            item.keyEquivalentModifierMask = []
            item.target = counter
            item.tag = code
            playback.addItem(item)
        }
        NSApp.mainMenu = bar
        applier = ShortcutApplier(store: ShortcutOverrides(defaults: MemoryDefaults())) { bar }
        applier.install()
    }

    override func tearDown() async throws {
        applier.uninstall()
        NSApp.mainMenu = oldMenu
    }

    private func send(_ code: UInt16, to window: NSWindow, _ flags: NSEvent.ModifierFlags = []) async throws {
        let scalar = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey, 125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey][Int(code)]!
        let text = PlaylistHarness.function(scalar)
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union([.numericPad, .function]), timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        NSApp.sendEvent(event)
        try await Task.sleep(for: .milliseconds(150))
    }

    /// The Library, Settings and sheets have no player: their arrows are theirs.
    func testAListInAWindowWithoutAPlayerMovesWithTheArrows() async throws {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(8, "p6-a"))
        let harness = PlaylistHarness(model: model)
        defer { harness.close(); model.shutdown() }
        let table = try await harness.ready(rows: 8)
        try await harness.click(row: 2)
        XCTAssertTrue(harness.window.makeFirstResponder(table))
        XCTAssertEqual(harness.selectedRows, [2])
        try await send(125, to: harness.window)
        XCTAssertEqual(harness.selectedRows, [3], "Down moves the list")
        try await send(126, to: harness.window)
        XCTAssertEqual(harness.selectedRows, [2], "Up moves the list")
        XCTAssertEqual(counter.fired, [], "the menu bar's arrows did nothing")
    }

    /// In a player window Up and Down belong to a list that has the keyboard, and Left and Right stay with the player.
    func testThePlayerWindowsPlaylistGetsUpAndDownAndThePlayerKeepsLeftAndRight() async throws {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(8, "p6-b"))
        model.showsPlaylist = true
        let controller = PlayerWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { model.shutdown(); window.close() }
        window.makeKeyAndOrderFront(nil)
        var table: NSTableView?
        for _ in 0..<200 where table?.numberOfRows != 8 {
            try await Task.sleep(for: .milliseconds(30))
            table = PlaylistHarness.find(NSTableView.self, in: window.contentView)
        }
        let list = try XCTUnwrap(table)
        XCTAssertTrue(window.makeFirstResponder(list))
        list.selectRowIndexes([2], byExtendingSelection: false)
        model.listPanel.listHasFocus = true
        try await send(125, to: window)
        XCTAssertEqual(list.selectedRowIndexes, [3], "Down moves the playlist")
        XCTAssertEqual(counter.fired, [])
        try await send(123, to: window)
        try await send(124, to: window)
        XCTAssertEqual(counter.fired, [123, 124], "Left and Right are still the player's")
        model.listPanel.listHasFocus = false
        model.transcript.listHasFocus = false
        XCTAssertTrue(window.makeFirstResponder(nil))
        counter.fired = []
        for code: UInt16 in [123, 124, 125, 126] { try await send(code, to: window) }
        XCTAssertEqual(counter.fired, [123, 124, 125, 126], "over the film all four arrows are the player's")
    }

    /// Arrows with Command, Option or Control stay with the menu bar, also in a window without a player.
    func testArrowsWithAModifierStayWithTheMenu() async throws {
        let window = AlwaysKeyWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        for flags: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union([.numericPad, .function]), timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
            XCTAssertFalse(ShortcutApplier.sendArrowPastTheMenu(event))
        }
    }

    /// Closing the playlist must not leave the arrows owned by a list that is gone (the volume keys would be dead).
    func testClosingThePlaylistGivesTheArrowsBack() async throws {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(8, "p6-c"))
        model.showsPlaylist = true
        let controller = PlayerWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { model.shutdown(); window.close() }
        window.makeKeyAndOrderFront(nil)
        var table: NSTableView?
        for _ in 0..<200 where table?.numberOfRows != 8 {
            try await Task.sleep(for: .milliseconds(30))
            table = PlaylistHarness.find(NSTableView.self, in: window.contentView)
        }
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(table)))
        try await Task.sleep(for: .milliseconds(200))
        let had = model.listPanel.listHasFocus
        model.showsPlaylist = false
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(had, "the list had the keyboard before")
        XCTAssertFalse(model.listPanel.listHasFocus)
    }

    // MARK: The last minute of the sleep timer

    /// The rounds in which a key did not bring "Keep Watching". The system asks the key monitors in no fixed order, so both are put in anew each time.
    private func roundsWithoutAnOffer(_ code: UInt16, to window: NSWindow) async throws -> [Int] {
        defer { SleepTimer.shared.cancel() }
        var missed: [Int] = []
        for round in 1...12 {
            applier.uninstall()
            applier.install()
            SleepTimer.shared.start(.minutes(1))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(SleepTimer.shared.isOffering, "nothing was pressed yet")
            try await send(code, to: window)
            if !SleepTimer.shared.isOffering { missed.append(round) }
            SleepTimer.shared.cancel()
        }
        return missed
    }

    /// An arrow in a list counts as a key press, whichever key monitor the system asks first.
    func testAnArrowInAListStillBringsTheKeepWatchingOffer() async throws {
        let window = AlwaysKeyWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let missed = try await roundsWithoutAnOffer(125, to: window)
        XCTAssertEqual(missed, [])
    }

    /// The same for a key that moves the cursor in a text field.
    func testAnArrowInATextFieldStillBringsTheKeepWatchingOffer() async throws {
        let window = AlwaysKeyWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        text.string = "a few words"
        window.contentView?.addSubview(text)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        XCTAssertTrue(window.makeFirstResponder(text))
        let missed = try await roundsWithoutAnOffer(123, to: window)
        XCTAssertEqual(missed, [])
        XCTAssertEqual(counter.fired, [], "the menu bar's arrows did nothing")
    }

    // MARK: Reel's windows without a player

    private func show(_ view: some View, _ size: NSSize) async throws -> NSWindow {
        let window = AlwaysKeyWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(600))
        return window
    }

    func testTheListOfSettingsMovesWithTheArrows() async throws {
        var shown: [SettingsView.Pane] = []
        let window = try await show(SettingsView(pane: .playback, onPaneChange: { shown.append($0) }), NSSize(width: SettingsView.width, height: SettingsView.height))
        defer { window.orderOut(nil) }
        let table = try XCTUnwrap(PlaylistHarness.find(NSTableView.self, in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(table))
        let first = table.selectedRow
        try await send(125, to: window)
        XCTAssertGreaterThan(table.selectedRow, first, "Down goes to the next pane")
        XCTAssertEqual(shown.count, 1)
        try await send(126, to: window)
        XCTAssertEqual(table.selectedRow, first, "Up goes back")
        XCTAssertEqual(shown.last, .playback)
        XCTAssertEqual(counter.fired, [], "the menu bar's arrows did nothing")
    }

    func testTheFilesOfTheLibraryMoveWithTheArrows() async throws {
        func folder(_ label: String) throws -> URL {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-p6-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            ScratchFiles.removeAtExit(url)
            return url.resolvingSymlinksInPath()
        }
        let media = try folder("media"), cache = try folder("cache")
        for n in 0..<12 { FileManager.default.createFile(atPath: media.appendingPathComponent(String(format: "f%02d.mkv", n)).path, contents: Data([1])) }
        let model = LibraryModel(store: LibraryStore(directory: try folder("support")), history: LibraryHistory(directory: try folder("history")), durations: LibraryDurations(directory: cache),
                                 posters: LibraryPosters(directory: cache.appendingPathComponent("Posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                                 facts: LibraryFactsStore(directory: try folder("facts")), smartFolders: SmartFolderStore(directory: try folder("smart")),
                                 exclusions: LibraryExclusions(directory: try folder("exclusions")))
        model.open()
        model.addFolder(media)
        for _ in 0..<400 {
            await model.deriveNow()
            if model.totalFiles == 12, !model.isScanning { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let window = try await show(LibraryView(model: model), LibraryView.defaultSize)
        defer { model.close(); window.orderOut(nil) }
        // A click on a file gives the files the keyboard: down the left column until one is hit.
        var y = window.contentView!.bounds.height - 60, number = 0
        while model.selection.isEmpty, y > 40 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                number += 1
                NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: LibraryLayout.horizontalPadding + 40, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!)
                try await Task.sleep(for: .milliseconds(60))
            }
            try await Task.sleep(for: .milliseconds(500))
            y -= 40
        }
        let start = try XCTUnwrap(model.cursor, "a file was clicked")
        try await send(124, to: window)
        let right = model.cursor
        XCTAssertNotEqual(right, start, "Right goes to the next file")
        try await send(125, to: window)
        XCTAssertNotEqual(model.cursor, right, "Down goes to the next row")
        try await send(126, to: window)
        XCTAssertEqual(model.cursor, right, "Up goes back")
        try await send(123, to: window)
        XCTAssertEqual(model.cursor, start, "Left goes back")
        XCTAssertEqual(counter.fired, [], "the menu bar's arrows did nothing")
    }

    /// Nothing in the Equalizer uses the arrows as it opens: the window hands them on to the menu bar, so they still steer the film.
    func testAWindowThatDoesNotUseTheArrowsHandsThemToTheMenu() async throws {
        let window = try await show(EqualizerView(audio: AudioSettings(defaults: MemoryDefaults())), EqualizerView.size)
        defer { window.orderOut(nil) }
        for code: UInt16 in [123, 124, 125, 126] { try await send(code, to: window) }
        XCTAssertEqual(counter.fired, [123, 124, 125, 126])
    }

    /// A 360 degree video looks around with the arrows, but not while the transcript's list has the keyboard (the playlist's was asked already).
    func testTheTranscriptsArrowsDoNotTurnA360Video() async throws {
        let model = PlaylistHarness.makeModel()
        let controller = PlayerWindowController(model: model)
        let window = try XCTUnwrap(controller.window)
        defer { model.shutdown(); window.close() }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        model.open(root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4"))
        for _ in 0..<200 where !model.hasMedia { try await Task.sleep(for: .milliseconds(30)) }
        model.pause()
        model.projection.choose(kind: .equirect360)
        model.projection.eventsNeedKeyWindow = false
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
        XCTAssertTrue(controller.handleProjectionEvent(down), "over the picture the arrow looks around")
        model.transcript.listHasFocus = true
        XCTAssertFalse(controller.handleProjectionEvent(down), "the transcript keeps its arrow")
    }
}
