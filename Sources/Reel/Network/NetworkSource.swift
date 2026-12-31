import CFFmpeg
import Foundation

/// What Reel will and will not do for a network address: which protocols a source may pull in (one allow-list entry
/// per kind of source, each with its reason), which of them the bundled FFmpeg really has, how credentials and
/// secrets in an address are kept out of everything the owner can see, and the plain-language open plan that
/// `--network-report` prints. Pure and testable; the Demuxer applies it.
enum NetworkSource {
    /// One kind of network source and the protocols it may use. A remote source can never use `file`, `concat`,
    /// `subfile`, `pipe` or `unix`, so a playlist or manifest on a server cannot read the disk.
    struct Entry: Equatable {
        let id: String
        let label: String
        let schemes: [String]
        /// The `protocol_whitelist` handed to libavformat for this kind of source.
        let whitelist: String
        /// Protocols that must exist in the FFmpeg build for it to work.
        let needs: [String]
        let reason: String
    }

    /// The allow list. Every protocol in a whitelist is here for the reason in the same row.
    static let entries: [Entry] = [
        Entry(id: "web", label: "HTTP / HTTPS (web, HLS, radio)", schemes: ["http", "https"],
              whitelist: "http,https,tls,tcp,crypto,data", needs: ["http", "tcp"],
              reason: "Web files and streams; HLS segments and keys come from the web too, never from the disk"),
        Entry(id: "ftp", label: "FTP", schemes: ["ftp"], whitelist: "ftp,tcp", needs: ["ftp", "tcp"],
              reason: "Plain file transfer; the control and data connections are both TCP"),
        Entry(id: "mms", label: "MMS / MMSH (Windows Media)", schemes: ["mms", "mmst", "mmsh"], whitelist: "mmsh,mmst,http,tcp", needs: ["mmst", "mmsh"],
              reason: "Windows Media streaming; the HTTP flavor rides on a web request"),
        Entry(id: "rtmp", label: "RTMP / RTMPS", schemes: ["rtmp", "rtmps"], whitelist: "rtmp,rtmps,tcp,tls,crypto", needs: ["rtmp", "tcp"],
              reason: "Flash-style live streaming over a TCP connection, optionally encrypted"),
        Entry(id: "rtsp", label: "RTSP / RTP", schemes: ["rtsp", "rtsps"], whitelist: "rtsp,rtp,udp,tcp,tls,srtp,crypto", needs: ["rtp", "udp"],
              reason: "Cameras and servers: control over TCP, media over RTP on UDP or interleaved"),
        Entry(id: "udp", label: "UDP / RTP multicast", schemes: ["udp", "rtp"], whitelist: "udp,rtp", needs: ["udp", "rtp"],
              reason: "Receive-only broadcast and multicast streams on this network"),
        Entry(id: "srtp", label: "Secure RTP", schemes: ["srtp"], whitelist: "srtp,rtp,udp,crypto", needs: ["srtp", "udp"],
              reason: "Encrypted RTP media on UDP"),
    ]

    /// Protocols people ask for that the bundled FFmpeg does not have, with the exact missing piece.
    static let notInBuild: [(schemes: [String], name: String, why: String)] = [
        (["srt"], "SRT", "this FFmpeg was built without libsrt"),
        (["sftp"], "SFTP", "this FFmpeg was built without libssh"),
        (["rist"], "RIST", "this FFmpeg was built without librist"),
        (["smb", "nfs", "afp"], "SMB, NFS and AFP", "Reel never opens a share address as a stream: connect to the share in File ▸ Open Other ▸ Browse Network (the system asks for the sign-in), then pick files from its folders"),
    ]

    enum Decision: Equatable {
        case allowed(Entry)
        /// The build cannot do it (and why, in plain words).
        case unavailable(String)
        /// Reel never opens it as a network stream.
        case refused(String)
    }

    // MARK: Build capabilities

    /// Names of the protocols the linked libavformat has, read from the library itself.
    static let compiledProtocols: Set<String> = {
        var names = Set<String>()
        var opaque: UnsafeMutableRawPointer? = nil
        while let cString = avio_enum_protocols(&opaque, 0) { names.insert(String(cString: cString)) }
        return names
    }()

    static func hasDemuxer(_ name: String) -> Bool { av_find_input_format(name) != nil }

    /// "dash" needs libxml2 in the build; this one has only the WebM manifest reader.
    static var hasDashDemuxer: Bool { hasDemuxer("dash") }

    // MARK: Decision

