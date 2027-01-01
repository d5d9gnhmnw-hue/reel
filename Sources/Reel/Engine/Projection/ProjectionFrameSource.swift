import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// One decoded picture handed to the projection renderer; `serial` changes whenever the picture does.
struct ProjectionFrame {
    let buffer: CVPixelBuffer
    let serial: Int
    /// Presentation time of the picture, in seconds.
    let time: Double
    /// The second view of a spatial video (MV-HEVC): the right eye, decoded as a picture of its own. nil for every other video.
    var second: CVPixelBuffer? = nil
}

/// What an engine offers the projection renderer: the decoded picture that belongs on screen right now. Off by default; nothing is kept or copied
/// until `setProjectionCapture(true)`, so a flat video costs exactly what it did before projection existed.
@MainActor
protocol ProjectionFrameSource: AnyObject {
    func setProjectionCapture(_ on: Bool)
    /// The picture for the current moment, nil until the engine has produced one (or when it has none to give).
    func projectionFrame() -> ProjectionFrame?
    /// Why no picture can come (a path that hands the display only compressed samples), nil while nothing is wrong.
    var projectionUnavailableReason: String? { get }
    /// A seek is on its way and its picture has not arrived: the paused display link must not sleep yet.
    var projectionSeekPending: Bool { get }
    /// Asks for both views of a spatial video (MV-HEVC) with every picture; off, only the base (left) view is read. Call before capture is turned on.
    func setProjectionTwoViews(_ on: Bool)
    /// Whether this engine can decode the second view of a spatial video at all.
    var providesTwoViews: Bool { get }
    /// What the two-view path is doing, for the statistics panel; nil when it is not in use.
    var twoViewStatus: String? { get }
}

extension ProjectionFrameSource {
    var projectionUnavailableReason: String? { nil }
    var projectionSeekPending: Bool { false }
    func setProjectionTwoViews(_ on: Bool) {}
    var providesTwoViews: Bool { false }
    var twoViewStatus: String? { nil }
}

// MARK: - Extended engine: the pictures the engine hands its display layer

/// The newest decoded pictures the extended engine enqueued, kept only while the projection renderer asks. The feeder thread adds pictures as it
/// hands them to the display layer; the main thread asks for the one whose time has come. Pictures older than the one in use are let go at once, so
/// the decoder's buffer pool is held up by a few frames at most.
final class ProjectionFrameRing: @unchecked Sendable {
    private struct Entry { let time: Double; let buffer: CVPixelBuffer; let serial: Int; let second: CVPixelBuffer? }
    private let lock = NSLock()
    private var enabled = false
    private var entries: [Entry] = []
    private var nextSerial = 1
    private var noted = 0
    private var withoutPicture = 0
    /// Two-view mode (spatial video): pictures that came with a right view, and without one.
    private(set) var wantsSecond = false
    private(set) var pairsNoted = 0
    private(set) var singlesNoted = 0
    /// Most pictures kept (the display layer holds about as many ahead of the clock), and a ceiling on their memory.
    static let maxEntries = 16
    static let maxBytes = 1_500_000_000
    private(set) var deepest = 0

    var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return enabled }

    func setEnabled(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        enabled = on
        if !on { entries.removeAll(); withoutPicture = 0 }
    }

    /// Forgets everything (a seek or a new run of the session starts over).
    func reset() { lock.lock(); entries.removeAll(); lock.unlock() }

    func setWantsSecond(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard wantsSecond != on else { return }
        wantsSecond = on; pairsNoted = 0; singlesNoted = 0
    }

    /// Feeder thread: a picture was handed to the display layer.
    func note(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { withoutPicture += 1; return }
        withoutPicture = 0
        noted += 1
        var second: CVPixelBuffer?
        if let attached = CMGetAttachment(sample, key: VideoDecoder.secondViewKey, attachmentModeOut: nil), CFGetTypeID(attached) == CVPixelBufferGetTypeID() {
            second = (attached as! CVPixelBuffer)
            pairsNoted += 1
        } else if wantsSecond { singlesNoted += 1 }
        entries.append(Entry(time: CMSampleBufferGetPresentationTimeStamp(sample).seconds, buffer: buffer, serial: nextSerial, second: second))
        nextSerial += 1
        // Never keep more than the ceiling: the oldest go first.
        while entries.count > Self.maxEntries { entries.removeFirst() }
        if let first = entries.first {
            let each = CVPixelBufferGetDataSize(first.buffer)
            while entries.count > 2, entries.count * each > Self.maxBytes { entries.removeFirst() }
        }
        deepest = max(deepest, entries.count)
    }

    /// The picture on screen at `time`: the newest one at or before it, else the earliest waiting. Older pictures are dropped.
    func frame(at time: Double) -> ProjectionFrame? {
        lock.lock(); defer { lock.unlock() }
        guard !entries.isEmpty else { return nil }
        var chosen = 0
        for (i, e) in entries.enumerated() where e.time <= time + 0.0005 { chosen = i }
        if chosen > 0 { entries.removeFirst(chosen) }
        let e = entries[0]
        return ProjectionFrame(buffer: e.buffer, serial: e.serial, time: e.time, second: e.second)
    }

    /// Pictures that arrived without an image buffer in a row (compressed samples for a system decoder): the projection cannot draw those.
    var compressedRun: Int { lock.lock(); defer { lock.unlock() }; return withoutPicture }
    var picturesNoted: Int { lock.lock(); defer { lock.unlock() }; return noted }
    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}

