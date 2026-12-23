import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Round X9: the playlist's idle restart (Views/PlaylistIdleRestart.swift). The numbers (typing after a long scroll, the restart's own gap, the
/// run-loop turns around it) are from `--scale-bench` with REEL_BENCH_STEPS=scroll,idle,typing.
@MainActor
final class RoundX9IdleRestartTests: XCTestCase {
    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func urls(_ count: Int) -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/private/tmp/reel-x9/Album \($0 / 100)/Track \(String(format: "%05d", $0)).mp4") }
    }

    // MARK: When the list may restart

    func testTheListRestartsOnlyWhenItHasDrawnManyRowsAndNothingIsBeingDoneWithIt() {
        let many = PlaylistPanelRows.idleRestartAbove + 1
        func may(drawn: Int = many, mouse: Bool = false, key: Double = 99, drag: Double = 99, wheel: Double = 99, modal: Bool = false) -> Bool {
            PlaylistIdleRestartView.mayRestart(drawn: drawn, mouseButtonsDown: mouse, secondsSinceKey: key, secondsSinceDrag: drag, secondsSinceWheel: wheel, modalWindowOpen: modal)
        }
        XCTAssertTrue(may())
        XCTAssertFalse(may(drawn: PlaylistPanelRows.idleRestartAbove), "few rows drawn: nothing to gain")
        XCTAssertFalse(may(mouse: true), "a mouse button is down: a drag or a click is going on")
        XCTAssertFalse(may(key: 0.2), "a key was pressed a moment ago: keyboard navigation")
        XCTAssertFalse(may(drag: 0.2), "the pointer was dragged a moment ago")
        XCTAssertFalse(may(wheel: 0.1), "the wheel turned a moment ago")
        XCTAssertFalse(may(modal: true), "a modal window or an open menu")
        XCTAssertTrue(may(key: PlaylistIdleRestartView.quietSinceInput))
    }

    func testARestartCountsFromZeroAndKeepsTheOffsetUntilTheNewListTookIt() async throws {
        let model = makeModel()
        model.playlist = Playlist.explicit(urls(5_000))
        let rows = model.panelRows
        for i in 0..<2_000 { rows.noteDrawn(i) }
        XCTAssertEqual(rows.drawnCount, 2_000)
        let epoch = rows.epoch
        rows.restartList(keepingOffset: 1234.5, regainFocus: true)
        XCTAssertEqual(rows.epoch, epoch + 1, "the list view is started afresh (its identity is the epoch)")
        XCTAssertEqual(rows.drawnCount, 0, "the count of drawn rows starts again")
        XCTAssertEqual(rows.pendingRestoreOffset, 1234.5)
        XCTAssertTrue(rows.isRestoringPlace, "the new list must not jump to the playing row meanwhile")
        XCTAssertTrue(rows.takeRestoreFocus())
        XCTAssertFalse(rows.takeRestoreFocus(), "focus is handed back once")
        rows.placeRestored()
        XCTAssertNil(rows.pendingRestoreOffset)
        for _ in 0..<100 where rows.isRestoringPlace { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(rows.isRestoringPlace, "later changes of the playing track scroll to it again")
    }

    // MARK: A real list

    /// Scroll a real playlist list a long way, stop: the list restarts by itself, and the place and the selection are the same afterwards.
    func testAScrolledListRestartsWhenIdleAtTheSamePlaceWithTheSameSelection() async throws {
        let model = makeModel()
        model.volume = 0
        model.playlist = Playlist.explicit(urls(4_000))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlaylistPanel(model: model))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func table(in view: NSView) -> NSTableView? {
            if let t = view as? NSTableView { return t }
            for sub in view.subviews { if let t = table(in: sub) { return t } }
            return nil
        }
        var scroll: NSScrollView?
        for _ in 0..<200 {
            if let t = table(in: window.contentView!), t.numberOfRows == 4_000, let s = t.enclosingScrollView { scroll = s; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let list = try XCTUnwrap(scroll, "the list did not appear")
        let rows = model.panelRows
        var y: CGFloat = 0
        while y < 60_000 {
            list.contentView.scroll(to: NSPoint(x: 0, y: y)); list.reflectScrolledClipView(list.contentView)
            y += 120
            try await Task.sleep(for: .milliseconds(2))
        }
        let target: CGFloat = 60_013
        list.contentView.scroll(to: NSPoint(x: 0, y: target)); list.reflectScrolledClipView(list.contentView)
        let selectedRow = 1_251
        model.listPanel.selection = [model.playlist.items[selectedRow]]
        try await Task.sleep(for: .milliseconds(100))
        let drawn = rows.drawnCount
        XCTAssertGreaterThan(drawn, PlaylistPanelRows.idleRestartAbove, "fixture: the scroll drew many rows")
        let restarts = rows.idleRestarts
        for _ in 0..<400 where rows.idleRestarts == restarts { try await Task.sleep(for: .milliseconds(10)) }
        try reelSkipUnless(rows.idleRestarts > restarts || NSEvent.pressedMouseButtons == 0, "a mouse button was down on this Mac")
        XCTAssertEqual(rows.idleRestarts, restarts + 1, "the list should restart once while idle")
        try await Task.sleep(for: .milliseconds(400))
        let after = try XCTUnwrap({ () -> NSScrollView? in table(in: window.contentView!)?.enclosingScrollView }())
        XCTAssertFalse(after === list, "a new list view")
        XCTAssertEqual(after.contentView.bounds.origin.y, target, accuracy: 0.5, "the place is the same")
        XCTAssertLessThan(rows.drawnCount, PlaylistPanelRows.idleRestartAbove, "only the rows around the place are kept (\(rows.drawnCount) of \(drawn))")
        let selected = (after.documentView as? NSTableView)?.selectedRowIndexes.map { $0 } ?? []
        XCTAssertEqual(selected, [selectedRow], "the selection is the same")
        XCTAssertEqual(model.listPanel.selection, [model.playlist.items[selectedRow]])
    }
}