    static func scheme(of url: URL) -> String { url.scheme?.lowercased() ?? "" }

    static func isDashManifest(_ url: URL) -> Bool { url.path.lowercased().hasSuffix(".mpd") }

    static func decision(for url: URL) -> Decision {
        let scheme = scheme(of: url)
        if scheme.isEmpty { return .refused("There is no protocol in this address (it should start with http://, rtsp:// and so on)") }
        if url.isFileURL { return .refused("This is a file on this Mac, not a network stream") }
        if let entry = entries.first(where: { $0.schemes.contains(scheme) }) {
            if let missing = entry.needs.first(where: { !compiledProtocols.contains($0) }) {
                return .unavailable("\(entry.label) is not in this build of FFmpeg (no \(missing) protocol)")
            }
            if entry.id == "web", isDashManifest(url), !hasDashDemuxer {
                return .unavailable("DASH manifests (.mpd) need FFmpeg's DASH reader, which needs libxml2; this build was made without it. HLS (.m3u8) and direct files work")
            }
            return .allowed(entry)
        }
        if let missing = notInBuild.first(where: { $0.schemes.contains(scheme) }) {
            return .unavailable("\(missing.name) is not available: \(missing.why)")
        }
        return .refused("\(scheme):// is not on Reel's list of network protocols")
    }

    /// A title of a source (`reelplex://`) is a web address in disguise. Without `crypto` and `data`: it is one file, never a list of parts.
    private static let sourceItem = Entry(id: "web", label: PlexFeature.shortName, schemes: Array(SourceItems.schemes), whitelist: "http,https,tls,tcp", needs: ["http", "tcp"],
                                          reason: "A film on a server the person signed in to")

    /// For the one who opens an address (the Demuxer): a title counts as a web address while its source can open it. Everything that takes an address from
    /// outside (a link, a playlist file, the clipboard, the command line) asks `decision(for:)`, which goes on refusing it.
    static func decisionToOpen(_ url: URL) -> Decision {
        guard url.isSourceItem else { return decision(for: url) }
        return SourceItems.openable(url) == nil ? .refused("This title is not available right now") : .allowed(sourceItem)
    }

    /// The protocol list for libavformat; empty when the address is not allowed.
    static func whitelist(for url: URL) -> String {
        if case .allowed(let entry) = decisionToOpen(url) { return entry.whitelist }
        return ""
    }

    // MARK: Credentials and secrets

    struct Credentials: Equatable {
        var user: String
        var password: String
    }

    /// Query values that are secrets whatever the server calls them.
    static let secretQueryNames: Set<String> = ["token", "access_token", "auth", "authorization", "key", "apikey", "api_key", "password", "pass", "passwd", "pwd", "secret", "sig", "signature", "sessionid", "session", "x-amz-signature", "x-amz-credential", "x-amz-security-token"]

    /// Words that make a query name a secret wherever they sit in it ("X-Plex-Token", "auth_token", "apiKey", "client_secret", "id_token").
    private static let secretNameParts = ["token", "secret", "passw", "passphrase", "apikey", "signature", "credential", "auth", "session", "jwt", "hmac", "hdnts", "policy", "privatekey", "accesskey"]

    /// Whether the value of a query parameter with this name must never be shown: the listed names, and any name that contains a secret word.
    static func isSecretQueryName(_ name: String) -> Bool {
        let lowered = (name.removingPercentEncoding ?? name).lowercased()
        if secretQueryNames.contains(lowered) { return true }
        let squeezed = lowered.filter { $0 != "-" && $0 != "_" && $0 != "." && $0 != " " }
        if ["key", "sig", "sid", "pw", "pin", "otp", "code"].contains(squeezed) { return true }
        if squeezed.hasSuffix("key") || squeezed.hasSuffix("sig") || squeezed.hasSuffix("sid") { return true }
        return secretNameParts.contains { squeezed.contains($0) }
    }

