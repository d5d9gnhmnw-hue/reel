import XCTest
@testable import Reel

/// Guards for the merge of the long-list copy (X8) into the project: the rebuilt playlist panel must stay one source of truth with the search
/// the project already had.
@MainActor
final class MergeM10Tests: XCTestCase {
    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    /// The panel's rows (background search) and `visiblePlaylistItems` (the model's own cached search) show the same files, in the same order,
    /// after every kind of edit.
    func testThePanelRowsAgreeWithTheModelsSearchAfterEveryEdit() async {
        let model = makeModel()
        let urls = (0..<30).map { URL(fileURLWithPath: "/private/tmp/reel-m10/Track \($0).mp4") }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "track 1"
        func check(_ list: [URL], _ why: String) async {
            model.playlist = Playlist.explicit(list)
            await model.panelRows.settle()
            XCTAssertEqual(model.panelRows.rows, model.visiblePlaylistItems, why)
            XCTAssertFalse(model.panelRows.rows.isEmpty, why)
        }
        await check(urls, "first list")
        await check(urls.reversed(), "another order")
        await check(Array(urls.reversed().dropFirst(15)), "a removal")
        await check(Array(urls.reversed().dropFirst(15)) + [URL(fileURLWithPath: "/private/tmp/reel-m10/Track 100.mp4")], "an addition")
        await check(urls.shuffled(), "a shuffle")
        model.listPanel.filter = "track 12"
        await model.panelRows.settle()
        XCTAssertEqual(model.panelRows.rows, model.visiblePlaylistItems, "a longer search text")
        model.listPanel.filter = ""
        XCTAssertEqual(model.panelRows.rows, model.visiblePlaylistItems, "search cleared")
    }

    /// A playlist file (or a disc) names the tracks after the search began: the rows follow the new names, as the model's own search does.
    func testNamesThatArriveAfterTheSearchChangeTheRowsShown() async {
        let model = makeModel()
        let urls = (0..<12).map { URL(fileURLWithPath: "/private/tmp/reel-m10-names/file\($0).mp4") }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "Opening Credits"
        await model.panelRows.settle()
        XCTAssertTrue(model.panelRows.rows.isEmpty)
        PlaylistMetadata.shared.declare([urls[3]: .init(title: "Opening Credits")])
        await model.panelRows.settle()
        XCTAssertEqual(model.visiblePlaylistItems, [urls[3]])
        XCTAssertEqual(model.panelRows.rows, [urls[3]], "the panel kept showing the result from before the name arrived")
    }

    // MARK: - The idle restart of the list (lane X9) next to the project's own window rules

    /// The list is never started afresh under a caret in the search field, during a full-screen change, while a button is held, or for a short list.
    func testTheIdleRestartLeavesAnEditedSearchFieldAndFullScreenChangesAlone() {
        let many = PlaylistPanelRows.idleRestartAbove + 500
        func may(drawn: Int = many, buttons: Bool = false, key: Double = 5, drag: Double = 5, wheel: Double = 5, modal: Bool = false,
                 editing: Bool = false, fullScreen: Bool = false) -> Bool {
            PlaylistIdleRestartView.mayRestart(drawn: drawn, mouseButtonsDown: buttons, secondsSinceKey: key, secondsSinceDrag: drag, secondsSinceWheel: wheel,
                                               modalWindowOpen: modal, editingText: editing, fullScreenTransition: fullScreen)
        }
        XCTAssertTrue(may(), "nothing going on: the restart is allowed")
        XCTAssertFalse(may(editing: true), "the caret is in a text field (the search field)")
        XCTAssertFalse(may(fullScreen: true), "the window is entering or leaving full screen")
        XCTAssertFalse(may(buttons: true), "a drag reorder or a click is in progress")
        XCTAssertFalse(may(modal: true), "a menu, sheet or panel is open")
        XCTAssertFalse(may(key: 0.1), "keyboard navigation")
        XCTAssertFalse(may(drawn: PlaylistPanelRows.idleRestartAbove), "a short list never restarts")
        XCTAssertFalse(may(drawn: 50))
    }

    /// A restart changes only the list's identity: the search text, the rows found and the playing-track follow are the model's, so a restart under an
    /// active search leaves the shown rows exactly as the model's own search has them.
    func testARestartDoesNotChangeTheRowsOfAnActiveSearch() async {
        let model = makeModel()
        let urls = (0..<2_000).map { URL(fileURLWithPath: "/private/tmp/reel-m10-r/Track \($0).mp4") }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "track 17"
        await model.panelRows.settle()
        let before = model.panelRows.rows
        model.panelRows.restartList(keepingOffset: 1_000, regainFocus: false)
        model.panelRows.placeRestored()
        await model.panelRows.settle()
        XCTAssertEqual(model.panelRows.rows, before)
        XCTAssertEqual(model.panelRows.rows, model.visiblePlaylistItems)
        XCTAssertEqual(model.panelRows.rowID(of: urls[17], playlist: model.playlist), model.panelRows.entries.first { $0.url == urls[17] }?.id)
    }

    /// The restart watcher is part of the list's background only: closing the panel removes it (its timers stop with the view).
    func testTheRestartWatcherIsOnlyOnTheListAndNeverOnTheSearchField() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let panel = try String(contentsOf: root.appendingPathComponent("Sources/Reel/Views/PlaylistPanel.swift"), encoding: .utf8)
        XCTAssertEqual(panel.components(separatedBy: "PlaylistIdleRestartWatcher(").count - 1, 1)
        let watcherLine = try XCTUnwrap(panel.components(separatedBy: "\n").firstIndex { $0.contains("PlaylistIdleRestartWatcher(") })
        let listLine = try XCTUnwrap(panel.components(separatedBy: "\n").firstIndex { $0.contains("PlaylistFollower(model: model, rows: rows") && $0.contains(".background") })
        XCTAssertLessThan(abs(watcherLine - listLine), 3, "the watcher sits with the list's follower, inside PlaylistList")
    }
}
