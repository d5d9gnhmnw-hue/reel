import SwiftUI

/// Video ▸ Projection: how the picture is laid out on the sphere (or not), the 3D layout and what is shown of it, and the view reset.
/// The current choice has a checkmark; labels never change with the state, so nothing in the menu changes size. Choices made here override what
/// the file said and are remembered for the video; "Use Detected Settings" goes back to the file's own tags.
struct ProjectionMenuItems: View {
    let model: PlayerModel?
    let keysFree: Bool

    private var projection: ProjectionController? { model?.projection }
    private var enabled: Bool { model?.canChangeProjection ?? false }
    private var setup: ProjectionSetup { projection?.setup ?? .flat }
    private var offReason: String { model?.projectionUnavailableReason ?? MenuReasons.noVideo }
    private var failure: String? { projection?.failureReason }

    var body: some View {
        Menu("Projection") {
            ForEach(ProjectionKind.allCases, id: \.self) { kind in
                checked(kind.title, on: setup.kind == kind) { projection?.choose(kind: kind) }
            }
            Divider()
            Menu("3D Layout") {
                ForEach(StereoLayout.allCases, id: \.self) { layout in
                    checked(layout.title, on: setup.layout == layout) { projection?.choose(layout: layout) }
                        .disabled(!enabled || (layout == .multiView && !(projection?.hasTwoViews ?? false)))
                }
            }
            .disabled(!enabled)
            Menu("3D View") {
                ForEach(StereoView.allCases, id: \.self) { view in
                    checked(view.title, on: setup.view == view) { projection?.choose(view: view) }
                        .disabled(!enabled || setup.layout == .mono)
                }
                Divider()
                checked("Swap Eyes", on: setup.swapEyes) { projection?.toggleSwapEyes() }
                    .disabled(!enabled || setup.layout == .mono)
            }
            .disabled(!enabled || setup.layout == .mono)
            .help(enabled ? MenuReasons.when(setup.layout == .mono, ProjectionReasons.notThreeD) : offReason)
            Divider()
            Button("Reset View") { projection?.resetView() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!enabled || !keysFree || !(projection?.looksAround ?? false) || (projection?.look.isHome ?? true))
                .help(resetReason)
            Button("Use Detected Settings") { projection?.useDetected() }
                .disabled(!enabled || !(projection?.isManual ?? false))
                .help(enabled ? MenuReasons.when(!(projection?.isManual ?? false), ProjectionReasons.alreadyDetected) : offReason)
        }
        .disabled(!enabled)
        .help(enabled ? (failure.map { "Projection is off: \($0)" } ?? "") : offReason)
    }

    private var resetReason: String {
        guard enabled else { return offReason }
        if !(projection?.looksAround ?? false) { return ProjectionReasons.nothingToLookAt }
        return MenuReasons.when(projection?.look.isHome ?? true, ProjectionReasons.alreadyHome)
    }

    @ViewBuilder
    private func checked(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if on { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
        .disabled(!enabled)
    }
}

/// The reasons a Video ▸ Projection command is off.
enum ProjectionReasons {
    static let notThreeD = "This video is not 3D. Choose a 3D Layout first"
    static let noSecondView = "This file has only one view"
    static let alreadyDetected = "The video is using the settings its file says"
    static let alreadyHome = "The view is already facing the front"
    static let noAdjustments = "Video Adjustments do not apply to a 360° or 3D picture, which the projection view draws"
    static let noGeometry = "Rotate, flip and crop do not apply to a 360° or 3D picture. Choose Flat in Video, Projection, or look around by dragging"
    static let nothingToLookAt = "Choose 360°, 180°, Cubemap or Fisheye to look around"
}

extension PlayerModel {
    /// The reason a command inside Video ▸ Projection is off (the submenus show no SwiftUI tooltips; MenuToolTips fills them in).
    func projectionDisabledReason(for title: String) -> String? {
        if let reason = projectionUnavailableReason { return reason }
        switch title {
        case "Reset View": return projection.looksAround ? ProjectionReasons.alreadyHome : ProjectionReasons.nothingToLookAt
        case "Use Detected Settings": return ProjectionReasons.alreadyDetected
        case StereoLayout.multiView.title: return ProjectionReasons.noSecondView
        default: return ProjectionReasons.notThreeD
        }
    }
}
