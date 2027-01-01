import SwiftUI

/// Settings, Files and Network: the account and the server. (Shown only while `PlexFeature.isShown`.)
struct PlexSettingsPane: View {
    var house = PlexHouse.shared
    @State private var size: Int?
    @State private var clears = false

    static func open() {
        SettingsWindow.lastPane = .plex
        SettingsWindow.show()
    }

    static func question(waiting: Int) -> String {
        let kept = waiting == 0 ? "" : " \(waiting) watched \(waiting == 1 ? "mark has" : "marks have") not reached your server yet and \(waiting == 1 ? "is" : "are") thrown away."
        return "Reel forgets the sign-in, the lists and the pictures on this Mac. Nothing changes on your server." + kept
    }

    var body: some View {
        Form {
            Section(header: Text("Account").hdrControl(words: true)) {
                LabeledContent {
                    if house.signIn == .signedOut {
                        Button("Open \(PlexFeature.shortName)…") { house.show() }.hdrControl()
                    } else {
                        Button("Sign Out…") { Task { await Self.askToSignOut { house.forget() } } }.hdrControl()
                    }
                } label: {
                    Text(account).hdrControl(words: true)
                }
                if let desk = house.desk {
                    LabeledContent("Server") {
                        Text("\(desk.server.name) · \(house.line)").foregroundStyle(.hdrSecondary).lineLimit(1)
                    }
                }
            }
            Section(header: Text("On this Mac").hdrControl(words: true)) {
                LabeledContent {
                    // Nothing is lost by it, so it does not ask: what is looked at comes again from the server.
                    Button("Clear") { Task { await clear() } }.hdrControl().disabled(clears || size ?? 0 == 0)
                } label: {
                    Text("Pictures and lists, \(Self.words(size))").monospacedDigit().hdrControl(words: true)
                }
            }
        }
        .formStyle(.grouped)
        // (The Keychain is asked only where somebody has signed in once.)
        .task { if house.wasSignedIn, house.signIn == .signedOut { await house.restore() } }
        .task(id: house.wasSignedIn) {
            // (After Sign Out: what is there once everything is gone.)
            await house.hasLeft()
            size = await PlexData.size()
        }
    }

    static func words(_ size: Int?) -> String {
        guard let size else { return "…" }
        return size == 0 ? "none" : ByteCountFormatStyle(style: .file, locale: Locale(identifier: "en_US")).format(Int64(size))
    }

    private func clear() async {
        clears = true
        await PlexData.clear()
        size = await PlexData.size()
        clears = false
    }

    /// Asks first, with what would be lost: marks and places that have not reached the server yet are thrown away.
    static func askToSignOut(then goOn: @escaping @MainActor () -> Void) async {
        // (Also for a server that is not shown now, or when none answered yet.)
        let waiting = max(await PlexHouse.shared.desk?.reports.waiting() ?? 0, PlexOutbox.shared.all.count)
        let alert = ReelAlert()
        alert.messageText = "Sign out of your server?"
        alert.informativeText = question(waiting: waiting)
        alert.addButton(withTitle: "Sign Out").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        let answer: (NSApplication.ModalResponse) -> Void = { if $0 == .alertFirstButtonReturn { goOn() } }
        if let window = SettingsWindow.window { alert.beginSheetModal(for: window, completionHandler: answer) } else { answer(alert.runModal()) }
    }

    private var account: String {
        switch house.signIn {
        case .signedIn: "Signed in"
        case .expired: "You need to sign in again"
        case .signedOut: "Not signed in"
        }
    }
}
