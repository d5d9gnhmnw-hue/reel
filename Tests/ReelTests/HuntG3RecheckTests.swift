import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// What the recheck of the playlist fixes found.
@MainActor
final class HuntG3RecheckTests: XCTestCase {
    private func longList(_ count: Int) async throws -> (PlayerModel, PlaylistHarness) {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(count))
        let h = PlaylistHarness(model: model)
        _ = try await h.ready(rows: count)
        return (model, h)
    }

    /// The table was told its selected rows by the clock: in a turn that lasted longer it still had the old rows, and another file got selected.
    func testAChangeInABusyTurnDoesNotSelectAnotherFile() async throws {
        for busy in [0.055, 0.065, 0.08, 0.1] {
            for sorting in [false, true] {
                let (model, h) = try await longList(30)
                try await h.click(row: 5)
                let picked = model.listPanel.selection
                let done = expectation(description: "the change")
                Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        if sorting { model.applyOrder(model.playlist.items.reversed(), undoTo: nil) } else { model.movePlaylistItems(from: [5], to: 11) }
                        let end = CACurrentMediaTime() + busy
                        while CACurrentMediaTime() < end {}
                        done.fulfill()
                    }
                }
                await fulfillment(of: [done], timeout: 5)
                try await h.pause(400)
                XCTAssertEqual(model.listPanel.selection, picked, "busy \(busy), sorting \(sorting)")
                XCTAssertEqual(h.selectedRows, [sorting ? 24 : 10])
                h.close()
            }
        }
    }

    /// Far down a long list a sort starts the list afresh; when the highlighted row is then off screen, Down went to the top of the list.
    func testTheArrowsGoOnFromTheHighlightedRowAfterASortDeepInALongList() async throws {
        let (model, h) = try await longList(2_000)
        defer { h.close() }
        var y: CGFloat = 25_000
        while y < 57_600 { h.scrollTo(y); y += 150; try await h.pause(2) }
        try await h.pause(100)
        try await h.click(row: 1_202)
        let picked = model.playlist.items[1_202]
        model.applyOrder(model.playlist.items.reversed(), undoTo: nil)
        try await h.pause(800)
        let at = try XCTUnwrap(model.playlist.items.firstIndex(of: picked))
        XCTAssertGreaterThan(model.panelRows.epoch, 0, "the list was not started afresh, so this shows nothing")
        try await h.down()
        XCTAssertEqual(model.listPanel.selection, [model.playlist.items[at + 1]])
    }

    /// Delete selects the next row now, so a key held a moment too long took row after row, with no way back.
    func testAHeldDeleteKeyRemovesOneRow() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        try await h.click(row: 5)
        for n in 0..<6 {
            NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber, context: nil,
                                             characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: n > 0, keyCode: 51)!, atStart: false)
            try await h.pause(40)
        }
        try await h.pause(200)
        XCTAssertEqual(model.playlist.count, 29)
    }

    /// With another selected row hidden by the search, Delete left nothing selected that can be seen.
    func testDeleteUnderASearchSelectsTheNextRowAlsoWithAHiddenSelection() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        let items = model.playlist.items
        model.listPanel.filter = "0001"
        _ = try await h.ready(rows: 11)
        try await h.click(row: 5)
        model.listPanel.selection = [items[3], items[14]]
        try await h.pause(200)
        try await h.delete()
        try await h.pause(300)
        XCTAssertEqual(model.listPanel.selection, [items[15]])
        XCTAssertTrue(model.playlist.items.contains(items[3]))
    }

    /// A list started afresh can take longer than the wait to get its table (seen under load): the selected row was then never told to it.
    func testATableThatComesLateIsStillToldTheSelectedRow() async throws {
        _ = NSApplication.shared
        let urls = PlaylistHarness.urls(30)
        let rows = PlaylistPanelRows()
        rows.update(items: urls, filter: "")
        let watcher = PlaylistIdleRestartView(rows: rows, selection: { [urls[7]] }, regainFocus: {})
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = NSView() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        window.contentView = container
        container.addSubview(watcher)
        watcher.listShows(rows.version)
        try await Task.sleep(for: .milliseconds(250))
        let source = ThirtyRows()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.dataSource = source
        let scroll = NSScrollView(frame: container.bounds)
        scroll.documentView = table
        container.addSubview(scroll)
        table.reloadData()
        for _ in 0..<50 where table.selectedRowIndexes.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 7))
        withExtendedLifetime(source) {}
    }

    @objc func noop(_ sender: Any?) {}

    /// The file moves Beta to a fixed command's key and Alpha to Beta's: Beta stays, so Alpha's key is a question and not an addition that fails.
    func testAKeyOfACommandThatStaysIsAConflict() throws {
        let bar = NSMenu()
        for (title, items) in [("Playback", [("Alpha", "1"), ("Beta", "2")]), ("Edit", [("Paste", "v")])] {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
            for (name, key) in items { let item = NSMenuItem(title: name, action: #selector(noop(_:)), keyEquivalent: key); item.target = self; menu.addItem(item) }
            top.submenu = menu
            bar.addItem(top)
        }
        let store = ShortcutOverrides(defaults: MemoryDefaults())
        let applier = ShortcutApplier(store: store) { bar }
        let editor = ShortcutEditor(store: store, applier: applier, menu: { bar })
        func id(_ n: String) throws -> String { try XCTUnwrap(editor.shortcuts.first { $0.id.hasSuffix(n) }?.id) }
        let alpha = try id("Alpha"), beta = try id("Beta")
        let file = ShortcutOverrides.File(format: ShortcutOverrides.fileFormat, version: 1, shortcuts: [.init(command: beta, key: "v", modifiers: ["command"]), .init(command: alpha, key: "2", modifiers: ["command"])])
        let plan = try editor.planImport(JSONEncoder().encode(file))
        XCTAssertEqual(plan.conflicts.map(\.id), [alpha])
        XCTAssertEqual(plan.skipped, [beta])
        editor.applyImport(plan, choices: [alpha: .useFile])
        XCTAssertEqual(editor.shortcut(alpha)?.binding.dump, "⌘2")
        XCTAssertEqual(editor.shortcut(beta)?.binding, ShortcutBinding.none)
    }
}

private final class ThirtyRows: NSObject, NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { 30 }
}
