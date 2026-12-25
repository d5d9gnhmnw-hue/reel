import AppKit
import Foundation

/// What the playlist panel remembers besides the list itself.
struct PlaylistPanelState: Equatable {
    var isShown = false
    var selection = Set<URL>()
    /// The list has keyboard focus: the arrow-key shortcuts for volume step aside so the arrows move the selection.
    var listHasFocus = false
    /// The video the list stops after: its end pauses there instead of moving on (PlayerModel+PlaylistFiles.swift).
    var stopAfter: URL?
    /// The panel's search text; empty shows every row.
    var filter = ""
    /// The order before the last sort, for Undo Sort.
    var orderBeforeSort: [URL]?
}

/// Folder and drop handling for the playlist. Everything here may touch the disk, so callers run it off the main thread.
enum PlaylistImport {
    /// Upper bound for what one dropped folder adds.
    static let maxFolderItems = 1000
    /// Most files looked at while choosing those (a tree of millions must not stall the drop).
    static let maxFolderScan = 50_000
    /// Most entries of any kind looked at (a home folder or a whole disk chosen by mistake must come to an end).
    nonisolated(unsafe) static var maxFolderEntries = 200_000
    /// How many files around the opened one are queued from its folder.
    static let queueBefore = 50
    static let queueAfter = 250
    static let maxSavedItems = 500

