import Foundation

/// The films of the Library on this Mac, for "On This Mac". Only when the Library has folders; they are read away from the main thread and never leave the Mac.
final class PlexLocalFiles: @unchecked Sendable {
    static let shared = PlexLocalFiles()
    static let keeps = 600.0

    private let lock = NSLock()
    private var names: [(key: String, url: URL)] = []
    private var folders: [String] = []
    private var readAt = Date.distantPast
    private var reading: Task<[(key: String, url: URL)], Never>?
    private let directory: URL

    init(directory: URL = LibraryPaths.supportDirectory) { self.directory = directory }

    @Sendable func find(_ words: String) async -> [URL] {
        let key = PlexArrangement.folded(words)
        guard !key.isEmpty else { return [] }
        let all = await list()
        let found = all.lazy.filter { $0.key.contains(key) }
        return Array(found.filter { $0.key.hasPrefix(key) }.prefix(PlexSearchModel.perGroup)) .map(\.url)
            + Array(found.filter { !$0.key.hasPrefix(key) }.prefix(PlexSearchModel.perGroup)).map(\.url)
    }

    private func list() async -> [(key: String, url: URL)] {
        let store = LibraryStore(directory: directory)
        let added = store.load()
        let paths = added.map(\.path)
        let task: Task<[(key: String, url: URL)], Never>? = lock.withLock {
            if paths.isEmpty { names = []; folders = paths; return nil }
            // (First: while the folders are being read, what is in memory is the list before, or none.)
            if let reading, paths == folders { return reading }
            if paths == folders, Date().timeIntervalSince(readAt) < Self.keeps { return nil }
            folders = paths
            let directory = directory
            let made = Task.detached(priority: .utility) { Self.read(added, store: store, directory: directory) }
            reading = made
            return made
        }
        guard let task else { return lock.withLock { names } }
        let found = await task.value
        return lock.withLock {
            if folders == paths { names = found; readAt = Date(); reading = nil }
            return found
        }
    }

    private static func read(_ added: [LibraryFolder], store: LibraryStore, directory: URL) -> [(key: String, url: URL)] {
        let removed = LibraryExclusions(directory: directory).snapshot
        var found: [(key: String, url: URL)] = []
        for var folder in added {
            guard store.access(&folder) else { continue }
            defer { store.release(folder) }
            for file in LibraryScanner.scan(folder) where !removed.contains(file.path) {
                found.append((PlexArrangement.folded((file.name as NSString).deletingPathExtension), URL(fileURLWithPath: file.path)))
            }
        }
        return found.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }
}
