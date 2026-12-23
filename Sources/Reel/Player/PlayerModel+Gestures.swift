import AppKit
import Foundation

/// What a gesture in progress started from.
struct GestureRuntime {
    var scrubOrigin = 0.0
    var scrubMoved = 0.0
    var volumeTarget = 0.0
    var zoomChanged = false
}

/// The player's side of the gestures (the arithmetic is in Models/GestureMath.swift and the event reading in Player/PlayerGestureRouter.swift).
/// Everything a gesture does goes through the same model calls as its keyboard and menu equivalent: Skip Back and Forward (arrows), Volume
/// Up and Down (arrows), View ▸ Zoom In / Out / Fit to Window / Fill Window, and Playback ▸ Previous / Next in Playlist.
extension PlayerModel {
    /// Starts a new open of a file: a gesture that was running belongs to the previous one and is dropped.
    func resetGestures() {
        gestureEpoch += 1
        gestureRuntime = GestureRuntime()
    }

    /// The pointer is over the control bar, the playlist panel, the statistics panel or a pill: those own their scrolling and clicks.
    var gestureBlocked: Bool { pointerIsOnControls || !gestureBlockers.isEmpty }

    /// `isHoveringControls`, unless the pointer has left the window. A window that opens under a resting pointer and then takes the size of its video can shrink
    /// away from it, and no "hover ended" comes until the mouse moves: the control bar would stay over the picture and scrolling would do nothing.
    var pointerIsOnControls: Bool {
        guard isHoveringControls else { return false }
        guard let window = windowController?.window else { return true }
        return window.frame.contains(Self.pointerLocation())
    }
    /// Where the pointer is on the screens. Tests give their own, so that the real mouse does not matter.
    static var pointerLocation: @MainActor () -> NSPoint = { NSEvent.mouseLocation }

    /// Messages while a gesture runs are not read out on every event (VoiceOver would never catch up); the end says it once.
    private func quietFlash(symbol: String, text: String) { flash(symbol: symbol, text: text, spoken: "", duration: 1.2) }

    // MARK: Seeking

    /// Starts a scrub from the playhead. False when one is already running (the timeline is being dragged) or there is nothing to scrub.
    func beginGestureScrub() -> Bool {
        guard hasMedia, duration > 0, !isScrubbing else { return false }
        beginScrub()
        gestureRuntime.scrubOrigin = currentTime
        gestureRuntime.scrubMoved = 0
        return true
    }

    func gestureScrub(by seconds: Double) {
        guard isScrubbing else { return }
        gestureRuntime.scrubMoved += seconds
        let target = GestureMath.scrubTarget(origin: gestureRuntime.scrubOrigin, moved: gestureRuntime.scrubMoved, duration: duration)
        scrub(to: target)
        let moved = target - gestureRuntime.scrubOrigin
        let offset = (moved < 0 ? "−" : "+") + TimeFormatting.clock(abs(moved))
        quietFlash(symbol: moved < 0 ? "backward.fill" : "forward.fill", text: "\(TimeFormatting.clock(target, forceHours: duration >= 3600))  \(offset)")
    }

    /// The fingers lifted: one exact seek to where the scrub ended (or, cancelled, back to where it began).
    func endGestureScrub(commit: Bool) {
        guard isScrubbing else { return }
        if commit {
            endScrub()
            Announcer.post(TimeFormatting.clock(scrubTime, forceHours: duration >= 3600))
        } else {
            cancelScrub(to: gestureRuntime.scrubOrigin)
        }
    }

    // MARK: Volume

    func beginGestureVolume() {
        gestureRuntime.volumeTarget = effectiveVolume
    }

    /// The target is kept as a continuous number: the volume itself snaps to 100 % and rounds to a thousandth, so small steps would otherwise stick there.
    func gestureVolume(by delta: Double) {
        gestureRuntime.volumeTarget = min(Self.maxVolume, max(0, gestureRuntime.volumeTarget + delta))
        volume = min(Self.clampedVolume(gestureRuntime.volumeTarget), volumeCeiling)
        quietFlash(symbol: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", text: Self.volumeText(volume))
    }

    func endGestureVolume() {
        Announcer.post("Volume \(Self.volumeText(effectiveVolume))")
    }

    // MARK: Zoom

    /// A pinch moved the zoom to `steps` (Framing's 5 % steps).
    func setGestureZoom(steps: Int) {
        guard canChangeFraming else { return }
        let clamped = Framing.clamped(steps)
        guard clamped != framing.zoomSteps else { return }
        var next = framing
        next.zoomSteps = clamped
        framing = next
        gestureRuntime.zoomChanged = true
        quietFlash(symbol: "plus.magnifyingglass", text: "Zoom \(framing.zoomPercent)%")
    }

    /// The fingers lifted: the zoom is remembered with the file (and the folder) and said once.
    func finishGestureZoom() {
        guard gestureRuntime.zoomChanged else { return }
        gestureRuntime.zoomChanged = false
        rememberFraming()
        Announcer.post("Zoom \(framing.zoomPercent)%")
    }
}