    /// An existing file (a link is followed), not a folder.
    static func isPlayableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Whether the file's volume is a local one (internal or external disk), as opposed to a network share.
    static func isOnLocalVolume(_ url: URL) -> Bool {
        if let answer = volumeIsLocalForTests { return answer(url) }
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey]) else { return false }
        return values.volumeIsLocal ?? false
    }

    /// Tests only: stands in for the system's answer (a test cannot mount a network share).
    nonisolated(unsafe) static var volumeIsLocalForTests: (@Sendable (URL) -> Bool)?

    /// The media files of the opened file's folder in Finder's natural order (Episode 2 before Episode 10), limited
    /// to a window around it. One listing of one folder; on a share it may take long, so the callers ask through `DriveQuestions`.
    static func neighbors(of url: URL, before: Int = queueBefore, after: Int = queueAfter) -> [URL] {
        guard url.isFileURL else { return [url] }
        DriveQuestions.looking(at: url.deletingLastPathComponent())
        let all = MediaTypes.siblings(of: url)
        // Match by name: the listing may spell the folder differently (/var vs /private/var); keep the caller's URL for the file.
        guard let at = all.firstIndex(where: { $0.lastPathComponent == url.lastPathComponent }) else { return [url] }
        var window = Array(all[max(0, at - before)..<min(all.count, at + 1 + after)])
        window[min(at, before)] = url
        return window
    }

    /// The pasteboard a drag puts its files on (tests hand in their own).
    @MainActor static var dragPasteboard = NSPasteboard(name: .drag)

    /// SwiftUI reads dropped files several at a time and hands them over in whatever order they arrive. The pasteboard has the order they were
    /// dragged in; it is used when it holds exactly the files that were handed over.
    @MainActor static func inDragOrder(_ urls: [URL], pasteboard: NSPasteboard? = nil) -> [URL] {
        guard urls.count > 1, let dragged = (pasteboard ?? dragPasteboard).readObjects(forClasses: [NSURL.self]) as? [URL], dragged.count == urls.count else { return urls }
        func key(_ url: URL) -> String { url.isFileURL ? url.ownAddress.standardizedFileURL.path : url.absoluteString }
        var place: [String: Int] = [:]
        for (n, url) in dragged.enumerated() { place[key(url)] = n }
        guard urls.allSatisfy({ place[key($0)] != nil }) else { return urls }
        return urls.sorted { place[key($0)]! < place[key($1)]! }
    }

    /// What a drop holds: runs of files and folders (folders read), and what each playlist file among them lists, in the order dropped.
    struct DropContents: Sendable {
        struct Group: Sendable { var urls: [URL]; var fromPlaylistFile: Bool }
        var groups: [Group] = []
        var declared: [URL: PlaylistMetadata.Declared] = [:]
        var unreadableLists = 0
        /// Lists had more entries than the limit; the rest were left out.
        var truncated = false
        /// Entries of the lists that are refused (a protocol Reel does not play, and so on).
        var blocked = 0
        /// Playlists named inside the lists that were not opened (more than the limit, nested too deep, not readable).
        var skippedLists = 0
        /// What was left out, for the line that says what was added; nil when nothing was.
        var leftOut: String? { PlaylistImport.leftOut(blocked: blocked, skippedLists: skippedLists, truncated: truncated) }
    }

    static func leftOut(missing: Int = 0, blocked: Int, skippedLists: Int, truncated: Bool) -> String? {
        var notes: [String] = []
        if missing > 0 { notes.append("\(missing) missing") }
        if blocked > 0 { notes.append("\(blocked) left out") }
        if skippedLists > 0 { notes.append("\(skippedLists) \(skippedLists == 1 ? "playlist" : "playlists") inside it left out") }
        if truncated { notes.append("list cut at \(PlaylistFile.maximumEntries)") }
        return notes.isEmpty ? nil : notes.joined(separator: ", ")
    }

    static func contents(of urls: [URL], languages: [String]) -> DropContents {
        var result = DropContents()
        var run: [URL] = []
        var budget = PlaylistFile.maximumEntries   // one limit for everything dropped together, however many lists it holds
        func closeRun() {
            if !run.isEmpty { result.groups.append(.init(urls: expand(run), fromPlaylistFile: false)); run = [] }
        }
        for url in urls {
            guard url.isFileURL, PlaylistFile.isPlaylistFile(url) else { run.append(url); continue }
            var visited = Set<String>()
            do {
                let parsed = try PlaylistFile.expand(url, languages: languages, visited: &visited, budget: &budget)
                closeRun()
                result.truncated = result.truncated || parsed.truncated
                result.blocked += parsed.blockedCount
                result.skippedLists += parsed.skippedNested
                var listed: [URL] = []
                for entry in parsed.entries {
                    guard let u = entry.url else { continue }
                    listed.append(u)
                    result.declared[u] = .init(title: entry.title, duration: entry.duration, isMissing: entry.isMissing)
                }
                result.groups.append(.init(urls: listed, fromPlaylistFile: true))
            } catch PlaylistFileError.isStreamManifest {
                run.append(url)   // a stream's own list plays as one item
            } catch {
                result.unreadableLists += 1
            }
        }
        closeRun()
        return result
    }

    /// Replaces folders by the playable files inside them (natural order by path, subfolders included, hidden files and
    /// packages skipped) and passes everything else through unchanged.
    static func expand(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls {
            guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                  values.isDirectory == true, values.isPackage != true else { result.append(url); continue }
            result.append(contentsOf: MusicOrder.albumOrder(mediaFiles(in: url)))
        }
        return Playlist.unique(result)
    }

    static func mediaFiles(in folder: URL) -> [URL] {
        let base = folder.standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [(path: String, url: URL)] = []
        var entries = 0
        for case let url as URL in walker {
            entries += 1
            if entries > maxFolderEntries { break }
            DriveQuestions.looking(at: url)   // a long walk is no silent drive
            // A symlink to a media file is a media file; a folder named like a video is not.
            guard MediaTypes.isMedia(url), PlaylistImport.isPlayableFile(url.path) else { continue }
            let full = url.standardizedFileURL.path
            // Rebuilt from the folder as given, so the URLs spell the path the way the caller did (/var vs /private/var).
            let relative = full.hasPrefix(base) ? String(full.dropFirst(base.count)) : nil
            files.append((relative ?? full, relative.map { folder.appendingPathComponent($0) } ?? url))
            // The cut-off falls on the natural order, so the whole folder is listed first (bounded, for a runaway tree).
            if files.count >= maxFolderScan { break }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }.prefix(maxFolderItems).map(\.url)
    }
}

/// The playlist as it is kept between launches: plain file paths and the playing position, nothing else.
enum PlaylistStore {
    private struct Saved: Codable { var paths: [String]; var index: Int }

    /// Encodes the local files of a list; nil when there is nothing worth keeping (fewer than two files).
    static func encode(_ playlist: Playlist) -> Data? {
        guard playlist.isExplicit else { return nil }
        let local = playlist.items.filter(\.isFileURL)
        guard local.count >= 2 else { return nil }
        let capped = Array(local.prefix(PlaylistImport.maxSavedItems))
        let index = playlist.current.flatMap { capped.firstIndex(of: $0) } ?? 0
        return try? JSONEncoder().encode(Saved(paths: capped.map(\.path), index: index))
    }