extension HybridEngine: ProjectionFrameSource {
    var projectionSource: (any ProjectionFrameSource)? { self }

    func setProjectionCapture(_ on: Bool) {
        projectionRing.setEnabled(on)
    }

    func projectionFrame() -> ProjectionFrame? {
        projectionRing.frame(at: currentTime)
    }

    var projectionSeekPending: Bool { isSeekWaitingForItsPicture }

    func setProjectionTwoViews(_ on: Bool) {
        projectionRing.setWantsSecond(on)
        setStereoViewsRequested(on)
    }

    var providesTwoViews: Bool { canDecodeTwoViews }

    var twoViewStatus: String? {
        guard projectionRing.wantsSecond else { return nil }
        let pairs = projectionRing.pairsNoted
        guard pairs > 0 else { return "waiting for the first pair of pictures (both views are decoded in software here: the Extended engine has no hardware path for the second view)" }
        var text = "left and right decoded in software by the Extended engine (the hardware path decodes the left view only) · \(pairs) pairs"
        if projectionRing.singlesNoted > 0 { text += " · \(projectionRing.singlesNoted) with one view only" }
        return text
    }

    var projectionUnavailableReason: String? {
        projectionRing.compressedRun >= 3 ? "This video reaches the screen as compressed Dolby Vision pictures; they cannot be projected" : nil
    }
}

// MARK: - Native engine: AVPlayerItemVideoOutput

/// Pictures from AVPlayer through an output attached to the item only while the projection renderer is on.
@MainActor
final class NativeProjectionSource: ProjectionFrameSource {
    private weak var engine: NativeEngine?
    private var output: AVPlayerItemVideoOutput?
    private weak var attachedItem: AVPlayerItem?
    private var capturing = false
    private var serial = 0
    private var last: ProjectionFrame?
    private let rotator = PixelRotator()
    /// The file's display rotation in counterclockwise quarter turns: the outputs hand out the stored picture, unlike the player layer.
    private var quarterTurns: Int { Int(((engine?.info?.primaryVideo?.rotation ?? 0) / 90).rounded()) }
    // Spatial video (MV-HEVC): the player's own multi-view output, which hands out the left and right pictures together.
    private var wantsTwoViews = false
    private var twoViewOutput: AVPlayerVideoOutput?
    private weak var twoViewPlayer: AVPlayer?
    private var lastPairTime = -1.0
    private var pairs = 0
    private var singles = 0
    private var firstPair: (width: Int, height: Int, format: String)?
    private var pairStamps: [Double] = []

    init(engine: NativeEngine) { self.engine = engine }

    var providesTwoViews: Bool { true }

    var projectionSeekPending: Bool { engine.map { $0.isSeeking || $0.awaitingSteppedPicture } ?? false }

    func setProjectionTwoViews(_ on: Bool) {
        guard wantsTwoViews != on else { return }
        wantsTwoViews = on
        if capturing { detach(); attachIfNeeded() }
    }

    var twoViewStatus: String? {
        guard wantsTwoViews else { return nil }
        guard pairs > 0 || singles > 0 else { return "waiting for the first pair of pictures" }
        let now = ProcessInfo.processInfo.systemUptime
        let recent = pairStamps.filter { now - $0 <= 1 }.count
        var text = "left and right decoded by the system (VideoToolbox) · \(recent) pairs/s"
        if let first = firstPair { text += " · \(first.width)×\(first.height) each, \(first.format)" }
        if singles > 0 { text += " · \(singles) with one view only" }
        return text
    }

    func setProjectionCapture(_ on: Bool) {
        engine?.steppedPictureArrived()
        capturing = on
        if on { attachIfNeeded() } else { detach() }
    }

