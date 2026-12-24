import SwiftUI

/// The red recording mark: a dot, "REC" and the time, in a fixed-size capsule at the top right of the picture. It stays while the control bar
/// hides, and its size does not change as the time counts up. Same glass capsule (with the scrim, halo and solid look) as the sleep and skip pills,
/// so it reads over dark and bright pictures alike.
struct RecordIndicator: View {
    let model: PlayerModel
    /// Inside the top-right pill column (the column places it); otherwise it positions itself at the top right.
    var embedded = false
    @Bindable private var registry = RecordingRegistry.shared

    static let size = CGSize(width: 132, height: 28)

    var body: some View {
        if let session = registry.session(for: model) {
            if embedded {
                mark(session)
            } else {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        mark(session)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, TopPillLayout.topMargin)
                .padding(.trailing, TopPillLayout.trailingMargin)
            }
        }
    }

    private func mark(_ session: RecordingSession) -> some View {
        TimelineView(.periodic(from: session.started, by: 1)) { context in
            let seconds = max(0, context.date.timeIntervalSince(session.started))
            Button { registry.stop(model) } label: {
                HStack(spacing: 6) {
                    Circle().fill(.hdr(Color.red)).frame(width: 9, height: 9)
                    Text("REC")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.hdrWhite)
                    Text(TimeFormatting.clock(seconds, forceHours: true))
                        .font(.system(size: 12, weight: .regular).monospacedDigit())
                        .foregroundStyle(.hdrWhite(0.85))
                    Image(systemName: "stop.fill").hdrSymbol()
                        .font(.system(size: 9))
                        .foregroundStyle(.hdrWhite(0.85))
                }
                .frame(width: Self.size.width, height: Self.size.height)
                .reelGlass(cornerRadius: Self.size.height / 2, tint: Color.black.opacity(SolidSurface.scrim))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Stop recording")
            .accessibilityLabel("Recording")
            .accessibilityValue(TimeFormatting.clock(seconds, forceHours: true))
            .accessibilityHint("Stops the recording")
        }
    }
}
