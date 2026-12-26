import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// Capture devices as sources (File ▸ Open Other ▸ Capture Device…). This file holds the plain types: what a device is, what the viewer asked for,
// the two small protocols the rest of the app talks to (a backend that produces frames, and a sink that takes them), and the counters the
// statistics panel reads. Nothing here touches hardware, so the tests drive all of it with fakes.

enum LiveSourceKind: String, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case camera, microphone, screen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .screen: "Screen or Window"
        }
    }

    /// The System Settings page where this kind of access is switched on.
    var privacyPaneURL: URL {
        let anchor: String
        switch self {
        case .camera: anchor = "Privacy_Camera"
        case .microphone: anchor = "Privacy_Microphone"
        case .screen: anchor = "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    var accessWord: String {
        switch self {
        case .camera: "the camera"
        case .microphone: "the microphone"
        case .screen: "screen recording"
        }
    }
}

/// One picture size a camera or capture card offers, with the frame rates it can run at in that size.
struct LiveFormat: Identifiable, Hashable, Sendable {
    var width: Int
    var height: Int
    /// Ascending, rounded to hundredths ("29.97", "30", "60").
    var frameRates: [Double]

    var id: String { "\(width)x\(height)" }
    var label: String { "\(width) × \(height)" }
    var pixels: Int { width * height }
}

struct LiveDevice: Identifiable, Hashable, Sendable {
    /// The system's unique ID for the device.
    var id: String
    var name: String
    var kind: LiveSourceKind
    /// A USB or Thunderbolt camera or capture card (as opposed to the one built into the Mac, or an iPhone through Continuity Camera).
    var isExternal = false
    var formats: [LiveFormat] = []
    /// The Mac's own built-in microphone or camera (sound from the built-in microphone through the built-in speakers rings).
    var isBuiltIn = false
}

/// What the viewer asked for in the sheet.
struct LiveRequest: Equatable, Sendable {
    var kind: LiveSourceKind
    /// The camera or microphone. Nil for the screen.
    var deviceID: String?
    var width = 0
    var height = 0
    var frameRate = 0.0
    /// A microphone that goes with a camera (nil: no sound with the picture).
    var audioDeviceID: String?
    /// Play the sound that is captured (a microphone, or the sound that comes with a capture card).
    var monitorAudio = true
    /// Screen only: take the Mac's own sound along (it is already coming out of the speakers, so it is captured for streaming and
    /// recording, not played a second time).
    var includeSystemAudio = false
    /// The name the window shows; the sheet fills it in.
    var title = ""
}

/// What a backend knows once it is running.
struct LiveStartInfo: Equatable, Sendable {
    var title: String
    var kind: LiveSourceKind
    /// The picture size (zero for a microphone).
    var size: CGSize
    /// "1920 × 1080 · 30 fps · 420v" for the Format row.
    var formatText: String
    var hasVideo: Bool
    var hasAudio: Bool
    /// "Built-in Microphone · 48 kHz · 1 ch" (nil without sound).
    var audioText: String?
    /// Whether the sound is played through the speakers (a screen's system sound never is).
    var playsAudio: Bool
}

/// Takes the frames and the sound of a live source as they arrive. This is the seam other features plug into (Record, Stream to Network):
/// they register a sink on the engine and receive the same buffers the screen shows, without depending on anything else in the app.
/// Called on the capture queue: keep it quick and never touch the main actor.
protocol LiveFrameSink: AnyObject {
    func liveSource(didOutputVideo sample: CMSampleBuffer)
    func liveSource(didOutputAudio sample: CMSampleBuffer)
}

extension LiveFrameSink {
    func liveSource(didOutputAudio sample: CMSampleBuffer) {}
}

/// What a backend reports to the engine. Called on the backend's own queues.
protocol LiveBackendHandler: AnyObject {
    func backend(didOutputVideo sample: CMSampleBuffer)
    func backend(didOutputAudio sample: CMSampleBuffer)
    /// The device handed over a frame the backend could not use (the camera was too slow for the display, a frame arrived late).
    func backendDidDropVideoFrame()
    /// The source went away (device unplugged, the shared window closed, permission taken back).
    func backend(didFail error: Error)
}

