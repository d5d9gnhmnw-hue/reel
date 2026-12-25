import Foundation

/// With "queue the following files from the same folder" off, the playlist holds only the opened file, but Previous and
/// Next keep stepping through the folder as they did before the playlist existed. The folder is read off the main thread
/// and kept here, never shown in the panel.
extension PlayerModel {
    /// Whether Next / Previous have somewhere to go.
    var canOpenNext: Bool { playlist.hasNext || folderNeighbor(offset: 1) != nil }
    var canOpenPrevious: Bool { playlist.hasPrevious || folderNeighbor(offset: -1) != nil }

    func loadFolderWalk(of url: URL) {
        let generation = loadGeneration
        let answer = DriveQuestions.ask(about: url.path) { PlaylistImport.neighbors(of: url, before: 10_000, after: 10_000) }
        Task { [weak self] in
            guard let files = await answer.later(within: DriveQuestions.limit) else { return }
            self?.applyFolderWalk(files, for: url, generation: generation)
        }
    }

    func applyFolderWalk(_ files: [URL], for url: URL, generation: Int) {
        guard loadGeneration == generation, self.url == url, files.count > 1 else { return }
        folderWalk = files
        placeInFolderWalk(of: url)
    }

    /// Looks the opened file up once: the buttons ask at every tick of the clock, and a folder can hold thousands.
    func placeInFolderWalk(of url: URL) {
        guard !folderWalk.isEmpty else { return }
        folderWalkPlace = (url, searchFolderWalk(for: url))
    }

    private func searchFolderWalk(for url: URL) -> Int? {
        Self.folderSearches += 1
        return folderWalk.firstIndex { $0.lastPathComponent == url.lastPathComponent }
    }

    /// Tests: how often the folder was searched for the opened file.
    nonisolated(unsafe) static var folderSearches = 0

    /// The file `offset` places from the opened one in the folder, only while the playlist is just that file.
    func folderNeighbor(offset: Int) -> URL? {
        guard let url, playlist.items == [url], !playlist.isExplicit, !folderWalk.isEmpty else { return nil }
        let place = folderWalkPlace.flatMap { $0.url == url ? $0 : nil }
        guard let at = place == nil ? searchFolderWalk(for: url) : place?.at else { return nil }
        let target = at + offset
        return folderWalk.indices.contains(target) ? folderWalk[target] : nil
    }
}
