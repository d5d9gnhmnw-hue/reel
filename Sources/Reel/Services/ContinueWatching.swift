import AppKit
import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// One unfinished video on the welcome screen.
struct ContinueWatchingItem: Identifiable, Equatable {
    let url: URL
    /// Where playback stopped, and how long the video is, in seconds.
    let position: Double
    let duration: Double

    var id: URL { url }
    /// The file's name without its extension.
    var title: String { ContinueWatching.title(for: url) }
    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
    var remaining: Double { max(0, duration - position) }
    var remainingText: String { ContinueWatching.remainingText(remaining) }
    /// "14:20", "1:02:03".
    var positionText: String { TimeFormatting.clock(position) }
    var accessibilityLabel: String { "\(title), \(remainingText), \(Int((fraction * 100).rounded())) percent watched" }
}

/// Which unfinished videos the welcome screen offers, and how they are described. Pure, so the rules are tested without files.
enum ContinueWatching {
    /// Cards shown at most.
    static let limit = 8
    /// A video counts as unfinished between these shares of its length (below it has barely been started, above it is over).
    static let minimumFraction = 0.02
    static let maximumFraction = 0.95

    static func items(points: [(url: URL, position: Double)], duration: (URL) -> Double?, exists: (URL) -> Bool, hidden: (URL, Double) -> Bool,
                      limit: Int = ContinueWatching.limit) -> [ContinueWatchingItem] {
        var result: [ContinueWatchingItem] = []
        var seen = Set<URL>()
        for point in points {
            guard result.count < limit else { break }
            guard point.url.isFileURL, point.position.isFinite, point.position > 0, seen.insert(point.url).inserted else { continue }
            guard let length = duration(point.url), length.isFinite, length > 0, !isSong(point.url, length: length) else { continue }
            let fraction = point.position / length
            guard fraction >= minimumFraction, fraction <= maximumFraction else { continue }
            guard exists(point.url), !hidden(point.url, point.position) else { continue }
            result.append(ContinueWatchingItem(url: point.url, position: point.position, duration: length))
        }
        return result
    }

    /// A place an older version kept for a song: no card. Nothing is opened here, so it goes by the file's ending and the saved length
    /// (BookSpeed.isSong has the rule for an opened file).
    static func isSong(_ url: URL, length: Double) -> Bool {
        let ending = url.pathExtension.lowercased()
        return MediaTypes.audio.contains(ending) && !["m4b", "aax", "aa"].contains(ending) && length < BookSpeed.longEnoughForAPlace
    }

    static func title(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        return name.isEmpty ? url.lastPathComponent : name
    }

