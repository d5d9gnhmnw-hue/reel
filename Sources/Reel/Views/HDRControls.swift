import SwiftUI

// Interface HDR for what Reel does not draw itself: the system's buttons, switches, pop-ups, sliders, text fields and progress bars.
//
// Their marks cannot be given a color above 1.0 (AppKit draws them at SDR white, a tint is cut off there), but the finished control can be
// multiplied by one: `colorMultiply` with an extended white raises everything the control draws by the same factor, in every state and size,
// and leaves black black. With the interface inactive the factor is 1 and the control draws the same pixels as without it (tested).
//
// A window's plain buttons, menu buttons, switches, checkboxes, progress views and labeled rows get this from `reelHDREnvironment()`. Text without a
// style of its own needs `.hdrPrimary` or, where the system chooses its look (a form's header, a sidebar), `.hdrControl()` too; a default style for a
// whole window would keep disabled labels from being dimmed. A control with a style of its own
// (`.pickerStyle`, `.buttonStyle(.borderedProminent)`, …), a picker, slider, stepper, link or text field needs `.hdrControl()`: SwiftUI has no way to
// set it for all of them. A test reads the sources and names a control that has neither.

private struct HDRControl: ViewModifier {
    let inLightWindows: Bool
    let words: Bool
    @Environment(\.hdrInterface) private var hdr
    @Environment(\.colorScheme) private var scheme

    private var isRaised: Bool { hdr.isActive && (inLightWindows || scheme == .dark) }

    func body(content: Content) -> some View {
        content
            .modifier(HDRWords(isOn: words))
            // Marks inside the control (a label's symbol, a tint) follow the factor, so they must not be raised a second time.
            .environment(\.hdrInterface, .off)
            .transformEnvironment(\.hdrRaisedAsAWhole) { $0 = $0 || isRaised }
            .colorMultiply(isRaised ? hdr.white() : .white)
    }
}

extension EnvironmentValues {
    /// Inside a control that `hdrControl()` raises: its marks are drawn at normal white and multiplied afterward.
    @Entry var hdrRaisedAsAWhole = false
}

/// The words of a control (a switch's label, a row's name, a form's heading) are ordinary text: the system draws them, light on dark, as white at 85 %,
/// here they are white, so that they come out as bright as the text beside the control. Words of a control that is switched off stay as the system
/// draws them. Only for controls whose words have no color of their own: a link or a plain button would lose it.
private struct HDRWords: ViewModifier {
    let isOn: Bool
    @Environment(\.hdrRaisedAsAWhole) private var isRaised
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if isOn, isRaised, isEnabled, scheme == .dark {
            content.foregroundStyle(Color.white, Color(nsColor: .secondaryLabelColor), Color(nsColor: .tertiaryLabelColor))
        } else {
            content
        }
    }
}

/// `.buttonStyle(.hdrGlass)` and `.hdrGlassProminent`: the system's glass buttons with a raised label. The glass itself stays as it is, like all glass, and a glass button is not multiplied: that would make
/// a flat picture of what the glass lets through.
private struct HDRGlassLabel: ViewModifier {
    @Environment(\.hdrInterface) private var hdr
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if hdr.isActive { content.foregroundStyle(hdr.white(isEnabled ? 1 : 0.35)) } else { content }
    }
}

/// A symbol made of several parts (a film strip with a stack behind it, a check mark cut out of a circle) is drawn into a picture that ends at SDR white,
/// however bright its color is. Raised, the symbol is therefore the stencil through which the color shows. It uses the style it is given, as
/// always; with the interface inactive it is the plain symbol.
private struct HDRSymbol: ViewModifier {
    @Environment(\.hdrInterface) private var hdr

    func body(content: Content) -> some View {
        if hdr.isActive {
            content.hidden().overlay { Rectangle().fill(.foreground).mask { content } }
        } else {
            content
        }
    }
}

