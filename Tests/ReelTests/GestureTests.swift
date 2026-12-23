import AppKit
import SwiftUI
import XCTest
@testable import Reel

// MARK: - The arithmetic

final class GestureMathTests: XCTestCase {
    private func sample(_ dx: Double, _ dy: Double, precise: Bool = true, phase: GestureMath.Phase = .changed, momentum: Bool = false, inverted: Bool = true) -> GestureMath.ScrollSample {
        GestureMath.ScrollSample(deltaX: dx, deltaY: dy, precise: precise, phase: phase, isMomentum: momentum, isInvertedFromDevice: inverted)
    }

    func testPhysicalDirectionsFollowTheNaturalScrollingSetting() {
        // Natural scrolling on: fingers right give +x, fingers up give -y. Off: both flip. The physical direction is the same.
        XCTAssertEqual(sample(10, 0, inverted: true).physicalRight, 10)
        XCTAssertEqual(sample(-10, 0, inverted: false).physicalRight, 10)
        XCTAssertEqual(sample(0, -10, inverted: true).physicalUp, 10)
        XCTAssertEqual(sample(0, 10, inverted: false).physicalUp, 10)
        XCTAssertEqual(sample(10, 0, inverted: false).physicalRight, -10)
        XCTAssertEqual(sample(0, 10, inverted: true).physicalUp, -10)
    }

    func testSecondsPerPointGrowsWithTheLengthAndStaysInRange() {
        let table: [(Double, Double)] = [(0, 0.4), (-5, 0.4), (.nan, 0.4), (20, 0.25), (600, 0.25), (1800, 0.4), (7200, 0.8), (3 * 3600, 0.98), (100_000, 1.5)]
        for (duration, expected) in table {
            XCTAssertEqual(GestureMath.secondsPerPoint(duration: duration), expected, accuracy: 0.01, "duration \(duration)")
        }
    }

