import Foundation

/// What a file path or address handed to Reel from outside (a Shortcuts action, an AppleScript command, a `reel://` link, the Services menu)
/// turns into, or why it is refused. One place decides, so every door into the app has the same rules.
///
/// Two policies:
/// - `.automation` (Shortcuts, AppleScript, Services): the owner wrote or ran the automation, so it reaches what File ▸ Open reaches for media: any
///   local file of a kind Reel plays (by extension), a playlist, a disc folder, and any address the network allow-list accepts. A file of another kind
///   (a text file, a system file, no extension) is refused: a script has no open panel to choose it with.
/// - `.link` (`reel://` from a web page or another app): anyone can put a link on a web page, so it is stricter. Only files with a known media
///   extension inside places the owner chose (Movies, Music, Desktop, Documents, Downloads, mounted volumes, folders of recent files), never
///   hidden folders; only http, https and rtsp addresses, with no login in them.
enum OpenRequest {
    enum Policy: Equatable { case automation, link }

    enum Target: Equatable {
        case file(URL)
        case stream(URL)

        var url: URL {
            switch self {
            case .file(let url), .stream(let url): return url
            }
        }
    }

    /// A refusal, in words fit for a dialog, a Shortcuts error or an AppleScript error message. Never contains a file name or an address.
    struct Refusal: Error, Equatable {
        let reason: String
    }

    static let maximumLength = 4096
    /// Schemes a link may name. Everything else the network allow-list knows (ftp, udp, rtmp …) needs the menu, where the owner types it.
    static let linkSchemes: Set<String> = ["http", "https", "rtsp", "rtsps"]

    /// Folders under the home folder a link may open files from.
    static let trustedHomeFolders = ["Movies", "Music", "Desktop", "Documents", "Downloads", "Public"]

    /// The places a link may open from, besides mounted volumes: the folders holding the owner's recent files (the owner chose them).
    @MainActor
    static var recentFolders: [URL] {
        RecentFiles.shared.existingURLs.map { $0.deletingLastPathComponent() }
    }

    static func resolve(_ text: String, policy: Policy, home: String = NSHomeDirectory(), extraTrustedFolders: [URL] = [],
                        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Result<Target, Refusal> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(Refusal(reason: "No file or address was given.")) }
        guard trimmed.utf8.count <= maximumLength else { return .failure(Refusal(reason: "That file name or address is too long.")) }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\u{0}" }) else {
            return .failure(Refusal(reason: "That file name or address has characters Reel does not accept."))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("file:") {
            guard let url = URL(string: trimmed), url.isFileURL else { return .failure(Refusal(reason: "That is not a file address Reel can read.")) }
            // file://server/share names a file on another machine; only this Mac's files.
            if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
                return .failure(Refusal(reason: "Only files on this Mac can be opened this way."))
            }
            return file(path: url.path, policy: policy, home: home, extra: extraTrustedFolders, fileExists: fileExists)
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return file(path: (trimmed as NSString).expandingTildeInPath, policy: policy, home: home, extra: extraTrustedFolders, fileExists: fileExists)
        }
        if policy == .link, !trimmed.contains("://") { return .failure(Refusal(reason: "A link must name a file or a full web address.")) }
        // A bare "name/with/slashes.mkv" is a mistyped path, not the host "name".
        if !trimmed.contains("://"), !(trimmed.split(separator: "/", maxSplits: 1).first.map { $0.contains(".") } ?? false) {
            return .failure(Refusal(reason: "That is not a file path or a web or stream address. Give the full path of a file."))
        }
        guard let address = NetworkSource.parse(trimmed) else { return .failure(Refusal(reason: "That is not a file path or a web or stream address.")) }
        return stream(address, policy: policy)
    }

    /// The path a request names, nil for an address (or nothing that can be opened): which drive has to be asked.
    static func path(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("file:") { return URL(string: trimmed)?.path }
        return trimmed.hasPrefix("/") || trimmed.hasPrefix("~") ? (trimmed as NSString).expandingTildeInPath : nil
    }

    // MARK: - Addresses

    static func stream(_ address: URL, policy: Policy) -> Result<Target, Refusal> {
        let scheme = NetworkSource.scheme(of: address)
        if policy == .link {
            guard linkSchemes.contains(scheme) else { return .failure(Refusal(reason: "Links can open web (http, https) and rtsp addresses only. Use File ▸ Open URL for other kinds.")) }
            if NetworkSource.credentials(in: address) != nil { return .failure(Refusal(reason: "Links with a login in the address are not accepted.")) }
        }
        switch NetworkSource.decision(for: address) {
        case .allowed: return .success(.stream(address))
        case .unavailable(let why), .refused(let why):
            // The reasons name protocols, never the address.
            return .failure(Refusal(reason: why.prefix(1).uppercased() + why.dropFirst() + "."))
        }
    }

    // MARK: - Files

    static func file(path: String, policy: Policy, home: String, extra: [URL], fileExists: (String) -> Bool) -> Result<Target, Refusal> {
        guard path.hasPrefix("/") else { return .failure(Refusal(reason: "Give the full path of the file.")) }
        DriveQuestions.looking(at: URL(filePath: path, directoryHint: .notDirectory))
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard fileExists(resolved.path) else { return .failure(Refusal(reason: "That file does not exist.")) }
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory)
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if isDirectory.boolValue {
            guard DiscDetector.detect(url) != nil else { return .failure(Refusal(reason: "That is a folder, not a video. Only disc folders open.")) }
        } else if MediaTypes.isSubtitle(url), !MediaTypes.isUnreadableSubtitle(url) {
            return .failure(Refusal(reason: "That is a subtitle file. Open a video first, then add it."))
        } else {
            // File ▸ Open lets a person pick any file in the open panel; a script or a link has no panel, so only the kinds Reel plays (and playlists).
            guard MediaTypes.isMedia(url) || PlaylistFile.isPlaylistFile(url) else { return .failure(Refusal(reason: "That file is not a kind of media Reel opens.")) }
        }
        if policy == .link, !isTrusted(resolved, home: home, extra: extra) {
            return .failure(Refusal(reason: "Links can only open files from Movies, Music, Desktop, Documents, Downloads, Public, Shared, a mounted volume or a folder you opened files from."))
        }
        return .success(.file(url))
    }

    /// Whether a link may open this (already symlink-resolved) path. Hidden folders never count, wherever they are.
    static func isTrusted(_ resolved: URL, home: String, extra: [URL]) -> Bool {
        let parts = resolved.pathComponents
        if parts.contains(where: { $0.hasPrefix(".") && $0 != "/" }) { return false }
        func inside(_ root: URL) -> Bool {
            let rootParts = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            // A root of "/" or "/Users" would trust everything under it.
            return rootParts.count >= 3 && parts.count > rootParts.count && Array(parts.prefix(rootParts.count)) == rootParts
        }
        let homeURL = URL(fileURLWithPath: home)
        for name in trustedHomeFolders where inside(homeURL.appendingPathComponent(name)) { return true }
        // /Volumes/<name>/…: a mounted disk. The boot volume's own link in /Volumes resolves to "/", which is not trusted by that.
        if parts.count > 3, parts[1] == "Volumes" { return true }
        if parts.count > 3, parts[1] == "Users", parts[2] == "Shared" { return true }
        for folder in extra where inside(folder) || folder.standardizedFileURL.resolvingSymlinksInPath() == resolved.deletingLastPathComponent() { return true }
        return false
    }
}
