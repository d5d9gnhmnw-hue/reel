import CoreGraphics
import Foundation

/// Hover previews for the timeline. One provider per open file: it makes small frames on a background
/// queue (AVAssetImageGenerator for the native engine, a private FFmpeg demuxer and decoder for the
/// extended one), drops requests the pointer has already left, and keeps a byte-bounded cache.
/// Local video files only: audio-only files and streams get no provider.
@MainActor
final class ThumbnailProvider {
    /// Longest side of a preview in pixels (shown at half that in points).
    nonisolated static let previewDimension = 320
    /// Upper bound on cached picture bytes.
    nonisolated static let cacheLimitBytes = 12 * 1_048_576
    /// How long the pointer must rest before a frame is decoded.
    nonisolated static let settleDelay: Duration = .milliseconds(70)

    private enum Backend {
        case native(NativeFrameGenerator)
        case ffmpeg(FFmpegFrameGenerator)
    }

    private var backend: Backend
    private let url: URL
    private let duration: Double
    private let cache = NSCache<NSNumber, CGImage>()
    private var task: Task<Void, Never>?
    private var latestKey = Int.min
    private let queue = DispatchQueue(label: "reel.thumbnails", qos: .utility)
    private let generation = GenerationBox()
    /// Frames generated since creation (diagnostics and tests).
    private(set) var generatedCount = 0

    /// Whether a file gets previews at all.
    nonisolated static func isEligible(url: URL, info: MediaInfo?) -> Bool {
        guard url.isFileURL else { return false }
        if let info { return info.primaryVideo != nil && !info.isAudioOnly }
        return true
    }

    init?(url: URL, info: MediaInfo?, engine: EngineKind, duration: Double) {
        // Bare H.264 and HEVC have no index: every picture would be the first one, or cost reading the file up to its place.
        guard Self.isEligible(url: url, info: info), info?.isRawPictures != true, duration > 0 else { return nil }
        self.duration = duration
        self.url = url
        // HDR files go through FFmpeg whichever engine plays them: AVAssetImageGenerator returns HDR pictures washed out.
        switch FrameExporter.source(info: info, engine: engine) {
        case .native: backend = .native(NativeFrameGenerator(url: url))
        case .ffmpeg: backend = .ffmpeg(FFmpegFrameGenerator(url: url))
        case .unavailable: return nil
        }
        cache.totalCostLimit = Self.cacheLimitBytes
    }

    /// Seconds between distinct previews: about 150 per file, never finer than half a second.
    var bucketSize: Double { max(0.5, duration / 150) }

    func key(for seconds: Double) -> Int { Int((min(max(0, seconds), duration) / bucketSize).rounded()) }

    func time(forKey key: Int) -> Double { min(max(0, Double(key) * bucketSize), max(0, duration - 0.1)) }

    func cached(at seconds: Double) -> CGImage? { cache.object(forKey: NSNumber(value: key(for: seconds))) }

    /// Calls `update` on the main actor with the preview for `seconds`: at once from the cache, otherwise
    /// when it has been made. A newer request cancels this one if it has not finished.
    func request(at seconds: Double, update: @escaping @MainActor (CGImage) -> Void) {
        let key = key(for: seconds)
        guard key != latestKey else { return }
        latestKey = key
        task?.cancel()
        generation.bump()
        if case .native(let generator) = backend { generator.cancel() }
        if let hit = cache.object(forKey: NSNumber(value: key)) {
            update(hit)
            return
        }
        let target = time(forKey: key)
        let ticket = generation.value
        let request = FrameRequest(seconds: target, maxDimension: Self.previewDimension, exact: false)
        task = Task { [weak self, generation, queue, backend] in
            try? await Task.sleep(for: Self.settleDelay)
            if Task.isCancelled { return }
            let image: CGImage?
            switch backend {
            case .native(let generator):
                image = try? await generator.frame(request).image
            case .ffmpeg(let generator):
                image = await withCheckedContinuation { continuation in
                    queue.async {
                        let result = try? generator.frame(request, isCancelled: { generation.value != ticket })
                        continuation.resume(returning: result?.image)
                    }
                }
            }
            guard !Task.isCancelled else { return }
            guard let image else {
                // AVFoundation remembers that it could not open the file (moved, unmounted, replaced): start afresh next time.
                if case .native = backend { await MainActor.run { self?.reopenNativeBackend() } }
                return
            }
            await MainActor.run {
                guard let self else { return }
                self.generatedCount += 1
                self.cache.setObject(image, forKey: NSNumber(value: key), cost: image.bytesPerRow * image.height)
                if self.latestKey == key { update(image) }
            }
        }
    }

    private func reopenNativeBackend() {
        if case .native = backend { backend = .native(NativeFrameGenerator(url: url)) }
    }

    /// Decoder worker threads this provider holds right now: the preview decoder is opened by the first preview and kept while the file is open.
    var decoderWorkers: Int {
        if case .ffmpeg(let generator) = backend, generator.holdsDecoder { return FFmpegFrameGenerator.decoderWorkers }
        return 0
    }

    /// The pointer left the timeline.
    func cancel() {
        task?.cancel()
        generation.bump()
        latestKey = Int.min
        if case .native(let generator) = backend { generator.cancel() }
    }

    func shutdown() {
        cancel()
        if case .ffmpeg(let generator) = backend { generator.abort() }
        cache.removeAllObjects()
    }
}

/// A counter the generator queue can read while the main actor bumps it.
final class GenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
    func bump() { lock.lock(); _value += 1; lock.unlock() }
}
