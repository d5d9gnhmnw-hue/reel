import SwiftUI

/// The Help menu's tools: the log window, the diagnostic report and the command line tool.
struct HelpToolsMenuItems: View {
    let model: PlayerModel?

    var body: some View {
        Divider()
        Button("Show Log") { LogWindow.show() }
        Button("Copy Diagnostic Report") { DiagnosticReport.copyToPasteboard(model: model) }
        Button("Install Command Line Tool…") { CommandLineTool.show() }
            .disabled(!CommandLineTool.isAvailable)
            .help(MenuReasons.when(!CommandLineTool.isAvailable, CommandLineTool.reason))
        if PlexFeature.isShown { PlexCheckMenuItem() }
    }
}
