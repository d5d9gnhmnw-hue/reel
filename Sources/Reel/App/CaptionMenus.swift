import SwiftUI

/// Subtitles ▸ Export Captions…: the progress is its own disabled line (no item changes width), Cancel exists only while a run is going, and the reason
/// the item is off is a line of text under it.
struct CaptionExportMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        let reason = model == nil ? MenuReasons.noVideo : model?.captionExportUnavailableReason
        Divider()
        Button("Export Captions…") { model?.exportCaptions() }
            .disabled(model == nil || reason != nil)
            .help(reason ?? "")
        if let line = model?.captionExportState.menuLine {
            Text(line)
            Button("Cancel Exporting Captions") { model?.cancelCaptionExport() }
        } else if let reason, model?.hasMedia == true { Text(reason) }
    }
}
