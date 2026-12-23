import Foundation

/// The files a window can step through: what was dropped or opened together,
/// or the media siblings of a single file.
///
/// Items are unique by URL. Shuffle keeps its own queue of the files not yet played (in random order) and a
/// history of the ones already played, so Previous retraces the order that actually happened and no file
/// comes up twice in a row.
struct Playlist: Equatable {
    enum RepeatMode: String, CaseIterable, Equatable {
        case off, all, one

        var next: RepeatMode {
            switch self {
            case .off: .all
            case .all: .one
            case .one: .off
            }
        }
    }

    var items: [URL] = [] { didSet { positions.invalidate() } }
    var index: Int = 0
    /// True when the user opened several files at once, so playback moves on by itself.
    var isExplicit = false
    /// True when the files after the opened one were queued from its folder.
    var isAutoQueued = false
    var repeatMode = RepeatMode.off
    private(set) var isShuffled = false
    /// Files not yet played in this shuffle round, in the order they will come up.
    private(set) var shuffleQueue: [URL] = []
    /// Files already played in this shuffle round, oldest first (the current one is not in it).
    private(set) var shuffleHistory: [URL] = []

    /// Where each item sits, built on first use after the list changes, so a shuffled Next step is a dictionary lookup and
    /// not a scan of the whole list (a scan cost 2.5 ms a step at 20,000 tracks).
    private var positions = PositionTable()

    private struct PositionTable: Equatable {
        private var table: [URL: Int]?
        static func == (a: PositionTable, b: PositionTable) -> Bool { true }
        mutating func invalidate() { table = nil }
        mutating func index(of url: URL, in items: [URL]) -> Int? {
            if table == nil {
                var built = [URL: Int](minimumCapacity: items.count)
                for (i, item) in items.enumerated() where built[item] == nil { built[item] = i }
                table = built
            }
            return table?[url]
        }
    }

    private mutating func position(of url: URL) -> Int? { positions.index(of: url, in: items) }

    var current: URL? { items.indices.contains(index) ? items[index] : nil }
    var count: Int { items.count }
    /// Whether the end of a file leads on to something by itself.
    var continuesAutomatically: Bool { isExplicit || isAutoQueued || isShuffled || repeatMode != .off }

    var hasNext: Bool {
        if isShuffled { return !shuffleQueue.isEmpty || (repeatMode == .all && count > 1) }
        return index + 1 < count || (repeatMode == .all && count > 1)
    }

    var hasPrevious: Bool {
        if isShuffled { return !shuffleHistory.isEmpty }
        return index > 0 || (repeatMode == .all && count > 1)
    }

    static func single(_ url: URL, siblings: [URL]) -> Playlist {
        var list = Playlist(items: Self.unique(siblings.isEmpty ? [url] : siblings), isExplicit: false)
        list.index = list.items.firstIndex(of: url) ?? 0
        if !list.items.contains(url) { list.items.insert(url, at: 0); list.index = 0 }
        return list
    }

    /// The addresses may come from the system: they must not ask their drive each time a row or a step looks at one (`ownAddress`).
    static func explicit(_ urls: [URL]) -> Playlist {
        Playlist(items: unique(urls.map(\.ownAddress)), index: 0, isExplicit: true)
    }

