import AppKit
import Foundation

/// File ▸ Open Other ▸ From Clipboard: what the text on the clipboard is, and whether Reel will open it. Only ever a path of an existing file or folder, or a
/// web or stream address that is on the network whitelist (the same one Open URL… uses). Nothing is run, nothing is looked up, and the text is
/// never passed to a shell.
enum ClipboardOpen {
    enum Result: Equatable {
        case file(URL)
        case stream(URL)
        case refused(String)
    }

    /// Schemes this command takes from the clipboard: web and RTSP addresses only (other protocols go through Open URL…, where the owner sees them).
    static let schemes: Set<String> = ["http", "https", "rtsp", "rtsps"]

    static func classify(_ text: String?, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Result {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return .refused("The clipboard has no text") }
        guard raw.count <= 4096, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return .refused("The clipboard text is not an address or a file path") }
        if raw.contains("://") {
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return .refused("This is not a web address") }
            if scheme == "file" { return .refused("Reel opens files by their path, not as file:// addresses from the clipboard") }
            guard url.host?.isEmpty == false else { return .refused("This is not a web address") }
            guard schemes.contains(scheme) else { return .refused("That kind of address is opened with File ▸ Open URL…") }
            // The one rule for every text from outside (Shortcuts, AppleScript, Services, the clipboard): OpenRequest, which asks the network allow-list.
            switch OpenRequest.resolve(raw, policy: .automation, fileExists: fileExists) {
            case .success(let target): return .stream(target.url)
            case .failure(let refusal): return .refused(refusal.reason)
            }
        }
        var path = raw
        if (path.hasPrefix("\"") && path.hasSuffix("\"")) || (path.hasPrefix("'") && path.hasSuffix("'")), path.count >= 2 { path = String(path.dropFirst().dropLast()) }
        path = (path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return .refused("The clipboard text is not a full file path or a web address") }
        guard fileExists(path) else { return .refused("There is no file at that path") }
        // Same rule as an automation `open`: media, playlists and disc folders only, never a text file, a system file or a plain folder.
        switch OpenRequest.resolve(path, policy: .automation, fileExists: fileExists) {
        case .success(let target): return .file(target.url)
        case .failure(let refusal): return .refused(refusal.reason)
        }
    }

    /// What the menu item's tooltip and the statistics row say about the current clipboard (never the text itself: it may be private).
    static func summary(_ text: String?) -> String {
        switch classify(text) {
        case .file: "A file path is on the clipboard"
        case .stream: "A web address is on the clipboard"
        case .refused(let why): why
        }
    }
}

@MainActor
extension WindowManager {
    /// Opens what `ClipboardOpen` accepts; says why in an alert-free way (the window's flash line) when it will not.
    func openFromClipboard(text: String? = NSPasteboard.general.string(forType: .string)) {
        let path = text.flatMap { OpenRequest.path(in: $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n"))) }
        guard let path else { return carryOut(ClipboardOpen.classify(text)) }
        let answer = DriveQuestions.ask(about: path) { () -> ClipboardOpen.Result in
            DriveQuestions.looking(at: URL(fileURLWithPath: path))
            return ClipboardOpen.classify(text)
        }
        if let kind = answer.now() { return carryOut(kind) }
        // A window that waits to open something is asked no second question: what it opens in the end would call this one off.
        let window = current.flatMap { $0.driveWait == nil && !$0.networkPlayback.isAwaitingList ? $0 : nil } ?? windowForOpening()
        whenAnswered(answer, showing: nil, in: window) { kind, _ in self.carryOut(kind) }
    }

    private func carryOut(_ kind: ClipboardOpen.Result) {
        switch kind {
        case .file(let url): open([url])
        case .stream(let url): windowForOpening().openNetworkStream(url)
        case .refused(let why):
            (current ?? newWindow().model).flash(symbol: "doc.on.clipboard", text: why, duration: 3)
        }
    }
}