    /// "32 min left", "1 h 5 min left", "2 h left", "Less than a minute left".
    static func remainingText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        let minutes = Int((max(0, seconds) / 60).rounded())
        if seconds < 30 || minutes < 1 { return "Less than a minute left" }
        if minutes < 60 { return "\(minutes) min left" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) h left" : "\(hours) h \(rest) min left"
    }

    /// A picture is made for a place in a file, not for the file's name: the name is a hash of the path and of the resume point (in 10-second steps),
    /// so a moved resume point gets a new picture and nothing on disk says what the video is called.
    static func cacheName(for url: URL, position: Double) -> String {
        let step = Int((max(0, position) / 10).rounded(.down))
        let digest = SHA256.hash(data: Data("\(url.absoluteString)|\(step)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
    }
}

/// File checks that cannot hang the caller: a file on a network volume that went away can keep `stat` waiting for a long time, so the checks
/// run on their own threads and the caller waits only `timeout` seconds in total. A path that did not answer in time counts as absent.
/// The threads for each drive are limited: the calls that hang stay stuck, and with one for every film and every return to Reel they would fill the
/// system's shared queues until nothing runs on them any more.
enum BoundedFileCheck {
    struct Answer: Sendable {
        /// Paths that exist, with the path they resolve to (symbolic links followed): two paths to one file share the second.
        var existing: [URL: String] = [:]
        /// Paths whose check finished (found or not); the others timed out.
        var answered: Set<URL> = []
    }

    /// Calls under way for one share or outside disk, and for the Mac's own disk (a dead link there must not hold up the other files).
    /// Fewer for a share would hide films: one over a VPN needs a tenth of a second and more for each file, and about 70 are asked about when Reel starts.
    private static let threadsPerDrive = 16
    private static let threadsForOwnDisk = 24

    private struct Call {
        var check: UUID
        var group: DispatchGroup
        var work: @Sendable () -> Void
    }

    private struct Line {
        var running = 0
        var waiting: [Call] = []
    }

    /// Seconds before each further look while a file has not answered (a disk that is waking up). After the last one it is left alone.
    static let laterLooks: [Double] = [3, 8, 20]

    private static let linesLock = NSLock()
    nonisolated(unsafe) private static var lines: [String: Line] = [:]

    static func check(_ urls: [URL], timeout: TimeInterval, exists: @escaping @Sendable (URL) -> Bool) -> Answer {
        let lock = NSLock()
        nonisolated(unsafe) var answer = Answer()
        let group = DispatchGroup()
        let id = UUID()
        var drives = Set<String>()
        for url in urls {
            group.enter()
            let drive = DriveQuestions.drive(of: url.path)
            drives.insert(drive)
            start(Call(check: id, group: group) {
                let found = exists(url)
                let resolved = found ? url.resolvingSymlinksInPath().standardizedFileURL.path : nil
                lock.lock()
                answer.answered.insert(url)
                if let resolved { answer.existing[url] = resolved }
                lock.unlock()
            }, on: drive)
        }
        _ = group.wait(timeout: .now() + timeout)
        // Nobody waits for the calls still in line: they are not made.
        linesLock.withLock {
            for drive in drives {
                lines[drive]?.waiting.removeAll { call in
                    guard call.check == id else { return false }
                    call.group.leave()
                    return true
                }
            }
        }
        lock.lock(); defer { lock.unlock() }
        return answer
    }

    private static func start(_ call: Call, on drive: String) {
        let limit = drive == "/" || drive.hasPrefix("/System/Volumes/") ? threadsForOwnDisk : threadsPerDrive
        let starts = linesLock.withLock { () -> Bool in
            var line = lines[drive] ?? Line()
            defer { lines[drive] = line }
            guard line.running < limit else { line.waiting.append(call); return false }
            line.running += 1
            return true
        }
        guard starts else { return }
        DispatchQueue.global(qos: .utility).async {
            var next: Call? = call
            while let current = next {
                current.work()
                current.group.leave()
                next = linesLock.withLock {
                    if lines[drive]?.waiting.isEmpty == false { return lines[drive]?.waiting.removeFirst() }
                    lines[drive]?.running -= 1
                    if lines[drive]?.running == 0 { lines[drive] = nil }
                    return nil
                }
            }
        }
    }
}

/// Gives up waiting for `work` after `seconds` (the work itself cannot be cancelled when it is stuck in the file system; it just ends up unheard).
private final class AnswerOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resume(_ value: T?) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(returning: value)
    }
}

