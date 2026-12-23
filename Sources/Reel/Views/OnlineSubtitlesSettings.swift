import SwiftUI

/// Settings ▸ Subtitles ▸ Online Subtitles: the owner's own OpenSubtitles API key (and optional account). They go to the Keychain and are never shown again.
struct OnlineSubtitlesSettingsSection: View {
    let credentials: OpenSubtitlesCredentials
    @State private var apiKey = ""
    @State private var username = ""
    @State private var password = ""
    @State private var status = ""
    @State private var isOn: Bool
    @State private var hasAccount: Bool

    init(credentials: OpenSubtitlesCredentials = .shared) {
        self.credentials = credentials
        _isOn = State(initialValue: credentials.isOn)
        _hasAccount = State(initialValue: credentials.canDownload)
    }

    var body: some View {
        Section {
            SecureField("API key", text: $apiKey, prompt: Text(isOn ? "Saved in the Keychain" : "Paste your own key"))
                .accessibilityLabel("OpenSubtitles API key")
            TextField("User name", text: $username, prompt: Text(hasAccount ? "Saved in the Keychain" : "Needed to download"))
                .accessibilityLabel("OpenSubtitles user name")
            SecureField("Password", text: $password, prompt: Text(hasAccount ? "Saved in the Keychain" : "Needed to download"))
                .accessibilityLabel("OpenSubtitles password")
            HStack {
                Text(status.isEmpty ? (isOn ? "On: Subtitles ▸ Find Subtitles Online… is available." : "Off until you add your own API key.") : status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Remove All") {
                    credentials.removeAll()
                    apiKey = ""; username = ""; password = ""
                    refresh("Removed from the Keychain.")
                }
                .frame(width: 100)
                .disabled(!isOn && !hasAccount)
                Button("Save") {
                    let saved = credentials.save(apiKey: apiKey.isEmpty ? credentials.apiKey : apiKey,
                                                 username: username.isEmpty ? credentials.username : username,
                                                 password: password.isEmpty ? credentials.password : password)
                    apiKey = ""; username = ""; password = ""
                    refresh(saved ? "Saved in the Keychain." : "The Keychain would not save it.")
                }
                .frame(width: 70)
                .disabled(apiKey.isEmpty && username.isEmpty && password.isEmpty)
            }
        } header: {
            Text("OpenSubtitles Account")
        } footer: {
            Text("Searches opensubtitles.com with your own free API key. Searching sends a fingerprint of the file and a title taken from its name; downloading also needs your account. Nothing is sent until you search, and Reel asks once before the first search.")
        }
    }

    private func refresh(_ message: String) {
        isOn = credentials.isOn
        hasAccount = credentials.canDownload
        status = message
    }
}