/// Whatever produces frames: the cameras and microphones (AVCapture), the screen (ScreenCaptureKit), or a fake in the tests.
protocol LiveCaptureBackend: AnyObject {
    /// Starts capturing and returns once frames can arrive. Throws a `LiveError` the viewer can read.
    func start(handler: LiveBackendHandler) async throws -> LiveStartInfo
    func stop()
    /// The window's volume and mute switch for the sound that is played (0 to 1).
    func setMonitor(volume: Float, muted: Bool)
}

enum LiveError: LocalizedError, Equatable {
    case denied(LiveSourceKind)
    case restricted(LiveSourceKind)
    case noDevice
    case unavailable(String)
    case failed(String)
    /// Only this window's own picture went: what the source sends goes on.
    case partLost(String)

    /// A separate microphone leaves the camera running, but a stream that has announced sound stands still in the player without it.
    static func disconnected(soundOnly: Bool) -> LiveError { soundOnly ? .failed("The microphone is not connected any more.") : .noDevice }

    var errorDescription: String? {
        switch self {
        case .denied(let kind): "Reel is not allowed to use \(kind.accessWord). Turn it on in System Settings, then open the device again."
        case .restricted(let kind): "This Mac does not allow Reel to use \(kind.accessWord)."
        case .noDevice: "That device is not connected any more."
        case .unavailable(let text): text
        case .failed(let text), .partLost(let text): text
        }
    }

    /// The kind whose System Settings page fixes this, when access is the problem.
    var privacyKind: LiveSourceKind? {
        switch self {
        case .denied(let kind): kind
        default: nil
        }
    }
}

/// The numbers behind the Device, Format and Frames rows. Written on the capture queue, read on the main thread.
final class LiveCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var _video = 0
    private var _dropped = 0
    private var _audio = 0
    private var _lastPeak: Double = -120
    private var _peak: Double = -120
    private var _audioSamples = 0
    private var _pausedSkipped = 0
    private var _firstFrame: Date?
    private var _lastFrame: Date?
    private var _sinkFrames = 0

    func video() { lock.withLock { _video += 1; let now = Date(); if _firstFrame == nil { _firstFrame = now }; _lastFrame = now } }
    func dropped() { lock.withLock { _dropped += 1 } }
    func pausedSkip() { lock.withLock { _pausedSkipped += 1 } }
    func audio(samples: Int, peakDecibels: Double) {
        lock.withLock {
            _audio += 1
            _audioSamples += samples
            _lastPeak = peakDecibels
            _peak = max(_peak - 0.5, peakDecibels)   // the readout falls slowly
        }
    }
    func sinkFrame() { lock.withLock { _sinkFrames += 1 } }

    struct Snapshot: Equatable {
        var videoFrames = 0
        var droppedFrames = 0
        var pausedFrames = 0
        var audioBuffers = 0
        var audioSamples = 0
        var peakDecibels = -120.0
        var lastFrame: Date?
        var sinkFrames = 0
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(videoFrames: _video, droppedFrames: _dropped, pausedFrames: _pausedSkipped, audioBuffers: _audio, audioSamples: _audioSamples,
                     peakDecibels: _peak, lastFrame: _lastFrame, sinkFrames: _sinkFrames)
        }
    }
}

