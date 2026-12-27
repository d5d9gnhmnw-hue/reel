import Foundation

/// Who Reel says it is, on every request: itself, never another program, and never the computer's name (PLAN.md 6.1).
struct PlexIdentity: Sendable {
    static let product = "Reel"
    static let device = "Mac"
    static let deviceName = "Reel on a Mac"
    /// The version of the server interface Reel was written against (api.md 8).
    static let apiVersion = "1.0.0"
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static var platformVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// Stands until a sign-in has been kept; random, never taken from the hardware.
    private static let thisRun = UUID().uuidString

    static func clientIdentifier(_ secrets: any PlexSecretStore) -> String {
        let kept = secrets.read()?.clientIdentifier ?? ""
        return kept.isEmpty ? thisRun : kept
    }

    /// The headers of api.md 1.1.
    static func headers(client: String) -> [(String, String)] {
        [("Accept", "application/json"), ("User-Agent", "\(product)/\(version)"),
         ("X-Plex-Client-Identifier", client), ("X-Plex-Product", product), ("X-Plex-Version", version),
         ("X-Plex-Platform", "macOS"), ("X-Plex-Platform-Version", platformVersion),
         ("X-Plex-Device", device), ("X-Plex-Device-Name", deviceName), ("X-Plex-Pms-Api-Version", apiVersion)]
    }

    static func request(_ url: URL, method: String = "GET", client: String, token: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers(client: client) { request.setValue(value, forHTTPHeaderField: name) }
        if let token, !token.isEmpty { request.setValue(token, forHTTPHeaderField: "X-Plex-Token") }
        return request
    }

    /// "a=b&c=d" with everything but plain characters encoded ("+" would be read as a space). A bare comma means "or" to the server (api.md 3.4),
    /// so it stays bare except in words a person typed.
    static func query(_ pairs: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/:")
        return pairs.map { name, value in
            let free = name == "query" || name.hasPrefix("title")
            let allowed = free ? plain : plain.union(CharacterSet(charactersIn: ","))
            // (An operator sits in the name: "title!", "year>>". It is encoded, as api.md 3.4 says.)
            return (name.addingPercentEncoding(withAllowedCharacters: plain) ?? "") + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
    }
}

/// The one place the other parts get their connections to the network from: one transport and one store for the whole app.
enum PlexNet {
    /// In tests and debug runs memory only; the Keychain otherwise.
    static let secrets: any PlexSecretStore = StateIsolation.isActive ? PlexMemorySecrets() : PlexKeychainSecrets()
    static let transport: any PlexTransport = PlexURLTransport()
    static let account = PlexAccount(transport: transport, secrets: secrets)

    /// `justSignedIn`: the first try lasts up to 20 s, because macOS may be asking about the local network (api.md 2.3).
    /// Never on the caller's thread: the first look into the Keychain can wait for the person's answer. (The last three are for tests.)
    @concurrent
    static func client(for server: PlexServerInfo, justSignedIn: Bool = false, transport: any PlexTransport = PlexNet.transport,
                       secrets: any PlexSecretStore = PlexNet.secrets, account: PlexAccount = PlexNet.account) async -> PlexServerClient {
        let connector = PlexConnector(server: server, transport: transport, client: PlexIdentity.clientIdentifier(secrets),
                                      mayGoUnencrypted: { secrets.read()?.serverTokens[PlexSecrets.unencryptedEntry(server.id)] != nil },
                                      firstPatience: justSignedIn ? 20 : 0,
                                      newAddresses: { try? await account.servers().first { $0.id == server.id }?.connections })
        return PlexServerClient(server: server.id, connector: connector, transport: transport, secrets: secrets, account: account)
    }
}
