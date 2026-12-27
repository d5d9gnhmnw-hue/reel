import AppKit
import Observation
import SwiftUI

// Interface HDR: the foreground of Reel's own interface (text, glyphs, buttons and other controls, the timeline, panel contents, borders;
// see HDRStyle.swift and HDRControls.swift) is drawn brighter than SDR white on a display that has headroom, the way the highlights of an
// HDR video are, in every window of Reel and whether a film is open or not. Panels, glass, scrims, shadows, pictures, subtitles and what
// macOS draws itself (menus, open and save panels, window buttons) are not. Reel's questions and messages are windows of its own (ReelAlert.swift), and a
// window's title is drawn again above the system's (HDRWindowTitle.swift).
//
// Two things are needed. A mark has to be drawn above 1.0: a SwiftUI `Color` in the linear sRGB space whose components are above 1.0
// (`Color(.sRGBLinear, red: 2.5, ...)`) keeps that value all the way into the window. And the display has to be asked to raise its range,
// else it cuts everything off at SDR white: each window holds a small layer that asks (HDRRequest.swift). Both come from one modifier,
// `reelHDREnvironment()`, at the root of every window, sheet and popover. With the setting Off, or on a display without headroom, neither is there.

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

/// What the interface is allowed to do right now: one value per window, read from the environment by the views. It depends on the setting and
/// the display and on nothing else: no system setting, no fade and no film turns it down.
struct HDRInterface: Equatable, Sendable {
    /// The top multiple of SDR white after every cap (1 = nothing above SDR white).
    var peak = 1.0
    /// The Maximum setting: every mark is drawn so its brightest color channel sits exactly at `peak`.
    var fullPeak = false

    static let off = HDRInterface(peak: 1)

    var isActive: Bool { peak > 1.001 }
    var effectivePeak: Double { peak }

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

    /// The multiple of SDR white the interface may reach: the setting's request, never above what the display offers, and
    /// 1 when the setting is Off or the display has no headroom.
    static func peak(strength: InterfaceHDRStrength, displayHeadroom: Double) -> Double {
        guard strength != .off, displayHeadroom > 1.01 else { return 1 }
        return max(1, min(strength.requestedPeak, displayHeadroom))
    }

    /// `liveHeadroom` is what the display delivers at this moment (it follows the brightness setting and is 1 until
    /// something asked for more). Maximum aims at it once it is known, so the brightest channel of every mark lands
    /// exactly on the display's peak; until then, and for the other settings, the display's potential headroom is used.
    static func resolve(strength: InterfaceHDRStrength, displayHeadroom: Double, liveHeadroom: Double = 1) -> HDRInterface {
        let full = strength.isMaximum
        let headroom = full && liveHeadroom > 1.01 && displayHeadroom > 1.01 ? liveHeadroom : displayHeadroom
        let peak = peak(strength: strength, displayHeadroom: headroom)
        return HDRInterface(peak: peak, fullPeak: full && peak > 1.001)
    }

    /// Why the interface is at SDR white right now, in plain words (empty when it is above). Several reasons are joined.
    static func offReasons(strength: InterfaceHDRStrength, displayHeadroom: Double) -> [String] {
        var reasons: [String] = []
        if strength == .off { reasons.append("the setting is Off") }
        if displayHeadroom <= 1.01 { reasons.append("this display has no HDR headroom") }
        return reasons
    }

    /// Headroom to use instead of the screen's (the debug flag and the tests simulate a display with it).
    nonisolated(unsafe) static var simulatedHeadroom: Double?
    /// What the simulated display gives at this moment (nil: all it has, as a display that answers).
    nonisolated(unsafe) static var simulatedLive: Double?
}

// MARK: - Environment

private struct HDRInterfaceKey: EnvironmentKey {
    static let defaultValue = HDRInterface.off
}

private struct HDRDisplayReadingKey: EnvironmentKey {
    static let defaultValue = HDRDisplayReading()
}

/// What the display of a window gives the interface, for the line in Settings and the statistics.
struct HDRDisplayReading: Equatable, Sendable {
    var strength = InterfaceHDRStrength.off
    /// The most the display could give, and what it gives now, as multiples of SDR white.
    var potential = 1.0
    var live = 1.0

    /// What the interface really gets: what the setting asks for, as far as the display delivers it at this moment.
    var given: Double { max(1, min(HDRInterface.peak(strength: strength, displayHeadroom: potential), live)) }

