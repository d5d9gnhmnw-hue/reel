import AppKit
import Observation
import SwiftUI

// Interface HDR: the foreground of Reel's own player interface (text, glyphs, buttons, the timeline, panel contents, borders;
// see HDRStyle.swift) is drawn brighter than SDR white on a display that has headroom, the way the highlights of an HDR video
// are. Panels, glass, scrims, shadows, pictures, subtitles, Settings and the system's menus are not.
//
// Mechanism: a SwiftUI `Color` in the linear sRGB space whose components are above 1.0 (`Color(.sRGBLinear, red: 2.5, ...)`).
// SwiftUI keeps such a value as extended range all the way into the window (probe: `ImageRenderer` in `.extendedLinear`
// reads 2.5 back from a symbol, text, shape and stroke filled with it, and exactly 1.0 from `Color.white`), and the window's
// layer is told to expect extended range content (`preferredDynamicRange = .high`) only while accents are active, so a
// display without headroom, or a setting of Off, leaves the window exactly as it was.

/// The Settings choice: how far above SDR white the accents may go.
enum InterfaceHDRStrength: String, CaseIterable, Identifiable, Sendable {
    case off, subtle, bright, maximum

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Off"
        case .subtle: "Subtle"
        case .bright: "Bright"
        case .maximum: "Maximum"
        }
    }

    /// The brightest an accent may be, as a multiple of SDR white, before the display's own headroom caps it.
    var requestedPeak: Double {
        switch self {
        case .off: 1
        case .subtle: 1.6
        case .bright: 2.5
        case .maximum: .infinity   // everything the display has
        }
    }

    /// Maximum: every mark at the display's own peak, at all times (no shares, no fade, no system setting turns it down).
    var isMaximum: Bool { self == .maximum }
}

/// The marks that get a named highlight (their own tones, and at Maximum their brightest channel exactly at the peak).
/// All other foreground marks follow the setting through `HDRForeground` at the same peak.
enum HDRElement: String, CaseIterable, Sendable {
    case timelineFill, timelineKnob, loopBand, playGlyph, activeButton
    case nowPlayingMarker, nowPlayingTitle, hdrBadge, hdrBadgeText, welcomeArtwork, welcomeTitle, messageGlint

    /// How much of the peak the element takes: all of it (1) for every element, so nothing is dimmer than plain text, which
    /// now follows the setting too (see `HDRForeground`). 0 would keep SDR white.
    var share: Double { 1 }

    var tone: HDRTone {
        switch self {
        case .timelineFill, .timelineKnob, .playGlyph, .welcomeArtwork, .welcomeTitle, .messageGlint, .hdrBadgeText: .white
        case .loopBand: .yellow
        case .activeButton, .nowPlayingMarker, .nowPlayingTitle: .accent
        case .hdrBadge: .purple
        }
    }

    var title: String {
        switch self {
        case .timelineFill: "Timeline, played part"
        case .timelineKnob: "Timeline knob"
        case .loopBand: "A–B loop band"
        case .playGlyph: "Play/pause glyph"
        case .activeButton: "Active control-bar button"
        case .nowPlayingMarker: "Now-playing marker"
        case .nowPlayingTitle: "Now-playing title"
        case .hdrBadge: "HDR badge"
        case .hdrBadgeText: "HDR badge text"
        case .welcomeArtwork: "Welcome artwork"
        case .welcomeTitle: "Welcome title"
        case .messageGlint: "Play/pause message glint"
        }
    }
}

/// A color the interface can raise above SDR white: its SDR look, and its sRGB components for scaling.
struct HDRTone: Sendable {
    /// What is drawn when no headroom is in use (exactly the color the view used before).
    let sdr: Color
    /// sRGB components (0...1) of the same color.
    let red: Double
    let green: Double
    let blue: Double

