import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Reel

/// Round X8: long playlists. Each test names the cost it proves is gone (measured with `--scale-bench`).
@MainActor
final class ListScaleX8Tests: XCTestCase {
    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func urls(_ count: Int) -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/private/tmp/reel-x8/Album \($0 / 100)/Track \(String(format: "%05d", $0)).mp4") }
    }

    private func seconds(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        return CFAbsoluteTimeGetCurrent() - start
    }

    // MARK: A row listens to its own file only

    /// Every row used to read one shared counter, so each picture or length that arrived for ANY file drew every row (and the panel, which added up
    /// the total time over the whole list) again: scrolling a list made the main thread build the whole list over and over.
    func testAFactArrivingForOneFileDoesNotTouchTheOtherRows() {
        let meta = PlaylistMetadata()
        let a = urls(2)[0], b = urls(2)[1]
        let factsA = meta.facts(for: a), factsB = meta.facts(for: b)
        var changedA = 0, changedB = 0
        func watch(_ f: PlaylistMetadata.Facts, _ count: @escaping () -> Void) {
            withObservationTracking { _ = f.duration; _ = f.thumbnailVersion; _ = f.title; _ = f.isMissing; _ = f.isAudioOnly } onChange: { count() }
        }
        watch(factsA) { changedA += 1 }
        watch(factsB) { changedB += 1 }
        meta.note(url: b, duration: 120, isAudioOnly: false)
        XCTAssertEqual(changedA, 0, "a length that arrived for another file changed this row")
        XCTAssertEqual(changedB, 1)
        XCTAssertEqual(factsB.duration, 120)
        meta.markMissing([a])
        XCTAssertEqual(changedA, 1)
        XCTAssertTrue(factsA.isMissing)
    }

    func testTheRowsNameIsWorkedOutOnceNotOnEveryDrawing() {
        let meta = PlaylistMetadata()
        let url = URL(fileURLWithPath: "/private/tmp/reel-x8/Show S01E02.final.mkv")
        XCTAssertEqual(meta.facts(for: url).title, "Show S01E02.final")
        XCTAssertTrue(meta.facts(for: url) === meta.facts(for: url), "one box per file")
        meta.declare([url: .init(title: "Episode Two", duration: 1320)])
        XCTAssertEqual(meta.facts(for: url).title, "Episode Two")
        XCTAssertEqual(meta.facts(for: url).duration, 1320)
    }

    func testARowThatScrolledAwayLeavesTheReadQueue() {
        let meta = PlaylistMetadata()
        let files = (0..<6).map { URL(fileURLWithPath: "/private/tmp/reel-x8/none-\($0).mp4") }
        // Two reads start at once; the rest wait.
        for f in files { meta.request(f) }
        for f in files.suffix(3) { meta.cancel(f) }
        // A cancelled file can be asked for again (it is not remembered as read).
        meta.request(files[5])
        meta.cancel(files[5])
    }

    // MARK: Hosted panel

    private func host(_ model: PlayerModel) -> (NSWindow, NSHostingView<some View>) {
        let view = NSHostingView(rootView: PlaylistPanel(model: model).frame(width: PlaylistPanel.width, height: 700))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PlaylistPanel.width, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        return (window, view)
    }

    private func spin(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// The panel with 20,000 rows draws a screenful of rows, and pictures or lengths arriving for hundreds of files, a track change and a selection
    /// change build neither the panel nor the list again (before: every one of them rebuilt the whole list).
    func testNothingRebuildsTheListWhileFactsArriveAndTheTrackChanges() async throws {
        let model = makeModel()
        let all = urls(20_000)
        model.playlist = Playlist.explicit(all)
        ListDiagnostics.reset()
        let (window, view) = host(model)
        defer { window.orderOut(nil); window.contentView = NSView(); _ = view }
        await spin(1.5)
        try reelSkipIf(ListDiagnostics.rowBodies == 0, "no rows were drawn (the screen may be locked)")
        XCTAssertLessThan(ListDiagnostics.rowBodies, 500, "the first drawing built \(ListDiagnostics.rowBodies) rows of 20,000")
        XCTAssertEqual(ListDiagnostics.listBodies, 1)

        ListDiagnostics.reset()
        let meta = PlaylistMetadata.shared
        // Files in the middle of the list, far from the screen: nothing on screen may be built again for them.
        for (n, url) in all[8_000..<8_400].enumerated() { meta.note(url: url, duration: Double(60 + n), isAudioOnly: false) }
        meta.markMissing(Array(all[10_000..<10_050]))
        await spin(0.8)
        XCTAssertEqual(ListDiagnostics.panelBodies, 0, "the panel was built again when lengths arrived")
        XCTAssertEqual(ListDiagnostics.listBodies, 0, "the list was built again when lengths arrived")
        XCTAssertEqual(ListDiagnostics.rowBodies, 0, "\(ListDiagnostics.rowBodies) rows were drawn again for lengths of files that are not on screen")

        ListDiagnostics.reset()
        model.listPanel.selection = [all[3], all[4]]
        model.playlist.index = 5
        await spin(0.8)
        XCTAssertEqual(ListDiagnostics.panelBodies, 0)
        XCTAssertEqual(ListDiagnostics.listBodies, 0, "a selection or a new current track built the list again")
        XCTAssertLessThan(ListDiagnostics.rowBodies, 400, "only the drawn rows may look again, never the 20,000")
    }

    /// After a long scroll the list holds thousands of drawn rows; a search that moves every row used to redraw all of them (42,000 row builds, 2 s).
    func testASearchAfterALongScrollDoesNotRedrawEveryRowEverDrawn() async throws {
        let model = makeModel()
        model.playlist = Playlist.explicit(urls(20_000))
        // Rows are drawn up to a thousand places down, as a scroll would.
        for i in 0..<1_000 { model.panelRows.noteDrawn(i) }
        let before = model.panelRows.epoch
        model.listPanel.filter = "track 0"
        await model.panelRows.settle()
        model.listPanel.filter = "track 00012"
        await model.panelRows.settle()
        XCTAssertGreaterThan(model.panelRows.epoch, before, "many drawn rows would change, so the list must start afresh")
        let after = model.panelRows.epoch
        // A few drawn rows: nothing is thrown away.
        model.listPanel.filter = "track 000121"
        await model.panelRows.settle()
        XCTAssertEqual(model.panelRows.epoch, after)
    }

    // MARK: Search

    /// A search over 20,000 rows is answered in the background: typing returns at once, the newest text wins, and clearing is instant.
    func testTypingASearchOverTwentyThousandRowsNeverRunsOnTheMainThread() async {
        let model = makeModel()
        model.playlist = Playlist.explicit(urls(20_000))
        let rows = model.panelRows
        XCTAssertEqual(rows.rows.count, 20_000)
        var worst = 0.0
        for text in ["t", "tr", "tra", "trac", "track", "track "] {
            worst = max(worst, seconds { model.listPanel.filter = text })
        }
        await rows.settle()
        for text in ["track 0", "track 00", "track 001", "track 0012"] {
            worst = max(worst, seconds { model.listPanel.filter = text })
            await rows.settle()
        }
        XCTAssertLessThan(worst, 0.016, "typing one character held the main thread for \(worst * 1000) ms")
        XCTAssertEqual(rows.rows, PlaylistSort.filter(model.playlist.items, query: "track 0012"), "the newest text must win")
        XCTAssertEqual(rows.rows.count, 12, "Track 00012, 00120 to 00129 and 10012")
        XCTAssertGreaterThan(rows.narrowedSearches, 0, "a longer text should look through the rows the shorter one found")

        let clear = seconds { model.listPanel.filter = "" }
        XCTAssertLessThan(clear, 0.016, "clearing the search took \(clear * 1000) ms")
        XCTAssertEqual(rows.rows.count, 20_000)
        XCTAssertFalse(rows.isSearching)
    }

    func testAnOlderSearchNeverReplacesANewerOne() async {
        let model = makeModel()
        model.playlist = Playlist.explicit(urls(5_000))
        model.listPanel.filter = "track 0001"
        model.listPanel.filter = "track 4999"
        await model.panelRows.settle()
        XCTAssertEqual(model.panelRows.rows.map(\.lastPathComponent), ["Track 04999.mp4"])
    }

    func testRowsTakenOutOfTheListLeaveASearchAtOnce() async {
        let model = makeModel()
        let all = urls(3_000)
        model.playlist = Playlist.explicit(all)
        model.listPanel.filter = "track 0012"
        await model.panelRows.settle()
        let shown = model.panelRows.rows
        XCTAssertEqual(shown.count, 11)
        model.removeFromPlaylist(Set(shown.prefix(3)))
        XCTAssertFalse(model.panelRows.rows.contains(shown[0]), "a removed file still showed in the search")
        await model.panelRows.settle()
        XCTAssertEqual(model.panelRows.rows.count, 8)
    }

    // MARK: Sorting

    func testSortingALongListDoesNotHoldTheMainThread() async throws {
        let model = makeModel()
        var all = urls(4_000)
        all.shuffle()
        model.playlist = Playlist.explicit(all)
        let wall = seconds { model.sortPlaylist(.name) }
        XCTAssertLessThan(wall, 0.05, "the sort call held the main thread for \(wall * 1000) ms")
        for _ in 0..<100 where model.playlist.items == all { await spin(0.05) }
        XCTAssertEqual(model.playlist.items, all.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })
        XCTAssertTrue(model.canUndoSort)
        model.undoPlaylistSort()
        XCTAssertEqual(model.playlist.items, all)
    }

    // MARK: Source guards

    private func source(_ file: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        return try String(contentsOf: dir.appendingPathComponent("Sources/Reel/\(file)"), encoding: .utf8)
    }

    /// The costs the profile found, kept from coming back: rows known by file address, the shared counter read in a row, a name worked out in a body.
    func testThePanelKeepsItsCheapShape() throws {
        let panel = try source("Views/PlaylistPanel.swift")
        XCTAssertTrue(panel.contains("ForEach(items.indices, id: \\.self)"), "the rows are known by their place")
        XCTAssertFalse(panel.contains(".id(url)"))
        XCTAssertFalse(panel.contains("metadata.revision"))
        XCTAssertFalse(panel.contains("visiblePlaylistItems"), "the panel must read the background rows, not filter in its body")
        XCTAssertFalse(panel.contains("reduce(0)"), "the total time is not added up in a body")
        let row = try source("Views/PlaylistRow.swift")
        XCTAssertFalse(row.contains("metadata.entry("))
        XCTAssertFalse(row.contains("metadata.title("))
        XCTAssertFalse(row.contains("revision"))
        XCTAssertFalse(row.contains(".task(id: url)"))
        let meta = try source("Views/PlaylistMetadata.swift")
        XCTAssertFalse(meta.contains("_ = revision"), "a shared counter read makes every row listen to every file")
    }
}
