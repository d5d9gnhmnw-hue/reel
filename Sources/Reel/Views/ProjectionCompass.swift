import SwiftUI

/// A small compass while a 360 or 180 degree video is looked around: a ring that turns with the view, with a bright mark at the middle of the
/// frame (the direction the picture faces), and a fixed caret for where the viewer looks. Fixed size, never interactive, state shown by color
/// and position only.
struct ProjectionCompass: View {
    let look: ProjectionLook
    static let size: CGFloat = 48

    var body: some View {
        ZStack {
            // The ring: turns opposite to the yaw, so the front mark moves to the side the viewer turned away from.
            ZStack {
                ForEach(0..<8, id: \.self) { i in
                    tick(strong: i % 2 == 0)
                        .rotationEffect(.degrees(Double(i) * 45))
                }
                // The middle of the frame.
                Circle().fill(.hdrWhite).frame(width: 7, height: 7)
                    .frame(width: Self.size, height: Self.size, alignment: .top)
                    .padding(.top, 0)
            }
            .rotationEffect(.degrees(-look.yawDegrees))
            Image(systemName: "arrowtriangle.up.fill").hdrSymbol()
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.hdrWhite(0.9))
        }
        .frame(width: Self.size, height: Self.size)
        .reelGlass(cornerRadius: Self.size / 2, tint: Color.black.opacity(SolidSurface.scrim))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("View direction")
        .accessibilityValue(Self.spoken(look))
    }

    private func tick(strong: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(.hdrWhite(strong ? 0.7 : 0.35)).frame(width: 1.5, height: strong ? 6 : 4)
            Spacer(minLength: 0)
        }
        .frame(width: Self.size, height: Self.size - 6)
    }

    /// "30 degrees right, 10 degrees up" (or "facing the front").
    static func spoken(_ look: ProjectionLook) -> String {
        func part(_ degrees: Double, _ positive: String, _ negative: String) -> String? {
            let value = Int(abs(degrees).rounded())
            return value == 0 ? nil : "\(value) degrees \(degrees > 0 ? positive : negative)"
        }
        let parts = [part(look.yawDegrees, "right", "left"), part(look.pitchDegrees, "up", "down")].compactMap { $0 }
        return parts.isEmpty ? "facing the front" : parts.joined(separator: ", ")
    }
}
