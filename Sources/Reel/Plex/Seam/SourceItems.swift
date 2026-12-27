import CoreGraphics
import Foundation

/// What an engine opens for an item. In memory only: it carries access data, so it prints as "openable media" and never as its address.
struct OpenableMedia: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// With `X-Plex-Token`, `X-Plex-Client-Identifier` and `X-Plex-Session-Identifier` in the query.
    let url: URL
    /// The chain macOS trusted for this server, as a PEM file for FFmpeg; nil: the list of the system.
    let certificateFile: String?
    /// The system player judges certificates by itself. Where it would refuse, FFmpeg plays MP4 as well.
    let needsExtendedEngine: Bool

    init(url: URL, certificateFile: String? = nil, needsExtendedEngine: Bool = false) {
        self.url = url
        self.certificateFile = certificateFile
        self.needsExtendedEngine = needsExtendedEngine
    }

    var description: String { "openable media" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The one door between the player and a source that is not a plain address. Without a provider, and for every file and web address, it answers nil: the hooks do nothing.
enum SourceItems {
    /// Fixed, so that "is this one?" needs no lock.
    static let schemes: Set<String> = [PlexItemAddress.scheme]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var providers: [String: any SourceItemProvider] = [:]

    static func register(_ provider: any SourceItemProvider, scheme: String = PlexItemAddress.scheme) {
        assert(schemes.contains(scheme), "Add the scheme to SourceItems.schemes")
        lock.withLock { providers[scheme] = provider }
    }

    static func remove(scheme: String = PlexItemAddress.scheme) { _ = lock.withLock { providers.removeValue(forKey: scheme) } }

    static func provider(for url: URL) -> (any SourceItemProvider)? {
        guard url.isSourceItem, let scheme = url.scheme?.lowercased() else { return nil }
        return lock.withLock { providers[scheme] }
    }

    /// The real address of an item, nil for everything else and for an item nobody can open now.
    static func openable(_ url: URL) -> OpenableMedia? {
        guard let media = provider(for: url)?.openable(url) else { return nil }
        noteServer(media.url)
        return media
    }

    /// The address for one of macOS's own readers (AVFoundation takes no options): the item's real one, every other address unchanged.
    static func addressForSystem(_ url: URL) -> URL { url.isSourceItem ? openable(url)?.url ?? url : url }

    /// For the asset of an item. The system player otherwise keeps a cache in the temporary folder ("MediaCache") with the whole address in its list, access data and
    /// all, and it stays there after Reel has quit. nil for every file and web address: their assets are made as ever.
    /// (Names of AVFoundation's own that are in no public header; WebKit uses the first. A macOS that does not know them ignores them: PlexCanaryTests then turns red.)
    static func assetOptions(for url: URL) -> [String: Any]? {
        url.isSourceItem ? ["AVURLAssetUsesNoPersistentCacheKey": true, "AVURLAssetDoNotLogURLsKey": true] : nil
    }

    /// Never empty and never the item's number, also when the source does not know it (any more).
    static func name(_ url: URL) -> String {
        let name = provider(for: url)?.name(url)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? unknownName : name
    }
    static let unknownName = "Video from your server"

    /// At quit. Nothing registered: nothing happens.
    static func flush(within seconds: Double) {
        for provider in lock.withLock({ Array(providers.values) }) { provider.flush(within: seconds) }
    }
}

/// The addresses of the servers that titles were opened at in this run. FFmpeg writes the host it connects to into its messages, and those go into the log
/// that a person may export and hand on: a name under plex.direct is blanked by its form, a number at home or a name of the owner's own only because it is known here.
/// In memory only. Until a title was opened nothing is known and no log line costs anything; afterward only a line that could name such a server is looked through.
extension SourceItems {
    private struct Server {
        let key: String
        /// One of these stands in every line that `pattern` could change.
        let signs: [String]
        let pattern: NSRegularExpression
    }
    nonisolated(unsafe) private static var servers: [Server] = []
    private static let serversKept = 16
    private static let serversLock = NSLock()

    /// `address`: where a title is really opened. Any thread.
    static func noteServer(_ address: URL) {
        guard let host = address.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return }
        let key = host + ":" + (address.port.map(String.init) ?? "")
        serversLock.lock()
        defer { serversLock.unlock() }
        guard !servers.contains(where: { $0.key == key }) else { return }
        // FFmpeg looks a name up, and at Debug it writes the number it found: "Connection attempt to 192.168.1.2 port 32400 failed".
        let port = isNumber(host) ? nil : " port \(address.port ?? (address.scheme?.lowercased() == "http" ? 80 : 443))"
        guard let pattern = serverPattern(host: host, port: address.port, numbersBefore: port) else { return }
        servers.append(Server(key: key, signs: [String(host.prefix { $0 != "%" })] + (port.map { [$0] } ?? []), pattern: pattern))
        if servers.count > serversKept { servers.removeFirst() }
    }

    /// A name with a dot in it is taken out wherever it stands, with a port after it or not. A number, or a short name, could be many things: it is taken out
    /// together with its port ("192.168.1.2:32400", "[fe80::1%en0]:32400", "192.168.1.2 port 32400"), and alone only where the address names no port.
    /// `numbersBefore`: with a name, every number that stands before these words (" port 32400"); which one the name leads to is not known here.
    private static func serverPattern(host: String, port: Int?, numbersBefore: String?) -> NSRegularExpression? {
        // (The name of an interface behind "%" is written "%25" inside an address.)
        let name = NSRegularExpression.escapedPattern(for: host).replacingOccurrences(of: "%", with: "%(?:25)?")
        let before = #"(?<![a-z0-9.-])"#
        var pattern: String
        if !isNumber(host), host.contains(".") {
            pattern = before + name + #"(?!\.?[a-z0-9-])(?::\d+)?"#
        } else if let port {
            pattern = before + #"\[?"# + name + #"\]?(?::| port )"# + "\(port)" + #"(?!\d)"#
        } else {
            pattern = before + #"\[?"# + name + #"\]?(?![a-z0-9.-])"#
        }
        if let numbersBefore {
            pattern += #"|(?<![a-z0-9.:-])(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9a-f]*:[0-9a-f:.]*(?:%[a-z0-9]+)?)"# + numbersBefore + #"(?!\d)"#
        }
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static func isNumber(_ host: String) -> Bool { host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." } }

    /// Tests: nothing is known again.
    static func forgetServers() { serversLock.withLock { servers = [] } }

    /// True when `text` may name one of them (cheap: asked for every log line).
    static func mayNameAServer(_ text: String) -> Bool {
        serversLock.lock()
        let known = servers
        serversLock.unlock()
        return known.contains { $0.signs.contains { text.range(of: $0, options: .caseInsensitive) != nil } }
    }

    /// `text` with every such address replaced by `words`.
    static func withoutServers(_ text: String, words: String) -> String {
        serversLock.lock()
        let known = servers
        serversLock.unlock()
        guard !known.isEmpty else { return text }
        var out = text
        for one in known {
            out = one.pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: NSRegularExpression.escapedTemplate(for: words))
        }
        return out
    }
}

/// Answers for the items of one scheme. A player keeps the one it opened a title with until that title is left, also after `SourceItems.remove()`: end the titles first
/// (`PlayerModel.endBySource`), which is also the way to end one that plays without an error.
protocol SourceItemProvider: AnyObject, Sendable {
    // Any thread, also a view that is being drawn: answered from memory behind a lock. Never waits, never reads disk, Keychain or network.

    /// nil: the item cannot be opened now, and its address is refused like any unknown one.
    func openable(_ item: URL) -> OpenableMedia?
    /// Where the film starts, asked after `prepare` and before the engine starts. nil: at the beginning, also because the person asked for that.
    /// (5 seconds or less, and the last 10 seconds of the film, are the beginning too.)
    func resumePlace(_ item: URL) -> Double?
    func name(_ item: URL) -> String?
    /// The same for all episodes of a show: a hash of server and show. nil: no series.
    func seriesKey(_ item: URL) -> String?
    /// The streams the server calls selected. Only read.
    func serverTracks(_ item: URL) -> SourceTracks?
    /// The picture shown while the film opens.
    func curtain(_ item: URL) -> CGImage?
    func chapters(_ item: URL, fromFile: [ChapterInfo], duration: Double) -> [ChapterInfo]
    /// Rows for the statistics panel, asked about once a second while it is open.
    func statisticsRows(_ item: URL) -> [(String, String)]

    // Away from the main thread.

    /// Before every open and every reopen (`again`: the film goes on after a break, or after `endBySource`). What it throws goes the way of a failed open.
    /// Nobody is called when `interrupt` is canceled: look at `isCancelled` between two requests. What comes after that is thrown away.
    func prepare(_ item: URL, again: Bool, interrupt: IOInterruptToken) async throws
    func artwork(_ item: URL) async -> CGImage?

    // The main actor.

    @MainActor func note(_ event: PlaybackEvent, of item: URL, in model: PlayerModel)
    /// Asked for every error of an open or of the playback, before anything is shown.
    @MainActor func answer(to error: Error, of item: URL, in model: PlayerModel) -> SourceAnswer
    /// Drawn in the player's window in place of the failure card; nil: the ordinary one.
    @MainActor func card(_ item: URL) -> SourceCard?

    /// At quit, on the main thread. Writes what is unsent to disk first, then waits at most `seconds`; returns at once when nothing is unsent.
    func flush(within seconds: Double)
}

/// A heading, a text, at most one button.
struct SourceCard: Sendable {
    let heading: String
    let text: String
    let button: String?
    /// nil: the button tries the title again, from where it broke off.
    let action: (@MainActor @Sendable () -> Void)?

    init(heading: String, text: String, button: String? = nil, action: (@MainActor @Sendable () -> Void)? = nil) {
        self.heading = heading
        self.text = text
        self.button = button
        self.action = action
    }
}

/// What a server has selected for a title (languages as the server writes them, "en" or "eng").
struct SourceTracks: Sendable, Equatable {
    var audioLanguage: String?
    var subtitleLanguage: String?
    var subtitlesOff = false
    var forcedOnly = false
}

enum SourceAnswer: Sendable {
    /// The source's own card is up; nothing else happens.
    case card
    /// Reel's reconnect takes over, with `prepare(again: true)` before each try.
    case tryAgain
    /// As for any web address, but never the sheet for a user name and password. A title the person chose gets the failure card. The next one of a list is tried five times
    /// more and then gets it: a list does not run on through a server that is away. `gone` and `tooLarge` skip one title, and so does the first `refused` of several.
    case ordinary
}

/// What happened to a title in a player. Places are seconds.
enum PlaybackEvent: Equatable, Sendable {
    /// `opening` comes once more, without `closed` before it, when the film goes on after a break.
    case opening, ready, playing, paused, buffering
    /// A jump, to this place.
    case moved(Double)
    /// The place is worth saving (every 30 seconds while it plays, on pause, before the title is left). Between them ask the model for `currentTime`.
    case place(Double)
    case ended
    /// The playback broke off here. (`answer(to:)` follows, except after `endBySource`.)
    case failed(Double)
    /// The title was left: closed, or replaced by another one. nil: it never got going, so there is no place to tell. (At quit nothing is closed: `flush`.)
    case closed(Double?)
}