/// A row of a sidebar. The system takes the symbol out of the label and draws it itself, in the accent color, white in the selected row, or gray while
/// the window is not in front; nothing outside the symbol reaches it, so the raised symbol gets its color here. A light window that is not in front
/// has solid gray words and symbols, and a brighter gray would vanish on a light background: they stay.
struct HDRSidebarLabel: View {
    let title: String
    let symbol: String
    @Environment(\.hdrInterface) private var hdr
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var isInFront

    var body: some View {
        if hdr.isActive, isInFront || scheme == .dark {
            Label { Text(title).hdrControl() } icon: { Image(systemName: symbol).hdrSymbol().foregroundStyle(HDRSidebarSymbolStyle()).accessibilityHidden(true) }
        } else {
            Label(title, systemImage: symbol)   // HDR-exempt: normal white, see above
        }
    }
}

/// Only a style learns that the row behind it is the selected one in the accent color; the label around it is not told.
private struct HDRSidebarSymbolStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        let color: HDRForeground = !environment.appearsActive ? .hdrWhite(0.35) : environment.backgroundProminence == .increased ? .hdrWhite : .hdr(.accentColor)
        return color.resolve(in: environment)
    }
}

extension Image {
    /// Lets a system symbol go above SDR white; every `Image(systemName:)` needs it (a test checks). It comes first, before the font and the style.
    func hdrSymbol() -> some View { modifier(HDRSymbol()) }
}

/// The defaults of a window. They only wrap the system's own look, whatever it is in that place.
private struct HDRButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Button(configuration).hdrControl() }
}

private struct HDRMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View { Menu(configuration).hdrControl() }
}

private struct HDRToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { Toggle(configuration).hdrControl(words: true) }
}

private struct HDRProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View { ProgressView(configuration).hdrControl() }
}

private struct HDRRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent { configuration.content } label: { configuration.label.modifier(HDRWords(isOn: true)) }.hdrControl()
    }
}

struct HDRGlassButtonStyle: PrimitiveButtonStyle {
    var isProminent = false

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        let button = Button(role: configuration.role, action: configuration.trigger) { configuration.label.modifier(HDRGlassLabel()) }
        if isProminent { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.glass) }
    }
}

extension PrimitiveButtonStyle where Self == HDRGlassButtonStyle {
    static var hdrGlass: HDRGlassButtonStyle { HDRGlassButtonStyle() }
    static var hdrGlassProminent: HDRGlassButtonStyle { HDRGlassButtonStyle(isProminent: true) }
}

extension View {
    /// Raises a control that the system draws to the brightness of the interface (see the file comment). `inLightWindows: false` is for a sidebar's
    /// headings, which are a solid gray: a brighter gray would vanish on a light background.
    /// `words: true` gives the control's own words the whole brightness (see `HDRWords`).
    func hdrControl(inLightWindows: Bool = true, words: Bool = false) -> some View { modifier(HDRControl(inLightWindows: inLightWindows, words: words)) }

    /// What every plain control in a window gets without being asked for (used by `reelHDREnvironment`).
    func hdrDefaults() -> some View {
        self
            .buttonStyle(HDRButtonStyle())
            .menuStyle(HDRMenuStyle())
            .toggleStyle(HDRToggleStyle())
            .progressViewStyle(HDRProgressStyle())
            .labeledContentStyle(HDRRowStyle())
    }

    /// `.sheet`, with Interface HDR: a sheet is a window of its own and asks the display itself.
    func hdrSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().reelHDREnvironment() }
    }

    func hdrSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(item: item, onDismiss: onDismiss) { content($0).reelHDREnvironment() }
    }

    /// `.popover`, with Interface HDR.
    func hdrPopover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge? = nil, @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) { content().reelHDREnvironment() }
    }
}

/// Under the picker in Settings: what the display of this window really gives the interface now. Always one line, so nothing moves when it changes.
struct HDRDisplayLine: View {
    @Environment(\.hdrDisplay) private var display

    var body: some View {
        Text(display.sentence)
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.hdrSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
