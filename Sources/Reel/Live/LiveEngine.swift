import AVFoundation
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// A live source in a player window: a camera, a capture card, a microphone or a shared screen or window. It has no file, no timeline and no
/// end; it shows what arrives. Frames go from the device to an `AVSampleBufferDisplayLayer` with "display immediately" set, so the picture is
/// as current as the hardware allows (no clock, no queue). The same buffers also go to any registered `LiveFrameSink` (Stream to Network, and
/// Record when that is merged).
@MainActor
final class LiveEngine: NSObject, PlaybackEngine, LiveBackendHandler, @unchecked Sendable {
    weak var delegate: PlaybackEngineDelegate?
    let kind = EngineKind.extended
    let info: MediaInfo? = nil
    let duration = 0.0
    private(set) var naturalSize = CGSize.zero
    private(set) var isPlaying = false
    var rate: Float = 1
    var volume: Float = 1 { didSet { applyMonitor() } }
    var isMuted = false { didSet { applyMonitor() } }
    let audioTracks: [TrackOption] = []
    let subtitleTracks: [TrackOption] = []
    let selectedAudioTrackID: String? = nil
    let selectedSubtitleTrackID: String? = nil
    let chapters: [ChapterInfo] = []
    let embeddedSubtitles: SubtitleTrack? = nil
    var usesHardwareDecoding: Bool? { nil }
    var willPlayAfterWake: Bool { false }
    var audioEnhancementReadout: AudioEnhancementBox.Readout { AudioEnhancementBox.Readout() }
    var audioEnhancementUnavailableReason: String? { "A live source plays at the Mac's volume" }

    let backend: LiveCaptureBackend
    nonisolated let counters = LiveCounters()
    private(set) var startInfo: LiveStartInfo?
    private let displayLayer: AVSampleBufferDisplayLayer?
    nonisolated private let port: LiveVideoPort?
    private let plainLayer = CALayer()
    var layer: CALayer { displayLayer ?? plainLayer }

    /// Read from the capture queues.
    nonisolated private let state = EngineState()
    private var startedAt: Date?
    private var timer: Timer?
    private var startTask: Task<Void, Never>?
    private var lastSample: (time: Date, frames: Int)?
    private var isShutDown = false
    /// The source gave up (sharing was stopped, the camera was unplugged).
    private var sourceFailed = false
    /// The window closed or moved to another source, or the source gave up: nothing more will arrive.
    var isFinished: Bool { isShutDown || sourceFailed }
    private var layerReleased = false
    /// The newest picture, for Save Frame.
    nonisolated private let latest = LatestFrame()
    nonisolated private let sinks = SinkList()

    /// - Parameter showsPicture: false for a microphone, which has no picture to show.
    init(backend: LiveCaptureBackend, showsPicture: Bool) {
        self.backend = backend
        let acquired = showsPicture ? DisplayLayerPool.shared.acquire() : nil
        displayLayer = acquired
        port = acquired.map { LiveVideoPort(layer: $0) }
        super.init()
        // (Only this window's own picture: what the source sends goes on, and so does a recording of it.)
        port?.onFailure = { [weak self] error in self?.tell(LiveError.partLost(error.localizedDescription)) }
    }

    var decoderDescription: String {
        guard let info = startInfo else { return "Starting…" }
        return info.hasVideo ? "None needed: frames go from the device to the display as they are" : "None needed (sound only)"
    }

    var hdrStatus: HDRStatus {
        HDRStatus(format: .sdr, metadata: HDRMetadata(), source: "live source", requestsFullRange: displayLayer.map { EDR.requestsFullRange($0) } ?? true,
                  display: displayLayer.map { EDR.display(showing: $0) } ?? DisplayHDR())
    }

    var currentTime: Double { startedAt.map { Date().timeIntervalSince($0) } ?? 0 }

    // MARK: Sinks (the "live frames out" seam)

    func addSink(_ sink: LiveFrameSink) { sinks.add(sink) }
    func removeSink(_ sink: LiveFrameSink) { sinks.remove(sink) }
    var sinkCount: Int { sinks.count }

    // MARK: Lifecycle

