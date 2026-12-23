import Foundation

/// Which file the Chromecast gets after the one it just finished. It reads the window's playlist when the file ends (not a copy made when casting
/// began), so an item added, removed or moved in between is honored. Each file is cast once per run unless the playlist repeats.
struct CastQueue: Equatable {
    /// Files already sent in this run (the first is the one cast from the window).
    private(set) var sent: [URL] = []
    /// Where the current file stood in the playlist when it was sent, for the case that it is removed while it plays.
    private var lastIndex = 0

    init(first: URL?, playlist: Playlist) {
        if let first { sent = [first] }
        lastIndex = first.flatMap { playlist.items.firstIndex(of: $0) } ?? playlist.index
    }

    var current: URL? { sent.last }

    /// The next file to send, or nil when the list is over (or has nothing playable left). `exists` is replaced in tests.
    mutating func next(in playlist: Playlist, exists: (URL) -> Bool = { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }) -> URL? {
        guard let playing = current else { return nil }
        let items = playlist.items
        guard !items.isEmpty else { return nil }
        let repeats = playlist.repeatMode == .all
        if playlist.repeatMode == .one { return exists(playing) ? playing : nil }
        var candidates: [URL] = []
        if playlist.isShuffled {
            candidates = playlist.shuffleQueue
        } else if let i = items.firstIndex(of: playing) {
            candidates = Array(items[(i + 1)...])
            if repeats { candidates += items[..<i] }
        } else {
            // The playing file was taken out of the list: what slid into its place comes next.
            let slot = min(lastIndex, items.count)
            candidates = Array(items[slot...])
            if repeats { candidates += items[..<slot] }
        }
        for url in candidates where exists(url) {
            if !repeats, sent.contains(url) { continue }
            sent.append(url)
            lastIndex = items.firstIndex(of: url) ?? lastIndex
            if sent.count > 200 { sent.removeFirst(sent.count - 200) }
            return url
        }
        return nil
    }
}
