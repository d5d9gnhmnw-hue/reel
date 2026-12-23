import SwiftUI

/// View ▸ Fit, Fill, Zoom In / Out, Reset Framing and Aspect Ratio. The current choice has a checkmark; labels never change
/// with the state, so nothing in the menu changes size.
struct FramingViewMenuItems: View {
    let model: PlayerModel?

    private var enabled: Bool { model?.canChangeFraming ?? false }
    private var framing: Framing { model?.framing ?? Framing() }
    /// Why the framing items are off: no video, or a video with no picture to frame.
    private var offReason: String { enabled ? "" : (model?.hasMedia == true ? "This video has no picture to frame" : MenuReasons.noVideo) }

    var body: some View {
        checked("Fit to Window", on: framing.mode == .fit) { model?.setFramingMode(.fit) }
            .keyboardShortcut("1", modifiers: [.command, .option])
            .help(offReason)
        checked("Fill Window", on: framing.mode == .fill) { model?.setFramingMode(.fill) }
            .keyboardShortcut("2", modifiers: [.command, .option])
            .help(offReason)
        Button("Zoom In") { model?.zoomFramingIn() }
            .keyboardShortcut("+", modifiers: [.command])
            .disabled(!enabled || framing.zoomSteps >= Framing.zoomRange.upperBound)
            .help(enabled ? MenuReasons.when(framing.zoomSteps >= Framing.zoomRange.upperBound, "Already at the largest zoom") : offReason)
        Button("Zoom Out") { model?.zoomFramingOut() }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(!enabled || framing.zoomSteps <= Framing.zoomRange.lowerBound)
            .help(enabled ? MenuReasons.when(framing.zoomSteps <= Framing.zoomRange.lowerBound, "Already at the smallest zoom") : offReason)
        Button("Reset Zoom") { model?.resetZoom() }
            .disabled(!enabled || framing.zoomSteps == 0)
            .help(enabled ? MenuReasons.when(framing.zoomSteps == 0, "The picture is not zoomed") : offReason)
        AspectRatioMenu(model: model)
        Button("Reset Framing") { model?.resetFraming() }
            .keyboardShortcut("0", modifiers: [.command, .option])
            .disabled(!enabled || framing.isDefault)
            .help(enabled ? MenuReasons.when(framing.isDefault, "The picture is already framed as it came") : offReason)
    }

    @ViewBuilder
    private func checked(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
        .disabled(!enabled)
    }
}

/// View ▸ Aspect Ratio, and the same submenu in the right-click menu on the picture.
struct AspectRatioMenu: View {
    let model: PlayerModel?

    var body: some View {
        let enabled = model?.canChangeFraming ?? false
        let current = (model?.framing ?? Framing()).aspect
        Menu("Aspect Ratio") {
            ForEach(Framing.Aspect.allCases, id: \.self) { aspect in
                Button(action: { model?.setAspectOverride(aspect) }) {
                    if current == aspect { Label(aspect.title, systemImage: "checkmark") } else { Text(aspect.title) }
                }
                .disabled(!enabled)
            }
        }
        .disabled(!enabled)
    }
}
