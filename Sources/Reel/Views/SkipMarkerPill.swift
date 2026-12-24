import SwiftUI

/// "Skip Intro", "Skip Recap", "Skip Credits" or "Next Episode" (and, for five seconds after an automatic skip, "Watch Intro" that goes
/// back). Same glass capsule as the sleep timer's pill. Its size depends only on its words, never on pointer or press, and its state is
/// shown by the words and the symbol, not by weight.
struct SkipMarkerPill: View {
    let content: SkipPillContent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: content.isUndo ? "arrow.counterclockwise" : "forward.end.fill").hdrSymbol()
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.hdrWhite)
                    .accessibilityHidden(true)
                Text(content.label)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.hdrWhite)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .frame(height: Self.height)
            .reelGlass(cornerRadius: Self.height / 2, tint: Color.black.opacity(SolidSurface.scrim))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(content.label)
        .accessibilityHint(content.accessibilityHint)
        .accessibilityAddTraits(.isButton)
    }

    static let height: CGFloat = 40
}
