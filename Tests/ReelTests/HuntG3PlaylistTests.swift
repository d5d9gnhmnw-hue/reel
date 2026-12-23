import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The playlist panel driven with real events (clicks, keys) and through the table's own drag data source.
@MainActor
final class HuntG3PlaylistTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-g3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private var fixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/bands-sdr.mp4")
    }

    /// Copies of a small video, so a window has something playing.
    private func clips(_ names: [String]) throws -> [URL] {
        try names.map { name in
            let url = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: url)
            return url
        }
    }

    private func playing(_ urls: [URL], at index: Int = 0) async throws -> PlayerModel {
        let model = PlaylistHarness.makeModel()
        var list = Playlist.explicit(urls)
        list.index = index
        model.open(urls[index], playlist: list, autoplay: true)
        for _ in 0..<300 where !model.hasMedia || model.status != .ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.hasMedia)
        return model
    }

    private func names(_ model: PlayerModel) -> [String] { model.playlist.items.map { $0.deletingPathExtension().lastPathComponent } }

    private func deepScroll(_ h: PlaylistHarness, to target: CGFloat) async throws {
        var y: CGFloat = 0
        while y < target { h.scrollTo(y); y += 150; try await h.pause(2) }
        h.scrollTo(target); try await h.pause(100)
    }

    private func longList(_ count: Int = 2_000) async throws -> (PlayerModel, PlaylistHarness) {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(count))
        let h = PlaylistHarness(model: model)
        _ = try await h.ready(rows: count)
        return (model, h)
    }

    // MARK: Reorder and drops (coverage with real data source calls)

    func testDraggingRowsReordersAndThePlayingTrackStaysMarked() async throws {
        let files = try clips((0..<8).map { "t\($0).mp4" })
        let model = try await playing(files, at: 3)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 8)
        try await h.reorder(rows: [5], to: 0)
        XCTAssertEqual(names(model), ["t5", "t0", "t1", "t2", "t3", "t4", "t6", "t7"])
        try await h.reorder(rows: [1, 2], to: 8)
        XCTAssertEqual(names(model), ["t5", "t2", "t3", "t4", "t6", "t7", "t0", "t1"])
        try await h.reorder(rows: [2], to: 6)    // the playing row itself
        XCTAssertEqual(names(model), ["t5", "t2", "t4", "t6", "t7", "t3", "t0", "t1"])
        XCTAssertEqual(model.url, files[3])
        XCTAssertEqual(model.playlist.current, files[3])
        XCTAssertTrue(model.isPlaying)
    }

    func testDroppingFilesAndAFolderAtAPlace() async throws {
        let files = try clips((0..<4).map { "t\($0).mp4" })
        let inner = folder.appendingPathComponent("more")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let extra = try clips(["a.mp4", "more/b.mp4", "more/c.mp4"])
        let model = try await playing(files, at: 1)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 4)
        try await h.drop([extra[0] as NSURL, inner as NSURL], at: 2, fromList: false)
        XCTAssertEqual(names(model), ["t0", "t1", "a", "b", "c", "t2", "t3"])
        XCTAssertEqual(model.url, files[1])
        XCTAssertEqual(h.selectedRows, [2, 3, 4], "what arrived is selected")
    }

    // MARK: Bugs

    /// Files dropped together landed in whatever order they were read.
    func testDroppingManyFilesKeepsTheOrderTheyWereDraggedIn() async throws {
        let dropped = try clips((0..<12).map { String(format: "f%02d.mp4", $0) })
        let files = try clips(["t0.mp4", "t1.mp4"])
        for _ in 0..<4 {
            let model = try await playing(files, at: 0)
            let h = PlaylistHarness(model: model)
            defer { h.close(); model.close() }
            _ = try await h.ready(rows: 2)
            try await h.drop(dropped.map { $0 as NSURL }, at: 1, fromList: false)
            XCTAssertEqual(names(model), ["t0"] + (0..<12).map { String(format: "f%02d", $0) } + ["t1"])
        }
    }

    /// Deleting far down a long list started the list afresh at the top with no keyboard focus.
    func testDeletingDeepInALongListKeepsThePlaceAndTheKeyboard() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        try await h.click(row: 630)
        let offset = h.offset
        try await h.delete()
        try await h.pause(600)
        XCTAssertEqual(model.playlist.count, 1_999)
        XCTAssertEqual(h.offset, offset, accuracy: 1, "the list jumped")
        XCTAssertTrue(h.listHasKeyboard, "the list lost the keyboard")
        // The next arrow and Delete still work on the list.
        try await h.down()
        XCTAssertFalse(model.listPanel.selection.isEmpty)
        try await h.delete()
        try await h.pause(600)
        XCTAssertEqual(model.playlist.count, 1_998)
    }

    /// After Delete the next arrow started again from the top of the list.
    func testDeleteSelectsTheRowThatTookItsPlace() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        try await h.click(row: 630)
        let offset = h.offset, items = model.playlist.items
        try await h.delete()
        try await h.pause(600)
        XCTAssertEqual(model.listPanel.selection, [items[631]])
        XCTAssertEqual(h.selectedRows, [630])
        try await h.down()
        XCTAssertEqual(model.listPanel.selection, [items[632]])
        XCTAssertEqual(h.offset, offset, accuracy: 60)
        try await h.delete()
        try await h.pause(600)
        XCTAssertFalse(model.playlist.items.contains(items[632]))
        XCTAssertTrue(model.playlist.items.contains(items[0]))
        XCTAssertEqual(model.listPanel.selection, [items[633]])
    }

    func testDeletingTheLastRowSelectsTheNewLastRowAlsoUnderASearch() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        let items = model.playlist.items
        try await h.click(row: 29)
        try await h.delete()
        try await h.pause(300)
        XCTAssertEqual(model.listPanel.selection, [items[28]])
        model.listPanel.filter = "0001"
        _ = try await h.ready(rows: 11)
        try await h.click(row: 3)
        try await h.delete()
        try await h.pause(300)
        XCTAssertEqual(model.listPanel.selection, [items[13]], "the next row that can be seen")
    }

    /// The highlighted row and the arrows parted company when the list changed under the selection.
    func testTheArrowsGoOnFromTheHighlightedRowAfterASearchIsCleared() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        let items = model.playlist.items
        model.listPanel.filter = "0001"
        _ = try await h.ready(rows: 11)
        try await h.click(row: 5)
        model.listPanel.filter = ""
        _ = try await h.ready(rows: 30)
        try await h.pause(300)
        XCTAssertEqual(h.selectedRows, [14])
        try await h.down()
        XCTAssertEqual(model.listPanel.selection, [items[15]])
    }

    func testTheArrowsGoOnFromTheHighlightedRowAfterDraggingItDown() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        try await h.click(row: 5)
        let moved = model.playlist.items[5]
        try await h.reorder(rows: [5], to: 11)
        try await h.pause(300)
        XCTAssertEqual(model.playlist.items[10], moved)
        XCTAssertEqual(h.selectedRows, [10])
        let next = model.playlist.items[11]
        try await h.down()
        XCTAssertEqual(model.listPanel.selection, [next])
    }

    func testTheArrowsGoOnFromTheHighlightedRowAfterASort() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        try await h.click(row: 5)
        model.applyOrder(model.playlist.items.reversed(), undoTo: nil)
        try await h.pause(300)
        XCTAssertEqual(h.selectedRows, [24])
        let next = model.playlist.items[25]
        try await h.down()
        XCTAssertEqual(model.listPanel.selection, [next])
    }

    /// Clear Playlist left the search text, and the next list opened mostly hidden.
    func testClearPlaylistAlsoClearsTheSearch() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        model.listPanel.filter = "00003"
        _ = try await h.ready(rows: 1)
        model.clearPlaylist()
        try await h.pause(200)
        XCTAssertEqual(model.listPanel.filter, "")
        let others = PlaylistHarness.urls(6, "g3-next")
        model.playlist = Playlist.explicit(others)
        _ = try await h.ready(rows: 6)
    }

    /// A drag begun before rows were added or removed moved whatever stood in its row by then.
    func testADragOverAListThatChangedUnderItMovesNothing() async throws {
        let (model, h) = try await longList(30)
        defer { h.close() }
        h.mouseDownThroughTheApp(row: 7)
        model.removeFromPlaylist([model.playlist.items[0]])
        try await h.pause(300)
        let after = model.playlist.items
        try await h.reorder(rows: [7], to: 20)
        XCTAssertEqual(model.playlist.items, after)
        // The next drag, begun on the list as it is, works.
        h.mouseDownThroughTheApp(row: 7)
        try await h.reorder(rows: [7], to: 20)
        XCTAssertEqual(model.playlist.items[19], after[7])
    }

    func testReorderingAndSortingDeepInALongListKeepThePlace() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        try await h.click(row: 630)
        try await h.reorder(rows: [630], to: 633)
        try await h.pause(600)
        XCTAssertEqual(h.offset, 30_000, accuracy: 60)
        XCTAssertTrue(h.listHasKeyboard)
        XCTAssertEqual(model.listPanel.selection.count, 1)
        // A list in another order, then a real sort by name (in the background at this length).
        let byName = PlaylistHarness.urls(2_000)
        model.applyOrder(byName.reversed(), undoTo: nil)
        try await h.pause(600)
        XCTAssertEqual(model.playlist.items.first, byName.last)
        model.sortPlaylist(.name)
        for _ in 0..<300 where model.playlist.items.first != byName.first { try await h.pause(30) }
        try await h.pause(600)
        XCTAssertEqual(model.playlist.items.first, byName.first, "the list was not sorted")
        XCTAssertEqual(h.offset, 30_000, accuracy: 60)
        XCTAssertTrue(h.listHasKeyboard)
    }

    /// Removing nearly everything from a long list scrolled far down ends at the end of what is left, not stuck.
    func testRemovingMostOfALongListScrolledFarDownShowsWhatIsLeft() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        model.removeFromPlaylist(Set(model.playlist.items.dropFirst(50)))
        try await h.pause(600)
        XCTAssertEqual(h.table?.numberOfRows, 50)
        XCTAssertLessThanOrEqual(h.offset, 50 * 48)
        XCTAssertFalse(model.panelRows.isRestoringPlace)
    }

    /// After the idle restart Shift and the arrows went on from the wrong end of a selection of several rows.
    func testTheIdleRestartLeavesASelectionOfSeveralRowsAndTheArrowsAlone() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        try await h.click(row: 630)
        try await h.click(row: 633, [.shift])
        XCTAssertGreaterThan(model.panelRows.drawnCount, PlaylistPanelRows.idleRestartAbove, "fixture")
        let restarts = model.panelRows.idleRestarts
        h.scrollTo(30_000); h.scrollTo(30_001)
        try await h.pause(2_500)
        XCTAssertEqual(model.panelRows.idleRestarts, restarts)
        try await h.down([.shift])
        XCTAssertEqual(h.selectedRows, [630, 631, 632, 633, 634])
    }

    func testAfterAnIdleRestartTheArrowsGoOnFromTheSelectedRow() async throws {
        let (model, h) = try await longList()
        defer { h.close() }
        try await deepScroll(h, to: 30_000)
        try await h.click(row: 630)
        h.scrollTo(30_000)
        let restarts = model.panelRows.idleRestarts
        for _ in 0..<60 where model.panelRows.idleRestarts == restarts { try await h.pause(100) }
        try reelSkipUnless(model.panelRows.idleRestarts > restarts || NSEvent.pressedMouseButtons == 0, "a mouse button was down on this Mac")
        XCTAssertEqual(model.panelRows.idleRestarts, restarts + 1)
        try await h.pause(500)
        XCTAssertTrue(h.listHasKeyboard)
        try await h.down([.shift])
        XCTAssertEqual(h.selectedRows, [630, 631])
        try await h.down()
        XCTAssertEqual(h.selectedRows, [632])
    }

    /// With a search typed, Delete (and the menu) acted on selected rows the search had hidden.
    func testDeleteUnderASearchRemovesOnlyRowsThatCanBeSeen() async throws {
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(PlaylistHarness.urls(30))
        let h = PlaylistHarness(model: model)
        defer { h.close() }
        _ = try await h.ready(rows: 30)
        try await h.click(row: 2)
        try await h.click(row: 3, [.shift])
        model.listPanel.filter = "0001"    // Tracks 00010 to 00019, and 00001
        try await h.pause(300)
        try await h.click(row: 0, [.command])    // Track 00001
        try await h.delete()
        XCTAssertEqual(model.playlist.count, 29, "only the row that can be seen goes")
        XCTAssertTrue(model.playlist.items.contains(PlaylistHarness.urls(30)[2]))
        XCTAssertTrue(model.playlist.items.contains(PlaylistHarness.urls(30)[3]))
    }

    func testQueueAndPlayNextUnderASearchLeaveHiddenRowsAlone() async throws {
        let files = try clips((0..<6).map { "t\($0).mp4" })
        let model = try await playing(files, at: 0)
        defer { model.close() }
        model.listPanel.selection = [files[2], files[3]]
        model.listPanel.filter = "t3"
        await model.panelRows.settle()
        XCTAssertEqual(model.queueCandidates, [files[3]])
    }

    /// A place in a searched list is a place among the rows shown, not in the whole playlist.
    func testDroppingAtAPlaceWhileSearchingLandsBeforeThatRow() async throws {
        let files = try clips(["x0.mp4", "x1.mp4", "y2.mp4", "y3.mp4", "x4.mp4"])
        let extra = try clips(["new.mp4"])
        let model = try await playing(files, at: 0)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 5)
        model.listPanel.filter = "y"
        await model.panelRows.settle()
        _ = try await h.ready(rows: 2)
        try await h.drop([extra[0] as NSURL], at: 1, fromList: false)    // before y3
        XCTAssertEqual(names(model), ["x0", "x1", "y2", "new", "y3", "x4"])
    }

    /// A playlist file dropped on the panel became one unplayable row.
    func testAPlaylistFileDroppedOnTheListAddsWhatItHolds() async throws {
        let files = try clips((0..<2).map { "t\($0).mp4" })
        let extra = try clips(["p1.mp4", "p2.mp4"])
        let list = folder.appendingPathComponent("list.m3u8")
        try "#EXTM3U\np1.mp4\np2.mp4\n".write(to: list, atomically: true, encoding: .utf8)
        let model = try await playing(files, at: 0)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 2)
        try await h.drop([list as NSURL], at: 1, fromList: false)
        XCTAssertEqual(names(model), ["t0", "p1", "p2", "t1"])
        _ = extra
    }

    /// With a list shown and nothing playing (the list kept from last time), a drop at a place put the files at the top.
    func testADropAtAPlaceWithNothingPlayingKeepsThePlace() async throws {
        let files = try clips((0..<4).map { "t\($0).mp4" })
        let extra = try clips(["new.mp4"])
        let model = PlaylistHarness.makeModel()
        model.playlist = Playlist.explicit(files)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 4)
        try await h.drop([extra[0] as NSURL], at: 3, fromList: false)
        for _ in 0..<100 where !model.hasMedia { try await h.pause(20) }
        XCTAssertEqual(names(model), ["t0", "t1", "t2", "new", "t3"])
        XCTAssertEqual(model.url, extra[0], "the dropped file starts")
    }

    /// Undo Sort stayed offered (and reordered) after the list was replaced by other files.
    func testUndoSortGoesAwayWithTheList() async throws {
        let files = try clips(["b.mp4", "a.mp4"])
        let others = try clips(["d.mp4", "c.mp4"])
        let model = try await playing(files, at: 0)
        defer { model.close() }
        model.sortPlaylist(.name)
        XCTAssertTrue(model.canUndoSort)
        model.open(others[0], playlist: Playlist.explicit(others), autoplay: false)
        XCTAssertFalse(model.canUndoSort)
    }

    /// Add to Queue with Shuffle on did nothing to what comes next.
    func testAddToQueueWithShuffleOnPlaysTheChosenRowsLast() async throws {
        let files = try clips((0..<12).map { "t\($0).mp4" })
        let model = try await playing(files, at: 0)
        defer { model.close() }
        model.toggleShuffle()
        model.listPanel.selection = [files[4], files[9]]
        model.addSelectionToQueue()
        XCTAssertEqual(Set(model.playlist.shuffleQueue.suffix(2)), [files[4], files[9]])
        XCTAssertEqual(model.playlist.shuffleQueue.count, 11)
    }

    /// "Clear Playlist" in the row menu was off while a search showed one row of many.
    func testClearPlaylistStaysAvailableWhileASearchShowsOneRow() async throws {
        let files = try clips(["x0.mp4", "x1.mp4", "y2.mp4"])
        let model = try await playing(files, at: 0)
        let h = PlaylistHarness(model: model)
        defer { h.close(); model.close() }
        _ = try await h.ready(rows: 3)
        model.listPanel.filter = "y"
        await model.panelRows.settle()
        _ = try await h.ready(rows: 1)
        let shown = try await h.contextMenu(row: 0)
        let menu = try XCTUnwrap(shown)
        let clear = try XCTUnwrap(menu.items.first { $0.title == "Clear Playlist" })
        XCTAssertTrue(clear.isEnabled)
    }
}
