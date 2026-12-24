import AppKit
import Foundation
import SwiftUI

/// Help ▸ Install Command Line Tool…: shows the one command that makes `reel` available in Terminal. Reel itself writes nothing outside
/// its own app: the command is for the owner to run (or copy).
@MainActor
enum CommandLineTool {
    static let reason = "This copy of Reel has no command line tool inside it"

    /// The script inside the app.
    static var scriptURL: URL? { Bundle.main.resourceURL?.appendingPathComponent("reel") }
    static var isAvailable: Bool {
        // Only inside an app bundle (a development build runs from a folder where "reel" would be the program's own name).
        guard let url = scriptURL, url.path.hasSuffix(".app/Contents/Resources/reel") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// The command to run: links the script into ~/.local/bin (no administrator password), which most shells put on the PATH.
    static func installCommand(script path: String) -> String {
        "mkdir -p ~/.local/bin && ln -sf \(shellQuoted(path)) ~/.local/bin/reel"
    }

    static func shellQuoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The explanation with the command in it, ready to be shown.
    static func makeAlert(command: String) -> ReelAlert {
        let alert = ReelAlert()
        alert.messageText = "Install the reel command"
        alert.informativeText = "Paste this line into Terminal. It adds a link named reel in ~/.local/bin and changes nothing else; Reel never writes outside its own app. If ~/.local/bin is not on your PATH, add it there first.\n\nThen run reel --help."
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Done")
        alert.width = 420
        alert.accessory = AnyView(Text(command)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(.hdrPrimary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading))
        return alert
    }

    static func show() {
        guard let script = scriptURL else { return }
        let command = installCommand(script: script.path)
        let alert = makeAlert(command: command)
        WindowManager.shared.current?.isPresentingSheet = true
        let response = alert.runModal()
        WindowManager.shared.current?.isPresentingSheet = false
        if response == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }
}