    /// One line for the owner; always there, so nothing moves when it changes.
    var sentence: String {
        if strength == .off { return "Off: the interface is drawn at normal white." }
        if potential <= 1.01 { return "This display has no HDR, so the interface is drawn at normal white." }
        if given <= 1.01 { return "This display could go brighter, but gives normal white right now." }
        return "This display gives the interface \(Self.number(given)) times normal white right now."
    }

    /// The same for the statistics panel.
    var summary: String {
        if strength == .off { return "off · normal white" }
        if potential <= 1.01 { return "\(strength.label) · this display has no HDR" }
        return "\(strength.label) · \(Self.number(given))× now, up to \(Self.number(HDRInterface.peak(strength: strength, displayHeadroom: potential)))×"
    }

    static func number(_ v: Double) -> String { String(format: "%.1f", v) }
}

extension EnvironmentValues {
    var hdrInterface: HDRInterface {
        get { self[HDRInterfaceKey.self] }
        set { self[HDRInterfaceKey.self] = newValue }
    }

    /// What the window's display gives (see `HDRDisplayReading`).
    var hdrDisplay: HDRDisplayReading {
        get { self[HDRDisplayReadingKey.self] }
        set { self[HDRDisplayReadingKey.self] = newValue }
    }
}

/// Resolves the window's `HDRInterface` from the setting and the display, gives every plain mark and control below it that brightness, and
/// holds the window's request to the display.
private struct HDRInterfaceReader: ViewModifier {
    @State private var watcher = HDRDisplayWatcher()
    private let prefs = Preferences.shared

