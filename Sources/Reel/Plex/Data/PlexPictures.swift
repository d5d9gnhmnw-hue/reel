import CoreGraphics
import Foundation
import ImageIO

/// The pictures of one server (design 15.2): from memory, else from disk, else from the server. In view first, then what comes next, and what
/// nobody waits for any more is given up. Unpacked away from the main thread at the size it is shown, in the form the screen takes as it is.
final class PlexPictures: PlexPictureSource, @unchecked Sendable {
    static let memoryLimit = 192 << 20
    /// Under the client's six requests at once, so that pictures never hold up a question.
    static let fetchesAtOnce = 4
    static let decodesAtOnce = 3
    static let mostPixels = 24_000_000
    /// Seconds for one asking (the client asks a second time by itself). A poster that takes longer holds a turn that all others wait for.
    static let patience = 10.0, patienceForWide = 20.0
    /// Seconds in which a picture that never came gets no turn again.
    static let rests = 60.0

    struct Counts: Equatable { var fetched = 0, fromDisk = 0, decoded = 0, decodedOnMain = 0 }

    private final class Job: @unchecked Sendable {
        let urgency: PlexGate.Urgency
        var waiters = 0
        var task: Task<CGImage?, Never>?
        init(_ urgency: PlexUrgency) { self.urgency = PlexGate.Urgency(urgency) }
    }

    /// One caller's wait, given back once.
    private final class Ticket: @unchecked Sendable { var isGiven = false }

    private let client: any PlexServing
    private let disk: PlexDisk
    private let generation: Int
    private let onGround: (@Sendable (UInt32, String) -> Void)?
    private let memory: PlexPictureMemory
    private let fetching = PlexGate(PlexPictures.fetchesAtOnce)
    private let decoding = PlexGate(PlexPictures.decodesAtOnce)
    private let lock = NSLock()
    private var jobs: [PlexPictureKey: Job] = [:]
    /// What came and was no picture, or is not there: not asked for again in this run.
    private var bad: Set<PlexPictureKey> = []
    /// What did not come in time, and until when it is left alone.
    private var resting: [PlexPictureKey: ContinuousClock.Instant] = [:]
    private let patience: (poster: Double, wide: Double)
    private let rests: Double
    private var counted = Counts()
    private var pressure: (any DispatchSourceMemoryPressure)?