    static let white = HDRTone(sdr: .white, red: 1, green: 1, blue: 1)
    static let yellow = HDRTone(sdr: .yellow, red: 1, green: 0.84, blue: 0.04)
    static let purple = HDRTone(sdr: .purple, red: 0.75, green: 0.35, blue: 0.95)
    /// The accent mixed toward white for dark glass (see `AccentOnDark`).
    static var accent: HDRTone {
        let c = AccentOnDark.rgb(accent: NSColor.controlAccentColor)
        return HDRTone(sdr: AccentOnDark.color, red: c.r, green: c.g, blue: c.b)
    }

    /// The same color at `gain` times its linear light, as an extended range color.
    func boosted(by gain: Double) -> Color {
        Color(.sRGBLinear, red: Self.linear(red) * gain, green: Self.linear(green) * gain, blue: Self.linear(blue) * gain)
    }

    /// The brightest linear component of the color at `gain` (what the display is asked to produce).
    func linearPeak(gain: Double) -> Double { max(Self.linear(red), Self.linear(green), Self.linear(blue)) * gain }

    static func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
}

/// What the interface is allowed to do right now: one value per window, read from the environment by the views.
struct HDRInterface: Equatable, Sendable {
    /// The top multiple of SDR white after every cap (1 = nothing above SDR white).
    var peak = 1.0
    /// Fades the boost in and out: 0 = SDR, 1 = the full peak. Animated by `HDRLevelEffect`.
    var level = 1.0
    /// The Maximum setting: every mark is drawn so its brightest color channel sits exactly at `peak`, and `level` (the
    /// fade when the controls appear, the settling of the glint) no longer dims anything.
    var fullPeak = false

    static let off = HDRInterface(peak: 1, level: 1)

    var isActive: Bool { effectivePeak > 1.001 }
    var effectivePeak: Double { fullPeak ? peak : 1 + (peak - 1) * min(1, max(0, level)) }

    /// The gain for one element: the whole way to the peak for share 1, none for share 0. At Maximum every element goes
    /// the whole way, and a colored one is scaled until its brightest channel reaches the peak (no further, so no channel
    /// is cut off by the display and the hue stays what it is).
    func gain(for element: HDRElement) -> Double {
        guard fullPeak else { return 1 + (effectivePeak - 1) * element.share }
        guard isActive else { return 1 }
        return max(1, peak / max(0.05, element.tone.linearPeak(gain: 1)))
    }

    /// The color to draw for an element: exactly its SDR color unless accents are active.
    func color(_ element: HDRElement) -> Color {
        guard isActive else { return element.tone.sdr }
        return element.tone.boosted(by: gain(for: element))
    }

    /// The same, for a color that is not one of the standard tones (white at an opacity, say): the SDR color is passed in.
    func color(_ element: HDRElement, sdr: Color, opacity: Double = 1) -> Color {
        guard isActive else { return sdr }
        let boosted = element.tone.boosted(by: gain(for: element))
        return opacity < 1 ? boosted.opacity(opacity) : boosted
    }

    /// The linear peak the display is asked for by one element (1.0 for white when nothing is boosted).
    func requestedPeak(for element: HDRElement) -> Double { element.tone.linearPeak(gain: isActive ? gain(for: element) : 1) }

    // MARK: Rules

    /// The multiple of SDR white the accents may reach: the setting's request, never above what the display offers, and
    /// 1 when the setting is Off, the display has no headroom, or the system asks for less light or motion.
    static func peak(strength: InterfaceHDRStrength, displayHeadroom: Double, suppressed: Bool) -> Double {
        guard !suppressed, strength != .off, displayHeadroom > 1.01 else { return 1 }
        return max(1, min(strength.requestedPeak, displayHeadroom))
    }

    /// Reduce Transparency, Increase Contrast, Reduce Motion and Low Power Mode all switch the accents off.
    static func isSuppressed(a11y: ReelA11y, lowPowerMode: Bool) -> Bool {
        a11y.reduceTransparency || a11y.increaseContrast || a11y.reduceMotion || lowPowerMode
    }

