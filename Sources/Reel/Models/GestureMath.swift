import CoreGraphics
import Foundation

/// Trackpad and wheel gestures over the video, as pure arithmetic: how far a finger moved becomes seconds, volume, zoom steps or a
/// playlist step. Nothing here touches AppKit or the player; the router (Player/PlayerGestureRouter.swift) turns events into these
/// samples and the model applies what comes back, so every rule is covered by table tests without a trackpad.
///
/// Directions are the physical ones: fingers (or the wheel) moving right or up are "right" and "up", whatever the "natural scrolling"
/// setting says. AppKit reports the content's movement: with natural scrolling on, fingers moving right give a positive horizontal delta
/// and fingers moving up a negative vertical one; with it off both signs flip. `isInvertedFromDevice` is that setting as the event carries it.
enum GestureMath {
    /// The phases of a scroll event, as the trackpad sends them (a mouse wheel has none).
    enum Phase: Equatable { case none, mayBegin, began, changed, stationary, ended, cancelled }

    /// One scroll event, reduced to what the rules need.
    struct ScrollSample: Equatable {
        var deltaX: Double
        var deltaY: Double
        /// A trackpad or Magic Mouse (points); false for a wheel (lines).
        var precise: Bool
        var phase: Phase
        /// The event is part of the coasting after the fingers lifted.
        var isMomentum: Bool
        var isInvertedFromDevice: Bool

        /// Fingers or wheel moving right (positive) or left (negative).
        var physicalRight: Double { isInvertedFromDevice ? deltaX : -deltaX }
        /// Fingers or wheel moving up (positive) or down (negative).
        var physicalUp: Double { isInvertedFromDevice ? -deltaY : deltaY }
    }

    // MARK: Seeking

