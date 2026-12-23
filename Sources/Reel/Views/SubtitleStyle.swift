import SwiftUI

/// How text subtitles look: the user's choices from Settings ▸ Subtitle Style.
struct SubtitleStyle: Equatable {
    enum TextColor: String, CaseIterable, Identifiable {
        case white, yellow, cyan, green, orange, pink
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
        var color: Color {
            switch self {
            case .white: .white
            case .yellow: Color(red: 1, green: 0.92, blue: 0.3)
            case .cyan: Color(red: 0.4, green: 0.92, blue: 1)
            case .green: Color(red: 0.5, green: 1, blue: 0.5)
            case .orange: Color(red: 1, green: 0.67, blue: 0.25)
            case .pink: Color(red: 1, green: 0.6, blue: 0.8)
            }
        }
    }

    enum Background: String, CaseIterable, Identifiable {
        /// Text only, with a soft shadow.
        case none
        /// A translucent box behind the text.
        case box
        /// A solid dark outline around the letters, no box.
        case outline
        var id: String { rawValue }
        var label: String {
            switch self {
            case .none: "None"
            case .box: "Box"
            case .outline: "Outline"
            }
        }
    }

    /// Distance from the bottom of the picture to the text, as a share of the picture's height.
    static let marginRange: ClosedRange<Double> = 0.02...0.40
    static let defaultMargin = 0.08

    var textColor: TextColor = .white
    var background: Background = .box
    var bottomMargin = SubtitleStyle.defaultMargin
    /// Closed captions keep the pen colors, italics and underline they carry (Settings ▸ Subtitles). Everything else about the look stays the viewer's.
    var useCaptionStyle = false
}

/// The styled subtitle text itself; the overlay and the Settings preview both draw it.
struct StyledSubtitleText: View {
    let text: String
    let fontSize: CGFloat
    let style: SubtitleStyle
    /// Closed captions only: styled runs, drawn instead of `text` when the viewer asked for the caption's own style.
    var runs: [CaptionRun]? = nil

    var body: some View {
        content
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(style.textColor.color)
            .multilineTextAlignment(.center)
            .lineSpacing(2)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background {
                if style.background == .box {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.55))
                }
            }
            .modifier(OutlineShadow(style: style.background))
    }

    @ViewBuilder private var content: some View {
        if style.useCaptionStyle, let runs, runs.contains(where: { !$0.isPlain }) {
            Text(Self.attributed(runs, fontSize: fontSize))
        } else {
            Text(text)
        }
    }

    /// The runs as one attributed string: explicit colors as plain sRGB (a caption never asks for more than 100 percent, and nothing here is boosted), italics, underline.
    static func attributed(_ runs: [CaptionRun], fontSize: CGFloat) -> AttributedString {
        var out = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if let color = run.color, color != .white {
                piece.foregroundColor = Color(.sRGB, red: Double(color.red) / 255, green: Double(color.green) / 255, blue: Double(color.blue) / 255, opacity: 1)
            }
            if run.italic { piece.font = .system(size: fontSize, weight: .semibold).italic() }
            if run.underline { piece.underlineStyle = .single }
            out.append(piece)
        }
        return out
    }
}

private struct OutlineShadow: ViewModifier {
    let style: SubtitleStyle.Background

    func body(content: Content) -> some View {
        switch style {
        case .outline:
            // No stroke API for Text: four hard shadows around the glyphs plus a soft one read as an outline.
            content
                .shadow(color: .black, radius: 0, x: 1.3, y: 0)
                .shadow(color: .black, radius: 0, x: -1.3, y: 0)
                .shadow(color: .black, radius: 0, x: 0, y: 1.3)
                .shadow(color: .black, radius: 0, x: 0, y: -1.3)
                .shadow(color: .black.opacity(0.8), radius: 2)
        case .box:
            content.shadow(color: .black.opacity(0.8), radius: 1.5)
        case .none:
            content.shadow(color: .black.opacity(0.9), radius: 2.5)
        }
    }
}