    static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return urls.filter { seen.insert($0).inserted }
    }

    // MARK: Stepping

    @discardableResult
    mutating func advance() -> URL? {
        var generator = SystemRandomNumberGenerator()
        return advance(using: &generator)
    }

    @discardableResult
    mutating func advance<G: RandomNumberGenerator>(using generator: inout G) -> URL? {
        guard hasNext, let playing = current else { return nil }
        if isShuffled {
            if shuffleQueue.isEmpty { refillQueue(using: &generator) }
            guard !shuffleQueue.isEmpty else { return nil }
            shuffleHistory.append(playing)
            let next = shuffleQueue.removeFirst()
            index = position(of: next) ?? index
            return current
        }
        index = index + 1 < count ? index + 1 : 0
        return current
    }

    @discardableResult
    mutating func retreat() -> URL? {
        guard hasPrevious else { return nil }
        if isShuffled {
            let previous = shuffleHistory.removeLast()
            // The file stepped back from comes up next again; but after the playing file was removed from the end
            // of a round, "current" is only a stale slot and may be the very file stepped back to.
            shuffleQueue.removeAll { $0 == previous }
            if let playing = current, playing != previous { shuffleQueue.insert(playing, at: 0) }
            index = items.firstIndex(of: previous) ?? index
            return current
        }
        index = index > 0 ? index - 1 : count - 1
        return current
    }

    /// Makes `new` the playing entry in the place of `old` (another title or menu of the same disc). A list that holds `new`
    /// already just moves to it.
    mutating func replace(_ old: URL, with new: URL) {
        guard !items.contains(new), let at = items.firstIndex(of: old) else { jump(to: new); return }
        items[at] = new
        index = at
        shuffleHistory = shuffleHistory.map { $0 == old ? new : $0 }
        shuffleQueue.removeAll { $0 == old }
    }

    mutating func jump(to url: URL) {
        guard url != current else { return }
        if let i = items.firstIndex(of: url) {
            if isShuffled, let playing = current {
                shuffleHistory.append(playing)
                shuffleQueue.removeAll { $0 == url }
            }
            index = i
        } else {
            insert([url], at: min(count, index + 1))
            index = items.firstIndex(of: url) ?? index
        }
    }

    // MARK: Shuffle

    mutating func setShuffle(_ on: Bool) {
        var generator = SystemRandomNumberGenerator()
        setShuffle(on, using: &generator)
    }

    mutating func setShuffle<G: RandomNumberGenerator>(_ on: Bool, using generator: inout G) {
        guard on != isShuffled else { return }
        isShuffled = on
        shuffleHistory = []
        shuffleQueue = []
        if on { refillQueue(using: &generator) }
    }

    /// Starts the next shuffle round now when this one is over (Repeat All, Shuffle on, nothing left in the queue), so the caller can arrange the
    /// round (by album, say) before the first song of it is picked. False when nothing was done.
    @discardableResult
    mutating func beginNextShuffleRound() -> Bool {
        var generator = SystemRandomNumberGenerator()
        guard isShuffled, shuffleQueue.isEmpty, repeatMode == .all, count > 1 else { return false }
        refillQueue(using: &generator)
        return true
    }

    /// A new round: everything but the current file, in random order (so the first pick can never repeat it).
    private mutating func refillQueue<G: RandomNumberGenerator>(using generator: inout G) {
        shuffleQueue = items.filter { $0 != current }.shuffled(using: &generator)
        shuffleHistory = []
    }

    /// The order the rest of this shuffle round plays in (Playback ▸ Shuffle Whole Albums groups it by album).
    mutating func replaceShuffleQueue(_ urls: [URL]) {
        let known = Set(shuffleQueue)
        shuffleQueue = urls.filter { known.contains($0) }
    }

    // MARK: Editing

    /// Adds files at `position` (clamped), skipping ones already listed. Returns what was added.
    @discardableResult
    mutating func insert(_ urls: [URL], at position: Int) -> [URL] {
        var generator = SystemRandomNumberGenerator()
        return insert(urls, at: position, using: &generator)
    }

    @discardableResult
    mutating func insert<G: RandomNumberGenerator>(_ urls: [URL], at position: Int, using generator: inout G) -> [URL] {
        let existing = Set(items)
        let fresh = Self.unique(urls).filter { !existing.contains($0) }
        guard !fresh.isEmpty else { return [] }
        let spot = min(max(0, position), items.count)
        let playing = current
        items.insert(contentsOf: fresh, at: spot)
        if let playing { index = items.firstIndex(of: playing) ?? index }
        if isShuffled {
            for url in fresh { shuffleQueue.insert(url, at: Int.random(in: 0...shuffleQueue.count, using: &generator)) }
        }
        return fresh
    }

    struct Removal: Equatable {
        /// The playing file was among the removed ones.
        var removedCurrent = false
        /// What should play instead: the file that followed it (nil when nothing follows).
        var replacement: URL?
    }

    /// Takes files off the list (never off the disk). When the playing file goes, the file after it takes over.
    @discardableResult
    mutating func remove(_ urls: Set<URL>) -> Removal {
        var generator = SystemRandomNumberGenerator()
        return remove(urls, using: &generator)
    }

    @discardableResult
    mutating func remove<G: RandomNumberGenerator>(_ urls: Set<URL>, using generator: inout G) -> Removal {
        guard !urls.isEmpty, items.contains(where: urls.contains) else { return Removal() }
        let playing = current
        let removedCurrent = playing.map(urls.contains) ?? false
        let removedBefore = items[..<min(index, items.count)].filter(urls.contains).count
        items.removeAll(where: urls.contains)
        shuffleQueue.removeAll(where: urls.contains)
        shuffleHistory.removeAll(where: urls.contains)
        var removal = Removal(removedCurrent: removedCurrent)
        if !removedCurrent {
            if let playing { index = items.firstIndex(of: playing) ?? index }
            return removal
        }
        if isShuffled {
            if shuffleQueue.isEmpty, repeatMode == .all, !items.isEmpty { refillAfterRemoval(using: &generator) }
            if !shuffleQueue.isEmpty {
                let next = shuffleQueue.removeFirst()
                index = items.firstIndex(of: next) ?? 0
                removal.replacement = next
            } else {
                index = min(index - removedBefore, max(0, items.count - 1))
            }
        } else {
            let slot = index - removedBefore
            if slot < items.count {
                index = slot
                removal.replacement = items[slot]
            } else if repeatMode == .all, !items.isEmpty {
                index = 0
                removal.replacement = items[0]
            } else {
                index = max(0, items.count - 1)
            }
        }
        return removal
    }

    private mutating func refillAfterRemoval<G: RandomNumberGenerator>(using generator: inout G) {
        shuffleQueue = items.shuffled(using: &generator)
        shuffleHistory = []
    }

    /// Drag-to-reorder: moves the rows at `offsets` so they end up before the row that is at `destination` now.
    mutating func move(from offsets: IndexSet, to destination: Int) {
        let valid = offsets.filter { items.indices.contains($0) }
        guard !valid.isEmpty else { return }
        let playing = current
        let moving = valid.map { items[$0] }
        var rest = items
        for i in valid.sorted(by: >) { rest.remove(at: i) }
        let before = valid.filter { $0 < destination }.count
        let spot = min(max(0, destination - before), rest.count)
        rest.insert(contentsOf: moving, at: spot)
        items = rest
        if let playing { index = items.firstIndex(of: playing) ?? index }
    }

    /// Places files right after the playing one (shuffle: at the front of what is still to come).
    mutating func playNext(_ urls: [URL]) {
        let playing = current
        let wanted = Self.unique(urls).filter { $0 != playing }
        guard !wanted.isEmpty else { return }
        let wantedSet = Set(wanted)
        let anchor = playing
        items.removeAll(where: wantedSet.contains)
        let spot = anchor.flatMap { items.firstIndex(of: $0) }.map { $0 + 1 } ?? items.count
        items.insert(contentsOf: wanted, at: spot)
        if let anchor { index = items.firstIndex(of: anchor) ?? index }
        if isShuffled {
            shuffleQueue.removeAll(where: wantedSet.contains)
            shuffleHistory.removeAll(where: wantedSet.contains)
            shuffleQueue.insert(contentsOf: wanted, at: 0)
        }
    }

    /// Shuffle plays by its own queue, so "last" has to be said there too; a file already played this round comes up again.
    mutating func queueLastInShuffle(_ urls: [URL]) {
        guard isShuffled else { return }
        let wanted = Set(urls)
        shuffleQueue.removeAll(where: wanted.contains)
        shuffleHistory.removeAll(where: wanted.contains)
        shuffleQueue.append(contentsOf: urls.filter { $0 != current })
    }

    /// Empties the list, except the file that is playing.
    mutating func clear(keepingCurrent keep: Bool) {
        let playing = keep ? current : nil
        items = playing.map { [$0] } ?? []
        index = 0
        shuffleHistory = []
        shuffleQueue = []
    }
}
