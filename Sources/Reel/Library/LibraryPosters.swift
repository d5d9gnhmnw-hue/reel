import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The small pictures of the Library: one frame from about a tenth into each video (the cover picture of a sound file), made with the
/// same thumbnail code as the timeline's hover previews, two at a time, only for files in sight, and kept as JPEGs in the app's caches
/// folder under a hashed name (the name says nothing about the video). The folder is bounded: the oldest pictures go first.
final class LibraryPosters: @unchecked Sendable {
    /// Longest side in pixels (a cell shows them 168 points wide).
    static let dimension = 360
    /// Most pixels a film's picture may have to get a poster: twice 8K, as in the Finder previews.
    static let maximumPixels = 7680 * 4320 * 2
    static let fileLimit = 6000
    static let byteLimit = 400 * 1_048_576
    static let concurrency = 2

    struct Result: @unchecked Sendable {
        var image: CGImage?
        var duration: Double?
    }

    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }

    let directory: URL
    private let memory = NSCache<NSString, Box>()
    private let lock = NSLock()
    private var failed = Set<String>()
    private var writes = 0
    /// One gate for the Mac's own disk and one for each other drive: a share that does not answer holds up its own pictures only.
    private var gates: [String: Gate] = [:]
    /// Tests: every pass of the generator ("made", "disk", "memory").
    nonisolated(unsafe) static var observer: (@Sendable (String) -> Void)?

    init(directory: URL = LibraryPaths.cacheDirectory.appendingPathComponent("Posters", isDirectory: true)) {
        self.directory = directory
        memory.totalCostLimit = 48 * 1_048_576
    }

    /// A hash of the path, size and modification time: a replaced file gets a new picture, and the name on disk says nothing about the video.
    static func cacheName(path: String, size: Int64, modified: Date) -> String {
        let digest = SHA256.hash(data: Data("\(path)|\(size)|\(Int(modified.timeIntervalSince1970))".utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
    }

    private func name(_ file: LibraryFile) -> String { Self.cacheName(path: file.path, size: file.size, modified: file.modified) }
    func fileURL(for file: LibraryFile) -> URL { directory.appendingPathComponent(name(file)) }

    /// A picture already in memory (cheap; fine on the main thread).
    func remembered(_ file: LibraryFile) -> CGImage? { memory.object(forKey: name(file) as NSString)?.image }

    /// The picture for a file: memory, then the saved JPEG, then made now (probing the file and decoding one frame). Run it from a task: it
    /// waits for its turn and gives up early when the task is cancelled (the row scrolled away).
    func poster(for file: LibraryFile) async -> Result {
        let key = name(file)
        if let hit = memory.object(forKey: key as NSString) { Self.observer?("memory"); return Result(image: hit.image, duration: nil) }
        // Reel's own cache asks no drive of the person's and waits for no turn.
        if let image = readSaved(file, key: key) { return Result(image: image, duration: nil) }
        if isFailed(key) { return Result() }
        let gate = gate(for: file.path)
        await gate.enter()
        defer { Task { await gate.leave() } }
        if Task.isCancelled { return Result() }
        if let hit = memory.object(forKey: key as NSString) { return Result(image: hit.image, duration: nil) }
        if isFailed(key) || CloudFile.isAway(file.path) { return Result() }
        let made = await make(file)
        if let image = made.image {
            remember(image, key: key)
            save(image, to: fileURL(for: file))
            Self.observer?("made")
        } else if !Task.isCancelled, FileManager.default.isReadableFile(atPath: file.path) {
            // Only a file that is there: one on a disk that is away is asked again when it is back.
            markFailed(key)
        }
        return made
    }

    /// What is kept from before, without looking at the video itself.
    func saved(for file: LibraryFile) async -> CGImage? {
        remembered(file) ?? readSaved(file, key: name(file))
    }

    private func readSaved(_ file: LibraryFile, key: String) -> CGImage? {
        guard let image = Self.read(fileURL(for: file)) else { return nil }
        Self.observer?("disk")
        remember(image, key: key)
        return image
    }

    /// Only the system's mount list is read to tell the drives apart; no drive is asked.
    private func gate(for path: String) -> Gate {
        let drive = DriveQuestions.drive(of: path)
        let name = DriveQuestions.isOwnDisk(drive) ? "" : drive
        return lock.withLock {
            if let gate = gates[name] { return gate }
            let gate = Gate(limit: Self.concurrency)
            gates[name] = gate
            return gate
        }
    }

    private func isFailed(_ key: String) -> Bool { lock.withLock { failed.contains(key) } }
    private func markFailed(_ key: String) { lock.withLock { _ = failed.insert(key) } }

    private func remember(_ image: CGImage, key: String) {
        memory.setObject(Box(image), forKey: key as NSString, cost: image.width * image.height * 4)
    }

    private func make(_ file: LibraryFile) async -> Result {
        let url = file.url
        guard !file.isDisc, let info = try? MediaProbe.probe(url) else { return Result() }
        let duration = info.duration > 0 ? info.duration : nil
        if Task.isCancelled { return Result(image: nil, duration: duration) }
        // The Library shows files nobody has opened: one with a gigantic picture must not cost gigabytes of memory for a small poster.
        if let video = info.primaryVideo, video.width * video.height > Self.maximumPixels { return Result(image: nil, duration: duration) }
        if ThumbnailProvider.isEligible(url: url, info: info) {
            let engine = EngineSelector.choose(for: info, mode: .automatic)
            let length = info.duration
            let seconds = length > 2 ? min(length * 0.1, length - 1) : 0
            guard let frame = try? await FrameExporter.thumbnail(url: url, info: info, engine: engine, seconds: seconds) else { return Result(image: nil, duration: duration) }
            return Result(image: ContinueWatchingThumbnails.scaled(frame.image, longestSide: Self.dimension), duration: duration)
        }
        // Sound only: the cover picture, when the file has one.
        if info.isAudioOnly, let art = MediaDetails.load(url)?.coverArt, let rep = NSBitmapImageRep(data: art), let cg = rep.cgImage {
            return Result(image: ContinueWatchingThumbnails.scaled(cg, longestSide: Self.dimension), duration: duration)
        }
        return Result(image: nil, duration: duration)
    }

    private static func read(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func save(_ image: CGImage, to url: URL) {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? (data as Data).write(to: url, options: .atomic)
        lock.lock(); writes += 1; let prune = writes % 100 == 1; lock.unlock()
        if prune { self.prune() }
    }

    /// Keeps the folder inside its limits: the oldest pictures are removed first.
    func prune(fileLimit: Int = LibraryPosters.fileLimit, byteLimit: Int = LibraryPosters.byteLimit) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.map { url -> (url: URL, date: Date, size: Int) in
            let v = try? url.resourceValues(forKeys: Set(keys))
            return (url, v?.contentModificationDate ?? .distantPast, v?.fileSize ?? 0)
        }.sorted { $0.date < $1.date }
        var total = entries.reduce(0) { $0 + $1.size }
        while !entries.isEmpty, entries.count > fileLimit || total > byteLimit {
            let oldest = entries.removeFirst()
            total -= oldest.size
            try? FileManager.default.removeItem(at: oldest.url)
        }
    }

    var savedCount: Int { (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?.count ?? 0 }

    /// At most `limit` pictures are made at once for one drive.
    actor Gate {
        private let limit: Int
        private var running = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(limit: Int) { self.limit = limit }
        func enter() async {
            if running < limit { running += 1; return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func leave() {
            if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
        }
    }
}
