import AppKit
import SwiftUI

// Whole-interface HDR: every foreground mark Reel draws in a player window follows the Interface HDR setting, not only the
// twelve named highlights. A foreground style resolves against the environment: with the interface active it returns the
// same color with its LINEAR red, green and blue multiplied by the window's gain (alpha untouched, so white at 60 % stays
// 60 % of the boosted white and a deliberately dim gray stays proportionally dim); otherwise it returns exactly the style
// the view used before. Backgrounds, scrims, shadows, glass and picture content never use it.

/// A foreground color that rises above SDR white with the interface (see the file comment).
struct HDRForeground: ShapeStyle {
    /// What to draw when no headroom is in use, and the color to scale when there is.
    enum Base: Sendable {
        case color(Color)
        /// The system label levels (what `.primary`, `.secondary`, `.tertiary`, `.quaternary` are in a dark window).
        case primary, secondary, tertiary, quaternary
    }

    let base: Base

    init(_ color: Color) { base = .color(color) }
    init(level: Base) { base = level }

    /// The style exactly as it was before (so an inactive interface draws the same pixels as always).
    private var plain: AnyShapeStyle {
        switch base {
        case .color(let c): AnyShapeStyle(c)
        case .primary: AnyShapeStyle(.primary)
        case .secondary: AnyShapeStyle(.secondary)
        case .tertiary: AnyShapeStyle(.tertiary)
        case .quaternary: AnyShapeStyle(.quaternary)
        }
    }

    /// Ordinary text. The system draws it, light on dark, as white at 85 %; raised, it gets the whole of the brightness the person chose.
    private var isOrdinaryText: Bool {
        switch base {
        case .primary: true
        case .color(let c): c == .primary
        default: false
        }
    }

    /// The color that gets scaled.
    private var source: Color {
        switch base {
        case .color(let c): c
        case .primary: Color(nsColor: .labelColor)
        case .secondary: Color(nsColor: .secondaryLabelColor)
        case .tertiary: Color(nsColor: .tertiaryLabelColor)
        case .quaternary: Color(nsColor: .quaternaryLabelColor)
        }
    }

    /// The boosted color in `environment`, or nil when the interface is not active (the style is then `plain`).
    func boostedColor(in environment: EnvironmentValues) -> Color? {
        let hdr = environment.hdrInterface
        guard hdr.isActive else { return nil }
        // The accent color resolves to a gray in a disabled view, although the view draws it in color.
        var enabled = environment
        enabled.isEnabled = true
        var color = source.resolve(in: enabled)
        if isOrdinaryText, color.linearRed > 0.5 { color.opacity = 1 }
        return hdr.boosted(color)
    }

    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if let color = boostedColor(in: environment) { return AnyShapeStyle(color) }
        // Inside a control that is raised as a whole: the control brings the brightness, the text only has to be white.
        if environment.hdrRaisedAsAWhole, isOrdinaryText, source.resolve(in: environment).linearRed > 0.5 { return AnyShapeStyle(Color.white) }
        return plain
    }
}

extension ShapeStyle where Self == HDRForeground {
    /// `base` raised above SDR white when the interface is active; exactly `base` otherwise.
    static func hdr(_ base: Color) -> HDRForeground { HDRForeground(base) }
    static var hdrWhite: HDRForeground { HDRForeground(.white) }
    /// White at an opacity (the opacity applies to the boosted white, so the hierarchy is kept).
    static func hdrWhite(_ opacity: Double) -> HDRForeground { HDRForeground(Color.white.opacity(opacity)) }
    /// A solid gray (0 is black, 1 is white).
    static func hdrGray(_ white: Double) -> HDRForeground { HDRForeground(Color(white: white)) }
    static var hdrPrimary: HDRForeground { HDRForeground(level: .primary) }
    static var hdrSecondary: HDRForeground { HDRForeground(level: .secondary) }
    static var hdrTertiary: HDRForeground { HDRForeground(level: .tertiary) }
}

extension HDRInterface {
    /// A resolved color with its linear channels scaled by the window's gain (alpha untouched), as an extended range `Color`.
    func boosted(_ resolved: Color.Resolved) -> Color {
        let gain = Float(effectivePeak)
        return Color(.sRGBLinear, red: Double(resolved.linearRed * gain), green: Double(resolved.linearGreen * gain),
                     blue: Double(resolved.linearBlue * gain), opacity: Double(resolved.opacity))
    }

    /// White at `opacity`, boosted when the interface is active: a `Color` for the few places that need one.
    func white(_ opacity: Double = 1) -> Color {
        guard isActive else { return Color.white.opacity(opacity) }
        return Color(.sRGBLinear, red: effectivePeak, green: effectivePeak, blue: effectivePeak, opacity: opacity)
    }

    /// Any sRGB color (components 0...1) boosted when active; the plain color otherwise.
    func color(red: Double, green: Double, blue: Double, opacity: Double = 1) -> Color {
        guard isActive else { return Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity) }
        let g = effectivePeak
        return Color(.sRGBLinear, red: HDRTone.linear(red) * g, green: HDRTone.linear(green) * g, blue: HDRTone.linear(blue) * g, opacity: opacity)
    }

    /// For AppKit and Core Animation drawing: the extended linear sRGB components of a color, boosted when active.
    func extendedLinear(red: Double, green: Double, blue: Double, alpha: Double = 1) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let g = isActive ? effectivePeak : 1
        return (CGFloat(HDRTone.linear(red) * g), CGFloat(HDRTone.linear(green) * g), CGFloat(HDRTone.linear(blue) * g), CGFloat(alpha))
    }

    /// An `NSColor` wrapping the extended linear `CGColor` (values may exceed 1.0). Plain sRGB when not active.
    func nsColor(red: Double, green: Double, blue: Double, alpha: Double = 1) -> NSColor {
        guard isActive else { return NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
        return NSColor(cgColor: cgColor(red: red, green: green, blue: blue, alpha: alpha)) ?? NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// A `CGColor` in extended linear sRGB (values may exceed 1.0). Plain sRGB when not active.
    func cgColor(red: Double, green: Double, blue: Double, alpha: Double = 1) -> CGColor {
        guard isActive else { return CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
        let c = extendedLinear(red: red, green: green, blue: blue, alpha: alpha)
        return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, components: [c.r, c.g, c.b, c.a])!
    }
}

/// The hairline between the playlist panel's header, rows and footer: the system divider at half strength as always, and
/// a white hairline that follows the interface when it is active.
struct HDRDivider: View {
    @Environment(\.hdrInterface) private var hdr

    var body: some View {
        if hdr.isActive {
            Rectangle().fill(.hdrWhite(0.18)).frame(height: 1)
        } else {
            Divider().opacity(0.5)
        }
    }
}
