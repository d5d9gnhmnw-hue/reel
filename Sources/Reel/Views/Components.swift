import AppKit
import SwiftUI

/// Reserves the width of the widest candidate so a label never resizes when its text changes.
struct StableText: View {
    let text: String
    let candidates: [String]

    init(_ text: String, among candidates: [String]) {
        self.text = text
        self.candidates = candidates
    }

    var body: some View {
        ZStack {
            ForEach(candidates, id: \.self) { Text($0).hidden() }
            Text(text)
        }
    }
}

/// The keyboard focus ring for the control bar: a white outline that stays visible on glass and on bright video.
struct BarFocusRing: View {
    let cornerRadius: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(.hdrWhite, lineWidth: 2)
            .padding(-1)
            .shadow(color: .black.opacity(0.6), radius: 1.5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A fixed-size icon button for the control bar; hover and press feedback by color only.
struct BarButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 34
    var iconSize: CGFloat = 16
    var isActive = false
    /// VoiceOver label when the tooltip is not the right thing to say (default: the tooltip).
    var name: String?
    /// VoiceOver value ("on", "off", "All") for buttons that carry a state.
    var value: String?
    /// The button switches something on and off (VoiceOver says so).
    var isToggle = false
    var hint: String?
    /// The glyph is an HDR highlight (the play/pause button).
    var highlight: HDRElement?
    let action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.reelA11y) private var a11y
    @Environment(\.hdrInterface) private var hdr
    @Environment(\.controlFocusReporter) private var reporter

    private var tint: Color {
        if isActive { return hdr.color(.activeButton) }
        let plain = hovering ? hdr.white() : hdr.white(a11y.increaseContrast ? 1 : 0.85)
        if let highlight { return hdr.color(highlight, sdr: plain, opacity: hovering ? 1 : 0.85) }
        return plain
    }

    private var hoverFill: Color { hovering ? hdr.white(0.12) : Color.clear }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .medium))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onChange(of: focused) { _, now in reporter?.report(help, .button, now) }
        .foregroundStyle(tint)
        .background(hoverFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .bottom) {
            // With Differentiate Without Color on, "on" is also a bar under the icon, not only the accent color.
            if isActive, a11y.differentiateWithoutColor {
                Capsule().fill(.hdrWhite).frame(width: 14, height: 3).padding(.bottom, 2)
            }
        }
        .overlay { if focused { BarFocusRing(cornerRadius: 8) } }
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(name ?? help)
        .accessibilityValue(value ?? "")
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(isToggle ? .isToggle : [])
    }
}

/// Brief center-of-screen feedback (play, pause, seek, volume, speed). It is announced aloud when it appears,
/// so it is hidden from the accessibility tree rather than read a second time.
struct HUDView: View {
    let message: PlayerModel.HUDMessage
    /// The width of the window the message sits in: the pill keeps 12 points clear of both edges, so in the smallest window a long message
    /// wraps instead of touching them. Nil when the parent already limits the width.
    var windowWidth: CGFloat?

    /// The most width the words get: 420, or less so that the whole pill (glyph 28, gap 10, padding 36) keeps 12 points clear of both window edges.
    /// (A frame(maxWidth:) on the pill would make a short one take the whole width offered, so the limit goes to the text instead.)
    private var textLimit: CGFloat {
        guard let windowWidth else { return 420 }
        return max(20, min(420, windowWidth - 24 - 28 - 10 - 36))
    }

    var body: some View {
        // A compact pill (symbol, then the value) rather than a big tile: it covers less of the picture and of the
        // overlays beside it. Its height is fixed and its minimum width reserves room for the longest values.
        HStack(spacing: 10) {
            HUDGlyph(symbol: message.symbol)
                .frame(width: 28)
            if let text = message.text {
                // A short value gets a pill as wide as its words; a long message (what was carried to this episode) wraps at 420 points, or
                // sooner in a small window, instead of running past it.
                BoundedTextWidth(limit: textLimit) {
                    Text(text)
                        .font(.system(size: 16, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(.hdrWhite)
        .padding(.horizontal, 18)
        .frame(minWidth: 72, minHeight: 52)
        .reelGlass(cornerRadius: 26, tint: Color.black.opacity(SolidSurface.scrim))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Lays out its one child as wide as the child wants, up to `limit` and up to the width on offer; a wider text wraps at that width. (A
/// plain `frame(maxWidth:)` would take the whole limit even for two words.)
private struct BoundedTextWidth: Layout {
    var limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(proposal.width ?? limit, limit)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

extension View {
    /// Fixed-width monospaced time text so the control bar never shifts.
    func timeStyle() -> some View {
        font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(.hdrWhite(0.9))
    }
}

/// The message symbol; play and pause get a short HDR glint as the pill appears.
private struct HUDGlyph: View {
    let symbol: String
    private var glints: Bool { symbol == "play.fill" || symbol == "pause.fill" }

    var body: some View {
        // The glint changes the environment below it, so the image that reads the color sits inside the modifier.
        GlyphImage(symbol: symbol, glints: glints).modifier(GlintIf(enabled: glints))
    }
}

private struct GlyphImage: View {
    let symbol: String
    let glints: Bool
    @Environment(\.hdrInterface) private var hdr

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(glints ? AnyShapeStyle(hdr.color(.messageGlint)) : AnyShapeStyle(.hdrWhite))
    }
}

private struct GlintIf: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.hdrGlint() } else { content }
    }
}

extension View {
    /// While the pointer is over this view, trackpad and wheel gestures on the video stay quiet: it owns its own scrolling and clicks
    /// (the statistics panel, the skip and sleep pills; the control bar and the playlist panel already mark themselves through `isHoveringControls`). `id` names it; the mark goes when the view does.
    func blocksGestures(_ model: PlayerModel, _ id: String) -> some View {
        self
            .onHover { inside in
                if inside { model.gestureBlockers.insert(id) } else { model.gestureBlockers.remove(id) }
            }
            .onDisappear { model.gestureBlockers.remove(id) }
    }
}
