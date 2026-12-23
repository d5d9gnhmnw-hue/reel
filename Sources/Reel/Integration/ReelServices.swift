import AppKit
import Foundation

/// Services ▸ Open in Reel: files selected in the Finder, or text that is a file path or a web address, from any app. The same rules as Shortcuts and
/// AppleScript (the reach of File ▸ Open). Registered through Info.plist (NSServices); the provider is set at launch.
@MainActor
final class ReelServices: NSObject {
    static let shared = ReelServices()
    /// Most files one use of the service opens.
    nonisolated static let maximumItems = 50

    /// Files first (the Finder sends file URLs), else the selected text.
    func handle(_ pasteboard: NSPasteboard, control: ExternalControl? = nil) -> ControlOutcome {
        let control = control ?? ExternalControl.shared
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty {
            let home = control.home
            return control.decide("service", via: .service, file: files[0].path, { () -> Result<[URL], OpenRequest.Refusal> in
                var targets: [URL] = []
                var firstRefusal: OpenRequest.Refusal?
                for file in files.prefix(Self.maximumItems) {
                    switch OpenRequest.resolve(file.path, policy: .automation, home: home) {
                    case .success(let target): targets.append(target.url)
                    case .failure(let why): firstRefusal = firstRefusal ?? why
                    }
                }
                return targets.isEmpty ? .failure(firstRefusal ?? .init(reason: "Nothing to open.")) : .success(targets)
            }) { targets in
                control.openTargets(targets)
                return .done("Opening in Reel.")
            }
        }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            return control.record("service", via: .service, .refused("There is no file or address to open."))
        }
        return control.open(text, policy: .automation, via: .service)
    }

    /// The method named by NSMessage in Info.plist.
    @objc func openInReel(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let outcome = MainActor.assumeIsolated { handle(pasteboard) }
        if !outcome.succeeded { error.pointee = outcome.message as NSString }
    }
}
