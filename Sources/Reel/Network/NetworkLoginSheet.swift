import AppKit
import SwiftUI

/// The login sheet for a server that wants a user name and password (HTTP Basic or Digest, FTP): two fields and a Remember
/// checkbox, one fixed size. Nothing typed is logged or shown again.
@MainActor
enum NetworkLoginSheet {
    static let accessorySize = CGSize(width: 300, height: 86)

    /// What is typed, for as long as the sheet is there.
    @MainActor
    @Observable
    final class Entry {
        var user = ""
        var password = ""
        var remember = false
        @ObservationIgnored fileprivate weak var alert: ReelAlert?
        fileprivate func submit() { alert?.press(alert?.defaultButton) }
    }

    /// A seam for the tests: answers the question instead of showing the sheet.
    nonisolated(unsafe) static var testAnswer: ((String, Bool) -> (NetworkSource.Credentials, Bool)?)?

    @discardableResult
    static func ask(host: String, wrongBefore: Bool, window: NSWindow?, model: PlayerModel?, completion: @escaping (NetworkSource.Credentials?, Bool) -> Void) -> ReelAlert {
        let (alert, entry) = makeAlert(host: host, wrongBefore: wrongBefore)
        if let testAnswer {
            let answer = testAnswer(host, wrongBefore)
            DispatchQueue.main.async { completion(answer?.0, answer?.1 ?? false) }
            return alert
        }
        model?.isPresentingSheet = true
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            model?.isPresentingSheet = false
            guard response == .alertFirstButtonReturn, !entry.user.isEmpty else { completion(nil, false); return }
            completion(NetworkSource.Credentials(user: entry.user, password: entry.password), entry.remember)
        }
        if let window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
        return alert
    }

    /// The question, ready to be shown.
    static func makeAlert(host: String, wrongBefore: Bool) -> (alert: ReelAlert, entry: Entry) {
        let alert = ReelAlert()
        alert.messageText = wrongBefore ? "That login did not work" : "Sign in to \(host)"
        alert.informativeText = wrongBefore ? "Check the user name and password for \(host) and try again." : "This server asks for a user name and password before it plays the stream."
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")
        let entry = Entry()
        entry.alert = alert
        alert.width = accessorySize.width
        alert.accessory = AnyView(NetworkLoginFields(entry: entry))
        return (alert, entry)
    }
}

private struct NetworkLoginFields: View {
    @Bindable var entry: NetworkLoginSheet.Entry
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("User name", text: $entry.user)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { entry.submit() }
            SecureField("Password", text: $entry.password)
                .hdrControl()
                .textFieldStyle(.roundedBorder)
                .onSubmit { entry.submit() }
            Toggle("Remember in Keychain", isOn: $entry.remember)
        }
        .frame(width: NetworkLoginSheet.accessorySize.width, height: NetworkLoginSheet.accessorySize.height, alignment: .topLeading)
        .onAppear { focused = true }
    }
}
