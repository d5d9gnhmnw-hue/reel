import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Synthetic frames and sound, for the tests, the snapshot gate and `--capture-test fake`. A real device is never needed to check the path from
/// "a sample arrives" to "it is on screen, counted, and handed to the sinks".
enum SyntheticMedia {
    /// An IOSurface-backed BGRA picture: color bars with a bright marker that moves with `index`.
    static func pixelBuffer(width: Int, height: Int, index: Int, format: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        guard format == kCVPixelFormatType_32BGRA else { return buffer }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return buffer }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bars: [(UInt8, UInt8, UInt8)] = [(235, 235, 235), (235, 235, 16), (16, 235, 235), (16, 235, 16), (235, 16, 235), (235, 16, 16), (16, 16, 235), (16, 16, 16)]
        let marker = (index * 8) % max(1, width)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let bar = bars[min(bars.count - 1, x * bars.count / max(1, width))]
                let onMarker = abs(x - marker) < 6 && y > height / 2
                let o = x * 4
                row[o] = onMarker ? 255 : bar.2
                row[o + 1] = onMarker ? 255 : bar.1
                row[o + 2] = onMarker ? 255 : bar.0
                row[o + 3] = 255
            }
        }
        return buffer
    }

    static func videoSample(_ buffer: CVPixelBuffer, time: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    /// Interleaved 16-bit mono PCM at 48 kHz: a sine of `amplitude` (0 to 1).
    static func audioSample(frames: Int = 960, amplitude: Double = 0.5, time: CMTime = .zero, floatSamples: Bool = false, frequency: Double = 440, rate: Double = 48_000) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: floatSamples ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked) : (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked),
                                               mBytesPerPacket: floatSamples ? 4 : 2, mFramesPerPacket: 1, mBytesPerFrame: floatSamples ? 4 : 2, mChannelsPerFrame: 1,
                                               mBitsPerChannel: floatSamples ? 32 : 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr, let format else { return nil }
        let bytesPerFrame = floatSamples ? 4 : 2
        var data = Data(count: frames * bytesPerFrame)
        data.withUnsafeMutableBytes { raw in
            for i in 0..<frames {
                let value = sin(2 * Double.pi * frequency * Double(i) / 48_000) * amplitude
                if floatSamples { raw.storeBytes(of: Float(value), toByteOffset: i * 4, as: Float.self) }
                else { raw.storeBytes(of: Int16(value * 32767), toByteOffset: i * 2, as: Int16.self) }
            }
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        guard data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }) == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: frames, presentationTimeStamp: time,
                                                                   packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}

