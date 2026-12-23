import AppKit
import SwiftUI

/// The four system display settings Reel adapts to. Views read them from `\.reelA11y`; the snapshot gate and the tests can
/// force any of them (`ReelA11y.forced`) because the real switches live in System Settings.
struct ReelA11y: Equatable, Sendable {
    var reduceMotion = false
    var reduceTransparency = false
    var increaseContrast = false
    var differentiateWithoutColor = false

    /// Glass is replaced by a solid, bordered surface.
    var solidSurfaces: Bool { reduceTransparency || increaseContrast }

    /// Settings forced on top of the system's (debug and tests only). Only the fields set to true win.
    nonisolated(unsafe) static var forced = ReelA11y()

    /// What System Settings says right now, with anything forced added.
    @MainActor
    static var current: ReelA11y {
        let workspace = NSWorkspace.shared
        return ReelA11y(reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
                        reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                        increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
                        differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor).merged(with: forced)
    }

    func merged(with other: ReelA11y) -> ReelA11y {
        ReelA11y(reduceMotion: reduceMotion || other.reduceMotion,
                 reduceTransparency: reduceTransparency || other.reduceTransparency,
                 increaseContrast: increaseContrast || other.increaseContrast,
                 differentiateWithoutColor: differentiateWithoutColor || other.differentiateWithoutColor)
    }
}

private struct ReelA11yKey: EnvironmentKey {
    static let defaultValue = ReelA11y()
}

extension EnvironmentValues {
    var reelA11y: ReelA11y {
        get { self[ReelA11yKey.self] }
        set { self[ReelA11yKey.self] = newValue }
    }
}

/// Injects `\.reelA11y` at the root of a window: the system's environment values plus anything forced.
private struct ReelA11yReader: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    func body(content: Content) -> some View {
        content.environment(\.reelA11y, ReelA11y(reduceMotion: reduceMotion, reduceTransparency: reduceTransparency,
                                                 increaseContrast: contrast == .increased,
                                                 differentiateWithoutColor: differentiate).merged(with: ReelA11y.forced))
    }
}

extension View {
    func reelA11yEnvironment() -> some View { modifier(ReelA11yReader()) }

    /// Liquid Glass, or a solid bordered surface when Reduce Transparency or Increase Contrast is on.
    /// `underlay: false` leaves out the black laid under the glass: the control bar gets its contrast from the dimming
    /// gradient behind it (`ControlsDimming`), so its glass stays glass.
    func reelGlass(cornerRadius: CGFloat, tint: Color? = nil, interactive: Bool = false, underlay: Bool = true) -> some View {
        modifier(ReelGlass(cornerRadius: cornerRadius, tint: tint, interactive: interactive, underlay: underlay))
    }
}

private struct ReelGlass: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool
    var underlay = true
    @Environment(\.reelA11y) private var a11y

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if a11y.solidSurfaces {
            content
                .background(shape.fill(SolidSurface.fill))
                .overlay(shape.strokeBorder(.hdrWhite(a11y.increaseContrast ? SolidSurface.strongBorder : SolidSurface.border), lineWidth: a11y.increaseContrast ? 1.5 : 1))
        } else {
            // The scrim sits under the glass, which then blurs and highlights it: over a white picture the glass alone
            // would turn light gray and white text would lose contrast.
            content
                .background(shape.fill(Color.black.opacity(tint == nil || !underlay ? 0 : SolidSurface.scrim)))
                .glassEffect(glass, in: .rect(cornerRadius: cornerRadius))
                // A soft dark halo gives the edge something to stand against on a white picture; on dark video it is invisible.
                .shadow(color: .black.opacity(SolidSurface.haloOpacity), radius: SolidSurface.haloRadius, y: 3)
        }
    }

    private var glass: Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }
}

/// The solid look that replaces glass, and the colors text uses on any dark surface in the player.
enum SolidSurface {
    /// Black laid under glass so white text keeps 4.5:1 even over a white picture (measured by `--snapshot`).
    static let scrim = 0.5
    /// The control bar's own light tint, over the dimming gradient behind it.
    static let barTint = 0.36
    /// Darkest point of that gradient (at the window's bottom edge) and the share of the window height it reaches.
    static let dimmingPeak = 0.88
    static let dimmingHeight: CGFloat = 260
    static let haloOpacity = 0.3
    static let haloRadius: CGFloat = 14
    static let fill = Color(white: 0.11)
    static let border = 0.28
    static let strongBorder = 0.75
}

/// The system accent color for marks and text on the player's dark glass. The plain accent blue is about 2:1 there; mixed
/// toward white it stays recognizably the accent and measures above 4.5:1 (see DesignPassTests).
enum AccentOnDark {
    /// The least the accent is mixed toward white, and the luminance the result must reach: 0.73 is 4.5:1 against the
    /// panel's dark glass at its lightest (luminance 0.12; measured 0.09 over a white picture).
    static let minimumWhiteMix: CGFloat = 0.55
    static let minimumLuminance = 0.73

    static var color: Color {
        let rgb = rgb(accent: NSColor.controlAccentColor)   // HDR-exempt: computes the accent tone that HDRTone.accent boosts
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    static func rgb(accent: NSColor) -> (r: Double, g: Double, b: Double) {
        let c = accent.usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1)
        var amount = minimumWhiteMix
        func mixed(_ v: CGFloat) -> Double { Double(v + (1 - v) * amount) }
        while amount < 1 {
            if Contrast.luminance(r: mixed(c.redComponent), g: mixed(c.greenComponent), b: mixed(c.blueComponent)) >= minimumLuminance { break }
            amount += 0.02
        }
        return (mixed(c.redComponent), mixed(c.greenComponent), mixed(c.blueComponent))
    }
}