func answerWithin<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T?) async -> T? {
    await withCheckedContinuation { continuation in
        let once = AnswerOnce<T>(continuation)
        Task.detached(priority: .utility) { once.resume(await work()) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { once.resume(nil) }
    }
}

/// The small pictures of the cards: JPEGs in the caches folder, under hashed names, made off the main thread.
struct ContinueWatchingThumbnails: Sendable {
    let directory: URL
    /// Longest side in pixels (a card shows them at about 176 points wide).
    static let dimension = 360
    /// Files kept; the oldest go first.
    static let fileLimit = 80

    /// The app's own caches folder; a throwaway folder in the temp directory (removed when the process exits) while a test or debug flag runs.
    static var defaultDirectory: URL {
        if StateIsolation.isActive {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-continue-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(url)
            return url
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Reel", isDirectory: true).appendingPathComponent("ContinueWatching", isDirectory: true)
    }

    func fileURL(for item: ContinueWatchingItem) -> URL {
        directory.appendingPathComponent(ContinueWatching.cacheName(for: item.url, position: item.position))
    }

    /// Tests only: told about every disk operation of the picture cache ("read", "write", "remove", "prune") on the thread that makes it,
    /// so a test can prove that none of them happens on the main thread.
    nonisolated(unsafe) static var diskObserver: (@Sendable (String) -> Void)?

    /// The saved picture, if there is one.
    func cached(for item: ContinueWatchingItem) -> CGImage? {
        Self.diskObserver?("read")
        guard let source = CGImageSourceCreateWithURL(fileURL(for: item) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The picture from the saved file, or made now from the video at the resume point and saved. Run it off the main thread.
    func image(for item: ContinueWatchingItem) async -> CGImage? {
        if let hit = cached(for: item) { return hit }
        // A file that is only in the cloud would be downloaded whole just to make its picture.
        if CloudFile.isAway(item.url.path) { return nil }
        let url = item.url
        guard let info = try? MediaProbe.probe(url), ThumbnailProvider.isEligible(url: url, info: info) else { return nil }
        let engine = EngineSelector.choose(for: info, mode: .automatic)
        let seconds = min(item.position, max(0, (info.duration > 0 ? info.duration : item.duration) - 1))
        guard let frame = try? await FrameExporter.thumbnail(url: url, info: info, engine: engine, seconds: seconds) else { return nil }
        let image = Self.scaled(frame.image, longestSide: Self.dimension)
        save(image, for: item)
        return image
    }

    private func save(_ image: CGImage, for item: ContinueWatchingItem) {
        Self.diskObserver?("write")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return }
            try (data as Data).write(to: fileURL(for: item), options: .atomic)
            prune()
        } catch {
            // The picture is only a convenience; without a cache it is made again next time.
        }
    }

    /// Removes the picture of a card whose file is gone.
    func remove(for item: ContinueWatchingItem) {
        Self.diskObserver?("remove")
        try? FileManager.default.removeItem(at: fileURL(for: item))
    }

    private func prune() {
        Self.diskObserver?("prune")
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys), files.count > Self.fileLimit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }.sorted { $0.1 < $1.1 }
        for (file, _) in dated.prefix(files.count - Self.fileLimit) { try? FileManager.default.removeItem(at: file) }
    }

    static func scaled(_ image: CGImage, longestSide: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > longestSide else { return image }
        let factor = Double(longestSide) / Double(longest)
        let width = max(1, Int((Double(image.width) * factor).rounded())), height = max(1, Int((Double(image.height) * factor).rounded()))
        guard let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}

/// What the welcome screen shows under "Continue Watching": the cards, their pictures, and what removing or restarting one does.
@MainActor
@Observable
final class ContinueWatchingStore {
    private(set) var items: [ContinueWatchingItem] = []
    /// Pictures by cache name; a card without one shows a placeholder.
    private(set) var pictures: [String: CGImage] = [:]

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let thumbnails: ContinueWatchingThumbnails
    @ObservationIgnored private let fileExists: @Sendable (URL) -> Bool
    /// How long a refresh waits for the file checks (a dead network volume must not hold the welcome screen back).
    @ObservationIgnored private let checkTimeout: TimeInterval
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    /// The wait for the next look at files that have not answered. Apart from `checkTask`, so that waiting for a look does not wait for this.
    @ObservationIgnored private var laterTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// Files that could not be probed for a length: not tried again while this window shows.
    @ObservationIgnored private var probeFailed = Set<URL>()
    /// Length probes started since creation (tests).
    @ObservationIgnored private(set) var probeCount = 0
    @ObservationIgnored private var pictureTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probing = Set<URL>()
    /// Pictures made since creation (tests).
    @ObservationIgnored private(set) var madeCount = 0

    init(preferences: Preferences, thumbnails: ContinueWatchingThumbnails = ContinueWatchingThumbnails(directory: ContinueWatchingThumbnails.defaultDirectory),
         checkTimeout: TimeInterval = 2.0,
         fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) {
        self.preferences = preferences
        self.thumbnails = thumbnails
        self.checkTimeout = checkTimeout
        self.fileExists = fileExists
    }

    /// Whether the section is on at all: it follows "Resume where playback stopped" (without resume points there is nothing to continue) and its own switch.
    var isEnabled: Bool { preferences.resumePlayback && preferences.showContinueWatching }

    func picture(for item: ContinueWatchingItem) -> CGImage? {
        pictures[ContinueWatching.cacheName(for: item.url, position: item.position)]
    }

    /// Reads the resume points again (the welcome screen appeared, or the app came forward) and starts what is missing: lengths of older
    /// points, then pictures. The main thread never touches the files: which of them still exist is found on other threads, and the cards
    /// follow when that is known (a moment later at most `checkTimeout` seconds).
    func refresh() { look(0) }

    /// `round` counts the further looks already made at files that did not answer.
    private func look(_ round: Int) {
        generation += 1
        laterTask?.cancel()
        guard isEnabled else {
            checkTask?.cancel()
            if !items.isEmpty { items = [] }
            return
        }
        let prefs = preferences
        // (Places of songs are left out before the newest are taken: they must not use up the room for films.)
        let points = Array(preferences.resumePoints().filter { point in point.url.isFileURL && !(prefs.savedDuration(for: point.url).map { length in ContinueWatching.isSong(point.url, length: length) } ?? false) }.prefix(60))
        // More candidates than cards: some of them will turn out to be gone.
        let candidates = ContinueWatching.items(points: points, duration: { prefs.savedDuration(for: $0) }, exists: { _ in true },
                                                hidden: { prefs.isHiddenFromContinueWatching($0, position: $1) }, limit: 24)
        let ticket = generation
        let exists = fileExists, timeout = checkTimeout
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            let answer = await Task.detached(priority: .utility) { BoundedFileCheck.check(candidates.map(\.url), timeout: timeout, exists: exists) }.value
            guard let self, !Task.isCancelled, ticket == self.generation else { return }
            self.apply(candidates, answer: answer)
            self.probeMissingDurations(in: points)
            self.loadPictures()
            guard answer.answered.count < candidates.count, round < BoundedFileCheck.laterLooks.count else { return }
            self.laterTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(BoundedFileCheck.laterLooks[round]))
                guard let self, !Task.isCancelled, ticket == self.generation else { return }
                // Read anew: a card removed meanwhile stays removed.
                self.look(round + 1)
            }
        }
    }

    /// Settles when the file checks of the latest `refresh()` are done (tests).
    func refreshAndWait() async {
        refresh()
        await checkTask?.value
    }

    private func apply(_ candidates: [ContinueWatchingItem], answer: BoundedFileCheck.Answer) {
        var seen = Set<String>()
        var list: [ContinueWatchingItem] = []
        for item in candidates {
            guard let resolved = answer.existing[item.url] else {
                if answer.answered.contains(item.url) {   // the file is gone: so is its picture (removed off the main thread, like every other cache operation)
                    let thumbnails = thumbnails
                    Task.detached(priority: .utility) { thumbnails.remove(for: item) }
                }
                continue
            }
            // The same file reached through two paths (a link) is one card.
            guard seen.insert(resolved).inserted else { continue }
            list.append(item)
            if list.count == ContinueWatching.limit { break }
        }
        if list != items { items = list }
    }

    /// Resume points saved before lengths were kept: open the file once, off the main thread, and note its length.
    private func probeMissingDurations(in points: [(url: URL, position: Double)]) {
        let missing = points.prefix(24).filter { preferences.savedDuration(for: $0.url) == nil && !probeFailed.contains($0.url) && !probing.contains($0.url) }.map(\.url)
        guard !missing.isEmpty else { return }
        probing.formUnion(missing)
        let exists = fileExists, timeout = checkTimeout
        probeTask = Task { [weak self] in
            var learned = false
            for url in missing {
                // Not the cloud-only ones either (reading downloads them); they are asked again once they are on the Mac.
                let present = await Task.detached(priority: .utility) { BoundedFileCheck.check([url], timeout: timeout, exists: exists).existing[url] != nil && !CloudFile.isAway(url.path) }.value
                guard present else { self?.probing.remove(url); continue }
                self?.probeCount += 1
                let length = await Task.detached(priority: .utility) { (try? MediaProbe.probe(url))?.duration }.value
                guard let self, !Task.isCancelled else { return }
                if let length, length > 0 { self.preferences.noteDuration(length, for: url); learned = true } else { self.probeFailed.insert(url) }
                self.probing.remove(url)
            }
            // Refresh only when something was learned: a file that cannot be probed must not start the same probe again and again.
            if learned { self?.refresh() }
        }
    }

    private func loadPictures() {
        let wanted = items.filter { picture(for: $0) == nil }
        guard !wanted.isEmpty else { return }
        pictureTask?.cancel()
        let thumbnails = thumbnails
        pictureTask = Task { [weak self] in
            for item in wanted {
                if Task.isCancelled { return }
                // One stuck file (a volume that stopped answering) must not hold the pictures of the cards behind it.
                let image = await answerWithin(12) { await thumbnails.image(for: item) }
                guard let self, !Task.isCancelled else { return }
                if let image {
                    self.pictures[ContinueWatching.cacheName(for: item.url, position: item.position)] = image
                    self.madeCount += 1
                }
            }
        }
    }

    /// "Remove from Continue Watching": the card goes; the resume point stays, so opening the file still resumes.
    func remove(_ item: ContinueWatchingItem) {
        preferences.dismissFromContinueWatching(item.url)
        items.removeAll { $0.id == item.id }
    }

    /// "Start from Beginning": forgets the resume point (and with it the card); the caller opens the file.
    func forgetPosition(of item: ContinueWatchingItem) {
        preferences.savePosition(nil, for: item.url)
        items.removeAll { $0.id == item.id }
    }

    func stop() {
        checkTask?.cancel()
        laterTask?.cancel()
        pictureTask?.cancel()
        probeTask?.cancel()
    }
}