    /// `liveHeadroom` is what the display delivers at this moment (it follows the brightness setting and is 1 until
    /// something bright is on screen). Maximum aims at it once it is known, so the brightest channel of every mark lands
    /// exactly on the display's peak; until then, and for the other settings, the display's potential headroom is used.
    static func resolve(strength: InterfaceHDRStrength, displayHeadroom: Double, liveHeadroom: Double = 1, a11y: ReelA11y,
                        lowPowerMode: Bool) -> HDRInterface {
        let full = strength.isMaximum
        let headroom = full && liveHeadroom > 1.01 && displayHeadroom > 1.01 ? liveHeadroom : displayHeadroom
        let peak = peak(strength: strength, displayHeadroom: headroom, suppressed: !full && isSuppressed(a11y: a11y, lowPowerMode: lowPowerMode))
        return HDRInterface(peak: peak, level: 1, fullPeak: full && peak > 1.001)
    }

    /// Why the accents are off right now, in plain words (nil when they are on). Several reasons are joined.
    static func offReasons(strength: InterfaceHDRStrength, displayHeadroom: Double, a11y: ReelA11y, lowPowerMode: Bool) -> [String] {
        var reasons: [String] = []
        if strength == .off { reasons.append("the setting is Off") }
        if displayHeadroom <= 1.01 { reasons.append("this display has no HDR headroom") }
        if strength.isMaximum { return reasons }   // Maximum is never turned down by the system settings below
        if a11y.reduceMotion { reasons.append("Reduce Motion is on") }
        if a11y.reduceTransparency { reasons.append("Reduce Transparency is on") }
        if a11y.increaseContrast { reasons.append("Increase Contrast is on") }
        if lowPowerMode { reasons.append("Low Power Mode is on") }
        return reasons
    }

    /// Headroom to use instead of the screen's (the debug flag and the tests simulate a display with it).
    nonisolated(unsafe) static var simulatedHeadroom: Double?
}

// MARK: - Environment

private struct HDRInterfaceKey: EnvironmentKey {
    static let defaultValue = HDRInterface.off
}

private struct HDRSettledKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var hdrInterface: HDRInterface {
        get { self[HDRInterfaceKey.self] }
        set { self[HDRInterfaceKey.self] = newValue }
    }

    /// Skips the ease-in and the glint, so an off-screen render (the probe, the report, the tests) reads the settled state.
    var hdrSettled: Bool {
        get { self[HDRSettledKey.self] }
        set { self[HDRSettledKey.self] = newValue }
    }
}

/// Eases the boost of everything below it: while `level` animates, the environment value is re-resolved each frame (a
/// short ease, no continuous redraw). Used when the controls appear and for the glint on the center message.
private struct HDRLevelEffect: ViewModifier, Animatable {
    var level: Double
    @Environment(\.hdrInterface) private var interface

    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func body(content: Content) -> some View {
        var scaled = interface
        scaled.level = interface.level * level
        return content.environment(\.hdrInterface, scaled)
    }
}

private struct HDREaseIn: ViewModifier {
    let from: Double
    let duration: Double
    @State private var level: Double
    @Environment(\.hdrInterface) private var interface
    @Environment(\.hdrSettled) private var settled

    init(from: Double, duration: Double) {
        self.from = from
        self.duration = duration
        _level = State(initialValue: from)
    }

    func body(content: Content) -> some View {
        content
            .modifier(HDRLevelEffect(level: settled ? 1 : level))
            .onAppear {
                guard interface.isActive else { level = 1; return }
                withAnimation(.easeOut(duration: duration)) { level = 1 }
            }
    }
}

/// Resolves the window's `HDRInterface` from the setting, the display and the system, and applies the window request.
private struct HDRInterfaceReader: ViewModifier {
    @Environment(\.reelA11y) private var a11y
    @State private var watcher = HDRDisplayWatcher()
    private let prefs = Preferences.shared

