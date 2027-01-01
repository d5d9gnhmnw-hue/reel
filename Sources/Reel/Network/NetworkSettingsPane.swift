import SwiftUI

/// Settings ▸ Network: how much to buffer, what to do when a stream drops, the proxy, saved logins and history.
struct NetworkSettingsPane: View {
    @State private var mode = NetworkSettings.shared.cacheMode
    @State private var reconnect = NetworkSettings.shared.reconnectAutomatically
    @State private var proxy = NetworkSettings.shared.useSystemProxy
    @State private var cleared: String?

    /// The button: it signs out of the server too, so it asks as Sign Out does when somebody is signed in.
    static func askAndForget(_ done: @escaping @MainActor () -> Void) {
        guard PlexFeature.isShown, PlexHouse.shared.signIn != .signedOut else { forgetSavedLogins(); done(); return }
        Task { await PlexSettingsPane.askToSignOut { forgetSavedLogins(); done() } }
    }

    static func forgetSavedLogins() {
        CredentialVault.shared.forgetEverything()
        if PlexFeature.isShown { PlexHouse.shared.forget() }
    }

    var body: some View {
        Form {
            Section {
                Picker("Network cache", selection: $mode) {
                    ForEach(NetworkCacheMode.allCases) { Text($0.label).tag($0) }
                }
                .hdrControl(words: true)
                .pickerStyle(.radioGroup)
                .accessibilityLabel("Network cache")
                Text(mode.explanation)
                    .font(.footnote)
                    .foregroundStyle(.hdrSecondary)
            } header: {
                Text("Buffering").hdrControl(words: true)
            } footer: {
                Text("Applies to streams opened from now on.")
                    .foregroundStyle(.hdrSecondary)
            }
            Section {
                Toggle("Reconnect automatically when a stream drops", isOn: $reconnect).accessibilityLabel("Reconnect automatically when a stream drops")
                Toggle("Use the proxy from System Settings", isOn: $proxy).accessibilityLabel("Use the proxy from System Settings")
            } footer: {
                Text("Reel tries again for a while (a broadcast for about three minutes), waiting longer each time, and says so in the middle of the picture.")
                    .foregroundStyle(.hdrSecondary)
            }
            TimeShiftSettingsSection()
            Section {
                HStack {
                    Button("Forget Saved Logins") {
                        Self.askAndForget { cleared = "Saved logins removed" }
                    }
                    Button("Clear Stream History") { StreamHistory.shared.clear(); cleared = "Stream history cleared" }
                    Spacer()
                    Text(cleared ?? " ")
                        .font(.footnote)
                        .foregroundStyle(.hdrSecondary)
                }
            } footer: {
                Text("A login is kept only when you tick Remember, and only in the Keychain.")
                    .foregroundStyle(.hdrSecondary)
            }
            if let updates = UpdateController.shared { UpdateSettingsSection(updates: updates) }
        }
        .formStyle(.grouped)
        .onChange(of: mode) { _, new in NetworkSettings.shared.cacheMode = new }
        .onChange(of: reconnect) { _, new in NetworkSettings.shared.reconnectAutomatically = new }
        .onChange(of: proxy) { _, new in NetworkSettings.shared.useSystemProxy = new }
    }
}
