import Foundation

/// What the Library knows about a file beyond its name: the picture size and codec, whether it is HDR, and a song's tags. Read once per file
/// from its container header (no decoding), kept in the caches folder, and counted only while the file still has the size and modification
/// time it was read at. Nothing is read until a view or a rule needs it (the list view, a smart folder, a sort by one of these).
struct LibraryFacts: Codable, Equatable, Sendable {
    var width = 0
    var height = 0
    var codec = ""
    var isHDR = false
    var bitRate: Int64 = 0
    var title = ""
    var artist = ""
    var album = ""
    var genre = ""
    var track = 0
    var year = 0
    var hasVideo = false

    /// "1920×1080", or empty for sound.
    var resolutionText: String { hasVideo && height > 0 ? "\(width)×\(height)" : "" }

    /// "4K", "1080p", "720p", "SD": the class a smart folder rule speaks in. Empty for sound.
    var resolutionClass: String {
        guard hasVideo, height > 0 else { return "" }
        let longest = max(width, height)
        if height >= 2000 || longest >= 3800 { return height >= 4000 || longest >= 7600 ? "8K" : "4K" }
        if height >= 1000 || longest >= 1900 { return "1080p" }
        if height >= 700 || longest >= 1260 { return "720p" }
        return "SD"
    }

    /// Facts from a probed file. Tags come from the container's keys in lower case ("artist", "album", "track" as "3" or "3/12", "date" as "2001-05-04").
    static func make(from info: MediaInfo) -> LibraryFacts {
        var facts = LibraryFacts()
        if let video = info.primaryVideo {
            facts.hasVideo = true
            facts.width = video.width
            facts.height = video.height
            facts.codec = video.codecDisplayName
            facts.isHDR = video.isHDR
        } else if let audio = info.audioStreams.first {
            facts.codec = audio.codecDisplayName
        }
        facts.bitRate = info.bitRate
        func tag(_ names: String...) -> String {
            for name in names { if let value = info.tags[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return String(value.prefix(200)) } }
            return ""
        }
        facts.title = tag("title")
        facts.artist = tag("artist", "album_artist", "albumartist")
        facts.album = tag("album")
        facts.genre = tag("genre")
        facts.track = Self.leadingNumber(tag("track", "tracknumber"))
        facts.year = Self.year(tag("date", "year", "originaldate"))
        return facts
    }

    /// "3" and "3/12" are 3; anything else is 0.
    static func leadingNumber(_ text: String) -> Int {
        let digits = text.prefix { $0.isNumber }
        guard let value = Int(digits), value >= 0, value < 100_000 else { return 0 }
        return value
    }

    /// The year of "2001", "2001-05-04" or "May 2001"; 0 when there is none.
    static func year(_ text: String) -> Int {
        let characters = Array(text)
        var best = 0
        var index = 0
        while index + 4 <= characters.count {
            let slice = String(characters[index..<index + 4])
            let before = index > 0 ? characters[index - 1] : " "
            let after = index + 4 < characters.count ? characters[index + 4] : " "
            if slice.allSatisfy(\.isNumber), !before.isNumber, !after.isNumber, let value = Int(slice), (1000...2999).contains(value) { best = value; break }
            index += 1
        }
        return best
    }
}

/// Facts found so far, in one small JSON file in the caches folder.
final class LibraryFactsStore: @unchecked Sendable {
    private struct Entry: Codable { var size: Int64; var modified: Double; var facts: LibraryFacts }

    private let file: URL?
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var pendingSave = false
    /// The most files kept (a library bigger than this keeps the newest reads).
    static let limit = 60_000

    init(directory: URL? = LibraryPaths.cacheDirectory) {
        file = directory?.appendingPathComponent("facts.json")
        if let file, let data = try? Data(contentsOf: file), let loaded = try? JSONDecoder().decode([String: Entry].self, from: data) { entries = loaded }
    }

    func facts(for file: LibraryFile) -> LibraryFacts? {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[file.path], e.size == file.size, e.modified == file.modified.timeIntervalSince1970 else { return nil }
        return e.facts
    }

