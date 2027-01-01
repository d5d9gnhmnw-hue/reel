import AppKit
import Foundation

/// The player's side of 360 and 3D video (Engine/Projection has the rest): window shape, window dragging, frame export.
extension PlayerModel {
    /// Video ▸ Projection applies to a picture.
    var canChangeProjection: Bool { hasMedia && !isFailed && !isAudioOnly && info?.primaryVideo != nil }

    /// Why the Projection menu is off right now.
    var projectionUnavailableReason: String? {
        if !hasMedia { return MenuReasons.noVideo }
        if isFailed { return MenuReasons.failed }
        if isAudioOnly || info?.primaryVideo == nil { return MenuReasons.noPicture }
        return nil
    }

    /// The projection or 3D layout changed (detected, chosen in the menu, or given up): the picture's shape, and with it the window's, may differ.
    func projectionSetupChanged() {
        // Dragging inside the picture looks around; it must not drag the window while that is on (the title bar still moves it).
        windowController?.window?.isMovableByWindowBackground = !projection.looksAround
        projectionChangedPictureStage()
        guard let engine else { return }
        let shown = projection.shownSize(for: engine.naturalSize)
        guard shown != naturalSize else { return }
        naturalSize = shown
        // In full screen `fit` remembers the shape for later.
        if displayNaturalSize.width > 0 { windowController?.fit(to: displayNaturalSize, allowGrow: false, animated: status == .ready && !projection.isApplyingDetection) }
    }

    /// A frame for Copy Frame and Save Frame: while a video is projected, what the window shows now (the current view); otherwise the exact frame of the file.
    func frameForExport(url: URL, info: MediaInfo?, engine kind: EngineKind?, seconds: Double, wantsHDRData: Bool) async throws -> RenderedFrame {
        if projection.isActive, var shown = projection.viewSnapshot?(wantsHDRData) { shown.isProjectedView = true; return shown }
        return try await FrameExporter.render(url: url, info: info, engine: kind, seconds: seconds, wantsHDRData: wantsHDRData)
    }
}
