import Foundation
import SwiftUI

/// The rows the playlist panel shows, kept in one small observable object so that only the list reads them: the whole list while no search is
/// typed, the rows that match while one is. A search over a long list runs in the background (the newest text wins, an older run is stopped), and
/// a search that only adds letters looks through the rows the shorter text found, not the whole list again.
@MainActor
@Observable
final class PlaylistPanelRows {
    private(set) var rows: [URL] = []
    /// The same rows with the place each has in the whole playlist, which is what the list knows a row by: a search takes rows out and the rest
    /// keep their identity, so the rows already drawn are not redrawn.
    private(set) var entries: [Entry] = []
    struct Entry: Identifiable, Equatable, Sendable { let id: Int; let url: URL }
    /// A search text is applied (the rows may be a few still-running moments behind it).
    private(set) var isSearching = false
    /// Counts the times `rows` was replaced; the footer's total time follows it.
    private(set) var version = 0

    /// Searches shorter than this many rows are answered at once; longer ones run in the background.
    static let backgroundThreshold = 400

    @ObservationIgnored private var items: [URL] = []
    /// The newest background sort request (an older one finishing later is dropped).
    @ObservationIgnored var sortGeneration = 0
    /// What the sort by date under way asks the drive.
    @ObservationIgnored var sortQuestion: (any DriveQuestion)?
    @ObservationIgnored private var filter = ""
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var stamp = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var found: (query: String, stamp: Int, rows: [Entry])?
    @ObservationIgnored private var all: [Entry] = []
    /// How many searches ran over the whole list / over an earlier result (for the bench and the tests).
    @ObservationIgnored private(set) var fullSearches = 0
    @ObservationIgnored private(set) var narrowedSearches = 0

    /// The names the search looks at changed (a playlist file or a disc named its tracks): look through the whole list again.
    func titlesChanged(items current: [URL], filter text: String) {
        guard !text.isEmpty else { return }
        stamp += 1
        found = nil
        let keep = filter
        filter = "\u{0}"  // forces the next update to treat the text as new
        update(items: current, filter: keep)
    }