    /// `data` with the place moved to the entry at `path`; nil when it is not in there.
    static func moved(_ data: Data, to path: String) -> Data? {
        guard var saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        let wanted = URL(fileURLWithPath: path).standardized.path
        guard let index = saved.paths.firstIndex(where: { URL(fileURLWithPath: $0).standardized.path == wanted }) else { return nil }
        saved.index = index
        return try? JSONEncoder().encode(saved)
    }

    /// The saved files that still exist (checked by `exists`), as an explicit playlist. Garbage and relative paths are dropped.
    static func decode(_ data: Data, exists: (String) -> Bool = { PlaylistImport.isPlayableFile($0) && MediaTypes.isMedia(URL(fileURLWithPath: $0)) }) -> Playlist? {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        let wanted = saved.index >= 0 && saved.index < saved.paths.count ? saved.paths[saved.index] : nil
        let urls = saved.paths.prefix(PlaylistImport.maxSavedItems)
            .filter { $0.hasPrefix("/") && !$0.contains("\0") && exists($0) }
            .map { URL(fileURLWithPath: $0).standardized }   // "/a/../a/b.mp4" and "/a/b.mp4" are one file
        guard !urls.isEmpty else { return nil }
        var list = Playlist.explicit(urls)
        let wantedPath = wanted.map { URL(fileURLWithPath: $0).standardized.path }
        list.index = wantedPath.flatMap { path in list.items.firstIndex { $0.path == path } } ?? 0
        return list
    }
}

extension PlayerModel {
    var showsPlaylist: Bool {
        get { listPanel.isShown }
        set {
            let was = listPanel.isShown
            listPanel.isShown = newValue
            // The playlist and the transcript share the trailing slot: one shown at a time.
            if newValue, transcript.isShown { sidePanelClosed(); transcript.isShown = false; transcriptShownChanged() }
            if was, !newValue { sidePanelClosed() }
        }
    }

    func togglePlaylist() { showsPlaylist.toggle() }

    /// The selected rows that are in view: the whole selection, less what a search has hidden.
    var visibleSelection: Set<URL> { panelRows.visible(listPanel.selection) }

    // MARK: - Opening

    /// Installs the list a file opens with. A list handed in (several files) wins; a file already listed just moves the
    /// position; a lone file starts a new list and, when the setting is on, quietly queues the rest of its folder.
    func adoptPlaylist(_ given: Playlist?, for url: URL) {
        let old = playlist
        var next: Playlist
        var queue = false
        // While a sleeping drive is waited for, Next and Previous go on through the folder that is known.
        folderWalk = driveWait != nil && folderWalk.contains(url) ? folderWalk : []
        placeInFolderWalk(of: url)
        if listPanel.stopAfter != url { listPanel.stopAfter = nil }   // the mark belongs to one video
        if let given {
            next = given
            if next.current != url, let at = next.items.firstIndex(of: url) { next.index = at }
        } else if old.items.contains(url) {
            next = old
            next.jump(to: url)
            playlist = next
            if walksFolder(of: url, in: next) { onceTheDriveAnswers { [weak self] in self?.loadFolderWalk(of: url) } }
            return
        } else {
            next = .single(url, siblings: [])
            queue = url.isFileURL && preferences.queueNextEpisodes
        }
        // Undo Sort and the search text belong to the list they were used on; a list that only gained files is still that list.
        if next.items != old.items, !Set(next.items).isSuperset(of: old.items) { listPanel.orderBeforeSort = nil; listPanel.filter = "" }
        next.repeatMode = old.repeatMode
        if old.isShuffled { next.setShuffle(true) }
        playlist = next
        listPanel.selection = listPanel.selection.intersection(Set(next.items))
        if queue { onceTheDriveAnswers { [weak self] in self?.queueFollowingFiles(of: url) } }
        if walksFolder(of: url, in: next) { onceTheDriveAnswers { [weak self] in self?.loadFolderWalk(of: url) } }   // Previous / Next still step through the folder, without listing it (PlayerModel+FolderWalk.swift)
    }

