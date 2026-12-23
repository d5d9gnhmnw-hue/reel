import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// A screen or one window through ScreenCaptureKit. The viewer chooses with the system's own picker (so Reel never lists windows itself and
/// never needs the screen recording question for the list); the frames arrive as IOSurface-backed 4:2:0 pixel buffers, which the display layer
/// shows without a copy. System sound is captured when asked for but never played back (it is already coming out of the speakers).
final class ScreenCaptureBackend: NSObject, LiveCaptureBackend, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// The chosen content: a filter from the picker, and a name for it.
    struct Selection: @unchecked Sendable {
        let filter: SCContentFilter
        let name: String
        /// Pixel size of the content.
        let size: CGSize
    }

    private let selection: Selection
    private let frameRate: Double
    private let includeSystemAudio: Bool
    private var stream: SCStream?
    private weak var handler: LiveBackendHandler?
    private let queue = DispatchQueue(label: "reel.live.screen", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "reel.live.screen.audio", qos: .userInitiated)

    init(selection: Selection, frameRate: Double, includeSystemAudio: Bool) {
        self.selection = selection
        self.frameRate = frameRate > 0 ? frameRate : 30
        self.includeSystemAudio = includeSystemAudio
    }

    /// The content's name and pixel size from what the picker returned.
    static func selection(from filter: SCContentFilter) -> Selection {
        let scale = CGFloat(max(1, filter.pointPixelScale))
        let rect = filter.contentRect
        var size = CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
        // Even sizes only: 4:2:0 frames cannot have an odd width or height.
        size = CGSize(width: max(2, floor(size.width / 2) * 2), height: max(2, floor(size.height / 2) * 2))
        var name = "Screen"
        if let window = filter.includedWindows.first {
            let app = window.owningApplication?.applicationName ?? ""
            let title = window.title ?? ""
            name = [app, title].filter { !$0.isEmpty }.joined(separator: " – ")
            if name.isEmpty { name = "Window" }
        } else if filter.includedDisplays.count > 1 {
            name = "Screens"
        } else if filter.includedDisplays.first != nil {
            name = "Screen"
        }
        return Selection(filter: filter, name: name, size: size)
    }

    func start(handler: LiveBackendHandler) async throws -> LiveStartInfo {
        self.handler = handler
        let config = SCStreamConfiguration()
        config.width = Int(selection.size.width)
        config.height = Int(selection.size.height)
        config.minimumFrameInterval = CMTime(seconds: 1 / frameRate, preferredTimescale: 600)
        // 4:2:0 is what the hardware encoders and the display layer take directly: half the memory traffic of BGRA.
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 5
        config.showsCursor = true
        if includeSystemAudio {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }
        let stream = SCStream(filter: selection.filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if includeSystemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
            try await stream.startCapture()
        } catch {
            throw Self.explain(error)
        }
        self.stream = stream
        let text = "\(Int(selection.size.width)) × \(Int(selection.size.height)) · \(LiveFormatList.rateLabel(frameRate)) · 420v"
        return LiveStartInfo(title: selection.name, kind: .screen, size: selection.size, formatText: text, hasVideo: true, hasAudio: includeSystemAudio,
                             audioText: includeSystemAudio ? "System sound · 48 kHz · 2 ch (captured, not played again)" : nil, playsAudio: false)
    }

    func stop() {
        handler = nil
        let stream = stream
        self.stream = nil
        Task { try? await stream?.stopCapture() }
    }

    func setMonitor(volume: Float, muted: Bool) {}

    static func explain(_ error: Error) -> LiveError {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain, ns.code == SCStreamError.userDeclined.rawValue { return .denied(.screen) }
        return .failed("Screen capture did not start: \(error.localizedDescription)")
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // Only frames that carry a picture: the stream also reports "nothing changed" and blank frames as samples.
            guard Self.isCompleteFrame(sampleBuffer) else { return }
            handler?.backend(didOutputVideo: sampleBuffer)
        case .audio:
            handler?.backend(didOutputAudio: sampleBuffer)
        default:
            break
        }
    }

    static func isCompleteFrame(_ sample: CMSampleBuffer) -> Bool {
        guard CMSampleBufferGetImageBuffer(sample) != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return false }
        return SCFrameStatus(rawValue: raw) == .complete
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        handler?.backend(didFail: Self.explain(error))
    }
}

/// The system picker for a screen or window. One shared picker; each request waits for one answer.
@MainActor
final class ScreenPicker: NSObject, SCContentSharingPickerObserver {
    static let shared = ScreenPicker()
    private var continuation: CheckedContinuation<ScreenCaptureBackend.Selection?, Never>?

    /// Shows the system picker and returns what the viewer chose (nil when they cancelled).
    func choose() async -> ScreenCaptureBackend.Selection? {
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else { return nil }
        // One question at a time: a second press while the picker is open ends the first.
        finish(nil)
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        configuration.excludedBundleIDs = [Bundle.main.bundleIdentifier ?? "local.reel"].filter { !$0.isEmpty }
        picker.defaultConfiguration = configuration
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.isActive = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            picker.present()
        }
    }

    private func finish(_ selection: ScreenCaptureBackend.Selection?) {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        let waiting = continuation
        continuation = nil
        waiting?.resume(returning: selection)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let selection = ScreenCaptureBackend.selection(from: filter)
        Task { @MainActor in self.finish(selection) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.finish(nil) }
    }
}
