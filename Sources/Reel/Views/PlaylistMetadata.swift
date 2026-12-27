import CoreGraphics
import Foundation
import Observation

/// Duration, audio-only flag and a small thumbnail for the playlist rows. Rows ask when they scroll into view; two
/// files are read at a time, off the main thread, and only on local volumes (never a network share or a stream).
@MainActor
@Observable
final class PlaylistMetadata {
    static let shared = PlaylistMetadata()
    /// Posted when the names a playlist search looks at changed; each window's panel rows search again.
    static let titlesChanged = Notification.Name("ReelPlaylistTitlesChanged")

    struct Entry: Equatable {
        var duration: Double?
        var isAudioOnly = false
        var hasPicture = false
    }

    static let maxEntries = 800
    static let maxThumbnails = 150
    static let simultaneousLoads = 2

    /// What a playlist file said about its entries: a title to show instead of the file name, a duration to show before the file is read,
    /// and whether the file was missing when the list was opened.
    struct Declared: Equatable {
        var title: String?
        var duration: Double?
        var isMissing = false
    }
    @ObservationIgnored private(set) var declared: [URL: Declared] = [:]

    /// What one row shows, in its own observable object: when a picture or a duration arrives for one file, only that file's row draws again.
    /// (Before, every row read one shared counter, so each arriving thumbnail redrew every row and the panel itself.)
    @MainActor @Observable
    final class Facts {
        fileprivate(set) var duration: Double?
        fileprivate(set) var isAudioOnly = false
        /// Counts the pictures that arrived for this file; the row reads it before it asks the picture cache.
        fileprivate(set) var thumbnailVersion = 0
        /// The name shown for the file, worked out once (looking up a disc title costs file-system calls).
        fileprivate(set) var title = ""
        fileprivate(set) var isMissing = false
    }

    @ObservationIgnored private var boxes: [URL: Facts] = [:]
    /// Bumped when the boxes were all dropped (a very long session): rows that read it ask again.
    private(set) var epoch = 0
    static let maxBoxes = 30_000
    /// Bumped when a duration changed or arrived (not for pictures): the playlist footer's total time follows it.
    private(set) var durationsVersion = 0

    /// The observable facts of one file for its row. Not tracked itself: reading it in a body only depends on the object's own properties.
    func facts(for url: URL) -> Facts {
        if let box = boxes[url] { return box }
        if boxes.count >= Self.maxBoxes { boxes.removeAll(); epoch += 1 }
        let box = Facts()
        fill(box, for: url)
        boxes[url] = box
        return box
    }

    private func fill(_ box: Facts, for url: URL) {
        let known = entries[url] ?? declared[url]?.duration.map { Entry(duration: $0) }
        if box.duration != known?.duration { box.duration = known?.duration }
        if box.isAudioOnly != (known?.isAudioOnly ?? false) { box.isAudioOnly = known?.isAudioOnly ?? false }
        let title = declared[url]?.title ?? PlaylistRow.title(for: url)
        if box.title != title { box.title = title }
        let missing = declared[url]?.isMissing == true
        if box.isMissing != missing { box.isMissing = missing }
    }

    private func refreshBox(_ url: URL) { if let box = boxes[url] { fill(box, for: url) } }

    /// A disc's track names arrived after rows were drawn: take the new names.
    func refreshTitles() {
        titlesRevision += 1
        for (url, box) in boxes { fill(box, for: url) }
        NotificationCenter.default.post(name: Self.titlesChanged, object: self)
    }

    func declare(_ values: [URL: Declared]) {
        guard !values.isEmpty else { return }
        for (url, value) in values { declared[url] = value }
        if declared.count > 20_000 { declared = values }
        for url in values.keys { refreshBox(url) }
        revision += 1
        titlesRevision += 1
        durationsVersion += 1
        NotificationCenter.default.post(name: Self.titlesChanged, object: self)
    }

    /// Somebody signed out of a source: nothing of its titles stays.
    func forget(scheme: String) {
        func isTheirs(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }
        guard declared.keys.contains(where: isTheirs) || entries.keys.contains(where: isTheirs) || boxes.keys.contains(where: isTheirs) else { return }
        declared = declared.filter { !isTheirs($0.key) }
        entries = entries.filter { !isTheirs($0.key) }
        // (A row that is still drawn keeps its box, with the name a title has that nobody knows.)
        for (url, box) in boxes where isTheirs(url) { fill(box, for: url) }
        boxes = boxes.filter { !isTheirs($0.key) }
        epoch += 1
        revision += 1
        titlesRevision += 1
        durationsVersion += 1
        NotificationCenter.default.post(name: Self.titlesChanged, object: self)
    }

    /// Entries found missing while stepping: they stay in the list, dimmed.
    func markMissing(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls { var value = declared[url] ?? Declared(); value.isMissing = true; declared[url] = value; refreshBox(url) }
        revision += 1
    }

    /// The file is there after all (a drive that came back, a download that finished): it plays and shows normally again.
    func clearMissing(_ url: URL) {
        guard declared[url]?.isMissing == true else { return }
        declared[url]?.isMissing = false
        refreshBox(url)
        revision += 1
    }