    /// A lone file with "queue the following files" off: Previous and Next step through its folder, also after it is opened again.
    private func walksFolder(of url: URL, in list: Playlist) -> Bool {
        url.isFileURL && !preferences.queueNextEpisodes && !list.isExplicit && list.items == [url]
    }

    /// Lists the folder off the main thread and, if nothing changed meanwhile, queues the neighbors.
    private func queueFollowingFiles(of url: URL) {
        let generation = loadGeneration
        // In line with the other questions to that drive: a share that sleeps or is gone holds up no one else, and costs only the neighbors.
        let answer = DriveQuestions.ask(about: url.path) { PlaylistImport.neighbors(of: url) }
        Task { [weak self] in
            guard let neighbors = await answer.later(within: DriveQuestions.limit) else { return }
            self?.applyQueued(neighbors, for: url, generation: generation)
        }
    }

    func applyQueued(_ neighbors: [URL], for url: URL, generation: Int) {
        guard loadGeneration == generation, self.url == url, playlist.items == [url], !playlist.isExplicit, neighbors.count > 1 else { return }
        var next = Playlist.single(url, siblings: neighbors)
        next.isAutoQueued = true
        next.repeatMode = playlist.repeatMode
        if playlist.isShuffled { next.setShuffle(true) }
        playlist = next
    }

    // MARK: - Editing from the panel

    /// Plays one entry of the list.
    func playPlaylistItem(_ url: URL) {
        guard playlist.items.contains(url) else { return }
        if url == self.url, hasMedia { if !playIsWanted { togglePlayPause() }; return }
        openInPlaylist(url)
    }

    /// Adds dropped or chosen files and folders at `position` (nil = the end). Folders are read off the main thread.
    func addToPlaylist(_ urls: [URL], at position: Int? = nil) {
        let urls = urls.map(\.ownAddress)
        let languages = preferences.encodingLanguageHints
        Task { [weak self] in
            // The files are looked at here too: on a slow share a folder's worth of checks would freeze the window.
            let (contents, media) = await Task.detached(priority: .userInitiated) {
                let contents = PlaylistImport.contents(of: urls, languages: languages)
                var media: [URL] = []
                for group in contents.groups { media += group.fromPlaylistFile ? group.urls : WindowManager.mediaURLs(in: group.urls) }
                return (contents, media)
            }.value
            guard let self else { return }
            PlaylistMetadata.shared.declare(contents.declared)
            insertIntoPlaylist(media, at: position)
            if media.isEmpty, contents.unreadableLists > 0 { flash(symbol: "exclamationmark.triangle", text: "The playlist could not be read") }
            else if media.isEmpty, contents.blocked > 0 { flash(symbol: "exclamationmark.triangle", text: "Nothing in this playlist can be played") }
            else if media.isEmpty, contents.groups.contains(where: \.fromPlaylistFile) { flash(symbol: "exclamationmark.triangle", text: "This playlist is empty") }
            else if let note = contents.leftOut { flash(symbol: "list.bullet", text: "Playlist added: " + note, duration: 3) }
        }
    }

    func insertIntoPlaylist(_ media: [URL], at position: Int? = nil) {
        let media = Playlist.unique(media.map(\.ownAddress))
        guard !media.isEmpty else { return }
        if url == nil, playlist.items.isEmpty || !hasMedia {
            // Nothing is playing: the first dropped file starts, the rest follow. Dropped at a place in a list, they stay at that place.
            if let position, !playlist.items.isEmpty {
                var list = playlist
                list.insert(media, at: position)
                list.isExplicit = true
                list.jump(to: media[0])
                open(media[0], playlist: list)
                listPanel.selection = Set(media)
                return
            }
            let existing = playlist.items.filter { !media.contains($0) }
            var list = Playlist.explicit(media + existing)
            list.repeatMode = playlist.repeatMode
            open(media[0], playlist: list)
            listPanel.selection = Set(media)
            return
        }
        let added = playlist.insert(media, at: position ?? playlist.count)
        if !added.isEmpty { playlist.isExplicit = true }
        listPanel.selection = Set(added)
    }

