import AVFoundation
import AVKit
import Foundation

/// What this class needs of AVKit's controller (tests stand in their own: the real one opens a window on the screen).
@MainActor
protocol PictureInPictureControlling: AnyObject {
    var isPictureInPictureActive: Bool { get }
    var isPictureInPicturePossible: Bool { get }
    func startPictureInPicture()
    func stopPictureInPicture()
    func invalidatePlaybackState()
}

extension AVPictureInPictureController: PictureInPictureControlling {}

/// Picture in Picture for either engine: AVPlayerLayer directly, the sample
/// buffer layer through the playback delegate.
@MainActor
final class PictureInPicture: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var model: PlayerModel?
    private var controller: (any PictureInPictureControlling)?
    private weak var attachedEngine: (any PlaybackEngine)?
    var isSupported: () -> Bool = { AVPictureInPictureController.isPictureInPictureSupported() }
    /// Makes the controller for an engine's layer.
    lazy var makeController: (any PlaybackEngine) -> (any PictureInPictureControlling)? = { [unowned self] in makeSystemController(for: $0) }

    /// The engine's layer shows a picture and knows where. On a sample buffer layer without one, AVKit divides by its size of zero when the
    /// small window starts and brings the whole app down ("Invalid view geometry: x is NaN"); a file that has just opened is in that state.
    var hasPicture: (any PlaybackEngine) -> Bool = { engine in
        guard let layer = (engine as? HybridEngine)?.displayLayer else { return true }
        guard layer.isReadyForDisplay else { return false }
        guard layer.responds(to: NSSelectorFromString("videoRect")), let rect = layer.value(forKey: "videoRect") as? CGRect else { return true }
        return rect.width > 0 && rect.height > 0
    }

    init(model: PlayerModel) {
        self.model = model
    }

    private var startTask: Task<Void, Never>?
    /// The small window was up when its engine went away: it comes back on the next one.
    private var resume = false
    private var watching = false
    /// When the small window was last asked for: AVKit calls it active only a moment later, and until then it counts as up.
    private var askedAt: ContinuousClock.Instant?

    var isAvailable: Bool {
        prepare()
        return controller?.isPictureInPicturePossible ?? false
    }

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    /// The small window is up, or on its way: the film opened next goes into it.
    var isWanted: Bool { resume || startTask != nil || isActive || justAsked }

    private var justAsked: Bool { askedAt.map { $0.duration(to: .now) < .seconds(1) } ?? false }

    func toggle() {
        // Pressed again while it was still on the way: that is the "off".
        if resume || startTask != nil { resume = false; cancelStart(); return }
        prepare()
        guard let controller else { return }
        if controller.isPictureInPictureActive { askedAt = nil; controller.stopPictureInPicture() } else { start(controller) }
    }

    /// The engine is about to be shut down. Asked before that, not after: an emptied player may already have taken the small window with it.
    func engineWillClose() {
        guard let controller else { return }
        // Another file has another layer: the small window of the old one would keep its last picture.
        let stillOnItsWay = justAsked
        askedAt = nil
        if controller.isPictureInPictureActive || startTask != nil || stillOnItsWay {
            resume = true
            cancelStart()
            controller.stopPictureInPicture()
        }
        self.controller = nil
        attachedEngine = nil
    }

    /// A seek: the small window asks again where playback is.
    func playbackJumped() { controller?.invalidatePlaybackState() }

    private func prepare() {
        guard let model, let engine = model.engine, isSupported() else { return }
        if attachedEngine === engine, controller != nil { return }
        attachedEngine = engine
        controller = makeController(engine)
        if !watching { watching = true; watch() }
    }

    /// A controller that has just been made is often not ready yet, and starting it then does nothing at all.
    private func start(_ controller: any PictureInPictureControlling) {
        cancelStart()
        if canStart(controller) { ask(controller); return }
        startTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                if canStart(controller) {
                    startTask = nil
                    ask(controller)
                    return
                }
            }
            self?.startTask = nil
            self?.model?.flash(symbol: "pip.exit", text: "Picture in Picture could not start")
        }
    }

    private func ask(_ controller: any PictureInPictureControlling) {
        askedAt = .now
        controller.startPictureInPicture()
    }

    private func canStart(_ controller: any PictureInPictureControlling) -> Bool {
        controller.isPictureInPicturePossible && model?.engine.map(hasPicture) == true
    }

    private func cancelStart() {
        startTask?.cancel()
        startTask = nil
    }

    // MARK: Following the player

    private func watch() {
        guard let model else { return }
        withObservationTracking {
            _ = model.engine
            _ = model.status
            _ = model.isPlaying
            _ = model.duration
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watch()
                self.playerChanged()
            }
        }
    }

    private func playerChanged() {
        guard let model else { return }
        if controller != nil, model.engine !== attachedEngine { engineWillClose() }
        controller?.invalidatePlaybackState()
        guard resume else { return }
        if case .failed = model.status { resume = false; return }
        if model.status == .empty { resume = false; return }
        guard model.status == .ready, model.engine != nil else { return }
        resume = false
        guard model.canPictureInPicture else { return }
        prepare()
        if let controller { start(controller) }
    }

    private func makeSystemController(for engine: any PlaybackEngine) -> (any PictureInPictureControlling)? {
        var made: AVPictureInPictureController?
        if let native = engine as? NativeEngine {
            made = AVPictureInPictureController(playerLayer: native.playerLayer)
        } else if let hybrid = engine as? HybridEngine {
            hybrid.markDisplayLayerTainted()   // the controller keeps the layer; it must not be reused for another file
            made = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: hybrid.displayLayer, playbackDelegate: self))
        }
        made?.delegate = self
        return made
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { (attachedEngine as? NativeEngine)?.pictureInPictureChanged(true) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { (attachedEngine as? NativeEngine)?.pictureInPictureChanged(false) }
    }

    /// The small window's return button: a minimized player window comes back, or the sound would go on with no picture anywhere.
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            // `resume` is set when Reel itself stops it for the next file.
            if !resume, let window = model?.windowController?.window, window.isMiniaturized { window.deminiaturize(nil) }
        }
        completionHandler(true)
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error) {
        MainActor.assumeIsolated {
            askedAt = nil
            (attachedEngine as? NativeEngine)?.pictureInPictureChanged(false)
            LogStore.shared.record(.warning, "Picture in Picture", "Could not start: " + error.localizedDescription)
            model?.flash(symbol: "pip.exit", text: "Picture in Picture could not start")
        }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated { playing ? model?.play() : model?.pause() }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated {
            let duration = model?.duration ?? 0
            return CMTimeRange(start: .zero, duration: duration > 0 ? CMTime(seconds: duration, preferredTimescale: 90_000) : .positiveInfinity)
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { !(model?.isPlaying ?? false) }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated { model?.seek(by: skipInterval.seconds) }
        completionHandler()
    }
}