    static func credentials(in url: URL) -> Credentials? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        // "http://:secret@host/" has an empty user name and still carries a password: it is a login too.
        guard !(components.user ?? "").isEmpty || !(components.password ?? "").isEmpty else { return nil }
        return Credentials(user: components.user ?? "", password: components.password ?? "")
    }

    /// The same address without a user name and password.
    static func stripped(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.user != nil || components.password != nil else { return url }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }

    /// What may be shown, logged, put in a menu or a title: no user name, no password, no secret query values.
    static func redacted(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "network stream" }
        components.user = nil
        components.password = nil
        // Percent-encoded, so that what is not secret stays as written ("%2B" must not become "+").
        if let items = components.percentEncodedQueryItems {
            components.percentEncodedQueryItems = items.map { isSecretQueryName($0.name) ? URLQueryItem(name: $0.name, value: "hidden") : $0 }
        }
        components.fragment = nil
        return components.string ?? "network stream"
    }

    static func redacted(_ text: String) -> String { URL(string: text).map(redacted) ?? "network stream" }

    // Up to the last @ before the path: a password may hold an @, and an apostrophe, which addresses do not encode.
    private static let loginInText = try! NSRegularExpression(pattern: #"(://)[^/\s]+@"#)
    // An address carried inside another one, percent-encoded: its login and its secret values.
    private static let encodedLoginInText = try! NSRegularExpression(pattern: #"(?i)(%3A%2F%2F)(?:(?!%2F|%3F|%23|%26)[^\s&/?#])+?%40"#)
    private static let encodedPairInText = try! NSRegularExpression(pattern: #"(?i)(%3F|%26)((?:(?!%3D|%26)[^\s&=?#'"])+)%3D((?:(?!%26|%23)[^\s&#'"])*)"#)
    private static let queryPairInText = try! NSRegularExpression(pattern: ##"([?&;])([^=&;\s'"#?]+)=([^&;\s'"#]*)"##)

    /// Request and response headers FFmpeg writes at Debug level.
    private static let headerInText = try! NSRegularExpression(pattern: #"(?i)\b((?:proxy-)?authorization|(?:set-)?cookie|x-plex-token)(\s*:[ \t]*)[^\r\n]+"#)
    /// Tokens in the answers of plex.tv and of a server, JSON and XML: `"authToken":"…"`, `accessToken="…"`.
    private static let tokenInText = try! NSRegularExpression(pattern: #"(?i)\b(authToken|auth_token|accessToken|authenticationToken|X-Plex-Token)(["']?\s*[:=]\s*)("(?:[^"\\]|\\.)*"?|'[^']*'?|[^\s,;&<>}"']+)"#)
    /// The name in the certificate of such a server holds its address, at home or in public.
    private static let plexHostInText = try! NSRegularExpression(pattern: #"(?i)(?:[a-z0-9-]+\.)*plex\.direct(?::\d+)?"#)

    static func mayHoldSecrets(_ text: String) -> Bool {
        text.contains("://") || text.contains("?") || text.range(of: "%3A%2F%2F", options: .caseInsensitive) != nil || text.range(of: "authorization", options: .caseInsensitive) != nil || text.range(of: "cookie", options: .caseInsensitive) != nil
            || text.range(of: "token", options: .caseInsensitive) != nil || text.range(of: "plex.direct", options: .caseInsensitive) != nil
            || SourceItems.mayNameAServer(text)
    }

    /// A line of text (an FFmpeg message, an error) with any login or secret query value in an address blanked.
    static func redactLogLine(_ text: String) -> String {
        var out = loginInText.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        out = headerInText.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1$2hidden")
        out = encodedLoginInText.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        // The carried address first: the pass for plain pairs takes it whole when its own name is a secret one.
        for pairs in [encodedPairInText, queryPairInText] {
            for match in pairs.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
                guard let nameRange = Range(match.range(at: 2), in: out), let valueRange = Range(match.range(at: 3), in: out), isSecretQueryName(String(out[nameRange])) else { continue }
                out.replaceSubrange(valueRange, with: "hidden")
            }
        }
        if out.range(of: "token", options: .caseInsensitive) != nil {
            out = PlexRedaction.blank(out)   // JSON inside JSON, printed headers, XML, URLQueryItem
            out = tokenInText.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1$2hidden")
        }
        if out.range(of: "plex.direct", options: .caseInsensitive) != nil {
            out = plexHostInText.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "a \(PlexFeature.shortName) server")
        }
        // A server reached by its number or under a name of its owner's own: known only because a title was opened there.
        out = SourceItems.withoutServers(out, words: "a \(PlexFeature.shortName) server")
        return out
    }

    /// For an asset of AVFoundation: an item's own options (see `SourceItems.assetOptions`), and the same ones for a web address with a key or a login in it,
    /// which the system player would otherwise leave in its list in the temporary folder, also after Reel has quit. What is a secret is judged by the same
    /// function as for the log. nil for every file and every other web address.
    static func assetOptions(for url: URL) -> [String: Any]? {
        if let item = SourceItems.assetOptions(for: url) { return item }
        guard !url.isFileURL, redactLogLine(url.absoluteString) != url.absoluteString else { return nil }
        return ["AVURLAssetUsesNoPersistentCacheKey": true, "AVURLAssetDoNotLogURLsKey": true]
    }

    /// A short name for titles and lists: host and last path component, never a secret.
    static func displayName(_ url: URL) -> String {
        let last = url.lastPathComponent
        let host = url.host ?? ""
        if last.isEmpty || last == "/" { return host }
        return host.isEmpty ? last : "\(last) (\(host))"
    }

    /// `scheme://host:port`: what a stored login belongs to.
    static func origin(of url: URL) -> String {
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(scheme(of: url))://\((url.host ?? "").lowercased())\(port)"
    }

    /// The key under which resume positions and similar per-address state are kept: the address without secrets.
    static func storageKey(_ url: URL) -> String { url.isFileURL ? url.absoluteString : redacted(url) }

    // MARK: What is handed to FFmpeg

    /// The address FFmpeg opens: the clean address with the stored login put back, UDP buffers added.
    static func address(for url: URL, vault: CredentialVault = .shared, mode: NetworkCacheMode = NetworkSettings.shared.cacheMode) -> String {
        // The one place where a title becomes its real address for FFmpeg.
        if let open = SourceItems.openable(url) { return open.url.absoluteString }
        var result = url
        if credentials(in: url) == nil, !url.isFileURL, let login = vault.credentials(for: url),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.user = login.user
            components.password = login.password
            result = components.url ?? url
        }
        if ["udp", "rtp"].contains(scheme(of: url)), var components = URLComponents(url: result, resolvingAgainstBaseURL: false) {
            var items = components.queryItems ?? []
            func add(_ name: String, _ value: String) { if !items.contains(where: { $0.name == name }) { items.append(URLQueryItem(name: name, value: value)) } }
            // A burst of TS packets from a multicast sender overruns the default 64 KB socket buffer; the FIFO rides out jitter.
            add("buffer_size", String(mode.udpSocketBuffer))
            add("fifo_size", String(mode.udpFifoPackets))
            add("overrun_nonfatal", "1")
            add("reuse", "1")
            components.queryItems = items
            result = components.url ?? result
        }
        return result.absoluteString
    }

    /// Turns what was typed or pasted into an address: trims, adds `https://` to a bare host, maps `mms://` to the
    /// TCP flavor first (the Windows Media players do the same), refuses anything with spaces or control characters.
    static func parse(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096, !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if !trimmed.contains("://") {
            // "radio.example.com:8000/live" or "example.com/stream.mp3"
            guard trimmed.contains("."), !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else { return nil }
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed), url.scheme != nil, url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Looks like a stream address worth offering when it is on the pasteboard.
    static func looksLikeStream(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: t), let scheme = url.scheme?.lowercased(), url.host != nil else { return false }
        return entries.contains { $0.schemes.contains(scheme) } || notInBuild.contains { $0.schemes.contains(scheme) }
    }

    // MARK: Plan

    /// What `--network-report` and the statistics panel say before a stream is opened.
    struct Plan {
        let displayAddress: String
        let decision: Decision
        let whitelist: String
        let cacheMode: NetworkCacheMode
        let timeoutSeconds: Int
        let reconnect: String
        let proxy: String?
        let credentialsInAddress: Bool
    }

    static func plan(for url: URL, mode: NetworkCacheMode = NetworkSettings.shared.cacheMode) -> Plan {
        let decision = decision(for: url)
        var whitelist = ""
        if case .allowed(let e) = decision { whitelist = e.whitelist }
        let isWeb: Bool = { if case .allowed(let e) = decision { return e.id == "web" }; return false }()
        return Plan(displayAddress: redacted(url), decision: decision, whitelist: whitelist, cacheMode: mode,
                    timeoutSeconds: mode.timeoutSeconds,
                    reconnect: isWeb ? "range resume up to \(mode.ffmpegReconnectRetries) tries, waiting at most \(mode.reconnectDelayMax) s, \(mode.ffmpegTotalDelay) s in all; then up to \(ReconnectPolicy.standard.maxAttempts) whole-stream retries (\(ReconnectPolicy.broadcast.maxAttempts) for a broadcast that has played)"
                                     : "up to \(ReconnectPolicy.standard.maxAttempts) whole-stream retries with growing waits (\(ReconnectPolicy.broadcast.maxAttempts) for a broadcast that has played)",
                    proxy: isWeb ? SystemProxy.describe(for: url) : nil,
                    credentialsInAddress: credentials(in: url) != nil)
    }
}
