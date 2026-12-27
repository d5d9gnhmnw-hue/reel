import AppKit
import Foundation
import UniformTypeIdentifiers

/// Playlist files (open and save) and the playlist tools of the Playback menu and the panel.
extension PlayerModel {
    // MARK: - Stop After Current

    /// True once, when the video that just ended is the one the list was told to stop after; the mark clears itself.
    func stopAfterCurrentDidEnd() -> Bool {
        guard let mark = listPanel.stopAfter else { return false }
        listPanel.stopAfter = nil
        return mark == url
    }

    var stopsAfterCurrent: Bool { listPanel.stopAfter != nil && listPanel.stopAfter == url }

    func toggleStopAfterCurrent() {
        guard hasMedia, let url else { return }
        listPanel.stopAfter = stopsAfterCurrent ? nil : url
        flash(symbol: "stop.circle", text: stopsAfterCurrent ? "Stops After This Video" : "Stop After Current Off")
    }

    // MARK: - Queue

    /// Files of the list that "Play Next" and "Add to Queue" would act on: the selected rows, never the playing one.
    var queueCandidates: Set<URL> { visibleSelection.subtracting(url.map { [$0] } ?? []) }

    var queueUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if queueCandidates.isEmpty { return "Select videos in the playlist first" }
        return nil
    }

    /// Moves the selected rows to the end of the list (they play after everything already there).
    func addSelectionToQueue() {
        let chosen = queueCandidates
        let moving = playlist.items.filter(chosen.contains)
        guard !moving.isEmpty else { return }
        let playing = playlist.current
        var items = playlist.items.filter { !chosen.contains($0) }
        items.append(contentsOf: moving)
        playlist.items = items
        if let playing { playlist.index = items.firstIndex(of: playing) ?? playlist.index }
        playlist.queueLastInShuffle(moving)
        playlist.isExplicit = true
        flash(symbol: "text.append", text: moving.count == 1 ? "Added to Queue" : "\(moving.count) Added to Queue")
    }

    func playSelectionNext() {
        let chosen = queueCandidates
        guard !chosen.isEmpty else { return }
        playNextInPlaylist(chosen)
        flash(symbol: "text.insert", text: chosen.count == 1 ? "Plays Next" : "\(chosen.count) Play Next")
    }

    // MARK: - Sort

    var sortUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if playlist.count < 2 { return MenuReasons.noPlaylist }
        return nil
    }

    var canUndoSort: Bool { listPanel.orderBeforeSort != nil }

    /// Lists longer than this are sorted in the background: sorting 20,000 titles by Finder rules takes the main thread a good part of a second.
    static let backgroundSortThreshold = 1500

    func sortPlaylist(_ sort: PlaylistSort) {
        guard playlist.count > 1 else { return }
        let before = playlist.items
        // The dates are asked of the drive, file by file.
        if sort == .dateAdded || before.count > Self.backgroundSortThreshold {
            sortInBackground(before, by: sort)
            return
        }
        var generator = SystemRandomNumberGenerator()
        let metadata = PlaylistMetadata.shared
        var facts = PlaylistSort.Facts()
        facts.title = { metadata.title(for: $0) ?? PlaylistText.title(for: $0) }
        facts.duration = { [weak self] url in
            if url == self?.url, let d = self?.duration, d > 0 { return d }
            return metadata.entry(for: url)?.duration
        }
        let sorted = PlaylistSort.sorted(before, by: sort, facts: facts, using: &generator)
        applyOrder(sorted, undoTo: before)
        flash(symbol: "arrow.up.arrow.down", text: "Sorted by \(sort.rawValue)")
    }

    /// The same sort for a long list or one by date, worked out away from the main thread from copies of what it needs; the result is used only if the list is
    /// still the one that was sorted (and only the newest request counts).
    private func sortInBackground(_ before: [URL], by sort: PlaylistSort) {
        let known = PlaylistMetadata.shared.durationSnapshot()
        let declared = known.declared, entries = known.entries
        let playing = url, playingLength = duration
        panelRows.sortGeneration += 1
        let generation = panelRows.sortGeneration
        let work: @Sendable () -> [URL] = {
            var facts = PlaylistSort.Facts()
            facts.title = { declared[$0]?.title ?? PlaylistText.title(for: $0) }
            facts.duration = { url in
                if url == playing, playingLength > 0 { return playingLength }
                return entries[url]?.duration ?? declared[url]?.duration
            }
            facts.dateAdded = { url in
                guard url.isFileURL else { return nil }
                DriveQuestions.looking(at: url)
                let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
                return values?.addedToDirectoryDate ?? values?.creationDate
            }
            var generator = SystemRandomNumberGenerator()
            return PlaylistSort.sorted(before, by: sort, facts: facts, using: &generator)
        }
        guard sort == .dateAdded, let file = before.first(where: \.isFileURL) else {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.finishBackgroundSort(work(), from: before, sort: sort, generation: generation)
            }
            return
        }
        panelRows.sortQuestion?.callOff()
        let answer = DriveQuestions.ask(about: file.path, work)
        panelRows.sortQuestion = answer
        Task { [weak self] in
            let sorted = await answer.later(within: DriveQuestions.limit)
            self?.finishBackgroundSort(sorted, from: before, sort: sort, generation: generation)
        }
    }

    /// `sorted` is nil when the drive did not answer.
    private func finishBackgroundSort(_ sorted: [URL]?, from before: [URL], sort: PlaylistSort, generation: Int) {
        guard generation == panelRows.sortGeneration, playlist.items == before else { return }
        guard let sorted else { flash(symbol: "exclamationmark.triangle", text: ResilienceWording.noAnswer, duration: 4); return }
        applyOrder(sorted, undoTo: before, isPermutation: true)
        flash(symbol: "arrow.up.arrow.down", text: "Sorted by \(sort.rawValue)")
    }

    func undoPlaylistSort() {
        guard let old = listPanel.orderBeforeSort else { return }
        // Entries added or removed since then: keep the old order for what is still there, new ones at the end.
        let now = Set(playlist.items)
        let kept = old.filter(now.contains)
        let keptSet = Set(kept)
        applyOrder(kept + playlist.items.filter { !keptSet.contains($0) }, undoTo: nil)
        flash(symbol: "arrow.uturn.backward", text: "Sort Undone")
    }

    func applyOrder(_ items: [URL], undoTo: [URL]?, isPermutation: Bool = false) {
        panelRows.sortGeneration += 1   // a sort that is still being worked out is out of date, even when this order is the one it began with
        guard isPermutation || (Set(items) == Set(playlist.items) && items.count == playlist.items.count) else { return }
        let playing = playlist.current
        playlist.items = items
        if let playing { playlist.index = items.firstIndex(of: playing) ?? playlist.index }
        listPanel.orderBeforeSort = undoTo
    }

    // MARK: - Search

    /// The rows the panel shows: the whole list, or the rows that match the search text.
    var visiblePlaylistItems: [URL] {
        guard !listPanel.filter.isEmpty else { return playlist.items }
        let metadata = PlaylistMetadata.shared
        // The panel asks several times in one drawing; the same list, text and titles give the same rows (a search over 5,000 rows is not cheap).
        if let cached = visibleRows.result(items: playlist.items, filter: listPanel.filter, titlesRevision: metadata.titlesRevision) { return cached }
        let rows = PlaylistSort.filter(playlist.items, query: listPanel.filter, title: { metadata.title(for: $0) ?? PlaylistText.title(for: $0) })
        visibleRows.store(rows, items: playlist.items, filter: listPanel.filter, titlesRevision: metadata.titlesRevision)
        return rows
    }

    // MARK: - Opening and saving playlist files

    /// Reads the playlist file at `url` (off the main thread) and plays it. Says why when nothing in it can play.
    /// `others`: what was dropped together with it. Videos and lists that this list does not name open as File ▸ Open would; its songs play from the
    /// list, and a cover picture or text file beside it (all of an album folder was dropped) is not media.
    func openPlaylistFile(_ url: URL, droppedWith others: [URL] = []) {
        let languages = preferences.encodingLanguageHints
        let ticket = newOpenRequest()
        networkPlayback.isAwaitingList = true   // the window is taken: a movie opened with the list gets its own
        Task { [weak self] in
            let (result, rest) = await Task.detached(priority: .userInitiated) { () -> (Result<ParsedPlaylist, Error>, [URL]) in
                var visited = Set<String>(), budget = PlaylistFile.maximumEntries
                let result = Result { try PlaylistFile.expand(url, languages: languages, visited: &visited, budget: &budget) }
                return (result, Self.notNamed(in: try? result.get(), others))
            }.value
            guard let self else { return }
            if self.claimOpenRequest(ticket) { self.finishOpeningPlaylist(result, from: url) }
            if !rest.isEmpty { WindowManager.shared.open(rest) }
        }
    }

    nonisolated static func notNamed(in list: ParsedPlaylist?, _ others: [URL]) -> [URL] {
        if others.isEmpty { return [] }
        func path(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        let named = Set((list?.entries ?? []).compactMap(\.url).filter(\.isFileURL).map(path))
        return others.flatMap { url -> [URL] in
            guard url.isFileURL else { return [url] }
            if WindowManager.isFolder(url), !WindowManager.looksAtDisc(url) {
                let inside = PlaylistImport.expand([url])
                let unnamed = inside.filter { !named.contains(path($0)) }
                // The folder itself when the list names none of its files: it opens as one list (an empty one is said to be).
                return unnamed.count == inside.count ? [url] : unnamed
            }
            let opens = !named.contains(path(url)) && (PlaylistFile.isPlaylistFile(url) || !WindowManager.mediaURLs(in: [url], guessing: false).isEmpty)
            return opens ? [url] : []
        }
    }

    func finishOpeningPlaylist(_ result: Result<ParsedPlaylist, Error>, from file: URL) {
        switch result {
        case .failure(let error):
            if let error = error as? PlaylistFileError, error == .isStreamManifest { open(file); return }
            flash(symbol: "exclamationmark.triangle", text: (error as? PlaylistFileError)?.errorDescription ?? "The playlist could not be read")
        case .success(let parsed):
            let playable = parsed.entries.filter { $0.url != nil }
            guard let first = (playable.first(where: { !$0.isMissing }) ?? playable.first)?.url else {
                flash(symbol: "exclamationmark.triangle", text: parsed.blockedCount > 0 ? "Nothing in this playlist can be played" : "This playlist is empty")
                return
            }
            var declared: [URL: PlaylistMetadata.Declared] = [:]
            for entry in playable {
                guard let u = entry.url else { continue }
                declared[u] = .init(title: entry.title, duration: entry.duration, isMissing: entry.isMissing)
            }
            PlaylistMetadata.shared.declare(declared)
            var list = Playlist.explicit(playable.compactMap(\.url))
            list.repeatMode = playlist.repeatMode
            open(first, playlist: list)
            showsPlaylist = true
            if let note = PlaylistImport.leftOut(missing: playable.filter(\.isMissing).count, blocked: parsed.blockedCount, skippedLists: parsed.skippedNested, truncated: parsed.truncated) {
                flash(symbol: "list.bullet", text: "Playlist opened: " + note)
            }
        }
    }

    var savePlaylistUnavailableReason: String? { playlist.items.isEmpty ? "The playlist is empty" : nil }

    /// The playlist as the items a file would hold. A title of a source has no address that could be written down.
    func playlistFileItems() -> [PlaylistFile.Item] {
        let metadata = PlaylistMetadata.shared
        return playlist.items.filter { !$0.isSourceItem }.map { u in
            PlaylistFile.Item(url: u, title: metadata.title(for: u), duration: (u == url && duration > 0 ? duration : nil) ?? metadata.entry(for: u)?.duration)
        }
    }

    func savePlaylist(as format: PlaylistFormat, to destination: URL) throws {
        // Never replace a file the list itself plays (an HLS list saved over itself would destroy its own entry).
        if let same = playlist.items.first(where: { $0.isFileURL && ConvertNaming.sameFile($0, destination) }) {
            throw ConvertError.failed("\(same.lastPathComponent) is in the playlist. Choose another name.")
        }
        let items = playlistFileItems(), leftOut = playlist.items.count - items.count
        if items.isEmpty, leftOut > 0 { throw ConvertError.failed("Videos from your server cannot be kept in a playlist file.") }
        let data = PlaylistFile.write(items, format: format, relativeTo: destination)
        try data.write(to: destination, options: .atomic)
        if data.count > PlaylistFile.maximumBytes {
            flash(symbol: "exclamationmark.triangle", text: "Saved, but the file is too large for Reel to open again", duration: 4)
        } else if playlist.items.count > PlaylistFile.maximumEntries {
            flash(symbol: "exclamationmark.triangle", text: "Saved. Reel opens only the first \(PlaylistFile.maximumEntries) entries of it", duration: 4)
        } else if leftOut > 0 {
            flash(symbol: "list.bullet", text: "Saved without \(leftOut) \(leftOut == 1 ? "video" : "videos") from your server", duration: 4)
        }
    }
}