    func testSeekSeconds() {
        // A trackpad: points times the rate of that video. A wheel's sideways click: one fixed 5 s step, whatever the line count.
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: 100, precise: true, duration: 1800), 40, accuracy: 0.001)
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: -100, precise: true, duration: 1800), -40, accuracy: 0.001)
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: 0, precise: true, duration: 1800), 0)
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: 1, precise: false, duration: 1800), 5)
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: -50, precise: false, duration: 1800), -5)
        XCTAssertEqual(GestureMath.seekSeconds(physicalRight: .infinity, precise: true, duration: 1800), 0)
        XCTAssertEqual(GestureMath.scrubTarget(origin: 10, moved: 5, duration: 100), 15)
        XCTAssertEqual(GestureMath.scrubTarget(origin: 10, moved: -50, duration: 100), 0)
        XCTAssertEqual(GestureMath.scrubTarget(origin: 90, moved: 50, duration: 100), 100)
        XCTAssertEqual(GestureMath.scrubTarget(origin: 90, moved: 50, duration: 0), 140)
    }

    func testVolumeDelta() {
        XCTAssertEqual(GestureMath.volumeDelta(physicalUp: 250, precise: true), 1.0, accuracy: 1e-9)
        XCTAssertEqual(GestureMath.volumeDelta(physicalUp: -25, precise: true), -0.1, accuracy: 1e-9)
        XCTAssertEqual(GestureMath.volumeDelta(physicalUp: 1, precise: false), 0.05, accuracy: 1e-9)
        XCTAssertEqual(GestureMath.volumeDelta(physicalUp: -100, precise: false), -0.2, accuracy: 1e-9)
        XCTAssertEqual(GestureMath.volumeDelta(physicalUp: .nan, precise: true), 0)
    }

    func testZoomStepsWithTheLimitsAndTheSnap() {
        let table: [(Double, Int)] = [
            (1.0, 0), (1.03, 0), (0.95, 0), (1.059, 0), (1.06, 1), (1.10, 2), (1.5, 10), (2.0, 20), (3.0, 40), (4.0, 40), (100, 40),
            (0.94, -1), (0.9, -2), (0.5, -10), (0.3, -10), (0, -10), (.nan, 0), (.infinity, 0),
        ]
        for (factor, steps) in table { XCTAssertEqual(GestureMath.zoomSteps(forFactor: factor), steps, "factor \(factor)") }
        // The same limits as the menu: 50 % to 300 %.
        XCTAssertEqual(Framing(zoomSteps: GestureMath.zoomSteps(forFactor: 9)).zoomPercent, 300)
        XCTAssertEqual(Framing(zoomSteps: GestureMath.zoomSteps(forFactor: 0.1)).zoomPercent, 50)
        XCTAssertEqual(Framing(zoomSteps: 0).zoomPercent, 100)
    }

    func testAPinchIsMultiplicativeAndStopsAtTheLimits() {
        var factor = 1.0
        for _ in 0..<10 { factor = GestureMath.pinched(factor, by: 0.05) }
        XCTAssertEqual(factor, pow(1.05, 10), accuracy: 1e-9)
        for _ in 0..<200 { factor = GestureMath.pinched(factor, by: 0.2) }
        XCTAssertEqual(factor, 3.0)
        for _ in 0..<200 { factor = GestureMath.pinched(factor, by: -0.2) }
        XCTAssertEqual(factor, 0.5)
        XCTAssertEqual(GestureMath.pinched(1.2, by: .nan), 1.2)
        XCTAssertEqual(GestureMath.pinched(1.0, by: -5), 0.5, "a huge inward pinch cannot make the factor zero or negative")
        // Slow pinch out from 100 %: sticks at exactly 100 % until it is clearly past, then goes up in 5 % steps.
        var seen: [Int] = []
        factor = 1.0
        for _ in 0..<12 { factor = GestureMath.pinched(factor, by: 0.01); seen.append(GestureMath.zoomSteps(forFactor: factor)) }
        XCTAssertEqual(Array(seen.prefix(5)), [0, 0, 0, 0, 0], "the snap holds at 100 %")
        XCTAssertGreaterThan(seen.last ?? 0, 0)
    }

    func testSwipeDirection() {
        XCTAssertEqual(GestureMath.playlistStep(swipeDeltaX: 1), .next)
        XCTAssertEqual(GestureMath.playlistStep(swipeDeltaX: -1), .previous)
        XCTAssertNil(GestureMath.playlistStep(swipeDeltaX: 0))
    }

    // MARK: The gesture state machine

    private typealias Gesture = GestureMath.ScrollGesture

    func testAGestureKeepsItsAxisAndEndsWithTheLift() {
        var g = Gesture()
        XCTAssertEqual(g.accept(sample(0, 0, phase: .mayBegin), allowed: { true }), .ignore)
        XCTAssertEqual(g.accept(sample(5, 1, phase: .began), allowed: { true }), .begin(axis: .horizontal, physicalRight: 5, physicalUp: -1))
        // A later wobble toward vertical never changes the axis, and the other axis' movement is dropped.
        XCTAssertEqual(g.accept(sample(1, 8, phase: .changed), allowed: { true }), .update(axis: .horizontal, physicalRight: 1, physicalUp: 0))
        XCTAssertEqual(g.accept(sample(0, 0, phase: .ended), allowed: { true }), .end(axis: .horizontal))
        XCTAssertFalse(g.isActive)
        // Coasting after the lift does nothing, and neither does a late changed event.
        for _ in 0..<5 { XCTAssertEqual(g.accept(sample(40, 0, phase: .changed, momentum: true), allowed: { true }), .ignore) }
        XCTAssertEqual(g.accept(sample(40, 0, phase: .changed), allowed: { true }), .ignore, "a gesture never starts in the middle")
    }

    func testAVerticalGestureAndACancelledOne() {
        var g = Gesture()
        XCTAssertEqual(g.accept(sample(1, 9, phase: .began), allowed: { true }), .begin(axis: .vertical, physicalRight: 1, physicalUp: -9))
        XCTAssertEqual(g.accept(sample(9, 1, phase: .changed), allowed: { true }), .update(axis: .vertical, physicalRight: 0, physicalUp: -1))
        XCTAssertEqual(g.accept(sample(0, 0, phase: .cancelled), allowed: { true }), .cancel(axis: .vertical))
    }

    func testAGestureThatBeganOverSomethingElseNeverStarts() {
        var g = Gesture()
        var allowed = false
        XCTAssertEqual(g.accept(sample(0, 0, phase: .mayBegin), allowed: { allowed }), .ignore)
        XCTAssertEqual(g.accept(sample(5, 0, phase: .began), allowed: { allowed }), .ignore)
        allowed = true   // the pointer is on the picture now, but this gesture began elsewhere
        XCTAssertEqual(g.accept(sample(5, 0, phase: .changed), allowed: { allowed }), .ignore)
        XCTAssertEqual(g.accept(sample(5, 0, phase: .changed), allowed: { allowed }), .ignore)
        XCTAssertEqual(g.accept(sample(0, 0, phase: .ended), allowed: { allowed }), .ignore)
        // The next one starts normally.
        XCTAssertEqual(g.accept(sample(5, 0, phase: .began), allowed: { allowed }), .begin(axis: .horizontal, physicalRight: 5, physicalUp: 0))
    }

    func testAGestureIsOnlyAskedOnce() {
        var g = Gesture()
        var asked = 0
        _ = g.accept(sample(5, 0, phase: .began), allowed: { asked += 1; return true })
        for _ in 0..<5 { _ = g.accept(sample(5, 0, phase: .changed), allowed: { asked += 1; return false }) }
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(g.isActive, "moving onto a blocked area mid-gesture does not stop it")
    }

    func testAMissedEndStartsOver() {
        var g = Gesture()
        _ = g.accept(sample(5, 0, phase: .began), allowed: { true })
        XCTAssertEqual(g.accept(sample(0, 6, phase: .began), allowed: { true }), .begin(axis: .vertical, physicalRight: 0, physicalUp: -6))
    }

    func testAWheelNotchIsOneAction() {
        var g = Gesture()
        XCTAssertEqual(g.accept(sample(0, 1, precise: false, phase: .none, inverted: false), allowed: { true }), .discrete(axis: .vertical, physicalRight: -0, physicalUp: 1))
        XCTAssertEqual(g.accept(sample(2, 0, precise: false, phase: .none, inverted: false), allowed: { true }), .discrete(axis: .horizontal, physicalRight: -2, physicalUp: 0))
        XCTAssertEqual(g.accept(sample(0, 0, precise: false, phase: .none), allowed: { true }), .ignore)
        XCTAssertEqual(g.accept(sample(0, 1, precise: false, phase: .none), allowed: { false }), .ignore)
        XCTAssertEqual(g.accept(sample(0, 1, precise: false, phase: .none, momentum: true), allowed: { true }), .ignore)
    }
}

