import SwiftUI

/// Reel ▸ Check for Updates… (the title follows what there is to do).
struct UpdateMenuItem: View {
    let updates: UpdateController

    nonisolated static func title(waitingVersion: String?, isInstallWaiting: Bool) -> String {
        if isInstallWaiting { return "Install Update and Reopen" }
        if let waitingVersion { return "Update to Reel \(waitingVersion)…" }
        return "Check for Updates…"
    }

    var body: some View {
        Button(Self.title(waitingVersion: updates.waitingVersion, isInstallWaiting: updates.isInstallWaiting)) {
            if updates.isInstallWaiting { updates.installWaitingUpdate() } else { updates.checkForUpdates() }
        }
        .disabled(!updates.isInstallWaiting && !updates.canCheck)
    }
}

/// Settings ▸ Network ▸ Updates. Sparkle stores the choice itself.
struct UpdateSettingsSection: View {
    let updates: UpdateController
    @State private var automatic = false

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $automatic)
        } header: {
            Text("Updates").hdrControl(words: true)
        } footer: {
            Text("Once a day Reel asks GitHub whether there is a new version. Nothing is installed until you say so.")
                .foregroundStyle(.hdrSecondary)
        }
        .onAppear { automatic = updates.checksAutomatically }
        .onChange(of: automatic) { _, new in if new != updates.checksAutomatically { updates.checksAutomatically = new } }
    }
}