    /// Delete and "Remove from Playlist" in the panel. When that leaves nothing selected, the row that takes the place of the last one to go is
    /// selected, so the arrows and the next Delete go on from there.
    func removeRowsFromPanel(_ urls: Set<URL>) {
        let shown = panelRows.rows
        var successor: URL?
        let selected = visibleSelection
        if !selected.isDisjoint(with: urls), selected.isSubset(of: urls), let last = shown.lastIndex(where: urls.contains) {
            successor = shown[(last + 1)...].first { !urls.contains($0) } ?? shown[..<last].last { !urls.contains($0) }
        }
        removeFromPlaylist(urls)
        if let successor, playlist.items.contains(successor) { listPanel.selection = [successor] }
    }

    /// Takes entries off the list (never the files). Removing the playing one moves on to the next, or stops at the end.
    func removeFromPlaylist(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        let removingPlaying = url.map(urls.contains) ?? false
        let wasPlaying = playIsWanted
        let removal = playlist.remove(urls)
        forgetSavedPlaylistIfNoLongerAList()
        listPanel.selection.subtract(urls)
        guard removingPlaying else { return }
        if let next = removal.replacement {
            open(next, playlist: playlist, autoplay: wasPlaying)
        } else {
            close()
        }
    }

    func movePlaylistItems(from offsets: IndexSet, to destination: Int) {
        playlist.move(from: offsets, to: destination)
    }

    func playNextInPlaylist(_ urls: Set<URL>) {
        let ordered = playlist.items.filter(urls.contains)
        playlist.playNext(ordered)
    }

    func clearPlaylist() {
        playlist.clear(keepingCurrent: url != nil)
        preferences.savedPlaylistData = nil   // also when the list on screen was only the folder of the open file
        listPanel.selection = []
        listPanel.orderBeforeSort = nil
        listPanel.filter = ""
    }

    /// Cut down to one entry by hand: the list that was kept must not come back at the next launch.
    private func forgetSavedPlaylistIfNoLongerAList() {
        if playlist.isExplicit, playlist.count < 2 { preferences.savedPlaylistData = nil }
    }

    func toggleShuffle() {
        playlist.setShuffle(!playlist.isShuffled)
        applyAlbumShuffle()
        flash(symbol: "shuffle", text: playlist.isShuffled ? "Shuffle On" : "Shuffle Off")
    }

    func cycleRepeat() {
        playlist.repeatMode = playlist.repeatMode.next
        flash(symbol: playlist.repeatMode == .one ? "repeat.1" : "repeat", text: Self.repeatLabel(playlist.repeatMode))
    }

    static func repeatLabel(_ mode: Playlist.RepeatMode) -> String {
        switch mode {
        case .off: "Repeat Off"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }

    // MARK: - Keeping the list between launches

    func playlistDidChange() {
        panelRows.update(items: playlist.items, filter: listPanel.filter)
        // As long as the restored list is as it was, only the place in it changes: the entries that are away stay saved.
        if let kept = savedBeyondShown {
            if kept.shown == playlist.items, let current = playlist.current, let data = PlaylistStore.moved(kept.saved, to: current.path) {
                preferences.savedPlaylistData = data
                return
            }
            savedBeyondShown = nil
        }
        if let data = PlaylistStore.encode(playlist) {
            preferences.savedPlaylistData = data
        } else if playlist.items.isEmpty {
            preferences.savedPlaylistData = nil
        }
    }

    func applyRestored(_ restored: Playlist?) {
        guard let restored, playlist.items.isEmpty, status == .empty else { return }
        // Entries on a drive that is not connected are not in `restored`; a start without it must not take them out of the saved list.
        let saved = preferences.savedPlaylistData
        playlist = restored
        preferences.savedPlaylistData = saved
        savedBeyondShown = saved.map { (restored.items, $0) }
    }

    /// At launch: the list of last time, minus files that are gone. Never over something already opened.
    func restoreSavedPlaylist() {
        guard playlist.items.isEmpty, status == .empty, let data = preferences.savedPlaylistData else { return }
        Task.detached(priority: .utility) { [model = self] in
            let restored = PlaylistStore.decode(data)
            await model.applyRestored(restored)
        }
    }
}

extension PlayerModel {
    /// Too many files for separate windows were opened or dropped: they are one playlist here, and this says why.
    func noteOpenedAsPlaylistInsteadOfWindows(count: Int) {
        flash(symbol: "rectangle.stack", text: "\(count) files opened as one playlist (too many for separate windows)", duration: 4)
    }
}
