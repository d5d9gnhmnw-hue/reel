import SwiftUI

/// The notice under Playback ▸ At End of Playlist: what will happen, how long is left, and Cancel. Same size and place as the sleep timer's offer
/// (the two never show together in one window); the clock is monospaced and reserves its width.
struct EndActionPill: View {
    private var end: EndOfPlaylistAction { EndOfPlaylistAction.shared }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "moon.zzz.fill").hdrSymbol()
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.hdr(Color.indigo.mix(with: .white, by: 0.45)))
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(end.action.noticeStart)
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(.hdrWhite(0.85))
            Text(SleepTimer.clockText(end.secondsLeft) ?? "0:30")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.hdrWhite)
                .frame(minWidth: 38, alignment: .leading)
            Button(action: { end.cancel() }) {
                Text("Cancel")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.hdr(Color.black))
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(.hdrWhite, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel")
            .accessibilityHint("Keeps the Mac as it is")
        }
        .padding(.horizontal, 16)
        .frame(height: SkipMarkerPill.height)
        .reelGlass(cornerRadius: SkipMarkerPill.height / 2, tint: Color.black.opacity(SolidSurface.scrim))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("End of playlist")
        .accessibilityValue("\(end.action.noticeStart) \(SleepTimer.clockText(end.secondsLeft) ?? "a moment")")
    }
}

/// Which pill the top slot shows: the end-of-playlist notice while one is counting, the sleep timer's offer otherwise.
struct SleepOrEndPill: View {
    var body: some View {
        if EndOfPlaylistAction.shared.isCounting { EndActionPill() } else { SleepOfferPill() }
    }
}