/// Corner radii used across the player, so nested and neighboring surfaces agree.
enum Radius {
    /// Large floating surfaces: the control bar and the playlist panel.
    static let surface: CGFloat = 20
    /// Smaller cards over the picture: statistics, the center message, the failure card, the welcome list.
    static let card: CGFloat = 16
    /// Thumbnails: the playlist rows and the timeline preview.
    static let thumbnail: CGFloat = 6
}

/// The soft dark gradient behind the control bar (what video players draw so white controls stay legible on any
/// picture). It replaces the flat 50 % black slab the bar used to carry under its glass.
struct ControlsDimming: View {
    var body: some View {
        LinearGradient(stops: [.init(color: .black.opacity(0), location: 0),
                               .init(color: .black.opacity(SolidSurface.dimmingPeak * 0.3), location: 0.3),
                               .init(color: .black.opacity(SolidSurface.dimmingPeak * 0.8), location: 0.56),
                               .init(color: .black.opacity(SolidSurface.dimmingPeak), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            // Up to 260 points tall but never taller than the window: a fixed height made windows under 260 points lay out too tall.
            .frame(maxHeight: SolidSurface.dimmingHeight)
            .layoutPriority(1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// WCAG contrast math, used by the tests and the snapshot gate to measure text over bright video.
enum Contrast {
    /// Relative luminance of an sRGB color (components 0...1).
    static func luminance(r: Double, g: Double, b: Double) -> Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    static func ratio(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Contrast of white text drawn at `alpha` over a background of the given luminance.
    static func whiteText(alpha: Double = 1, over background: Double) -> Double {
        // White at partial opacity over the background blends toward it.
        let blended = background + (1 - background) * alpha
        return ratio(blended, background)
    }
}

/// Spoken announcements for changes that are otherwise only visible for a moment (the center HUD).
@MainActor
enum Announcer {
    /// Every announcement made, newest last (tests read it; the app never does).
    private(set) static var log: [String] = []
    static var recordsOnly = false

    static func post(_ text: String) {
        guard !text.isEmpty else { return }
        log.append(text)
        if log.count > 200 { log.removeFirst(100) }
        guard !recordsOnly, let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    static func resetLog() { log = []; pending = nil; pendingTimer?.invalidate(); pendingTimer = nil; lastCoalesced = nil }

    // MARK: Repeating values

    /// How often a repeating value (the volume under a held key) is spoken at most.
    static let coalesceInterval: TimeInterval = 0.5
    private static var lastCoalesced: Date?
    private static var pending: String?
    private static var pendingTimer: Timer?

    /// For a value that changes many times a second: the first change is spoken at once, later ones within `coalesceInterval` are merged and
    /// only the newest is spoken, when the interval is over. VoiceOver never builds a queue that talks on after the key is released.
    static func postCoalesced(_ text: String) {
        let now = Date()
        if let last = lastCoalesced, now.timeIntervalSince(last) < coalesceInterval {
            pending = text
            guard pendingTimer == nil else { return }
            let timer = Timer(timeInterval: coalesceInterval - now.timeIntervalSince(last), repeats: false) { _ in
                MainActor.assumeIsolated {
                    pendingTimer = nil
                    guard let text = pending else { return }
                    pending = nil
                    lastCoalesced = Date()
                    post(text)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            pendingTimer = timer
            return
        }
        pending = nil
        lastCoalesced = now
        post(text)
    }

    /// What a HUD message says out loud: its text, or a description of the symbol when it has none.
    static func text(symbol: String, text: String?) -> String {
        if let text, !text.isEmpty { return text }
        switch symbol {
        case "pause.fill": return "Paused"
        case "play.fill": return "Playing"
        case "forward.frame": return "Next frame"
        case "backward.frame": return "Previous frame"
        default: return ""
        }
    }
}

extension TimeFormatting {
    /// A duration the way VoiceOver should say it: "1 minute 20 seconds", "42 minutes", "2 hours 5 minutes".
    static func spoken(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "unknown" }
        let total = Int(min(max(0, seconds), maximumSeconds).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        var parts: [String] = []
        if h > 0 { parts.append(h == 1 ? "1 hour" : "\(h) hours") }
        if m > 0 { parts.append(m == 1 ? "1 minute" : "\(m) minutes") }
        if s > 0 || parts.isEmpty { parts.append(s == 1 ? "1 second" : "\(s) seconds") }
        return parts.joined(separator: " ")
    }
}

/// Which kind of control in the player window has keyboard focus. A focused button owns Space (it presses the button
/// instead of pausing) and a focused slider owns the arrow keys.
enum ControlFocusKind: Equatable {
    case button, slider
}

/// Lets a control tell the model it gained or lost keyboard focus.
struct ControlFocusReporter {
    var report: (_ id: String, _ kind: ControlFocusKind, _ focused: Bool) -> Void
}

private struct ControlFocusReporterKey: EnvironmentKey {
    static let defaultValue: ControlFocusReporter? = nil
}

extension EnvironmentValues {
    var controlFocusReporter: ControlFocusReporter? {
        get { self[ControlFocusReporterKey.self] }
        set { self[ControlFocusReporterKey.self] = newValue }
    }
}