    init(client: any PlexServing, disk: PlexDisk = .shared, memoryLimit: Int = PlexPictures.memoryLimit, patience: Double = PlexPictures.patience, rests: Double = PlexPictures.rests,
         onGround: (@Sendable (UInt32, String) -> Void)? = nil) {
        self.client = client
        self.patience = (patience, max(patience, PlexPictures.patienceForWide))
        self.rests = rests
        self.disk = disk
        self.onGround = onGround
        memory = PlexPictureMemory(limit: memoryLimit)
        generation = disk.generation(client.server)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak memory] in memory?.trim(to: 48 << 20) }
        source.activate()
        pressure = source
    }

    deinit { pressure?.cancel() }

    /// The server is back: what did not come in time is not left alone any more.
    func forgetRests() { lock.withLock { resting = [:] } }

    var counts: Counts { lock.withLock { counted } }
    /// Pictures in line for a turn at the server (tests).
    var waitingForServer: Int { fetching.waiting }
    /// Bytes of unpacked pictures held, and the pictures themselves (bench).
    var bytesHeld: Int { memory.bytes }
    func held() -> [CGImage] { memory.all() }
    func forgetMemory() { memory.removeAll() }

    func ready(_ key: PlexPictureKey) -> CGImage? { memory.picture(key) }

    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        if let known = memory.picture(key) { return known }
        let ticket = Ticket()
        let job: Job? = lock.withLock {
            if bad.contains(key) || Task.isCancelled { return nil }
            if let until = resting[key] {
                if until > .now { return nil }
                resting[key] = nil
            }
            let job = jobs[key] ?? Job(urgency)
            if urgency == .inView { job.urgency.value = .inView }
            job.waiters += 1
            if job.task == nil {
                jobs[key] = job
                job.task = Task.detached(priority: urgency == .inView ? .userInitiated : .utility) { [weak self] in await self?.make(key, job) }
            }
            return job
        }
        guard let job, let task = job.task else { return nil }
        return await withTaskCancellationHandler {
            let image = await task.value
            give(ticket, key, job)
            return image
        } onCancel: {
            give(ticket, key, job)
        }
    }

    /// The last one to stop waiting ends the job.
    private func give(_ ticket: Ticket, _ key: PlexPictureKey, _ job: Job) {
        let task: Task<CGImage?, Never>? = lock.withLock {
            guard !ticket.isGiven else { return nil }
            ticket.isGiven = true
            job.waiters -= 1
            guard job.waiters == 0, jobs[key] === job else { return nil }
            jobs[key] = nil
            return job.task
        }
        task?.cancel()
    }

    /// From memory or disk, never from the server: for a wall that flies (design 15.2). Cancel the task to give it up.
    @concurrent
    func kept(_ key: PlexPictureKey) async -> CGImage? {
        if let known = memory.picture(key) { return known }
        let (size, name) = (key.size.pixels, Self.fileName(key))
        guard let data = disk.read(key.server, name, .picture, limit: 16 << 20, seen: true), await decoding.enter(PlexGate.Urgency(.inView)) else { return nil }
        defer { decoding.leave() }
        let image = decode(data, key)
        if image != nil { lock.withLock { counted.fromDisk += 1 } } else if Self.decode(data, box: size) == nil { disk.remove(key.server, name, .picture) }
        return image
    }

    static func fileName(_ key: PlexPictureKey) -> String {
        let size = key.size.pixels
        return PlexDisk.name([key.server.raw, key.path, "\(size.width)x\(size.height)"])
    }

    /// The caller cancels its task, which is what counts (two windows may wait for one picture). Nothing that somebody waits for is ended here.
    func leave(_ key: PlexPictureKey) {
        let task: Task<CGImage?, Never>? = lock.withLock {
            guard let job = jobs[key], job.waiters == 0 else { return nil }
            jobs[key] = nil
            return job.task
        }
        task?.cancel()
    }

    private func make(_ key: PlexPictureKey, _ job: Job) async -> CGImage? {
        let (size, name) = (key.size.pixels, Self.fileName(key))
        if let data = disk.read(key.server, name, .picture, limit: 16 << 20, seen: true) {
            guard await decoding.enter(job.urgency) else { return nil }
            let image = decode(data, key)
            decoding.leave()
            if let image { lock.withLock { counted.fromDisk += 1 }; return image }
            disk.remove(key.server, name, .picture)   // damaged: asked for again
        }
        guard PlexClean.path(key.path) != nil else { return nil }
        guard await fetching.enter(job.urgency) else { return nil }
        let data: Data, began = ContinuousClock.now, seconds = size.width > 1_000 ? patience.wide : patience.poster
        do {
            lock.withLock { counted.fetched += 1 }
            // (A preview picture of a film's file is small as it is, and is no picture the server makes another size of.)
            let isPreview = key.path.hasPrefix("/library/parts/")
            data = try await client.data(path: isPreview ? key.path : "/photo/:/transcode",
                                         query: isPreview ? [] : [("url", key.path), ("width", "\(size.width)"), ("height", "\(size.height)"), ("minSize", "1"), ("format", "jpg")],
                                         maxBytes: size.width > 1_000 ? 8 << 20 : 4 << 20, seconds: seconds)
            fetching.leave()
        } catch {
            fetching.leave()
            // Gone, too large or no answer to read: asking again changes nothing. A server that sleeps is asked later; a picture that let its
            // whole time pass gives the others a rest from it.
            switch error {
            case .gone, .tooLarge, .notUnderstood: lock.withLock { _ = bad.insert(key) }
            case .unreachable where ContinuousClock.now - began >= .seconds(seconds): lock.withLock { resting[key] = .now + .seconds(rests) }
            default: break
            }
            return nil
        }
        guard await decoding.enter(job.urgency) else {
            // (It has come: kept for the next time without unpacking it.)
            if Self.pixels(data) != nil { disk.write(data, key.server, name, .picture, generation: generation) }
            return nil
        }
        let image = decode(data, key)
        decoding.leave()
        guard let image else { lock.withLock { _ = bad.insert(key) }; return nil }
        disk.write(data, key.server, name, .picture, generation: generation)
        return image
    }

    private func decode(_ data: Data, _ key: PlexPictureKey) -> CGImage? {
        let onMain = Thread.isMainThread
        guard disk.generation(client.server) == generation, let made = Self.decode(data, box: key.size.pixels) else { return nil }
        lock.withLock {
            counted.decoded += 1
            if onMain { counted.decodedOnMain += 1 }
        }
        if case .wide = key.size { memory.keepWide(made.image, for: key) } else { memory.keep(made.image, for: key) }
        onGround?(made.ground, key.path)
        return made.image
    }

    /// The size a picture says it has; nil for what is no picture or claims too much. Nothing is unpacked.
    static func pixels(_ data: Data) -> (source: CGImageSource, width: Int, height: Int)? {
        let lazy = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, lazy), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, lazy) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= 16_384, height <= 16_384, width * height <= mostPixels else { return nil }
        return (source, width, height)
    }

    /// Filled into `box` (never enlarged), unpacked, and drawn into the layout the screen uses. With its average color.
    static func decode(_ data: Data, box: (width: Int, height: Int)) -> (image: CGImage, ground: UInt32)? {
        guard let found = pixels(data) else { return nil }
        let scale = min(1, max(Double(box.width) / Double(found.width), Double(box.height) / Double(found.height)))
        let longest = min(Int((Double(max(found.width, found.height)) * scale).rounded(.up)), 2 * max(box.width, box.height))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(1, longest), kCGImageSourceShouldCacheImmediately: true]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(found.source, 0, options as CFDictionary) else { return nil }
        let own = thumbnail.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
        let layout = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let space = own ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: thumbnail.width, height: thumbnail.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: layout) else { return nil }
        context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: thumbnail.width, height: thumbnail.height))
        guard let image = context.makeImage() else { return nil }
        return (image, average(of: image))
    }

    /// 0x00RRGGBB; never 0, which says "not known".
    static func average(of image: CGImage) -> UInt32 {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        let layout = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &pixels, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: space, bitmapInfo: layout) else { return 0x010101 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        var sum = (0, 0, 0)
        for at in stride(from: 0, to: pixels.count, by: 4) { sum = (sum.0 + Int(pixels[at]), sum.1 + Int(pixels[at + 1]), sum.2 + Int(pixels[at + 2])) }
        return max(0x010101, UInt32(sum.0 / 64) << 16 | UInt32(sum.1 / 64) << 8 | UInt32(sum.2 / 64))
    }
}

