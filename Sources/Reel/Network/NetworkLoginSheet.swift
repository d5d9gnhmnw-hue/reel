import AppKit

/// The login sheet for a server that wants a user name and password (HTTP Basic or Digest, FTP). A standard fixed-size
/// alert sheet: two fields and a Remember checkbox. Nothing typed is logged or shown again.
@MainActor
enum NetworkLoginSheet {
    static let accessorySize = NSSize(width: 280, height: 86)

    /// A seam for the tests: answers the question instead of showing the sheet.
    nonisolated(unsafe) static var testAnswer: ((String, Bool) -> (NetworkSource.Credentials, Bool)?)?

    @discardableResult
    static func ask(host: String, wrongBefore: Bool, window: NSWindow?, model: PlayerModel?, completion: @escaping (NetworkSource.Credentials?, Bool) -> Void) -> NSAlert {
        let alert = NSAlert()
        if let testAnswer {
            let answer = testAnswer(host, wrongBefore)
            DispatchQueue.main.async { completion(answer?.0, answer?.1 ?? false) }
            return alert
        }
        alert.messageText = wrongBefore ? "That login did not work" : "Sign in to \(host)"
        alert.informativeText = wrongBefore ? "Check the user name and password for \(host) and try again." : "This server asks for a user name and password before it plays the stream."
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        let view = NSView(frame: NSRect(origin: .zero, size: accessorySize))
        let user = NSTextField(frame: NSRect(x: 0, y: 58, width: 280, height: 24))
        user.placeholderString = "User name"
        user.setAccessibilityLabel("User name")
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 280, height: 24))
        password.placeholderString = "Password"
        password.setAccessibilityLabel("Password")
        let remember = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)
        remember.frame = NSRect(x: 0, y: 2, width: 280, height: 22)
        for v in [user, password, remember] as [NSView] { view.addSubview(v) }
        alert.accessoryView = view
        alert.window.initialFirstResponder = user
        model?.isPresentingSheet = true
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            model?.isPresentingSheet = false
            guard response == .alertFirstButtonReturn, !user.stringValue.isEmpty else { completion(nil, false); return }
            completion(NetworkSource.Credentials(user: user.stringValue, password: password.stringValue), remember.state == .on)
        }
        if let window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
        return alert
    }
}
