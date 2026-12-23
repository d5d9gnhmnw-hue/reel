import SwiftUI

/// Takes the place of the "time left" label while the timeline has a live edge: "LIVE" with a red dot when playback is at the newest picture,
/// the distance behind it in gray otherwise. Pressing it goes to the edge. Always 68 × 20: nothing about it changes size.
struct LiveEdgeButton: View {
    @Bindable var model: PlayerModel
    static let size = CGSize(width: 68, height: 20)

    var body: some View {
        let atEdge = model.isAtLiveEdge
        let finished = model.liveTimeline?.isFinished ?? false
        Button { model.goToLive() } label: { LiveEdgeLabel(model: model) }
        .buttonStyle(.plain)
        .disabled(!model.canGoToLive || finished)
        .help(model.goToLiveReason ?? (atEdge ? "Playing at the newest picture" : "Go to the newest picture"))
        .accessibilityLabel(model.goToLiveTitle)
        .accessibilityValue(atEdge ? "at the newest picture" : "\(TimeFormatting.spoken(model.secondsBehindLive)) behind")
    }
}

/// What the button draws. Separate so the HDR scene can draw it without the dimming of a button that has no engine behind it.
struct LiveEdgeLabel: View {
    var model: PlayerModel

    var body: some View {
        let atEdge = model.isAtLiveEdge
        let finished = model.liveTimeline?.isFinished ?? false
        let edgeTitle = model.liveTimeline?.kind == .growingFile ? "END" : "LIVE"
        HStack(spacing: 5) {
            Circle().fill(.hdr(atEdge && !finished ? Color.red : Color.gray)).frame(width: 7, height: 7)
            Text(atEdge ? edgeTitle : "−" + TimeFormatting.clock(model.secondsBehindLive, forceHours: model.secondsBehindLive >= 3600))
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.hdrWhite(atEdge ? 1 : 0.8))
        }
        .padding(.horizontal, 8)
        .frame(width: LiveEdgeButton.size.width, height: LiveEdgeButton.size.height)
        .background(.hdr(Color.black.opacity(0.45)), in: Capsule())
        .contentShape(Capsule())
    }
}
