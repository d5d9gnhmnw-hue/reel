import SwiftUI

/// Settings ▸ Network: how much to buffer, what to do when a stream drops, the proxy, saved logins and history.
struct NetworkSettingsPane: View {
    @State private var mode = NetworkSettings.shared.cacheMode
    @State private var reconnect = NetworkSettings.shared.reconnectAutomatically
    @State private var proxy = NetworkSettings.shared.useSystemProxy
    @State private var cleared: String?

    var body: some View {
        Form {
            Section {
                Picker("Network cache", selection: $mode) {
                    ForEach(NetworkCacheMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                .accessibilityLabel("Network cache")
                Text(mode.explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Buffering")
            } footer: {
                Text("Applies to streams opened from now on.")
            }
            Section {
                Toggle("Reconnect automatically when a stream drops", isOn: $reconnect).accessibilityLabel("Reconnect automatically when a stream drops")
                Toggle("Use the proxy from System Settings", isOn: $proxy).accessibilityLabel("Use the proxy from System Settings")
            } footer: {
                Text("Reel tries again up to five times, waiting longer each time, and says so in the middle of the picture.")
            }
            TimeShiftSettingsSection()
            Section {
                HStack {
                    Button("Forget Saved Logins") { CredentialVault.shared.forgetEverything(); cleared = "Saved logins removed" }
                    Button("Clear Stream History") { StreamHistory.shared.clear(); cleared = "Stream history cleared" }
                    Spacer()
                    Text(cleared ?? " ")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("A login is kept only when you tick Remember, and only in the Keychain.")
            }
            if let updates = UpdateController.shared { UpdateSettingsSection(updates: updates) }
        }
        .formStyle(.grouped)
        .onChange(of: mode) { _, new in NetworkSettings.shared.cacheMode = new }
        .onChange(of: reconnect) { _, new in NetworkSettings.shared.reconnectAutomatically = new }
        .onChange(of: proxy) { _, new in NetworkSettings.shared.useSystemProxy = new }
    }
}
