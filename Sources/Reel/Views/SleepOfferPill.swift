import SwiftUI

/// The last minute of a sleep timer, after a key or a click: how long is left and a "Keep Watching" button. Its size never changes (the clock
/// is monospaced and reserves its width); the state shows in color only.
struct SleepOfferPill: View {
    private var timer: SleepTimer { SleepTimer.shared }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "moon.zzz.fill").hdrSymbol()
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.hdr(Color.indigo.mix(with: .white, by: 0.45)))
                .frame(width: 22)
                .accessibilityHidden(true)
            Text("Pausing in")
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(.hdrWhite(0.85))
            Text(SleepTimer.clockText(timer.secondsLeft) ?? "0:00")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.hdrWhite)
                .frame(minWidth: 38, alignment: .leading)
            Button(action: { timer.keepWatching() }) {
                Text("Keep Watching")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.hdr(Color.black))
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(.hdrWhite, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Keep Watching")
            .accessibilityHint("Delays the sleep timer by the same amount")
        }
        .padding(.horizontal, 16)
        .frame(height: SkipMarkerPill.height)
        .reelGlass(cornerRadius: SkipMarkerPill.height / 2, tint: Color.black.opacity(SolidSurface.scrim))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sleep timer")
        .accessibilityValue("Pausing in \(SleepTimer.clockText(timer.secondsLeft) ?? "a moment")")
    }
}