    func body(content: Content) -> some View {
        content
            .environment(\.hdrInterface, HDRInterface.resolve(strength: prefs.interfaceHDR, displayHeadroom: watcher.headroom,
                                                              liveHeadroom: watcher.liveHeadroom, a11y: a11y, lowPowerMode: watcher.lowPowerMode))
            .background(WindowReader { watcher.attach($0) })
            .onChange(of: prefs.interfaceHDR, initial: true) { _, _ in watcher.applyWindowRequest(wanted: wantsExtendedRange) }
            .onChange(of: wantsExtendedRange, initial: true) { _, wanted in watcher.applyWindowRequest(wanted: wanted) }
    }

    private var wantsExtendedRange: Bool {
        HDRInterface.resolve(strength: prefs.interfaceHDR, displayHeadroom: watcher.headroom, liveHeadroom: watcher.liveHeadroom,
                             a11y: a11y, lowPowerMode: watcher.lowPowerMode).isActive
    }
}

extension View {
    /// Puts the window's `HDRInterface` in the environment. Apply once at the root of a player window, inside `reelA11yEnvironment`.
    func reelHDREnvironment() -> some View { modifier(HDRInterfaceReader()) }

    /// Fades the highlights in from SDR to full over `duration` when this view appears (the control bar, so a bright
    /// accent never pops in over a dark scene).
    func hdrEaseIn(from: Double = 0, duration: Double = 0.45) -> some View { modifier(HDREaseIn(from: from, duration: duration)) }

    /// Starts at `peakLevel` of the boost and settles to `restLevel`: a short glint that is brightest as the view appears.
    func hdrGlint(rest: Double = 0.4) -> some View { modifier(HDRGlint(rest: rest)) }
}

private struct HDRGlint: ViewModifier {
    let rest: Double
    @State private var level = 0.0
    @Environment(\.hdrInterface) private var interface
    @Environment(\.hdrSettled) private var settled

    func body(content: Content) -> some View {
        content
            .modifier(HDRLevelEffect(level: settled ? 1 : level))
            .task {
                guard interface.isActive else { return }
                withAnimation(.easeOut(duration: 0.16)) { level = 1 }
                try? await Task.sleep(for: .milliseconds(180))
                withAnimation(.easeInOut(duration: 0.6)) { level = rest }
            }
    }
}

// MARK: - Display and system state

/// Follows what decides whether accents can be bright: the headroom of the screen the window is on and Low Power Mode.
@MainActor
@Observable
final class HDRDisplayWatcher {
    private(set) var headroom = 1.0
    /// What the display delivers right now (1 until bright content is on screen; follows the brightness setting).
    private(set) var liveHeadroom = 1.0
    private(set) var lowPowerMode = false
    /// The system does not always announce a change of the live headroom, so it is also read once a second, but only while
    /// the window can be seen: a minimized, hidden, covered or closed window has nothing to redraw.
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private let pollInterval: TimeInterval
    /// How many times the timer has fired (tests prove the pause with it).
    @ObservationIgnored private(set) var pollTicks = 0
    /// Whether the window can be seen right now. Replaced in tests; the default (`canBeSeen`) asks the window.
    @ObservationIgnored var isWindowLive: (NSWindow) -> Bool = { _ in false }
    /// The window server has reported this window as on screen at least once (see `canBeSeen`).
    @ObservationIgnored private var seenOnScreen = false

    /// On screen, not minimized, app not hidden, and not wholly behind other windows. The report that says so arrives a moment after a window
    /// is ordered in (and never without a window server), so until it has said "seen" once, being ordered in is enough.
    private func canBeSeen(_ window: NSWindow) -> Bool {
        if window.occlusionState.contains(.visible) { seenOnScreen = true }
        return !window.isMiniaturized && !NSApp.isHidden && window.isVisible && (window.occlusionState.contains(.visible) || !seenOnScreen)
    }
    @ObservationIgnored private var windowClosed = false
    var isPolling: Bool { poll != nil }
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    /// The observers of the current window only (they are replaced when the view moves to another one).
    @ObservationIgnored private var windowTokens: [NSObjectProtocol] = []
    /// Whether accents are on, so the request can be made as soon as the window is known.
    @ObservationIgnored private(set) var requestedRange = false
    /// The layer whose request this watcher raised, and what it asked for before, so it is put back exactly.
    @ObservationIgnored private weak var raisedLayer: CALayer?
    @ObservationIgnored private var originalRange: CALayer.DynamicRange = .standard

