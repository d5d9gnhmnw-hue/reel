import SwiftUI

/// The row that stands where a file's timeline is: a live source has no timeline, only "Live" and how long it has been running.
struct LiveBarRow: View {
    @Bindable var model: PlayerModel
    @Environment(\.reelA11y) private var a11y

    var body: some View {
        HStack(spacing: 10) {
            LivePill(isRunning: model.isPlaying)
            Spacer(minLength: 0)
            Text(TimeFormatting.clock(model.displayTime, forceHours: model.displayTime >= 3600))
                .timeStyle()
                .frame(width: 62, alignment: .trailing)
                .accessibilityLabel("Running for")
                .accessibilityValue(TimeFormatting.spoken(model.displayTime))
        }
        .frame(height: 22)
        .accessibilityElement(children: .contain)
    }
}

/// "● LIVE": red while the picture is running, gray while it is paused (the device keeps running).
struct LivePill: View {
    var isRunning: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(.hdr(isRunning ? Color.red : Color.gray)).frame(width: 7, height: 7)
            Text("LIVE")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.hdrWhite)
        }
        .padding(.horizontal, 8)
        .frame(width: 56, height: 20)
        .background(.hdr(Color.black.opacity(0.45)), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live source")
        .accessibilityValue(isRunning ? "running" : "paused")
    }
}

/// The column of pills at the top right of the picture: the red Record mark, the Live pill (while the control bar is hidden) and the Streaming pill
/// with its Stop button. `TopPillLayout` says where the column goes so nothing else ever covers it or is covered by it.
struct LivePills: View {
    @Bindable var model: PlayerModel
    @Environment(\.reelA11y) private var a11y

    var body: some View {
        VStack(alignment: .trailing, spacing: TopPillLayout.spacing) {
            RecordIndicator(model: model, embedded: true)
            if model.showsFloatingLivePill {
                LivePill(isRunning: model.isPlaying)
                    .padding(4)
                    .reelGlass(cornerRadius: 16, tint: Color.black.opacity(SolidSurface.scrim))
                    .transition(a11y.reduceMotion ? .identity : .opacity)
            }
            if model.streamState.isActive {
                StreamingPill(model: model)
                    .transition(a11y.reduceMotion ? .identity : .opacity)
            }
        }
        .animation(a11y.reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.streamState.isActive)
    }
}

extension PlayerModel {
    /// The Live pill floats over the picture while the control bar (which has its own) is hidden.
    var showsFloatingLivePill: Bool { isLive && !(controlsVisible || !isPlaying) }
}

/// "Streaming · 2 viewers   Stop": always visible while a stream runs, so it can never run unnoticed.
struct StreamingPill: View {
    @Bindable var model: PlayerModel
    /// Fixed, so the pill layout (TopPillLayout) knows its size.
    static let width: CGFloat = 290

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right").hdrSymbol()
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.hdr(Color.green))
                .accessibilityHidden(true)
            Text("Streaming")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.hdrWhite)
            Text(model.streamState.viewerText)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.hdrWhite(0.75))
                .lineLimit(1)
                .frame(width: 88, alignment: .leading)
            Button("Stop") { model.stopStreaming() }
                .buttonStyle(.hdrGlass)
                .controlSize(.small)
                .frame(width: 52)
                .accessibilityLabel("Stop streaming")
                .accessibilityHint("Closes the address and disconnects every viewer")
        }
        .padding(.horizontal, 12)
        .frame(width: Self.width, height: 34)
        .reelGlass(cornerRadius: 17, tint: Color.black.opacity(SolidSurface.scrim))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Streaming to the network")
        .accessibilityValue(model.streamState.viewerText)
    }
}

/// A live source that stopped or could not start: the sentence, and the button that fixes a permission problem.
struct LiveFailureCard: View {
    let message: String
    let title: String
    var settingsKind: LiveSourceKind?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").hdrSymbol()
                .font(.system(size: 30))
                .foregroundStyle(.hdr(.yellow))
                .accessibilityHidden(true)
            Text("Can't Show \(title)")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            Text(message)
                .font(.callout)
                .foregroundStyle(.hdrSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 10) {
                if let kind = settingsKind {
                    Button("Open System Settings") { NSWorkspace.shared.open(kind.privacyPaneURL) }.buttonStyle(.hdrGlass)
                }
                Button("Open Capture Device…") { WindowManager.shared.showCaptureSheet() }.buttonStyle(.hdrGlass)
            }
            .padding(.top, 4)
        }
        .foregroundStyle(.hdrPrimary)
        .padding(24)
        .reelGlass(cornerRadius: Radius.card, tint: Color.black.opacity(SolidSurface.scrim))
        .padding(.bottom, 80)
        .accessibilityElement(children: .contain)
    }
}