    func load() {
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let started = try await self.backend.start(handler: self)
                guard !self.isShutDown else { self.backend.stop(); return }
                self.didStart(started)
            } catch {
                guard !self.isShutDown else { return }
                self.delegate?.engine(self, didFail: error)
            }
        }
    }

    private func didStart(_ started: LiveStartInfo) {
        startInfo = started
        naturalSize = started.size
        startedAt = Date()
        applyMonitor()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isShutDown else { return }
                self.delegate?.engine(self, timeDidChange: self.currentTime)
            }
        }
        delegate?.engineDidBecomeReady(self)
        delegate?.engineAudioEnhancementAvailabilityDidChange(self)
    }

    func play() {
        guard startInfo != nil, !isPlaying else { return }
        isPlaying = true
        state.setPaused(false)
        applyMonitor()
        delegate?.engine(self, playbackStateDidChange: true)
    }

    /// Pausing freezes the picture and silences the sound; the device keeps running, and a stream or recording of it carries on.
    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        state.setPaused(true)
        applyMonitor()
        delegate?.engine(self, playbackStateDidChange: false)
    }

    func seek(to seconds: Double) {}
    func stepFrame(forward: Bool) {}
    func setAudioEnhancement(night: Bool, dialogue: Bool) {}
    func selectAudioTrack(_ id: String?) {}
    func selectSubtitleTrack(_ id: String?) {}

    private func applyMonitor() {
        backend.setMonitor(volume: min(1, volume), muted: isMuted || !isPlaying)
    }

    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        delegate = nil
        isPlaying = false
        timer?.invalidate()
        timer = nil
        startTask?.cancel()
        backend.stop()
        releaseLayer()
    }

    /// Clears the picture and hands the layer back to the pool for the next file.
    private func releaseLayer() {
        guard !layerReleased, let layer = displayLayer, let port else { return }
        layerReleased = true
        let token = DisplayLayerPool.shared.beginRelease()
        Task { @MainActor in
            await port.flush(removingDisplayedImage: true)
            await port.detach()
            DisplayLayerPool.shared.endRelease(token, layer: layer, reusable: !port.failed)
        }
    }

    // MARK: Frames in

    nonisolated func backend(didOutputVideo sample: CMSampleBuffer) {
        counters.video()
        latest.store(sample)
        sinks.forEach { counters.sinkFrame(); $0.liveSource(didOutputVideo: sample) }
        guard let port else { return }
        if state.paused { if state.hasPlayed { counters.pausedSkip() }; return }
        Self.markDisplayImmediately(sample)
        if !port.show(sample) { counters.dropped() }
    }

    nonisolated func backend(didOutputAudio sample: CMSampleBuffer) {
        let (peak, frames) = AudioLevelMeter.peakDecibels(of: sample)
        counters.audio(samples: frames, peakDecibels: peak)
        sinks.forEach { $0.liveSource(didOutputAudio: sample) }
    }

    nonisolated func backendDidDropVideoFrame() { counters.dropped() }

    nonisolated func backend(didFail error: Error) {
        // (When only the microphone of a camera goes, the pictures still come.)
        var gone = true
        switch error as? LiveError {
        case .partLost, .disconnected(soundOnly: true): gone = false
        default: break
        }
        tell(error, sourceIsGone: gone)
    }

    nonisolated private func tell(_ error: Error, sourceIsGone: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self, !self.isShutDown else { return }
            if sourceIsGone { self.sourceFailed = true }
            self.delegate?.engine(self, didFail: error)
        }
    }

    nonisolated static func markDisplayImmediately(_ sample: CMSampleBuffer) {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(array) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }

    // MARK: Statistics and Save Frame

    func statistics() -> PlaybackStatistics {
        var stats = PlaybackStatistics(engine: .extended)
        stats.hdr = hdrStatus
        let snap = counters.snapshot
        let now = Date()
        if let info = startInfo {
            stats.videoCodec = nil
            stats.decoder = decoderDescription
            stats.hardwareDecoding = nil
            if info.hasVideo {
                stats.framesDelivered = snap.videoFrames - snap.pausedFrames - snap.droppedFrames
                stats.droppedFrames = snap.droppedFrames
                if let last = lastSample, now > last.time, snap.videoFrames >= last.frames {
                    stats.deliveryRate = Double(snap.videoFrames - last.frames) / now.timeIntervalSince(last.time)
                }
                lastSample = (now, snap.videoFrames)
            }
            if info.hasAudio {
                stats.audioCodec = info.audioText
                stats.audioPath = info.playsAudio ? "AVCaptureAudioPreviewOutput · \(AudioLevelMeter.text(snap.peakDecibels))" : "captured, not played · \(AudioLevelMeter.text(snap.peakDecibels))"
            }
            var live = LiveStatistics(sourceKind: info.kind, device: info.title, format: info.hasVideo ? info.formatText : "sound only")
            live.droppedFrames = snap.droppedFrames
            live.pausedFrames = snap.pausedFrames
            live.elapsed = currentTime
            live.sinkCount = sinks.count
            live.sinkFrames = snap.sinkFrames
            stats.live = live
        }
        return stats
    }

    /// The picture on screen now: a recording of a screen that stands still starts with it.
    var currentPicture: StillPicture? { latest.picture }

    /// The newest picture as an image, for Save Current Frame and Copy Current Frame.
    func currentImage() -> CGImage? { latest.image() }
    var hasPicture: Bool { startInfo?.hasVideo == true }

    /// Test seam: feeds a frame as if the device had sent it.
    func inject(video sample: CMSampleBuffer) { backend(didOutputVideo: sample) }
    func inject(audio sample: CMSampleBuffer) { backend(didOutputAudio: sample) }
}

