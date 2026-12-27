import Foundation

/// The titles and pictures of a server, put together for the pages, and taken away again.
enum PlexData {
    /// What the house hands the pages: one desk for all windows.
    @MainActor static func desk(server: PlexServerInfo, client: any PlexServing, reports: any PlexReporting, disk: PlexDisk = .shared) -> PlexDesk {
        let stores = Stores()
        let pictures = PlexPictures(client: client, disk: disk) { color, path in stores.ground(color, of: path) }
        return PlexDesk(server: server, queries: PlexQueries(client: client, disk: disk), pictures: pictures, reports: reports) { library in
            let store = PlexTitleStore(library: library, client: client, disk: disk)
            stores.add(store)
            return store
        }
    }

    /// Sign Out: titles, pictures, last pages and certificate files of every server. What was made before writes nothing any more and shows no
    /// new picture: not for Clear.
    /// (Unsent marks lie elsewhere and are the reporter's; Reel's own entries for titles go with `PlexHouse.forget`.)
    static func forgetAll(disk: PlexDisk = .shared) { disk.forgetAll() }

    static func forget(_ server: PlexServerKey, disk: PlexDisk = .shared) { disk.forget(server) }

    /// Clear in Settings: the pictures and lists on this Mac go, the sign-in stays, and open windows go on. Not on the caller's thread.
    @concurrent static func clear(disk: PlexDisk = .shared) async { disk.clear() }

    /// How much Clear would give back.
    @concurrent static func size(disk: PlexDisk = .shared) async -> Int { PlexDisk.Kind.allCases.reduce(0) { $0 + disk.bytes($1) } }

    private final class Stores: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [PlexTitleStore] = []
        func add(_ store: PlexTitleStore) { lock.withLock { all.append(store) } }
        func ground(_ color: UInt32, of picture: String) {
            let stores = lock.withLock { all }
            Task { for store in stores { await store.ground(color, of: picture) } }
        }
    }
}
