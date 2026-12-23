import AppKit

/// Reads the trackpad's and wheel's events for one player window and turns them into model calls (see GestureMath.swift for the rules and
/// PlayerModel+Gestures.swift for what each call does). The window's local event monitor hands every scroll, pinch, smart-magnify and swipe
/// event here first; an event that was used is consumed, anything else goes on as before.
@MainActor
final class PlayerGestureRouter {
    private weak var model: PlayerModel?
    private var scroll = GestureMath.ScrollGesture()
    private var pinchFactor = 1.0
    private var pinching = false
    private var pinchRefused = false
    /// The model's open count when the gesture in progress began: another file in between (a playlist moving on) ends the gesture here.
    private var scrollEpoch = 0
    private var pinchEpoch = 0

    /// What the window knows that the event does not say.
    struct Context {
        var isKeyWindow = true
        /// A text field or text view is being edited.
        var isTextEditing = false
        /// A mouse button is down (a window drag, a scrubber drag): the gesture never fights it.
        var mouseButtonsDown = false
    }

    init(model: PlayerModel) { self.model = model }

    /// Whether anything here may start now: media is playing in this window, no sheet is up, the pointer is not over the control bar or a
    /// panel, nobody is typing or dragging.
    private func allowed(_ context: Context) -> Bool {
        guard let model, model.hasMedia, !model.isPresentingSheet, !model.gestureBlocked, !model.isScrubbing else { return false }
        return context.isKeyWindow && !context.isTextEditing && !context.mouseButtonsDown
    }

    static func sample(from event: NSEvent) -> GestureMath.ScrollSample {
        let phase: GestureMath.Phase
        if event.phase.contains(.mayBegin) { phase = .mayBegin }
        else if event.phase.contains(.began) { phase = .began }
        else if event.phase.contains(.changed) { phase = .changed }
        else if event.phase.contains(.stationary) { phase = .stationary }
        else if event.phase.contains(.ended) { phase = .ended }
        else if event.phase.contains(.cancelled) { phase = .cancelled }
        else { phase = .none }
        return GestureMath.ScrollSample(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas,
                                        phase: phase, isMomentum: !event.momentumPhase.isEmpty, isInvertedFromDevice: event.isDirectionInvertedFromDevice)
    }

    /// True when the event was used and must not go any further.
    func handle(_ event: NSEvent, context: Context) -> Bool {
        guard let model else { return false }
        let prefs = model.preferences
        switch event.type {
        case .scrollWheel:
            return handleScroll(Self.sample(from: event), model: model, context: context)
        case .magnify:
            guard prefs.gesturePinchZoom || pinching else { return false }
            return handleMagnify(phase: event.phase, magnification: Double(event.magnification), model: model, context: context)
        case .smartMagnify:
            return smartMagnify(model: model, context: context)
        case .swipe:
            return swipe(deltaX: Double(event.deltaX), model: model, context: context)
        default:
            return false
        }
    }

    /// A two-finger double tap: Fit and Fill swap.
    func smartMagnify(model: PlayerModel, context: Context) -> Bool {
        guard model.preferences.gestureSmartMagnify, allowed(context), model.canChangeFraming else { return false }
        model.setFramingMode(model.framing.mode == .fit ? .fill : .fit)
        return true
    }

    /// A three-finger (or page) swipe: the previous or next video of the playlist.
    func swipe(deltaX: Double, model: PlayerModel, context: Context) -> Bool {
        guard model.preferences.gestureSwipePlaylist, allowed(context), let step = GestureMath.playlistStep(swipeDeltaX: deltaX) else { return false }
        if step == .next { model.openNext() } else { model.openPrevious() }
        return true
    }

    func handleScroll(_ sample: GestureMath.ScrollSample, model: PlayerModel, context: Context) -> Bool {
        let prefs = model.preferences
        // A gesture that began on another file does not go on into this one (its target, volume start and zoom belong to the old video).
        if scroll.isActive, scrollEpoch != model.gestureEpoch { scroll.reset() }
        let step = scroll.accept(sample) { allowed(context) && (prefs.gestureSeek || prefs.gestureVolume) }
        if scroll.isActive || sample.phase == .began { scrollEpoch = model.gestureEpoch }
        switch step {
        case .ignore:
            return false
        case .discrete(let axis, let right, let up):
            if axis == .horizontal, prefs.gestureSeek {
                // A stream of unknown length cannot be moved through: the click does nothing and says nothing.
                guard model.duration > 0 else { return false }
                model.seek(by: GestureMath.seekSeconds(physicalRight: right, precise: sample.precise, duration: model.duration))
                return true
            }
            if axis == .vertical, prefs.gestureVolume {
                model.adjustVolume(by: GestureMath.volumeDelta(physicalUp: up, precise: sample.precise))
                return true
            }
            return false
        case .begin(let axis, let right, let up):
            if axis == .horizontal {
                guard prefs.gestureSeek, model.beginGestureScrub() else { return false }
                model.gestureScrub(by: GestureMath.seekSeconds(physicalRight: right, precise: sample.precise, duration: model.duration))
                return true
            }
            guard prefs.gestureVolume else { return false }
            model.beginGestureVolume()
            model.gestureVolume(by: GestureMath.volumeDelta(physicalUp: up, precise: sample.precise))
            return true
        case .update(let axis, let right, let up):
            if axis == .horizontal {
                guard model.isScrubbing, prefs.gestureSeek else { return false }
                model.gestureScrub(by: GestureMath.seekSeconds(physicalRight: right, precise: sample.precise, duration: model.duration))
                return true
            }
            guard prefs.gestureVolume else { return false }
            model.gestureVolume(by: GestureMath.volumeDelta(physicalUp: up, precise: sample.precise))
            return true
        case .end(let axis):
            if axis == .horizontal { guard model.isScrubbing else { return false }; model.endGestureScrub(commit: true); return true }
            guard prefs.gestureVolume else { return false }
            model.endGestureVolume()
            return true
        case .cancel(let axis):
            if axis == .horizontal { guard model.isScrubbing else { return false }; model.endGestureScrub(commit: false); return true }
            return false
        }
    }

    func handleMagnify(phase: NSEvent.Phase, magnification: Double, model: PlayerModel, context: Context) -> Bool {
        if pinching, pinchEpoch != model.gestureEpoch { pinching = false }
        if phase.contains(.began) || phase.contains(.mayBegin) {
            pinching = false
            pinchEpoch = model.gestureEpoch
            pinchRefused = !(model.preferences.gesturePinchZoom && allowed(context) && model.canChangeFraming)
            guard !pinchRefused else { return false }
            pinching = true
            pinchFactor = model.framing.zoomFactor
            if phase.contains(.began) { applyPinch(magnification, model: model) }
            return true
        }
        guard pinching else { return false }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            pinching = false
            model.finishGestureZoom()
            return true
        }
        applyPinch(magnification, model: model)
        return true
    }

    private func applyPinch(_ magnification: Double, model: PlayerModel) {
        pinchFactor = GestureMath.pinched(pinchFactor, by: magnification)
        model.setGestureZoom(steps: GestureMath.zoomSteps(forFactor: pinchFactor))
    }
}