    /// Seconds of video for one point of finger travel. Longer videos move faster so a swipe can cross a film as well as an episode:
    /// 0.4 s per point up to half an hour, growing with the square root of the length, never below 0.25 or above 1.5.
    static func secondsPerPoint(duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0.4 }
        return min(1.5, max(0.25, 0.4 * (duration / 1800).squareRoot()))
    }

    /// Seconds a wheel's sideways click moves: always this many, whatever the number of lines in the event (a fast or accelerated wheel
    /// sends several lines at once, and shift plus a vertical wheel arrives as sideways lines too).
    static let wheelSeekStep = 5.0

    /// Seconds to move for a horizontal scroll: points for a trackpad (or Magic Mouse), one fixed step per event for a notched wheel.
    static func seekSeconds(physicalRight: Double, precise: Bool, duration: Double) -> Double {
        guard physicalRight.isFinite else { return 0 }
        if precise { return physicalRight * secondsPerPoint(duration: duration) }
        return physicalRight > 0 ? wheelSeekStep : (physicalRight < 0 ? -wheelSeekStep : 0)
    }

    /// The place a scrub ends at: the starting time plus everything moved, kept inside the video.
    static func scrubTarget(origin: Double, moved: Double, duration: Double) -> Double {
        let raw = origin + moved
        guard duration.isFinite, duration > 0 else { return max(0, raw) }
        return min(max(0, raw), duration)
    }

    // MARK: Volume

    /// Change of the volume (1 is 100 %) for a vertical scroll: 250 points of finger travel are the whole 0 to 100 % range; a wheel
    /// notch is one arrow-key step (5 %), capped at 20 % per event.
    static func volumeDelta(physicalUp: Double, precise: Bool) -> Double {
        guard physicalUp.isFinite else { return 0 }
        if precise { return physicalUp * 0.004 }
        return min(0.2, max(-0.2, physicalUp * 0.05))
    }

    // MARK: Pinch

    /// Inside this distance of 100 % the zoom sticks to exactly 100 %.
    static let snapDistance = 0.06

    /// The zoom step (Framing's 5 % steps, 50 to 300 %) for a continuous pinch factor, with the snap at 100 %.
    static func zoomSteps(forFactor factor: Double) -> Int {
        guard factor.isFinite else { return 0 }
        let clamped = min(3.0, max(0.5, factor))
        if abs(clamped - 1) < snapDistance { return 0 }
        return Framing.clamped(Int(((clamped - 1) / Framing.zoomStepSize).rounded()))
    }

    /// The pinch factor after one more magnification event (`magnification` is the change since the previous event: +0.1 is 10 % bigger).
    static func pinched(_ factor: Double, by magnification: Double) -> Double {
        guard magnification.isFinite else { return factor }
        return min(3.0, max(0.5, factor * (1 + max(-0.9, min(magnification, 3)))))
    }

    // MARK: Swipe

    enum PlaylistStep: Equatable { case previous, next }

    /// A swipe event's horizontal delta: AppKit sends +1 for a swipe to the left and -1 for a swipe to the right. Left goes on, right goes back.
    static func playlistStep(swipeDeltaX: Double) -> PlaylistStep? {
        if swipeDeltaX > 0 { return .next }
        if swipeDeltaX < 0 { return .previous }
        return nil
    }

    // MARK: A scroll gesture from first touch to lift

    /// One scroll gesture: it picks an axis from its first movement and keeps it (a diagonal wobble never turns a seek into a volume change),
    /// ignores the coasting after the fingers lift, and never starts in the middle: whether it may run is decided when the fingers touch
    /// down, so a gesture that began over the control bar stays refused until the fingers lift, wherever the pointer is later.
    struct ScrollGesture {
        enum Axis: Equatable { case horizontal, vertical }

        enum Step: Equatable {
            case ignore
            /// A mouse wheel notch: one self-contained action.
            case discrete(axis: Axis, physicalRight: Double, physicalUp: Double)
            case begin(axis: Axis, physicalRight: Double, physicalUp: Double)
            case update(axis: Axis, physicalRight: Double, physicalUp: Double)
            case end(axis: Axis)
            case cancel(axis: Axis)
        }

        private enum State: Equatable { case idle, armed, rejected, running(Axis) }
        private var state = State.idle

        var isActive: Bool { if case .running = state { true } else { false } }
        var axis: Axis? { if case .running(let a) = state { a } else { nil } }

        /// `allowed` is asked once per gesture, as the fingers touch down (whether the pointer is over something that owns scrolling, whether a
        /// text field has focus, whether this switch is on); once a gesture runs it is not asked again.
        mutating func accept(_ s: ScrollSample, allowed: () -> Bool) -> Step {
            // Coasting after the lift never moves anything: the gesture already ended with the lift.
            if s.isMomentum { return .ignore }
            let moving = s.deltaX != 0 || s.deltaY != 0
            switch s.phase {
            case .none:
                // A wheel (or a device without phases): one notch, one action, on the stronger axis.
                guard moving, allowed() else { return .ignore }
                return .discrete(axis: abs(s.deltaX) > abs(s.deltaY) ? .horizontal : .vertical, physicalRight: s.physicalRight, physicalUp: s.physicalUp)
            case .mayBegin:
                state = allowed() ? .armed : .rejected
                return .ignore
            case .began:
                if case .running = state { state = .idle }   // the end of the last one was missed: start over
                if state == .idle { state = allowed() ? .armed : .rejected }
                return moveIfArmed(s, moving: moving)
            case .changed, .stationary:
                if case .running(let axis) = state {
                    return .update(axis: axis, physicalRight: axis == .horizontal ? s.physicalRight : 0, physicalUp: axis == .vertical ? s.physicalUp : 0)
                }
                return moveIfArmed(s, moving: moving)
            case .ended, .cancelled:
                defer { state = .idle }
                guard case .running(let axis) = state else { return .ignore }
                return s.phase == .ended ? .end(axis: axis) : .cancel(axis: axis)
            }
        }

        private mutating func moveIfArmed(_ s: ScrollSample, moving: Bool) -> Step {
            guard state == .armed, moving else { return .ignore }
            let axis: Axis = abs(s.deltaX) > abs(s.deltaY) ? .horizontal : .vertical
            state = .running(axis)
            return .begin(axis: axis, physicalRight: s.physicalRight, physicalUp: s.physicalUp)
        }

        mutating func reset() { state = .idle }
    }
}