    /// The list or the search text may have changed.
    func update(items new: [URL], filter text: String) {
        var itemsChanged = false
        if new.count != items.count || new != items { items = new; all = new.enumerated().map { Entry(id: $0.offset, url: $0.element) }; stamp += 1; itemsChanged = true }
        let filterChanged = text != filter
        filter = text
        guard itemsChanged || filterChanged else { return }
        generation += 1
        task?.cancel()
        task = nil
        if text.isEmpty {
            found = nil
            if isSearching { isSearching = false }
            setRows(all, contentMoved: itemsChanged)
            return
        }
        if !isSearching { isSearching = true }
        // Rows that left the list stop showing at once (the search over the new list is still on its way).
        if itemsChanged, !rows.isEmpty {
            let present = Set(items)
            if rows.contains(where: { !present.contains($0) }) { setRows(entries.filter { present.contains($0.url) }, contentMoved: true) }
        }
        let source: [Entry]
        if let f = found, f.stamp == stamp, !f.query.isEmpty, text.hasPrefix(f.query) { source = f.rows; narrowedSearches += 1 } else { source = all; fullSearches += 1 }
        let titles = PlaylistMetadata.shared.declared
        let titleOf: @Sendable (URL) -> String = { titles[$0]?.title ?? PlaylistText.title(for: $0) }
        if source.count <= Self.backgroundThreshold {
            finish(Self.search(source, text, titleOf, { false }), generation: generation, stamp: stamp, query: text, contentMoved: itemsChanged)
            return
        }
        let gen = generation, stampNow = stamp
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Self.search(source, text, titleOf, { Task.isCancelled })
            guard !Task.isCancelled else { return }
            await self?.finish(result, generation: gen, stamp: stampNow, query: text, contentMoved: itemsChanged)
        }
    }

    nonisolated private static func search(_ source: [Entry], _ text: String, _ titleOf: @Sendable (URL) -> String, _ stop: () -> Bool) -> [Entry] {
        let hits = PlaylistSort.matchingIndices(source.map(\.url), query: text, title: titleOf, isCancelled: stop)
        return hits.map { source[$0] }
    }

    /// The list's id of the row that shows a file (its place in the whole playlist), and so where to scroll to.
    func rowID(of url: URL, playlist: Playlist) -> Int? {
        if !isSearching { return index(of: url, playlist: playlist) }
        return entries.first { $0.url == url }?.id
    }

    /// Where a file sits in the rows shown. The playing file is almost always at the playlist's own position, which is checked first.
    func index(of url: URL, playlist: Playlist) -> Int? {
        if !isSearching, playlist.index < rows.count, rows[playlist.index] == url { return playlist.index }
        return rows.firstIndex(of: url)
    }

    /// Waits for a search that is still running (tests and the bench).
    func settle() async { await task?.value }

    private func finish(_ result: [Entry], generation gen: Int, stamp stampNow: Int, query: String, contentMoved: Bool) {
        guard gen == generation else { return }
        found = (query, stampNow, result)
        setRows(result, contentMoved: contentMoved)
    }

    /// `contentMoved`: the playlist itself changed (sorted, shuffled, rows taken out), so a drawn row may now show another file. A search only takes
    /// rows in and out; the rows that stay keep their file.
    private func setRows(_ new: [Entry], contentMoved: Bool) {
        if entries.count == new.count, entries == new { return }
        // Rows are known by their place in the list, so every row from the first change on shows another file.
        do {
            var common = 0
            let limit = min(entries.count, new.count)
            while common < limit, entries[common] == new[common] { common += 1 }
            let changed = max(entries.count, new.count) - common
            // The list keeps every row it has drawn; after a long scroll a change under thousands of them redraws them all (2 s at 20,000 rows).
            // When many drawn rows would change, the list is started afresh (it draws a screenful in about 60 ms).
            if changed > 100, touched.count > Self.freshListAbove {
                // A list that changed under the user (rows removed, moved or sorted) stays where it was, with the keyboard it had. A search, or
                // other files altogether, starts where a new list starts.
                if contentMoved, restoreOffset == nil, sharesMostRows(with: new), let place = watcher?.currentPlace() {
                    let end = CGFloat(new.count) * place.rowPitch - place.visibleHeight
                    remember(place, offset: max(0, min(place.offset, end)))
                }
                epoch &+= 1
                touched.removeAll(keepingCapacity: true)
            }
        }
        entries = new
        rows = new.map(\.url)
        version &+= 1
    }

    /// The version of the list when the mouse button last went down in it: a drag's row numbers are those of that list.
    @ObservationIgnored var versionAtMouseDown: Int?

    /// Whether the rows are still the ones the drag that just ended began over. Asked once per move.
    func takeDragIsCurrent() -> Bool {
        defer { versionAtMouseDown = nil }
        return versionAtMouseDown.map { $0 == version } ?? true
    }

    private func sharesMostRows(with new: [Entry]) -> Bool {
        guard !new.isEmpty else { return false }
        let old = Set(rows)
        return new.reduce(0) { $0 + (old.contains($1.url) ? 1 : 0) } * 2 >= new.count
    }

    /// The rows of `selection` that are in the list as shown: what a search has hidden is left alone by Delete, the menus and the queue.
    func visible(_ selection: Set<URL>) -> Set<URL> {
        guard isSearching, !selection.isEmpty else { return selection }
        if shown?.version != version { shown = (version, Set(rows)) }
        return selection.intersection(shown!.urls)
    }
    @ObservationIgnored private var shown: (version: Int, urls: Set<URL>)?

    /// The place in the whole playlist that a drop before shown row `offset` means.
    func playlistPosition(beforeRow offset: Int) -> Int {
        guard isSearching else { return offset }
        if entries.indices.contains(offset) { return entries[offset].id }
        return entries.last.map { $0.id + 1 } ?? items.count
    }

    /// Rows drawn since the list was started (the list view's identity is `epoch`).
    @ObservationIgnored private var touched = Set<Int>()
    static let freshListAbove = 400
    private(set) var epoch = 0
    func noteDrawn(_ index: Int) { touched.insert(index) }

    // MARK: Idle restart (the list keeps every row it has drawn; see PlaylistIdleRestart.swift)

    /// More rows than this drawn since the list started, and a pause in scrolling, starts the list afresh at the same place. Typing in the search
    /// then drops at most this many drawn rows (about 40 microseconds each) instead of every row a long scroll went through.
    static let idleRestartAbove = 800
    var drawnCount: Int { touched.count }
    /// Where the new list scrolls to, and whether it takes the keyboard focus back (set by `restartList`, taken by the watcher of the new list).
    @ObservationIgnored private var restoreOffset: CGFloat?
    @ObservationIgnored private var restoreFocus = false
    /// How many idle restarts there were, and when the last one was asked for (bench and tests).
    @ObservationIgnored private(set) var idleRestarts = 0
    /// A restart is putting the place back: the new list must not jump to the playing row meanwhile (it does when the list is new, otherwise).
    @ObservationIgnored private(set) var isRestoringPlace = false

    /// The watcher of the list on screen, which knows where that list is scrolled to and whether it has the keyboard.
    @ObservationIgnored weak var watcher: PlaylistIdleRestartView?

    private func remember(_ place: PlaylistListPlace, offset: CGFloat) {
        restoreOffset = offset
        restoreFocus = place.hadFocus
        isRestoringPlace = true
    }

    func restartList(keepingOffset offset: CGFloat, regainFocus: Bool) {
        restoreOffset = offset
        restoreFocus = regainFocus
        isRestoringPlace = true
        idleRestarts += 1
        epoch &+= 1
        touched.removeAll(keepingCapacity: true)
    }
    func placeRestored() {
        restoreOffset = nil
        // A moment later: the new list's follower looks at this flag when it appears, which can be after the place was put back.
        Task { @MainActor [weak self] in try? await Task.sleep(for: .milliseconds(150)); self?.isRestoringPlace = false }
    }
    /// Where the new list must scroll to (nil when no restart is waiting for its list).
    var pendingRestoreOffset: CGFloat? { restoreOffset }
    func takeRestoreFocus() -> Bool { defer { restoreFocus = false }; return restoreFocus }
}

/// One playlist row that reads what is playing and what is selected itself, so the list around it is not rebuilt when the track changes or a row is
/// picked: only the few rows on screen look again. The row's own look is `PlaylistRow`.
struct PlaylistLiveRow: View {
    let url: URL
    let index: Int
    let model: PlayerModel

    var body: some View {
        let _ = model.panelRows.noteDrawn(index)
        let isCurrent = url == model.url
        PlaylistRow(url: url, isCurrent: isCurrent, isPlaying: isCurrent && model.isPlaying, isSelected: model.listPanel.selection.contains(url),
                    liveDuration: isCurrent && model.duration > 0 ? model.duration : nil)
    }
}