/// The pause flag, read on the capture queues.
private final class EngineState: @unchecked Sendable {
    private let lock = NSLock()
    private var _paused = true
    private var _played = false
    var paused: Bool { lock.withLock { _paused } }
    /// Pictures that arrive before the first play are not "held while paused": nobody paused yet.
    var hasPlayed: Bool { lock.withLock { _played } }
    func setPaused(_ value: Bool) { lock.withLock { _paused = value; if !value { _played = true } } }
}

/// The newest video sample, kept so Save Frame can turn it into an image on demand (no work per frame).
final class LatestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var newest: StillPicture?
    var picture: StillPicture? { lock.withLock { newest } }

    func store(_ sample: CMSampleBuffer) {
        guard CMSampleBufferGetImageBuffer(sample) != nil else { return }
        let picture = StillPicture(sample)
        lock.withLock { newest = picture }
    }

    func image() -> CGImage? {
        guard let sample = picture?.sample, let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
        var cg: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cg)
        return cg
    }
}

/// The registered sinks, safe to walk from a capture queue.
private final class SinkList: @unchecked Sendable {
    private final class WeakSink { weak var sink: LiveFrameSink?; init(_ sink: LiveFrameSink) { self.sink = sink } }
    private let lock = NSLock()
    private var items: [WeakSink] = []

    func add(_ sink: LiveFrameSink) { lock.withLock { items.removeAll { $0.sink == nil }; items.append(WeakSink(sink)) } }
    func remove(_ sink: LiveFrameSink) { lock.withLock { items.removeAll { $0.sink == nil || $0.sink === sink } } }
    var count: Int { lock.withLock { items.filter { $0.sink != nil }.count } }
    func forEach(_ body: (LiveFrameSink) -> Void) {
        let live = lock.withLock { items.compactMap(\.sink) }
        live.forEach(body)
    }
}

/// The way a live picture reaches its display layer: the layer's renderer sits on a synchronizer of its own (the macOS 27 way to feed
/// a renderer) and each frame goes in with `enqueueImmediately`, marked "display immediately", so nothing waits for a clock.
final class LiveVideoPort: @unchecked Sendable {
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let receiver: AVSampleBufferVideoRenderer.Receiver
    private let lock = NSLock()
    private var _failed = false
    var onFailure: (@Sendable (Error) -> Void)?
    var failed: Bool { lock.withLock { _failed } }

    @MainActor init(layer: AVSampleBufferDisplayLayer) {
        receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        synchronizer.rate = 1
    }

    /// True when the renderer took the frame.
    func show(_ sample: CMSampleBuffer) -> Bool {
        switch receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sample)) {
        case .enqueued, .enqueuedWithDecodeFailures:
            return true
        case .cancelledDueToFlush:
            return false
        case .cancelledDueToFlushRequiredToResume:
            receiver.flush()
            return false
        case .cancelledDueToError(let error):
            let first = lock.withLock { () -> Bool in defer { _failed = true }; return !_failed }
            if first { onFailure?(error) }
            return false
        @unknown default:
            return false
        }
    }

    func flush(removingDisplayedImage: Bool) async { await receiver.flush(removingDisplayedImage: removingDisplayedImage) }

    func detach() async { _ = await synchronizer.removeReceiver(receiver, at: .invalid) }
}