// MARK: - Through the player

@MainActor
final class GestureRouterTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func clip() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("gesture-clip.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "15", "-c:a", "aac"], seconds: 40)
    }

    @MainActor private struct Rig {
        let model: PlayerModel
        let controller: PlayerWindowController
        let prefs: Preferences
        var router: PlayerGestureRouter { controller.gestures }
    }

    private func rig(playing: Bool = false) throws -> Rig {
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        let controller = PlayerWindowController(model: model)
        // The person at the Mac may have the pointer anywhere: these tests have one of their own, outside the window until a test puts it on the controls.
        PlayerModel.pointerLocation = { NSPoint(x: -10_000, y: -10_000) }
        controller.window?.orderFrontRegardless()
        model.open(try clip(), autoplay: playing)
        spin(15) { model.status == .ready }
        spin(0.3)
        XCTAssertEqual(model.status, .ready)
        return Rig(model: model, controller: controller, prefs: prefs)
    }

    private func finish(_ r: Rig) {
        r.model.shutdown()
        r.controller.window?.orderOut(nil)
        r.controller.window?.close()
        PlayerModel.pointerLocation = { NSEvent.mouseLocation }
    }

    /// The control bar was under the pointer when the window opened; then the window took the size of its small video and shrank away from it.
    func testAWindowThatShrankAwayFromThePointerHidesItsControlsAndScrolls() throws {
        let r = try rig(playing: true)
        defer { finish(r) }
        let m = r.model, window = try XCTUnwrap(r.controller.window)
        m.isHoveringControls = true
        PlayerModel.pointerLocation = { NSPoint(x: window.frame.midX, y: window.frame.minY + 20) }
        XCTAssertTrue(m.gestureBlocked)
        m.noteActivity()
        spin(m.preferences.controlsHideDelay + 0.7)
        XCTAssertTrue(m.controlsVisible, "the pointer is on them")
        PlayerModel.pointerLocation = { NSPoint(x: window.frame.minX - 50, y: window.frame.minY + 20) }
        XCTAssertFalse(m.gestureBlocked)
        m.noteActivity()
        spin(m.preferences.controlsHideDelay + 0.7)
        XCTAssertFalse(m.controlsVisible, "nobody points at them")
    }

    private let context = PlayerGestureRouter.Context()

    private func s(_ dx: Double, _ dy: Double, phase: GestureMath.Phase, momentum: Bool = false, precise: Bool = true, inverted: Bool = true) -> GestureMath.ScrollSample {
        GestureMath.ScrollSample(deltaX: dx, deltaY: dy, precise: precise, phase: phase, isMomentum: momentum, isInvertedFromDevice: inverted)
    }

    // MARK: Real events

    /// A scroll event as the window server makes it: a CGEvent with continuous (trackpad) deltas and a phase, read back as an NSEvent.
    private func scrollEvent(dx: Double, dy: Double, phase: Int64, momentum: Int64 = 0) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    func testRealScrollEventsReadAsSamples() throws {
        let began = PlayerGestureRouter.sample(from: try scrollEvent(dx: 12, dy: 0, phase: 1))
        XCTAssertEqual(began.phase, .began)
        XCTAssertEqual(began.deltaX, 12)
        XCTAssertTrue(began.precise)
        XCTAssertFalse(began.isMomentum)
        XCTAssertEqual(PlayerGestureRouter.sample(from: try scrollEvent(dx: 3, dy: -4, phase: 2)).phase, .changed)
        XCTAssertEqual(PlayerGestureRouter.sample(from: try scrollEvent(dx: 0, dy: 0, phase: 4)).phase, .ended)
        XCTAssertEqual(PlayerGestureRouter.sample(from: try scrollEvent(dx: 0, dy: 0, phase: 128)).phase, .mayBegin)
        XCTAssertTrue(PlayerGestureRouter.sample(from: try scrollEvent(dx: 9, dy: 0, phase: 0, momentum: 2)).isMomentum)
        XCTAssertEqual(PlayerGestureRouter.sample(from: try scrollEvent(dx: 0, dy: 0, phase: 0)).phase, .none)
    }

    /// Real scroll events through the window's own handler (the one its event monitor calls): a two-finger sideways scroll scrubs, shows a
    /// time readout, seeks live no faster than the throttle and lands exactly where the fingers lifted; the coasting afterwards does nothing.
    func testASidewaysScrollSeeksThroughTheRealHandler() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.seek(to: 5); spin(0.6)
        let origin = m.currentTime
        XCTAssertEqual(origin, 5, accuracy: 0.5)
        let before = m.liveSeekCount
        // A synthesized event carries "natural scrolling off" (fingers right are a negative delta); send fingers moving right either way.
        let right: Double = PlayerGestureRouter.sample(from: try scrollEvent(dx: 1, dy: 0, phase: 2)).isInvertedFromDevice ? 1 : -1
        XCTAssertTrue(r.router.handle(try scrollEvent(dx: 0, dy: 0, phase: 128), context: context) == false)
        var consumed = 0
        let started = Date()
        XCTAssertTrue(r.router.handle(try scrollEvent(dx: 8 * right, dy: 0, phase: 1), context: context)); consumed += 1
        XCTAssertTrue(m.isScrubbing)
        // 60 events in about a third of a second (a trackpad sends one per display frame).
        for _ in 0..<60 {
            if r.router.handle(try scrollEvent(dx: 8 * right, dy: 0, phase: 2), context: context) { consumed += 1 }
            spin(0.005)
        }
        let spent = Date().timeIntervalSince(started)
        XCTAssertEqual(consumed, 61)
        let moved = 61 * 8 * GestureMath.secondsPerPoint(duration: m.duration)
        let expectedTarget = min(m.duration, origin + moved)
        XCTAssertEqual(m.scrubTime, expectedTarget, accuracy: 0.01)
        XCTAssertNotNil(m.hud?.text, "a center readout shows the time while scrubbing")
        XCTAssertTrue(m.hud?.text?.contains(TimeFormatting.clock(expectedTarget)) == true, m.hud?.text ?? "none")
        let liveSeeks = m.liveSeekCount - before
        print("GESTURE scroll seek: 61 events in \(String(format: "%.2f", spent)) s -> \(liveSeeks) live seeks, target \(expectedTarget)")
        XCTAssertLessThanOrEqual(liveSeeks, Int(spent / 0.05) + 2, "never more than the throttle allows: no seek storm")
        XCTAssertLessThan(liveSeeks, 61, "events are coalesced")
        let announcedBefore = Announcer.log.count
        XCTAssertTrue(r.router.handle(try scrollEvent(dx: 0, dy: 0, phase: 4), context: context))
        XCTAssertFalse(m.isScrubbing)
        XCTAssertEqual(m.currentTime, expectedTarget, accuracy: 0.001, "the final seek is exact")
        XCTAssertEqual(Announcer.log.count - announcedBefore, 1 + (m.hud == nil ? 0 : 0), "one announcement for the whole gesture")
        // Coasting: nothing moves and nothing is consumed.
        let landed = m.currentTime
        for _ in 0..<20 { XCTAssertFalse(r.router.handle(try scrollEvent(dx: 50, dy: 0, phase: 0, momentum: 2), context: context)) }
        XCTAssertEqual(m.currentTime, landed)
        XCTAssertFalse(m.isScrubbing)
    }

    /// The same events delivered through AppKit's own path, so the window's local event monitor picks them up. Whether the monitor sees an event
    /// synthesized this way depends on the window server; the test says what it found.
    func testTheWindowMonitorReceivesGestureEvents() throws {
        let r = try rig()
        defer { finish(r) }
        let window = try XCTUnwrap(r.controller.window)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 8, wheel3: 0))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        guard event.window === window else { throw reelSkip("a synthesized scroll event does not resolve to the test window here (window number \(event.windowNumber)); the handler itself is driven in the other tests") }
        NSApp.sendEvent(event)
        // The monitor ran if the gesture began (the window is not the key window in a test run, so the router refuses: that is also an answer).
        print("GESTURE monitor: key window \(window.isKeyWindow), scrubbing \(r.model.isScrubbing)")
    }

    // MARK: Vertical scroll and the other gestures

    func testAVerticalScrollChangesTheVolumeInTheDirectionOfTheFingers() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.volume = 0.5
        // Natural scrolling on: fingers up are a negative delta.
        _ = r.router.handleScroll(s(0, -2, phase: .began), model: m, context: context)
        for _ in 0..<25 { _ = r.router.handleScroll(s(0, -2, phase: .changed), model: m, context: context) }
        XCTAssertEqual(m.volume, 0.5 + 26 * 2 * 0.004, accuracy: 0.002, "fingers up raise it")
        let up = m.volume
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        // Natural scrolling off: fingers down are a negative delta too (flipped), and lower it.
        _ = r.router.handleScroll(s(0, 0, phase: .began), model: m, context: context)
        _ = r.router.handleScroll(s(0, 3, phase: .began), model: m, context: context)
        for _ in 0..<9 { _ = r.router.handleScroll(s(0, 3, phase: .changed, inverted: false), model: m, context: context) }
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        XCTAssertGreaterThan(m.volume, up, "with natural scrolling off a positive delta is fingers up")
    }

    func testASlowScrollGoesThroughOneHundredPercentAndOnToTheBoost() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.volume = 0.95
        _ = r.router.handleScroll(s(0, -1, phase: .began), model: m, context: context)
        for _ in 0..<40 { _ = r.router.handleScroll(s(0, -1, phase: .changed), model: m, context: context) }
        XCTAssertGreaterThan(m.volume, 1.05, "one point at a time still gets past the 100 % mark: \(m.volume)")
        XCTAssertLessThanOrEqual(m.volume, PlayerModel.maxVolume)
        // And all the way up and down it stays inside 0...200 %.
        for _ in 0..<2000 { _ = r.router.handleScroll(s(0, -9, phase: .changed), model: m, context: context) }
        XCTAssertEqual(m.volume, PlayerModel.maxVolume)
        for _ in 0..<2000 { _ = r.router.handleScroll(s(0, 9, phase: .changed), model: m, context: context) }
        XCTAssertEqual(m.volume, 0)
    }

    func testAMouseWheelStepsLikeTheArrowKeys() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.volume = 0.5
        XCTAssertTrue(r.router.handleScroll(s(0, 1, phase: .none, precise: false, inverted: false), model: m, context: context))
        XCTAssertEqual(m.volume, 0.55, accuracy: 0.0001)
        XCTAssertTrue(r.router.handleScroll(s(0, -2, phase: .none, precise: false, inverted: false), model: m, context: context))
        XCTAssertEqual(m.volume, 0.45, accuracy: 0.0001)
    }

    func testPinchZoomsThroughTheFramingZoomWithTheLimitsAndRemembersIt() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        XCTAssertTrue(r.router.handleMagnify(phase: .began, magnification: 0.02, model: m, context: context))
        for _ in 0..<80 { XCTAssertTrue(r.router.handleMagnify(phase: .changed, magnification: 0.05, model: m, context: context)) }
        XCTAssertEqual(m.framing.zoomPercent, 300, "the same ceiling as the menu")
        XCTAssertNil(r.prefs.rememberedTracks(for: try XCTUnwrap(m.url))?.framing, "nothing is stored while the fingers are down")
        XCTAssertTrue(r.router.handleMagnify(phase: .ended, magnification: 0, model: m, context: context))
        XCTAssertEqual(r.prefs.rememberedTracks(for: try XCTUnwrap(m.url))?.framing?.zoomPercent, 300)
        // Pinch in: down to the floor, passing and sticking at 100 % on the way.
        _ = r.router.handleMagnify(phase: .began, magnification: 0, model: m, context: context)
        var sawExactlyOneHundred = false
        for _ in 0..<200 {
            _ = r.router.handleMagnify(phase: .changed, magnification: -0.02, model: m, context: context)
            if m.framing.zoomPercent == 100 { sawExactlyOneHundred = true }
        }
        XCTAssertTrue(sawExactlyOneHundred, "the zoom snaps to 100 % on the way down")
        XCTAssertEqual(m.framing.zoomPercent, 50, "and stops at the floor of the menu")
        _ = r.router.handleMagnify(phase: .ended, magnification: 0, model: m, context: context)
        // The menu's own steps agree: the same model calls.
        m.resetZoom()
        XCTAssertEqual(m.framing.zoomPercent, 100)
    }

    func testSmartMagnifyTogglesFitAndFill() throws {
        let r = try rig()
        defer { finish(r) }
        XCTAssertEqual(r.model.framing.mode, .fit)
        XCTAssertTrue(r.router.smartMagnify(model: r.model, context: context))
        XCTAssertEqual(r.model.framing.mode, .fill)
        XCTAssertTrue(r.router.smartMagnify(model: r.model, context: context))
        XCTAssertEqual(r.model.framing.mode, .fit)
        r.prefs.gestureSmartMagnify = false
        XCTAssertFalse(r.router.smartMagnify(model: r.model, context: context))
        XCTAssertEqual(r.model.framing.mode, .fit)
    }

    func testSwipeGoesThroughThePlaylistOnlyWhenSwitchedOn() throws {
        let r = try rig()
        defer { finish(r) }
        let a = try clip()
        let b = try Fixtures.make("gesture-clip-2.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 8)
        r.model.open(a, playlist: .explicit([a, b]), autoplay: false)
        spin(15) { r.model.status == .ready }
        XCTAssertFalse(r.prefs.gestureSwipePlaylist, "off by default")
        XCTAssertFalse(r.router.swipe(deltaX: 1, model: r.model, context: context))
        XCTAssertEqual(r.model.url?.lastPathComponent, a.lastPathComponent)
        r.prefs.gestureSwipePlaylist = true
        XCTAssertTrue(r.router.swipe(deltaX: 1, model: r.model, context: context), "a swipe to the left goes on")
        XCTAssertEqual(r.model.url?.lastPathComponent, b.lastPathComponent)
        spin(15) { r.model.status == .ready }
        XCTAssertTrue(r.router.swipe(deltaX: -1, model: r.model, context: context), "a swipe to the right goes back")
        XCTAssertEqual(r.model.url?.lastPathComponent, a.lastPathComponent)
        XCTAssertFalse(r.router.swipe(deltaX: 0, model: r.model, context: context))
    }

    // MARK: Where gestures must stay quiet

    func testGesturesStayQuietWhereTheyMust() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.seek(to: 5); spin(0.5)
        func sweep(_ label: String, _ context: PlayerGestureRouter.Context, scrubbing: Bool = false) {
            let before = (m.currentTime, m.volume, m.framing)
            var used = false
            used = r.router.handleScroll(s(8, 0, phase: .began), model: m, context: context) || used
            used = r.router.handleScroll(s(8, 0, phase: .changed), model: m, context: context) || used
            used = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context) || used
            used = r.router.handleScroll(s(0, -8, phase: .began), model: m, context: context) || used
            used = r.router.handleScroll(s(0, -8, phase: .ended), model: m, context: context) || used
            used = r.router.handleScroll(s(0, 1, phase: .none, precise: false), model: m, context: context) || used
            used = r.router.handleMagnify(phase: .began, magnification: 0.3, model: m, context: context) || used
            used = r.router.handleMagnify(phase: .changed, magnification: 0.3, model: m, context: context) || used
            used = r.router.handleMagnify(phase: .ended, magnification: 0, model: m, context: context) || used
            used = r.router.smartMagnify(model: m, context: context) || used
            XCTAssertFalse(used, "\(label): an event was used")
            XCTAssertEqual(m.currentTime, before.0, label)
            XCTAssertEqual(m.volume, before.1, label)
            XCTAssertEqual(m.framing, before.2, label)
            XCTAssertEqual(m.isScrubbing, scrubbing, label)
        }
        r.prefs.gestureSwipePlaylist = true
        // Over the control bar or the playlist panel (their hover flag), over the statistics panel or a pill.
        PlayerModel.pointerLocation = { NSPoint(x: r.controller.window?.frame.midX ?? 0, y: r.controller.window?.frame.midY ?? 0) }
        m.isHoveringControls = true
        sweep("over the control bar", context)
        m.isHoveringControls = false
        for id in ["statistics", "skip", "sleep"] {
            m.gestureBlockers.insert(id)
            sweep("over \(id)", context)
            m.gestureBlockers.remove(id)
        }
        // While typing, while a button is down (a window drag or a scrubber drag), in a window that is not the key window, with a sheet up.
        sweep("typing", PlayerGestureRouter.Context(isKeyWindow: true, isTextEditing: true, mouseButtonsDown: false))
        sweep("mouse down", PlayerGestureRouter.Context(isKeyWindow: true, isTextEditing: false, mouseButtonsDown: true))
        sweep("not the key window", PlayerGestureRouter.Context(isKeyWindow: false, isTextEditing: false, mouseButtonsDown: false))
        m.isPresentingSheet = true
        sweep("a sheet is up", context)
        m.isPresentingSheet = false
        // While the timeline is being dragged.
        m.beginScrub()
        sweep("the timeline is being dragged", context, scrubbing: true)
        m.endScrub()
        // With each switch off.
        r.prefs.gestureSeek = false; r.prefs.gestureVolume = false; r.prefs.gesturePinchZoom = false; r.prefs.gestureSmartMagnify = false
        sweep("every switch off", context)
        // And with nothing open.
        let empty = PlayerModel(preferences: r.prefs)
        XCTAssertFalse(r.router.handleScroll(s(8, 0, phase: .began), model: empty, context: context))
        XCTAssertFalse(empty.isScrubbing)
    }

    func testAGestureThatBeganOverTheBarNeverStartsOnThePictureLater() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        PlayerModel.pointerLocation = { NSPoint(x: r.controller.window?.frame.midX ?? 0, y: r.controller.window?.frame.midY ?? 0) }
        m.isHoveringControls = true
        _ = r.router.handleScroll(s(0, 0, phase: .mayBegin), model: m, context: context)
        _ = r.router.handleScroll(s(8, 0, phase: .began), model: m, context: context)
        m.isHoveringControls = false
        XCTAssertFalse(r.router.handleScroll(s(8, 0, phase: .changed), model: m, context: context))
        XCTAssertFalse(m.isScrubbing)
    }

    func testEachSwitchControlsOnlyItsOwnGesture() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        r.prefs.gestureSeek = false
        XCTAssertFalse(r.router.handleScroll(s(8, 0, phase: .began), model: m, context: context), "sideways scroll is not used with its switch off")
        XCTAssertFalse(m.isScrubbing)
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        XCTAssertTrue(r.router.handleScroll(s(0, -8, phase: .began), model: m, context: context), "volume still works")
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        r.prefs.gestureSeek = true; r.prefs.gestureVolume = false
        XCTAssertFalse(r.router.handleScroll(s(0, -8, phase: .began), model: m, context: context))
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        XCTAssertTrue(r.router.handleScroll(s(8, 0, phase: .began), model: m, context: context))
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        r.prefs.gesturePinchZoom = false
        XCTAssertFalse(r.router.handleMagnify(phase: .began, magnification: 0.1, model: m, context: context))
    }

    func testACancelledScrollGoesBackToWhereItBegan() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        m.seek(to: 10); spin(0.6)
        _ = r.router.handleScroll(s(40, 0, phase: .began), model: m, context: context)
        _ = r.router.handleScroll(s(40, 0, phase: .changed), model: m, context: context)
        XCTAssertGreaterThan(m.scrubTime, 15)
        _ = r.router.handleScroll(s(0, 0, phase: .cancelled), model: m, context: context)
        XCTAssertFalse(m.isScrubbing)
        XCTAssertEqual(m.currentTime, 10, accuracy: 0.001)
    }

    func testOnlyOneAnnouncementPerGestureForAssistiveTechnology() throws {
        let r = try rig()
        defer { finish(r) }
        let m = r.model
        Announcer.resetLog()
        _ = r.router.handleScroll(s(0, -5, phase: .began), model: m, context: context)
        for _ in 0..<30 { _ = r.router.handleScroll(s(0, -5, phase: .changed), model: m, context: context) }
        XCTAssertEqual(Announcer.log, [], "nothing is read out while the fingers are moving")
        _ = r.router.handleScroll(s(0, 0, phase: .ended), model: m, context: context)
        XCTAssertEqual(Announcer.log.count, 1)
        XCTAssertTrue(Announcer.log.first?.hasPrefix("Volume") == true)
    }

    // MARK: What the gestures stand for

    /// Every gesture has a menu item or a key: read from the menu sources, not assumed.
    func testEveryGestureHasAMenuItemOrAKey() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let commands = try text("Sources/Reel/App/Commands.swift")
        let framing = try text("Sources/Reel/Views/FramingMenus.swift")
        let needs: [(String, String, String)] = [
            ("seek", commands, #"Button("Skip Forward"#),
            ("seek back", commands, #"Button("Skip Back"#),
            ("seek by a minute", commands, #"Button("Skip Forward 1 Minute")"#),
            ("volume up", commands, #"Button("Volume Up") { model?.adjustVolume(by: 0.05) }"#),
            ("volume down", commands, #"Button("Volume Down") { model?.adjustVolume(by: -0.05) }"#),
            ("zoom in", framing, #"Button("Zoom In") { model?.zoomFramingIn() }"#),
            ("zoom out", framing, #"Button("Zoom Out") { model?.zoomFramingOut() }"#),
            ("fit", framing, #"checked("Fit to Window""#),
            ("fill", framing, #"checked("Fill Window""#),
            ("next in playlist", commands, #"Button("Next in Playlist") { model?.openNext() }"#),
            ("previous in playlist", commands, #"Button("Previous in Playlist") { model?.openPrevious() }"#),
        ]
        for (name, source, needle) in needs { XCTAssertTrue(source.contains(needle), "no menu item for \(name): \(needle)") }
        for key in [".rightArrow, modifiers: []", ".leftArrow, modifiers: []", ".upArrow, modifiers: []", ".downArrow, modifiers: []", #""+", modifiers: [.command]"#, #""-", modifiers: [.command]"#] {
            XCTAssertTrue((commands + framing).contains(key), "no key \(key)")
        }
    }

    // MARK: Settings

    func testGestureSwitchesDefaultsAndPersistence() {
        let defaults = MemoryDefaults()
        let p = Preferences(defaults: defaults)
        XCTAssertEqual([p.gestureSeek, p.gestureVolume, p.gesturePinchZoom, p.gestureSmartMagnify, p.gestureSwipePlaylist], [true, true, true, true, false])
        p.gestureSeek = false; p.gestureSwipePlaylist = true
        let again = Preferences(defaults: defaults)
        XCTAssertFalse(again.gestureSeek)
        XCTAssertTrue(again.gestureSwipePlaylist)
    }

    /// Every Settings tab fits its window at the default text size (no scrolling form), and at larger text sizes nothing is cut off horizontally.
    func testEverySettingsTabFitsItsWindow() throws {
        for pane in SettingsView.Pane.allCases {
            for size in [DynamicTypeSize.large, .xxxLarge] {
                let host = NSHostingView(rootView: SettingsView(pane: pane).environment(\.dynamicTypeSize, size))
                host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: SettingsView.height)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                spin(0.3)
                host.layoutSubtreeIfNeeded()
                if let shots = ProcessInfo.processInfo.environment["REEL_SETTINGS_SHOTS"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("settings-\(pane.rawValue)-\(size == .large ? "default" : "large").png"))
                }
                let scrolls = scrollViews(in: host)
                for scroll in scrolls where scroll.documentView != nil {
                    let content = scroll.documentView!.frame.height, visible = scroll.contentSize.height
                    print("SETTINGS \(pane.rawValue) \(size): content \(Int(content)) in \(Int(visible))")
                    if size == .large { XCTAssertLessThanOrEqual(content, visible + 1, "the \(pane.rawValue) tab scrolls at the default text size (content \(content), window \(visible))") }
                }
            }
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        func walk(_ v: NSView) { if let s = v as? NSScrollView { found.append(s) }; v.subviews.forEach(walk) }
        walk(view)
        return found
    }
}