/// Unpacked pictures, never more bytes than the limit (the two wide ones beside them); the least recently looked at go first.
final class PlexPictureMemory: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var kept: [PlexPictureKey: (image: CGImage, cost: Int, used: Int)] = [:]
    private var wide: [(key: PlexPictureKey, image: CGImage)] = []
    private var total = 0
    private var clock = 0

    init(limit: Int) { self.limit = limit }

    var bytes: Int { lock.withLock { total } }
    func all() -> [CGImage] { lock.withLock { kept.values.map(\.image) + wide.map(\.image) } }

    func picture(_ key: PlexPictureKey) -> CGImage? {
        lock.withLock {
            guard var found = kept[key] else { return wide.first { $0.key == key }?.image }
            clock += 1
            found.used = clock
            kept[key] = found
            return found.image
        }
    }

    func keep(_ image: CGImage, for key: PlexPictureKey) {
        lock.withLock {
            let cost = image.bytesPerRow * image.height
            clock += 1
            total += cost - (kept[key]?.cost ?? 0)
            kept[key] = (image, cost, clock)
            if total > limit { drop(to: limit / 20 * 19) }
        }
    }

    /// The one shown and the next.
    func keepWide(_ image: CGImage, for key: PlexPictureKey) {
        lock.withLock {
            wide.removeAll { $0.key == key }
            wide.append((key, image))
            if wide.count > 2 { wide.removeFirst() }
        }
    }

    func trim(to bytes: Int) { lock.withLock { drop(to: bytes) } }

    func removeAll() {
        lock.withLock {
            kept = [:]
            wide = []
            total = 0
        }
    }

    private func drop(to most: Int) {
        for (key, entry) in kept.sorted(by: { $0.value.used < $1.value.used }) {
            if total <= most { break }
            total -= entry.cost
            kept[key] = nil
        }
    }
}

/// Pictures that are on this Mac already.
protocol PlexKeptPictures: Sendable {
    @concurrent func kept(_ key: PlexPictureKey) async -> CGImage?
}

extension PlexPictures: PlexKeptPictures {}