/// Loudness of a block of PCM sound, in decibels below full scale, for the Audio row.
enum AudioLevelMeter {
    /// The loudest sample in the buffer, -120 for silence or a format this does not read.
    static func peakDecibels(of sample: CMSampleBuffer) -> (decibels: Double, frames: Int) {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee, asbd.mFormatID == kAudioFormatLinearPCM else { return (-120, frames) }
        var blockBuffer: CMBlockBuffer?
        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil,
                                                                blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard sizeNeeded > 0 else { return (-120, frames) }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: sizeNeeded, blockBufferAllocator: nil,
                                                                              blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer)
        guard status == noErr else { return (-120, frames) }
        var peak = 0.0
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        for buffer in buffers {
            guard let data = buffer.mData, buffer.mDataByteSize > 0 else { continue }
            switch (isFloat, asbd.mBitsPerChannel) {
            case (true, 32):
                let count = Int(buffer.mDataByteSize) / 4
                let p = data.bindMemory(to: Float.self, capacity: count)
                for i in 0..<count { peak = max(peak, Double(abs(p[i]))) }
            case (true, 64):
                let count = Int(buffer.mDataByteSize) / 8
                let p = data.bindMemory(to: Double.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(p[i])) }
            case (false, 16):
                let count = Int(buffer.mDataByteSize) / 2
                let p = data.bindMemory(to: Int16.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(Double(p[i])) / 32768) }
            case (false, 32):
                let count = Int(buffer.mDataByteSize) / 4
                let p = data.bindMemory(to: Int32.self, capacity: count)
                for i in 0..<count { peak = max(peak, abs(Double(p[i])) / 2147483648) }
            default:
                return (-120, frames)
            }
        }
        return (decibels(forPeak: peak), frames)
    }

    static func decibels(forPeak peak: Double) -> Double {
        guard peak > 0.000_001 else { return -120 }
        return max(-120, min(0, 20 * log10(peak)))
    }

    static func text(_ decibels: Double) -> String {
        decibels <= -100 ? "silent" : String(format: "peak %.0f dB", decibels)
    }
}

/// The frame rates worth offering for a picture size: the rates a device reports, thinned to the usual ones.
enum LiveFormatList {
    /// Groups a device's formats by picture size, unions the frame rates, and sorts the sizes from large to small.
    static func formats(from raw: [(width: Int, height: Int, minRate: Double, maxRate: Double)]) -> [LiveFormat] {
        var bySize: [String: (w: Int, h: Int, rates: Set<Double>)] = [:]
        for entry in raw where entry.width > 0 && entry.height > 0 && entry.maxRate > 0 {
            let key = "\(entry.width)x\(entry.height)"
            var item = bySize[key] ?? (entry.width, entry.height, [])
            for rate in candidateRates where rate >= entry.minRate - 0.01 && rate <= entry.maxRate + 0.01 { item.rates.insert(rate) }
            // A device that reports only odd rates still gets its own top rate.
            item.rates.insert((entry.maxRate * 100).rounded() / 100)
            bySize[key] = item
        }
        return bySize.values.map { LiveFormat(width: $0.w, height: $0.h, frameRates: $0.rates.sorted()) }
            .sorted { $0.pixels != $1.pixels ? $0.pixels > $1.pixels : $0.width > $1.width }
    }

    static let candidateRates: [Double] = [5, 10, 15, 24, 25, 29.97, 30, 50, 59.94, 60, 100, 120]

    static func rateLabel(_ rate: Double) -> String {
        rate == rate.rounded() ? String(format: "%.0f fps", rate) : String(format: "%.2f fps", rate)
    }

    /// The pair the sheet starts on for a device: the largest size that can run at 30 frames or more, at 30 (or its top rate).
    static func defaultChoice(for formats: [LiveFormat]) -> (format: LiveFormat, rate: Double)? {
        guard !formats.isEmpty else { return nil }
        let fine = formats.first { ($0.frameRates.last ?? 0) >= 29.9 } ?? formats[0]
        let rate = fine.frameRates.filter { abs($0 - 30) < 0.1 }.min { abs($0 - 30) < abs($1 - 30) } ?? fine.frameRates.last ?? 30
        return (fine, rate)
    }
}

extension FourCharCode {
    /// "420v", "yuvs", "BGRA": what the Format row shows for a pixel format.
    var fourCCText: String {
        let bytes = [UInt8((self >> 24) & 0xFF), UInt8((self >> 16) & 0xFF), UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return String(format: "0x%08X", self) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