    func title(for url: URL) -> String? { declared[url]?.title }
    func isMissing(_ url: URL) -> Bool { declared[url]?.isMissing == true }

    /// Bumped whenever anything about an entry changes (kept for callers outside the views; the rows use `facts(for:)`).
    @ObservationIgnored private(set) var revision = 0
    /// Bumped when the titles a search looks at may have changed (a playlist file declared them).
    @ObservationIgnored private(set) var titlesRevision = 0
    @ObservationIgnored private var entries: [URL: Entry] = [:]
    @ObservationIgnored private let thumbnails = NSCache<NSURL, CGImage>()
    @ObservationIgnored private var queued: [URL] = []
    @ObservationIgnored private var queuedSet = Set<URL>()
    @ObservationIgnored private var requested = Set<URL>()
    @ObservationIgnored private var running = 0

    init() { thumbnails.countLimit = Self.maxThumbnails }

    func entry(for url: URL) -> Entry? {
        entries[url] ?? declared[url]?.duration.map { Entry(duration: $0) }
    }

    /// The known lengths, copied (cheaply: dictionaries share their storage until one changes) for a sum worked out in the background.
    func durationSnapshot() -> (entries: [URL: Entry], declared: [URL: Declared]) { (entries, declared) }

    func thumbnail(for url: URL) -> CGImage? {
        thumbnails.object(forKey: url as NSURL)
    }

    /// Records what the player already knows about the playing file.
    func note(url: URL, duration: Double, isAudioOnly: Bool) {
        guard duration > 0 else { return }
        var entry = entries[url] ?? Entry()
        guard entry.duration != duration || entry.isAudioOnly != isAudioOnly else { return }
        entry.duration = duration
        entry.isAudioOnly = isAudioOnly
        entries[url] = entry
        refreshBox(url)
        revision += 1
        durationsVersion += 1
    }

    func request(_ url: URL) {
        guard url.isFileURL, entries[url] == nil, !requested.contains(url), declared[url]?.isMissing != true else { return }
        requested.insert(url)
        queued.append(url)
        queuedSet.insert(url)
        pump()
    }

    /// The row scrolled away before its file was read: it is taken out of the queue (a fling over 20,000 rows must not read all of them).
    func cancel(_ url: URL) {
        guard queuedSet.remove(url) != nil, let i = queued.lastIndex(of: url) else { return }
        queued.remove(at: i)
        requested.remove(url)
    }

    private func pump() {
        while running < Self.simultaneousLoads, let url = queued.popLast() {
            queuedSet.remove(url)
            running += 1
            Task { [weak self] in
                let result = await Self.read(url)
                self?.finish(url, result)
            }
        }
    }

    private func finish(_ url: URL, _ result: (entry: Entry, picture: CGImage?)) {
        running -= 1
        if entries.count >= Self.maxEntries { entries.removeAll(); requested.removeAll() }
        // A duration the player already reported stays.
        var entry = result.entry
        if let known = entries[url]?.duration, entry.duration == nil { entry.duration = known }
        let durationChanged = entries[url]?.duration != entry.duration
        entries[url] = entry
        if let picture = result.picture { thumbnails.setObject(picture, forKey: url as NSURL) }
        refreshBox(url)
        if result.picture != nil, let box = boxes[url] { box.thumbnailVersion += 1 }
        revision += 1
        if durationChanged { durationsVersion += 1 }
        pump()
    }

    private static func read(_ url: URL) async -> (entry: Entry, picture: CGImage?) {
        let info: MediaInfo? = await Task.detached(priority: .utility) {
            guard PlaylistImport.isOnLocalVolume(url), !CloudFile.isAway(url.path) else { return nil }
            return try? Demuxer(url: url).info
        }.value
        guard let info else { return (Entry(), nil) }
        var entry = Entry(duration: info.duration > 0 ? info.duration : nil, isAudioOnly: info.isAudioOnly)
        guard info.primaryVideo != nil, !info.isAudioOnly, let duration = entry.duration else { return (entry, nil) }
        let picture = await frame(of: url, info: info, duration: duration)
        entry.hasPicture = picture != nil
        return (entry, picture)
    }

    /// One frame about a tenth of the way in, made by the same code as the timeline previews.
    private static func frame(of url: URL, info: MediaInfo, duration: Double) async -> CGImage? {
        let native = ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased())
        guard let provider = ThumbnailProvider(url: url, info: info, engine: native ? .native : .extended, duration: duration) else { return nil }
        let gate = Gate()
        let image: CGImage? = await withCheckedContinuation { continuation in
            gate.continuation = continuation
            provider.request(at: min(max(1, duration * 0.1), 120)) { gate.finish($0) }
            Task {
                try? await Task.sleep(for: .seconds(8))
                gate.finish(nil)
            }
        }
        provider.shutdown()
        return image
    }

    /// Resumes its continuation once, whichever of the picture and the timeout comes first.
    @MainActor private final class Gate {
        var continuation: CheckedContinuation<CGImage?, Never>?
        func finish(_ image: CGImage?) {
            continuation?.resume(returning: image)
            continuation = nil
        }
    }
}