    /// Watchers alive now (each polls once a second); tests check that closing a window ends its watcher.
    nonisolated(unsafe) static var liveCount = 0

    init(pollInterval: TimeInterval = 1) {
        self.pollInterval = pollInterval
        Self.liveCount += 1
        isWindowLive = { [weak self] window in self?.canBeSeen(window) ?? false }
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
        for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePolling() }
            })
        }
        tokens.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
    }

    isolated deinit {
        Self.liveCount -= 1
        poll?.invalidate()
        restoreWindowRequest()
        (tokens + windowTokens).forEach { NotificationCenter.default.removeObserver($0) }
    }

    func attach(_ window: NSWindow?) {
        guard window !== self.window else { return }
        // The window being left goes back to what it asked for before, and its observers go.
        restoreWindowRequest()
        windowTokens.forEach { NotificationCenter.default.removeObserver($0) }
        windowTokens = []
        self.window = window
        windowClosed = false
        seenOnScreen = false
        if let window {
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeScreenProfileNotification] {
                windowTokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
            }
            // Whether the window can be seen decides whether the timer runs.
            for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
                         NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] {
                windowTokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updatePolling() }
                })
            }
            windowTokens.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowClosed = true; self?.updatePolling() }
            })
        }
        refresh()
        applyWindowRequest(wanted: requestedRange)
        updatePolling()
    }

    /// Starts or stops the once-a-second read to match what can be seen. Coming back reads the display at once, so the
    /// interface is right on the first frame instead of up to a second later.
    func updatePolling() {
        let live = !windowClosed && window.map(isWindowLive) == true
        if live, poll == nil {
            let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pollTicks += 1; self?.refresh() }
            }
            timer.tolerance = pollInterval / 2
            RunLoop.main.add(timer, forMode: .common)
            poll = timer
            refresh()
        } else if !live, let timer = poll {
            timer.invalidate()
            poll = nil
        }
    }

    func refresh() {
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        let display = EDR.display(of: window?.screen ?? NSScreen.main)
        let value = HDRInterface.simulatedHeadroom ?? display.potentialHeadroom
        // Rounded so the small steps of the system's own ramp do not redraw the interface for nothing.
        let live = HDRInterface.simulatedHeadroom == nil ? (display.currentHeadroom * 20).rounded() / 20 : 1
        if low != lowPowerMode { lowPowerMode = low }
        if value != headroom { headroom = value }
        if live != liveHeadroom { liveHeadroom = live }
    }

    /// Tells the window's content layer to expect extended range content while accents are on, and puts it back when
    /// they are not (so an SDR display or a setting of Off leaves the layer exactly as the system made it).
    func applyWindowRequest(wanted: Bool) {
        requestedRange = wanted
        guard wanted else { restoreWindowRequest(); return }
        guard let layer = window?.contentView?.layer else { return }
        if raisedLayer !== layer {
            restoreWindowRequest()
            raisedLayer = layer
            originalRange = layer.preferredDynamicRange
        }
        if layer.preferredDynamicRange != .high { layer.preferredDynamicRange = .high }
    }

    /// Puts the layer this watcher raised back to what it asked for before (nothing to do when it never raised one).
    private func restoreWindowRequest() {
        guard let layer = raisedLayer else { return }
        raisedLayer = nil
        if layer.preferredDynamicRange != originalRange { layer.preferredDynamicRange = originalRange }
    }
}

/// Hands the window an invisible view lives in to a closure (zero size, draws nothing).
private struct WindowReader: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) { nsView.onWindow = onWindow }

    final class ReaderView: NSView {
        var onWindow: (@MainActor (NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onWindow?(window) } }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