/// A device that does not exist: sends color bars at a steady rate. Used by the tests, the snapshot gate and `--capture-test fake`.
final class FakeCaptureBackend: LiveCaptureBackend, @unchecked Sendable {
    let width: Int
    let height: Int
    let frameRate: Double
    let withAudio: Bool
    let title: String
    let kind: LiveSourceKind
    /// Once a second, for 100 ms, the picture is all white and the sound is a loud 1 kHz beep, both starting at the same instant: a way to measure
    /// how far a pipeline moves the sound against the picture.
    let beepAndFlash: Bool
    /// Tests: the first pictures never arrive (a busy encoder, a camera that wakes late) while the sound runs from the start.
    let videoStartsAtFrame: Int
    private var flash: CVPixelBuffer?
    /// When set, `start` throws it (permission and unplugged-device paths).
    var failure: LiveError?
    private(set) var monitor: (volume: Float, muted: Bool) = (1, false)
    private(set) var stopped = false
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "reel.live.fake")
    private weak var handler: LiveBackendHandler?
    private var index = 0
    /// A few pictures made once and sent round and round, so the fake costs the machine nothing and the numbers are the player's own.
    private var ring: [CVPixelBuffer] = []

    init(width: Int = 640, height: Int = 360, frameRate: Double = 30, withAudio: Bool = false, title: String = "Test Camera", kind: LiveSourceKind = .camera, beepAndFlash: Bool = false, videoStartsAtFrame: Int = 0) {
        self.beepAndFlash = beepAndFlash
        self.videoStartsAtFrame = videoStartsAtFrame
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.withAudio = withAudio
        self.title = title
        self.kind = kind
    }

    func start(handler: LiveBackendHandler) async throws -> LiveStartInfo {
        if let failure { throw failure }
        self.handler = handler
        let hasVideo = kind != .microphone
        if hasVideo, beepAndFlash, let white = SyntheticMedia.pixelBuffer(width: width, height: height, index: 0) {
            CVPixelBufferLockBaseAddress(white, [])
            if let base = CVPixelBufferGetBaseAddress(white) { memset(base, 255, CVPixelBufferGetBytesPerRow(white) * height) }
            CVPixelBufferUnlockBaseAddress(white, [])
            flash = white
        }
        if hasVideo { ring = (0..<8).compactMap { SyntheticMedia.pixelBuffer(width: width, height: height, index: $0 * 20) } }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 1 / frameRate)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        return LiveStartInfo(title: title, kind: kind, size: hasVideo ? CGSize(width: width, height: height) : .zero,
                             formatText: hasVideo ? "\(width) × \(height) · \(LiveFormatList.rateLabel(frameRate)) · BGRA" : "", hasVideo: hasVideo, hasAudio: withAudio || kind == .microphone,
                             audioText: withAudio || kind == .microphone ? "Test Microphone · 48 kHz · 1 ch" : nil, playsAudio: withAudio || kind == .microphone)
    }

    private func tick() {
        guard let handler else { return }
        let time = CMTime(value: Int64(index), timescale: Int32(frameRate.rounded()))
        let rate = max(1, Int(frameRate.rounded()))
        let inBeep = beepAndFlash && index % rate < max(1, rate / 10)
        if kind != .microphone, index >= videoStartsAtFrame, !ring.isEmpty, let sample = SyntheticMedia.videoSample(inBeep ? (flash ?? ring[index % ring.count]) : ring[index % ring.count], time: time) {
            handler.backend(didOutputVideo: sample)
        }
        if withAudio || kind == .microphone,
           let audio = SyntheticMedia.audioSample(frames: 48_000 / rate, amplitude: inBeep ? 0.8 : (beepAndFlash ? 0 : 0.25), time: time, frequency: inBeep ? 1_000 : 440) { handler.backend(didOutputAudio: audio) }
        index += 1
    }

    func stop() {
        stopped = true
        timer?.cancel()
        timer = nil
        handler = nil
    }

    func setMonitor(volume: Float, muted: Bool) { monitor = (volume, muted) }
}

/// A catalog with devices that are not there. Access is whatever the test sets.
struct FakeDeviceCatalog: LiveDeviceCatalog {
    var cameraList: [LiveDevice] = []
    var microphoneList: [LiveDevice] = []
    var accessByKind: [LiveSourceKind: LiveAccess] = [:]
    /// What asking changes the answer to.
    var answerToAsking: LiveAccess = .allowed
    var backendFactory: ((LiveRequest) -> LiveCaptureBackend?)?

    func cameras() -> [LiveDevice] { cameraList }
    func microphones() -> [LiveDevice] { microphoneList }
    func access(for kind: LiveSourceKind) -> LiveAccess { accessByKind[kind] ?? .allowed }
    func requestAccess(for kind: LiveSourceKind) async -> LiveAccess { answerToAsking }
    func makeBackend(for request: LiveRequest) -> LiveCaptureBackend? { backendFactory?(request) ?? FakeCaptureBackend(title: request.title.isEmpty ? "Test Camera" : request.title, kind: request.kind) }
}

extension FakeDeviceCatalog {
    /// A camera, a capture card and two microphones: what the snapshots and the whole-interface report show.
    static var sample: FakeDeviceCatalog {
        FakeDeviceCatalog(
            cameraList: [LiveDevice(id: "cam1", name: "Studio Camera", kind: .camera, isExternal: true,
                                    formats: [LiveFormat(width: 1920, height: 1080, frameRates: [24, 30, 60]), LiveFormat(width: 1280, height: 720, frameRates: [30, 60])]),
                         LiveDevice(id: "cam2", name: "HDMI Capture Card", kind: .camera, isExternal: true, formats: [LiveFormat(width: 1920, height: 1080, frameRates: [30])])],
            microphoneList: [LiveDevice(id: "mic1", name: "Studio Microphone", kind: .microphone, isExternal: true),
                             LiveDevice(id: "mic2", name: "Mac Studio Microphone", kind: .microphone, isBuiltIn: true)])
    }
}