extension WindowManager {
    /// File ▸ Save Playlist As… : name, format by extension (M3U8 by default, PLS, XSPF), then the file.
    func showSavePlaylistPanel() {
        guard let model = current, !model.playlist.items.isEmpty else { return }
        let panel = NSSavePanel()
        panel.message = "Save the playlist as a file (.m3u8, .m3u, .pls or .xspf)"
        panel.nameFieldStringValue = "Playlist.m3u8"
        panel.allowedContentTypes = PlaylistFormat.allCases.compactMap { UTType(filenameExtension: $0.fileExtension) }
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                model.savePlaylistChosen(url)
            }
        }
    }

    /// File ▸ Open Other ▸ Playlist File…: the open panel limited to playlist files.
    func showOpenPlaylistPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = PlaylistFormat.allCases.compactMap { UTType(filenameExtension: $0.fileExtension) }
        panel.allowsOtherFileTypes = true
        panel.message = "Choose a playlist (M3U, M3U8, PLS or XSPF)"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.openPlaylistFile(url) }
        }
    }

    /// Plays a playlist file in a window of its own (or the empty front one).
    func openPlaylistFile(_ url: URL) { windowForOpening().openPlaylistFile(url) }
}

/// The rows a playlist search found, kept while the list, the search text and the known titles stay the same.
final class VisiblePlaylistRows {
    private var items: [URL] = []
    private var filter = ""
    private var revision = -1
    private var rows: [URL] = []

    func result(items current: [URL], filter text: String, titlesRevision: Int) -> [URL]? {
        guard revision == titlesRevision, filter == text, items.count == current.count, items == current else { return nil }
        return rows
    }

    func store(_ found: [URL], items current: [URL], filter text: String, titlesRevision: Int) {
        items = current; filter = text; revision = titlesRevision; rows = found
    }
}

extension PlayerModel {
    /// The save panel's answer: written, or said why not.
    func savePlaylistChosen(_ url: URL) {
        let format = PlaylistFormat.format(forExtension: url.pathExtension) ?? .m3u8
        do { try savePlaylist(as: format, to: url) } catch {
            flash(symbol: "exclamationmark.triangle", text: "Could not save: \(error.localizedDescription)", duration: 4)
        }
    }
}
