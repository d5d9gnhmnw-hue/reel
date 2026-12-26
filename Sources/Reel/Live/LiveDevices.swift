@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// What the sheet lists, and whether Reel may use it. The real one asks AVFoundation; the tests hand in a fake.
protocol LiveDeviceCatalog {
    func cameras() -> [LiveDevice]
    func microphones() -> [LiveDevice]
    /// Reads the permission without asking for it.
    func access(for kind: LiveSourceKind) -> LiveAccess
    /// Asks for it (the system shows its own question). Only ever called after the viewer pressed Open.
    func requestAccess(for kind: LiveSourceKind) async -> LiveAccess
    /// A backend for the request, or nil when the device is gone.
    func makeBackend(for request: LiveRequest) -> LiveCaptureBackend?
}

enum LiveAccess: Equatable, Sendable {
    case allowed, notAsked, denied, restricted

    /// The one sentence the sheet shows (empty when nothing needs saying).
    func sentence(for kind: LiveSourceKind) -> String {
        switch self {
        case .allowed, .notAsked: ""
        case .denied: LiveError.denied(kind).errorDescription ?? ""
        case .restricted: LiveError.restricted(kind).errorDescription ?? ""
        }
    }
}

struct SystemLiveDeviceCatalog: LiveDeviceCatalog {
    func cameras() -> [LiveDevice] {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera]
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
        return session.devices.filter { $0.isConnected && !$0.isSuspended }.map { device in
            // One entry for each range: joined, they would offer rates between two that the device does not have.
            let raw = device.formats.flatMap { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return format.videoSupportedFrameRateRanges.map { (Int(dims.width), Int(dims.height), $0.minFrameRate, $0.maxFrameRate) }
            }
            return LiveDevice(id: device.uniqueID, name: device.localizedName, kind: .camera, isExternal: device.deviceType == .external,
                              formats: LiveFormatList.formats(from: raw), isBuiltIn: device.deviceType == .builtInWideAngleCamera)
        }
    }

    func microphones() -> [LiveDevice] {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return session.devices.filter { $0.isConnected }.map {
            LiveDevice(id: $0.uniqueID, name: $0.localizedName, kind: .microphone, isExternal: $0.deviceType == .external, isBuiltIn: $0.deviceType == .microphone && $0.transportType == Self.builtInTransport)
        }
    }

    /// 'bltn': the transport type of the Mac's own hardware.
    static let builtInTransport: Int32 = 0x626C_746E

    func access(for kind: LiveSourceKind) -> LiveAccess {
        switch kind {
        case .screen: return CGPreflightScreenCaptureAccess() ? .allowed : .notAsked
        case .camera: return Self.map(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone: return Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
        }
    }

    static func map(_ status: AVAuthorizationStatus) -> LiveAccess {
        switch status {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .denied
        }
    }

    func requestAccess(for kind: LiveSourceKind) async -> LiveAccess {
        switch kind {
        case .screen:
            // The system picker is the permission for a screen or window; there is nothing to ask for here.
            return .allowed
        case .camera: _ = await AVCaptureDevice.requestAccess(for: .video)
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        return access(for: kind)
    }

    func makeBackend(for request: LiveRequest) -> LiveCaptureBackend? {
        switch request.kind {
        case .screen: return nil   // made by the screen picker, which holds the chosen content
        case .camera:
            guard let id = request.deviceID, let device = AVCaptureDevice(uniqueID: id) else { return nil }
            let audio = request.audioDeviceID.flatMap { AVCaptureDevice(uniqueID: $0) }
            return AVCaptureLiveBackend(video: device, audio: audio, request: request)
        case .microphone:
            guard let id = request.deviceID, let device = AVCaptureDevice(uniqueID: id) else { return nil }
            return AVCaptureLiveBackend(video: nil, audio: device, request: request)
        }
    }
}

/// Cameras, capture cards and microphones through one `AVCaptureSession`. Frames go to the display layer exactly as the device delivers them
/// (no conversion on the CPU); the sound is played by `AVCaptureAudioPreviewOutput`, which the system routes to the speakers itself.
final class AVCaptureLiveBackend: NSObject, LiveCaptureBackend, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let video: AVCaptureDevice?
    private let audio: AVCaptureDevice?
    private let request: LiveRequest
    private let queue = DispatchQueue(label: "reel.live.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "reel.live.capture.audio", qos: .userInitiated)
    private weak var handler: LiveBackendHandler?
    private var preview: AVCaptureAudioPreviewOutput?
    private var observers: [NSObjectProtocol] = []

    init(video: AVCaptureDevice?, audio: AVCaptureDevice?, request: LiveRequest) {
        self.video = video
        self.audio = audio
        self.request = request
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func start(handler: LiveBackendHandler) async throws -> LiveStartInfo {
        self.handler = handler
        var size = CGSize.zero
        var formatText = ""
        var audioText: String?
        session.beginConfiguration()
        if let video {
            let input: AVCaptureDeviceInput
            do { input = try AVCaptureDeviceInput(device: video) } catch { session.commitConfiguration(); throw LiveError.failed("Reel could not open \(video.localizedName): \(error.localizedDescription)") }
            guard session.canAddInput(input) else { session.commitConfiguration(); throw LiveError.failed("\(video.localizedName) is in use by another app.") }
            session.addInput(input)
            let chosen = Self.pickFormat(for: video, width: request.width, height: request.height, frameRate: request.frameRate)
            if let chosen {
                do {
                    try video.lockForConfiguration()
                    video.activeFormat = chosen
                    // Without one of its own that fits, the device keeps the rate it has.
                    if let duration = Self.frameDuration(for: request.frameRate, in: chosen.videoSupportedFrameRateRanges.map { ($0.minFrameDuration, $0.maxFrameDuration) }) {
                        video.activeVideoMinFrameDuration = duration
                        video.activeVideoMaxFrameDuration = duration
                    }
                    video.unlockForConfiguration()
                } catch {
                    // The device keeps its own format; the picture still works.
                }
            }
            let active = video.activeFormat
            let dims = CMVideoFormatDescriptionGetDimensions(active.formatDescription)
            size = CGSize(width: Int(dims.width), height: Int(dims.height))
            let rate = video.activeVideoMinFrameDuration.seconds > 0 ? 1 / video.activeVideoMinFrameDuration.seconds : 0
            let subtype = CMFormatDescriptionGetMediaSubType(active.formatDescription)
            formatText = "\(Int(dims.width)) × \(Int(dims.height)) · \(LiveFormatList.rateLabel((rate * 100).rounded() / 100)) · \(subtype.fourCCText)"
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { session.commitConfiguration(); throw LiveError.failed("The camera's picture could not be read.") }
            session.addOutput(output)
        }
        if let audio {
            let input: AVCaptureDeviceInput
            do { input = try AVCaptureDeviceInput(device: audio) } catch { session.commitConfiguration(); throw LiveError.failed("Reel could not open \(audio.localizedName): \(error.localizedDescription)") }
            if session.canAddInput(input) { session.addInput(input) }
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(output) { session.addOutput(output) }
            if request.monitorAudio {
                let monitor = AVCaptureAudioPreviewOutput()
                monitor.volume = 1
                if session.canAddOutput(monitor) { session.addOutput(monitor); preview = monitor }
            }
            audioText = audio.localizedName
        }
        session.commitConfiguration()
        let center = NotificationCenter.default
        for device in [video, audio].compactMap({ $0 }) {
            observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
                let soundOnly = self?.video != nil && device === self?.audio
                self?.handler?.backend(didFail: LiveError.disconnected(soundOnly: soundOnly))
            })
        }
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.handler?.backend(didFail: LiveError.failed(error?.localizedDescription ?? "The device stopped."))
        })
        // startRunning blocks until the device is open (up to a few seconds); never on the caller's thread.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [session] in
                session.startRunning()
                continuation.resume()
            }
        }
        guard session.isRunning else { throw LiveError.failed("The device did not start. It may be in use by another app.") }
        let name = request.title.isEmpty ? (video ?? audio)?.localizedName ?? "Capture" : request.title
        return LiveStartInfo(title: name, kind: request.kind, size: size, formatText: formatText, hasVideo: video != nil, hasAudio: audio != nil,
                             audioText: audioText, playsAudio: preview != nil)
    }

    func stop() {
        let session = session
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        handler = nil
        queue.async {
            if session.isRunning { session.stopRunning() }
        }
    }

    func setMonitor(volume: Float, muted: Bool) {
        preview?.volume = muted ? 0 : max(0, min(1, volume))
    }

    /// The format of the device that matches the size (and, within it, the frame rate), preferring uncompressed formats.
    static func pickFormat(for device: AVCaptureDevice, width: Int, height: Int, frameRate: Double) -> AVCaptureDevice.Format? {
        let preferred: Set<FourCharCode> = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                           kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_32BGRA,
                                           kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
        let sized = device.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return width <= 0 || (Int(d.width) == width && Int(d.height) == height)
        }
        let capable = sized.filter { f in frameRate <= 0 || f.videoSupportedFrameRateRanges.contains { frameRate >= $0.minFrameRate - 0.01 && frameRate <= $0.maxFrameRate + 0.01 } }
        let pool = capable.isEmpty ? sized : capable
        return pool.first { preferred.contains(CMFormatDescriptionGetMediaSubType($0.formatDescription)) } ?? pool.first
    }

    /// The time of one picture to ask for: that of the wanted rate, moved into the range of the format that has the rate. AVFoundation compares exactly and
    /// ends the app over a time outside every range, and a USB camera's "30" is 30.00003: a thirtieth of a second is outside. nil: ask for nothing.
    static func frameDuration(for rate: Double, in ranges: [(min: CMTime, max: CMTime)]) -> CMTime? {
        guard rate > 0 else { return nil }
        let wanted = CMTime(seconds: 1 / rate, preferredTimescale: 600_000)
        for range in ranges where range.min.isNumeric && range.max.isNumeric && range.min > .zero && range.max >= range.min {
            guard rate >= 1 / range.max.seconds - 0.01, rate <= 1 / range.min.seconds + 0.01 else { continue }
            return max(range.min, min(range.max, wanted))
        }
        return nil
    }

    // MARK: Delegates

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput { handler?.backend(didOutputAudio: sampleBuffer) } else { handler?.backend(didOutputVideo: sampleBuffer) }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { handler?.backendDidDropVideoFrame() }
    }
}