    func body(content: Content) -> some View {
        let strength = prefs.interfaceHDR
        let hdr = HDRInterface.resolve(strength: strength, displayHeadroom: watcher.headroom, liveHeadroom: watcher.liveHeadroom)
        content
            .hdrDefaults()
            .environment(\.hdrInterface, hdr)
            .environment(\.hdrDisplay, HDRDisplayReading(strength: strength, potential: watcher.headroom, live: watcher.givenNow))
            .overlay(alignment: .bottomLeading) {
                HDRRequestHost(watcher: watcher, strength: strength, headroom: watcher.headroom, hdr: hdr)
                    .frame(width: HDRRequestView.side, height: HDRRequestView.side)
                    .padding(HDRRequestView.inset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

extension View {
    /// Interface HDR for a window of its own: the brightness for everything in it, and the request to the display. It belongs at the root of
    /// every window, sheet and popover (a sheet is a window too: use `hdrSheet` and `hdrPopover`), inside `reelA11yEnvironment`.
    func reelHDREnvironment() -> some View { modifier(HDRInterfaceReader()) }
}

// MARK: - Display and system state

/// Follows the display a window is on (how much brighter than SDR white it could go, and goes now) and keeps the window's request to it.
@MainActor
@Observable
final class HDRDisplayWatcher {
    /// The most the display can give.
    private(set) var headroom = 1.0
    /// What the display delivers right now (1 until something asked for more; follows the brightness setting). 1 on a simulated display.
    private(set) var liveHeadroom = 1.0
    /// The same for people: on a simulated display what it is said to give.
    private(set) var givenNow = 1.0
    /// The system does not always announce a change of the live headroom, so it is also read once a second, but only while
    /// the window can be seen and the setting is not Off: a minimized, hidden, covered or closed window has nothing to redraw, and neither has one at normal white.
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
    /// The setting is Off: nothing on this window follows the display, so nothing reads it once a second.
    @ObservationIgnored private var isSettingOff = false
    var isPolling: Bool { poll != nil }
    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    /// The observers of the current window only (they are replaced when the view moves to another one).
    @ObservationIgnored private var windowTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var wakeToken: UUID?
    /// A read of the live headroom that has not been seen twice yet: while the display ramps up, the interface does not follow every step.
    @ObservationIgnored private var unsettled: (value: Double, tries: Int)?

    /// What the window asks for: the peak of the setting on this display (never the live value, or the display would never go higher), nil for nothing.
    @ObservationIgnored private(set) var wantedPeak: Double?
    /// The view that holds the request.
    @ObservationIgnored weak var request: HDRRequestView? {
        didSet {
            guard request !== oldValue else { return }
            request?.onWindow = { [weak self] in self?.attach($0) }
            request?.ask(wantedPeak, step: check.step)
        }
    }
    @ObservationIgnored private(set) lazy var check = HDRRequestCheck(delay: Self.checkDelay, read: { [weak self] in self?.reading ?? .init(live: 1, potential: 1, isSeen: false) },
                                                                      ask: { [weak self] in guard let self else { return }; self.request?.ask(self.wantedPeak, step: $0) },
                                                                      redraw: { [weak self] in self?.request?.redraw() })
    /// The window's title, which macOS draws at SDR white.
    @ObservationIgnored let title = HDRWindowTitle()
    /// How long the display has to answer. Shortened in tests.
    static var checkDelay: TimeInterval = 2

    /// Watchers alive now (each polls once a second while its setting is on); tests check that closing a window ends its watcher.
    nonisolated(unsafe) static var liveCount = 0
    private struct Entry { weak var watcher: HDRDisplayWatcher? }
    private static var entries: [Entry] = []
    /// The watchers of all windows that are open now, in the order they came.
    static var open: [HDRDisplayWatcher] {
        entries.compactMap(\.watcher).filter { !$0.windowClosed && $0.window?.isVisible == true }
    }

    init(pollInterval: TimeInterval = 1) {
        self.pollInterval = pollInterval
        Self.liveCount += 1
        isWindowLive = { [weak self] window in self?.canBeSeen(window) ?? false }
        // Before the window is known: the main display, so a window is right from its first frame.
        refresh()
    }

    isolated deinit {
        Self.liveCount -= 1
        poll?.invalidate()
        check.end()
        if let wakeToken { WorkspaceEventHub.shared.remove(wakeToken) }
        (tokens + windowTokens).forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func observe(_ name: Notification.Name, _ object: AnyObject? = nil, _ action: @escaping @MainActor (HDRDisplayWatcher) -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
    }

    private func watchTheApp() {
        guard tokens.isEmpty else { return }
        tokens = [observe(NSApplication.didChangeScreenParametersNotification) { $0.refresh() },
                  observe(NSApplication.didHideNotification) { $0.updatePolling() },
                  observe(NSApplication.didUnhideNotification) { $0.updatePolling() }]
        wakeToken = WorkspaceEventHub.shared.add(didWake: { [weak self] in self?.askAgain() })
        Self.entries.removeAll { $0.watcher == nil }
        Self.entries.append(Entry(watcher: self))
    }

    func attach(_ window: NSWindow?) {
        guard window !== self.window else { return }
        windowTokens.forEach { NotificationCenter.default.removeObserver($0) }
        windowTokens = []
        self.window = window
        windowClosed = false
        seenOnScreen = false
        if let window {
            watchTheApp()
            // Another display, and back from the Dock or full screen: the request is drawn again and looked at again.
            windowTokens += [NSWindow.didChangeScreenNotification, NSWindow.didChangeScreenProfileNotification, NSWindow.didDeminiaturizeNotification,
                             NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification].map { observe($0, window) { $0.updatePolling(); $0.askAgain() } }
            // Whether the window can be seen decides whether the timer runs.
            windowTokens += [NSWindow.didMiniaturizeNotification, NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                             NSWindow.didBecomeMainNotification].map { observe($0, window) { $0.updatePolling() } }
            windowTokens.append(observe(NSWindow.willCloseNotification, window) { $0.windowClosed = true; $0.updatePolling() })
            // The layer over the whole window, when there is one, is as large as the window.
            windowTokens.append(observe(NSWindow.didResizeNotification, window) { $0.request?.place() })
        }
        title.attach(window)
        refresh()
        if wantedPeak != nil, window != nil { check.begin() } else { check.end() }
        updatePolling()
    }

    /// Starts or stops the once-a-second read to match what can be seen. Coming back reads the display at once, so the
    /// interface is right on the first frame instead of up to a second later.
    func updatePolling() {
        // A closed window that was brought back is open again.
        if windowClosed, poll == nil, let window, window.isVisible, window.occlusionState.contains(.visible) { windowClosed = false }
        let live = !isSettingOff && !windowClosed && window.map(isWindowLive) == true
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
        let display = EDR.display(of: window?.screen ?? NSScreen.main)
        let value = HDRInterface.simulatedHeadroom ?? display.potentialHeadroom
        // Rounded so the small steps of the system's own ramp do not redraw the interface for nothing.
        let live = HDRInterface.simulatedHeadroom == nil ? (display.currentHeadroom * 20).rounded() / 20 : HDRInterface.simulatedLive ?? 1
        if value != headroom { headroom = value }
        settle(live)
        if window != nil { check.noteReading() }
    }

    /// Takes over the live headroom once it stands still: a display that is asked for more goes up over a moment, and following it would show the
    /// interface dim first. A read that has not settled is looked at again soon, a limited number of times.
    private func settle(_ live: Double) {
        let given = HDRInterface.simulatedHeadroom == nil ? live : HDRInterface.simulatedLive ?? headroom
        guard live != liveHeadroom || given != givenNow else { unsettled = nil; return }
        if window == nil || poll == nil || unsettled?.value == live || (unsettled?.tries ?? 0) >= 40 {
            unsettled = nil
            if live != liveHeadroom { liveHeadroom = live }
            if given != givenNow { givenNow = given }
            return
        }
        unsettled = (live, (unsettled?.tries ?? 0) + 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in MainActor.assumeIsolated { if self?.unsettled != nil { self?.refresh() } } }
    }

    // MARK: The request

    /// The window's setting, with every change of it.
    func follow(_ strength: InterfaceHDRStrength) {
        guard isSettingOff != (strength == .off) else { return }
        isSettingOff = strength == .off
        updatePolling()
    }

    /// The setting or the display says what the window should ask for (nil: nothing). Called with every change, also before the window is known.
    func want(_ peak: Double?) {
        guard peak != wantedPeak else { return }
        wantedPeak = peak
        if peak != nil, window != nil { check.begin() } else { check.end() }
        request?.ask(peak, step: check.step)
    }

    /// The window came to another display, back from the Dock, or the Mac woke: drawn again, and looked at again.
    private func askAgain() {
        refresh()
        guard wantedPeak != nil else { return }
        request?.redraw()
        check.begin()
    }

    private var reading: HDRRequestCheck.Reading {
        let seen = !windowClosed && window.map(isWindowLive) == true
        if let simulated = HDRInterface.simulatedHeadroom { return .init(live: HDRInterface.simulatedLive ?? simulated, potential: simulated, isSeen: seen) }
        let display = EDR.display(of: window?.screen)
        return .init(live: display.currentHeadroom, potential: display.potentialHeadroom, isSeen: seen)
    }

    /// The window in numbers, for the reports.
    var status: HDRWindowStatus? {
        guard let window else { return nil }
        let strength = Preferences.shared.interfaceHDR
        let now = reading
        var root = window
        while let parent = root.sheetParent ?? root.parent { root = parent }
        return HDRWindowStatus(name: HDRWindowStatus.kind(of: window), strength: strength, asked: HDRInterface.peak(strength: strength, displayHeadroom: headroom), live: now.live,
                               potential: now.potential, isAlive: request?.isAlive == true, step: check.step, outcome: check.outcome,
                               isFilmPlaying: (root.windowController as? PlayerWindowController)?.model.isPlaying == true)
    }
}

/// One open window in numbers: what it asks the display for and what it gets.
struct HDRWindowStatus: Equatable, Sendable {
    /// What kind of window it is. Never a file's name: the title of a player window is one.
    let name: String
    let strength: InterfaceHDRStrength
    let asked: Double
    let live: Double
    let potential: Double
    let isAlive: Bool
    let step: HDRRequestStep
    let outcome: HDRRequestCheck.Outcome
    let isFilmPlaying: Bool

    @MainActor static func kind(of window: NSWindow) -> String {
        if let parent = window.sheetParent { return "Sheet on \(kind(of: parent))" }
        if window.windowController is PlayerWindowController { return "Player" }
        if window.parent != nil { return "Popover" }
        return window.title.isEmpty ? "Window" : window.title
    }

    var line: String {
        "\(name): \(strength.label), asks for \(HDRDisplayReading.number(asked))×, display gives \(HDRDisplayReading.number(live))× of \(HDRDisplayReading.number(potential))×, "
            + "request \(isAlive ? "alive" : "none") (\(step.label), \(outcome.rawValue)), film \(isFilmPlaying ? "playing" : "not playing")"
    }

    /// Every open window that has Reel's interface.
    @MainActor static var all: [HDRWindowStatus] { HDRDisplayWatcher.open.compactMap(\.status) }
}

/// Puts the window's request into it (see `HDRRequestView`).
private struct HDRRequestHost: NSViewRepresentable {
    let watcher: HDRDisplayWatcher
    let strength: InterfaceHDRStrength
    let headroom: Double
    let hdr: HDRInterface

    private var peak: Double? {
        let peak = HDRInterface.peak(strength: strength, displayHeadroom: headroom)
        return peak > 1.001 ? peak : nil
    }

    func makeNSView(context: Context) -> HDRRequestView {
        let view = HDRRequestView()
        watcher.follow(strength)
        watcher.want(peak)
        watcher.request = view
        watcher.title.show(hdr)
        return view
    }

    func updateNSView(_ nsView: HDRRequestView, context: Context) {
        watcher.follow(strength)
        watcher.want(peak)
        watcher.title.show(hdr)
    }
}