    private func detach() {
        if let output, let item = attachedItem { let place = item.currentTime(); item.remove(output); engine?.holdPlace(of: item, at: place) }
        if twoViewOutput != nil, let player = twoViewPlayer ?? engine?.player { player.videoOutput = nil }
        twoViewOutput = nil
        twoViewPlayer = nil
        output = nil
        attachedItem = nil
        last = nil
        lastPairTime = -1
        pairs = 0; singles = 0; firstPair = nil; pairStamps = []
    }

    private func attachTwoViews() {
        guard capturing, wantsTwoViews, twoViewOutput == nil, let engine, let item = engine.item else { return }
        let wide = (engine.info?.primaryVideo?.bitDepth ?? 8) > 8
        let specification = AVVideoOutputSpecification(tagCollections: [[CMTag].stereoscopicForVideoOutput()])
        specification.defaultOutputSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: wide ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
        ]
        let out = AVPlayerVideoOutput(specification: specification)
        engine.player.videoOutput = out
        twoViewOutput = out
        twoViewPlayer = engine.player
        attachedItem = item
        // Attached while paused, the output has nothing until the item produces a picture again: ask for the current one.
        if !engine.isPlaying { engine.player.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    private func twoViewFrame() -> ProjectionFrame? {
        guard let out = twoViewOutput else { return last }
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        guard let sample = out.sample(forHostTime: host) else { return last }
        let time = sample.presentationTime.seconds
        // The same pair again (paused, or between two pictures): the one we have is the one on screen.
        if time == lastPairTime, last != nil { return last }
        var left: CVPixelBuffer?, right: CVPixelBuffer?
        for tagged in sample.taggedBuffers {
            guard case .pixelBuffer(let readOnly) = tagged.content else { continue }
            let buffer: CVPixelBuffer = readOnly.withUnsafeBuffer { $0 }
            if tagged.tags.contains(.stereoView(.leftEye)) { left = buffer } else if tagged.tags.contains(.stereoView(.rightEye)) { right = buffer }
        }
        guard let left else { return last }
        if right == nil { singles += 1 } else {
            pairs += 1
            pairStamps.append(ProcessInfo.processInfo.systemUptime)
            if pairStamps.count > 240 { pairStamps.removeFirst(pairStamps.count - 240) }
            if firstPair == nil {
                let type = CVPixelBufferGetPixelFormatType(left)
                firstPair = (CVPixelBufferGetWidth(left), CVPixelBufferGetHeight(left), String(format: "%c%c%c%c", Int(type >> 24) & 0xff, Int(type >> 16) & 0xff, Int(type >> 8) & 0xff, Int(type) & 0xff))
            }
        }
        lastPairTime = time
        serial += 1
        engine?.steppedPictureArrived()
        let turns = quarterTurns
        last = ProjectionFrame(buffer: rotator.upright(left, quarterTurns: turns), serial: serial, time: time,
                               second: right.map { rotator.upright($0, quarterTurns: turns) })
        return last
    }

    private func attachIfNeeded() {
        if wantsTwoViews { attachTwoViews(); return }
        guard capturing, let engine, let item = engine.item, attachedItem !== item else { return }
        if let output, let old = attachedItem { old.remove(output) }
        let wide = (engine.info?.primaryVideo?.bitDepth ?? 8) > 8
        let attributes: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: wide ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes(rawAttributes: attributes))
        output.suppressesPlayerRendering = false
        let place = item.currentTime()
        item.add(output)
        self.output = output
        attachedItem = item
        if engine.isPlaying { engine.holdPlace(of: item, at: place) }
        // Attached while paused, the output has nothing until the item produces a picture again: ask for the current one.
        if !engine.isPlaying { engine.player.seek(to: place, toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    func projectionFrame() -> ProjectionFrame? {
        attachIfNeeded()
        if wantsTwoViews { return twoViewFrame() }
        guard let output, let item = attachedItem else { return last }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        // Paused, or between two pictures: the one we have is the one on screen. (A frame step or a seek makes a new one.)
        let wanted = itemTime.isValid && output.hasNewPixelBuffer(forItemTime: itemTime) ? itemTime : (last == nil ? item.currentTime() : nil)
        guard let wanted else { return last }
        let result = output.pixelBufferAndDisplayTime(forItemTime: wanted)
        guard let readOnly = result.pixelBuffer else { return last }
        let buffer: CVPixelBuffer = readOnly.withUnsafeBuffer { $0 }
        serial += 1
        engine?.steppedPictureArrived()
        last = ProjectionFrame(buffer: rotator.upright(buffer, quarterTurns: quarterTurns), serial: serial, time: result.itemTimeForDisplay.seconds)
        return last
    }
}

extension NativeEngine {
    var projectionSource: (any ProjectionFrameSource)? { projectionSourceStorage }
}