    /// One pass over the lock for a whole library.
    func snapshot(for files: [LibraryFile]) -> [String: LibraryFacts] {
        lock.lock(); defer { lock.unlock() }
        var result: [String: LibraryFacts] = [:]
        result.reserveCapacity(entries.count)
        for file in files {
            if let e = entries[file.path], e.size == file.size, e.modified == file.modified.timeIntervalSince1970 { result[file.path] = e.facts }
        }
        return result
    }

    func store(_ facts: LibraryFacts, for file: LibraryFile) {
        lock.lock()
        entries[file.path] = Entry(size: file.size, modified: file.modified.timeIntervalSince1970, facts: facts)
        if entries.count > Self.limit + 2000 { trimLocked() }
        let schedule = !pendingSave && self.file != nil
        if schedule { pendingSave = true }
        lock.unlock()
        if schedule { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [self] in save() } }
    }

    private func trimLocked() {
        // Keep the ones read most recently by modification time of the file; a rarely used cache needs nothing cleverer.
        let drop = entries.count - Self.limit
        for key in entries.sorted(by: { $0.value.modified < $1.value.modified }).prefix(drop).map(\.key) { entries.removeValue(forKey: key) }
    }

    func keep(only paths: Set<String>) {
        lock.lock(); entries = entries.filter { paths.contains($0.key) }; lock.unlock()
    }

    func save() {
        guard let file else { return }
        lock.lock()
        let data = try? JSONEncoder().encode(entries)
        pendingSave = false
        lock.unlock()
        guard let data else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}

/// Reads the facts of many files in the background, a few at a time, and tells the caller as they arrive. Bounded: at most `concurrency`
/// files are open at once, whatever the library's size; cancelling the task stops it between files. `maximumInFlight` is what tests and
/// `--library-bench` read to prove the bound.
final class LibraryFactsReader: @unchecked Sendable {
    static let concurrency = 2

    private let lock = NSLock()
    private var inFlight = 0
    private(set) var maximumInFlight = 0
    private(set) var filesRead = 0
    private(set) var filesFailed = 0

    /// The facts of one file, nil when it cannot be opened.
    static func read(_ url: URL) -> LibraryFacts? {
        // Never a disc (DVD-Video or Blu-ray folder or image): it is one Library item, and a second reader would compete with the playing one.
        if url.isFileURL, DiscDetector.detect(url) != nil { return nil }
        return LogStore.quietly {
            guard let demuxer = try? Demuxer(url: url) else { return nil }
            return LibraryFacts.make(from: demuxer.info)
        }
    }

    /// Reads `files` (already filtered to local ones) and calls `deliver` with batches of results. `read` is replaceable for tests.
    func run(files: [LibraryFile], store: LibraryFactsStore, read: @escaping @Sendable (URL) -> LibraryFacts? = { LibraryFactsReader.read($0) },
             reachable: @escaping @Sendable (URL) -> Bool = { _ in true }, deliver: @escaping @Sendable (Int) -> Void) async {
        var iterator = files.makeIterator()
        await withTaskGroup(of: Void.self) { group in
            func addNext() -> Bool {
                guard !Task.isCancelled, let file = iterator.next() else { return false }
                group.addTask(priority: .utility) { [self] in
                    guard !Task.isCancelled else { return }
                    begin()
                    let facts = read(file.url)
                    end(success: facts != nil)
                    // A file that cannot be opened is remembered as "nothing known" so it is not tried again on every pass. One that could
                    // not be reached at all (the disk went away, no permission) is tried again.
                    if facts != nil || reachable(file.url) { store.store(facts ?? LibraryFacts(), for: file) }
                }
                return true
            }
            for _ in 0..<Self.concurrency { _ = addNext() }
            var sinceDelivery = 0
            while await group.next() != nil {
                sinceDelivery += 1
                if sinceDelivery >= 150 { deliver(sinceDelivery); sinceDelivery = 0 }
                _ = addNext()
            }
            if sinceDelivery > 0 { deliver(sinceDelivery) }
        }
    }

    private func begin() {
        lock.lock(); inFlight += 1; maximumInFlight = max(maximumInFlight, inFlight); lock.unlock()
    }

    private func end(success: Bool) {
        lock.lock(); inFlight -= 1; if success { filesRead += 1 } else { filesFailed += 1 }; lock.unlock()
    }
}
