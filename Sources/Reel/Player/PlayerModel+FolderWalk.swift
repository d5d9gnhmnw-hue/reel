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
    }

    /// The file `offset` places from the opened one in the folder, only while the playlist is just that file.
    func folderNeighbor(offset: Int) -> URL? {
        guard let url, playlist.items == [url], !playlist.isExplicit, !folderWalk.isEmpty,
              let at = folderWalk.firstIndex(where: { $0.lastPathComponent == url.lastPathComponent }) else { return nil }
        let target = at + offset
        return folderWalk.indices.contains(target) ? folderWalk[target] : nil
    }
}
