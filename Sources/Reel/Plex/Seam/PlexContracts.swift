import AppKit
import Foundation
import Observation

// What the parts of the Plex window agree on. The lanes write what stands behind these types in their own files and change nothing here:
// a missing piece goes into the report as "hook wanted".

// MARK: - The network

/// One request, one answer. The app uses an ephemeral `URLSession` without cache and cookies, tests a table of answers.
protocol PlexTransport: Sendable {
    /// Ends the request once more than `maxBytes` have come, or after `seconds`. Follows no redirect to another host.
    func data(for request: URLRequest, maxBytes: Int, seconds: Double) async throws -> (Data, HTTPURLResponse)
}

/// Where the sign-in is kept: the Keychain in the app, memory in tests. Called away from the main thread only.
protocol PlexSecretStore: Sendable {
    func read() -> PlexSecrets?
    func write(_ secrets: PlexSecrets)
    func removeAll()
}

/// Prints nothing of what it holds.
struct PlexSecrets: Codable, Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    /// A random identifier of this copy of Reel, made once.
    var clientIdentifier: String
    var accountToken: String
    /// By `PlexServerKey.raw`.
    var serverTokens: [String: String]

    var description: String { "Plex secrets" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// A sign-in that waits for the person in the browser.
struct PlexPin: Sendable, Equatable, Identifiable {
    let id: Int
    let code: String
    /// The page the browser opens.
    let page: URL
}

enum PlexSignInState: Sendable, Equatable { case signedOut, signedIn, expired }

/// Signing in and out, and the list of servers. The only place that talks to plex.tv.
protocol PlexAccounting: Sendable {
    func state() async -> PlexSignInState
    func beginSignIn() async throws(PlexError) -> PlexPin
    /// true: signed in, and the sign-in is kept. false: the person is not done yet.
    func check(_ pin: PlexPin) async throws(PlexError) -> Bool
    func servers() async throws(PlexError) -> [PlexServerInfo]
    /// Forgets here first; what plex.tv says to it changes nothing.
    func signOut() async
}

/// (Not the shorter name: tools/check-private.py stops a release at it.)
struct PlexServerInfo: Sendable, Identifiable, Equatable {
    let id: PlexServerKey
    let name: String
    let isOwned: Bool
    let connections: [PlexConnection]
}

struct PlexConnection: Sendable, Hashable {
    enum Reach: Int, Sendable, Comparable {
        case home, away, relay
        static func < (a: Reach, b: Reach) -> Bool { a.rawValue < b.rawValue }

        /// The line under the server's name in the sidebar.
        var words: String {
            switch self {
            case .home: "At home"
            case .away: "Away from home"
            case .relay: "Through a relay, slow"
            }
        }
    }

    /// The name that belongs to the certificate.
    let uri: URL
    let address: String
    let port: Int
    let reach: Reach
    let isEncrypted: Bool
}

/// The best way to one server at this moment.
protocol PlexConnecting: Sendable {
    /// `again`: what is known is not good any more (after waking, after a change of network, after a lost connection).
    func best(again: Bool) async throws(PlexError) -> PlexConnection
}

/// A question to a server. Only paths from the documentation, never one put together from an answer's `key` with another host in it.
struct PlexRequest<Answer: Decodable & Sendable>: Sendable {
    var method = "GET"
    var path: String
    var query: [(String, String)] = []
    /// Besides the ones every request has. Never a token.
    var headers: [(String, String)] = []
    var maxBytes = 4 << 20
    var seconds = 15.0
}

/// For requests whose answer says nothing.
struct PlexNothing: Decodable, Sendable { init() {}; init(from decoder: any Decoder) {} }

/// One server. It alone holds the server's token: the other parts name a path and get an answer.
protocol PlexServing: Sendable {
    var server: PlexServerKey { get }
    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer
    /// A picture or a subtitle file.
    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data
    /// What FFmpeg and the system player open for `path` (a part's `key`), on the best connection now. The one place where a token gets into an address.
    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia
    /// The connection in use, for the sidebar and the statistics.
    func connection() async -> PlexConnection?
}

// MARK: - What is on the server

enum PlexKind: String, Sendable, Codable, Hashable { case movie, show, season, episode }

struct PlexLibrary: Sendable, Identifiable, Hashable, Codable {
    /// The number in `/library/sections/{id}`, a string like every key.
    let id: String
    let title: String
    /// `.movie` or `.show`; other libraries are not listed.
    let kind: PlexKind
    /// `contentChangedAt`: the titles on disk are good while it stays the same.
    let changedAt: Int
}

enum PlexWatched: Sendable, Hashable {
    case no, yes
    /// A film with a place in it, or a show with this many episodes left.
    case partly(left: Int)
}

/// What a cell on a wall needs, about 250 bytes.
struct PlexTitle: Sendable, Identifiable, Hashable {
    let id: PlexItemID
    var kind = PlexKind.movie
    var title: String
    var sortTitle: String
    /// 0: not known.
    var year: Int16 = 0
    var addedAt: UInt32 = 0
    var updatedAt: UInt32 = 0
    /// Seconds.
    var duration: Float = 0
    var place: Float = 0
    var watched = PlexWatched.no
    /// The path of the poster on the server.
    var picture: String?
    /// The poster's average color (0x00RRGGBB), worked out when it was first decoded; 0: not known.
    var ground: UInt32 = 0
    /// The sizes its files have; empty: not known (for a show until somebody asks, `PlexTitleStore`).
    var quality: PlexQualities = []
}

/// A film, an episode or a show with everything its page shows.
struct PlexDetails: Sendable, Identifiable, Equatable {
    var title: PlexTitle
    var id: PlexItemID { title.id }
    var summary = ""
    /// "PG-13", as the server writes it.
    var contentRating: String?
    var genres: [String] = []
    var directors: [String] = []
    var cast: [String] = []
    /// The path of the wide picture.
    var wide: String?
    /// An episode's show and place in it.
    var episode: PlexEpisodePlace?
    var versions: [PlexVersion] = []
    var chapters: [PlexChapter] = []
    var markers: [PlexMarker] = []
}

struct PlexEpisodePlace: Sendable, Hashable {
    let show: PlexItemID
    let showTitle: String
    let season: Int
    let number: Int
}

struct PlexChapter: Sendable, Hashable { let start: Double; let end: Double; let title: String? }

/// Intro, credits, commercial. (The documentation writes "credit" and "credits": both are `.credits`.)
struct PlexMarker: Sendable, Hashable {
    enum Kind: Sendable, Hashable { case intro, credits, commercial }
    let kind: Kind
    let start: Double
    let end: Double
}

/// One file of a film (`Media`), or several that follow each other.
struct PlexVersion: Sendable, Identifiable, Hashable {
    struct Part: Sendable, Hashable {
        let id: Int
        /// `Part.key`, a path on the server.
        let key: String
        let size: Int64
        let duration: Double
    }
    struct Stream: Sendable, Hashable {
        enum Kind: Sendable, Hashable { case video, audio, subtitle }
        let id: Int
        let kind: Kind
        let codec: String
        var language: String?
        var title: String?
        var isSelected = false
        var isForced = false
        /// Set for a subtitle file beside the film.
        var key: String?
    }
    let id: Int
    /// Its place in the server's list (`mediaIndex`).
    let index: Int
    var container = ""
    var width = 0
    var height = 0
    /// Kilobits a second.
    var bitrate = 0
    var videoCodec = ""
    var profile = ""
    var bitDepth = 8
    var chroma = "4:2:0"
    var range = HDRFormat.sdr
    var audioCodec = ""
    var audioChannels = 0
    var parts: [Part] = []
    var streams: [Stream] = []
}

/// What this Mac's media engine decodes, asked once.
struct MediaEngineFacts: Sendable, Equatable { var decodesAV1: Bool }

/// The questions of the pages. `PlexQueries` asks a server, `PlexSample` answers from memory.
protocol PlexQuerying: Sendable {
    func libraries() async throws(PlexError) -> [PlexLibrary]
    /// What was started, the last one first.
    func started(limit: Int) async throws(PlexError) -> [PlexDetails]
    /// New in a library, the newest first.
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle]
    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails
    /// All episodes of a show in their order, specials last.
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails]
    /// `library` nil: everywhere.
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle]
}

// MARK: - Titles and pictures

enum PlexSort: String, Sendable, Codable, CaseIterable, Hashable {
    case title, added, year, duration, quality
    var words: String {
        switch self {
        case .title: "Title"
        case .added: "Date Added"
        case .year: "Year"
        case .duration: "Duration"
        case .quality: "Quality"
        }
    }
}

enum PlexShow: String, Sendable, Codable, CaseIterable, Hashable {
    case everything, unwatched, inProgress
    var words: String {
        switch self {
        case .everything: "Everything"
        case .unwatched: "Unwatched"
        case .inProgress: "In Progress"
        }
    }
}

/// A finished order: made away from the main thread, swapped in as a whole.
struct PlexArrangement: Sendable {
    let titles: [PlexTitle]
    /// What a search compares, folded beforehand (`folded`), one for each title.
    let keys: [String]
    /// Whether the qualities are known, when it was asked for one or ordered by them.
    var qualities = Qualities.known
    enum Qualities: Sendable { case known, looking, unknown }

    static let empty = PlexArrangement(titles: [], keys: [])

    static func folded(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US")) }
}

/// All titles of one library. Sorts, merges and folds; never on the main thread.
protocol PlexTitleStoring: Sendable {
    /// What is known now: from disk at once, later with what the server added.
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement
    /// The same with only what is there in `quality` (nil: all).
    func arranged(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) async -> PlexArrangement
    /// Each time there is something new to show. Ends with its task.
    func changes() async -> AsyncStream<Void>
    /// Load Again.
    func loadAgain() async throws(PlexError)
    /// A mark set by hand shows at once (and is taken back the same way).
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async
}

extension PlexTitleStoring {
    func arranged(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) async -> PlexArrangement {
        let all = await arranged(sort, show: show)
        guard let quality else { return all }
        let left = all.titles.indices.filter { all.titles[$0].quality.has(quality) }
        return PlexArrangement(titles: left.map { all.titles[$0] }, keys: left.map { all.keys[$0] }, qualities: all.qualities)
    }
}

/// The sizes pictures are asked for in, in pixels: few, so that the server can use its work again.
enum PlexPictureSize: Sendable, Hashable {
    case small, standard, large
    /// Stills and cards.
    case still
    /// The one wide picture, this many pixels across (2560 at most).
    case wide(Int)

    var pixels: (width: Int, height: Int) {
        switch self {
        case .small: (280, 420)
        case .standard: (380, 570)
        case .large: (640, 960)
        case .still: (416, 234)
        case .wide(let width): (min(2560, max(640, width)), min(2560, max(640, width)) * 9 / 16)
        }
    }
}

struct PlexPictureKey: Sendable, Hashable {
    let server: PlexServerKey
    let path: String
    let size: PlexPictureSize
}

enum PlexUrgency: Sendable { case inView, ahead }

protocol PlexPictureSource: Sendable {
    /// From memory only; the main thread may ask.
    func ready(_ key: PlexPictureKey) -> CGImage?
    /// From disk, then from the server; decoded at its size, away from the main thread.
    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage?
    /// The cell is gone.
    func leave(_ key: PlexPictureKey)
}

// MARK: - Marks and places

/// What Reel tells the server.
protocol PlexReporting: Sendable {
    /// Into the outbox, behind a lock: at once, on any thread, so that at quit the last place is there.
    func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date)
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError)
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError)
    func sendWaiting() async
    /// Unsent marks and places on this Mac (Sign Out asks once when there are some).
    func waiting() async -> Int
}

// MARK: - What the pages share

/// A place in the Plex window. It can be kept: it holds no title and no address.
enum PlexPlace: Hashable, Codable, Sendable {
    case watch
    case library(String)
    case film(PlexItemID)
    case show(PlexItemID)
    case search(String)
}

/// What gets played.
struct PlexPlayable: Sendable, Hashable {
    let item: PlexItemID
    /// "The Harbor", "Northline · S2 E5 · The Long Way".
    let title: String
    var duration = 0.0
    /// Files that follow each other.
    var parts = 1
}

enum PlexStart: Sendable { case resume, beginning }

/// Everything the pages have of one server. One object for all windows, so a mark set in one is right in all.
@MainActor
final class PlexDesk {
    let server: PlexServerInfo
    let queries: any PlexQuerying
    let pictures: any PlexPictureSource
    let reports: any PlexReporting
    private let store: (PlexLibrary) -> any PlexTitleStoring
    private var catalogs: [String: PlexCatalog] = [:]

    init(server: PlexServerInfo, queries: any PlexQuerying, pictures: any PlexPictureSource, reports: any PlexReporting, store: @escaping (PlexLibrary) -> any PlexTitleStoring) {
        self.server = server
        self.queries = queries
        self.pictures = pictures
        self.reports = reports
        self.store = store
    }

    /// The titles of a library, the same object for every window.
    func catalog(_ library: PlexLibrary) -> PlexCatalog {
        if let known = catalogs[library.id] { return known }
        let made = PlexCatalog(store: store(library))
        catalogs[library.id] = made
        return made
    }
}

// MARK: - Errors

/// Each has one sentence and at most one button.
enum PlexError: Error, Equatable, Sendable {
    case notSignedIn, signInExpired
    case busy(retryAfter: Double?)
    case noNetwork, localNetworkDenied
    case unreachable(server: String)
    case encryptionUnavailable, certificateIncomplete, certificateRefused
    /// 503 while the server starts or changes its database.
    case starting(progress: Double?)
    /// The decision, or an HTTP status. Also "away from home without a pass", whose form is not documented.
    case refused(code: Int, serverSays: String?)
    /// An order to stop, in the answer to a report.
    case ended(serverSays: String?)
    /// The title or its file is not there.
    case gone
    case tooLarge
    case notUnderstood(what: String)
    /// The request belonged to something that is over. Never shown.
    case canceled
}

extension PlexError: LocalizedError {
    var errorDescription: String? { sentence }

    var sentence: String {
        switch self {
        case .notSignedIn: "Sign in to see your server."
        case .signInExpired: "You need to sign in again. Your settings are kept."
        case .busy: "The service is busy right now. Try again in a moment."
        case .noNetwork: "This Mac is not connected to a network."
        case .localNetworkDenied: "macOS does not let Reel use the local network, so your server is reached from outside."
        case .unreachable(let server): "\(Self.plain(server) ?? "The server") does not answer. It may be asleep."
        case .encryptionUnavailable: "Your server cannot be reached with encryption from here."
        case .certificateIncomplete: "This server's certificate is incomplete. It has to fetch a new one."
        case .certificateRefused: "macOS does not trust this server's certificate."
        case .starting: "The server is starting up. Reel tries again by itself."
        case .refused(_, let says): Self.plain(says) ?? "The server does not play this title."
        case .ended(let says): Self.plain(says) ?? "The server ended this playback."
        case .gone: "The server knows this title but cannot find its file. A drive may be missing there."
        case .tooLarge: "The server's answer is too large to read."
        case .notUnderstood: "Reel could not read the server's answer."
        case .canceled: "Canceled."
        }
    }

    /// The one button, nil where waiting is all there is to do.
    var button: String? {
        switch self {
        case .notSignedIn, .signInExpired: "Sign In…"
        case .localNetworkDenied: "Open Settings"
        case .noNetwork, .starting, .canceled: nil
        case .ended: "Back to \(PlexFeature.shortName)"
        default: "Try Again"
        }
    }

    /// Words from a server or its name: plain text, one paragraph, 300 characters at most, no access data.
    static func plain(_ text: String?) -> String? {
        guard let text else { return nil }
        let bad = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))
        let clean = String(text.prefix(2_000)).components(separatedBy: bad).filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let shown = NetworkSource.redactLogLine(clean)
        return shown.isEmpty ? nil : shown.count > 300 ? shown.prefix(299) + "…" : shown
    }
}

// MARK: - Keys

/// A window that wants keys before the menu bar gets them (see ShortcutApplier): the menu bar takes a bare key first, even while its command is off.
@MainActor
protocol WantsKeysBeforeMenu: NSWindow {
    func wantsBeforeMenu(_ event: NSEvent) -> Bool
}

extension WantsKeysBeforeMenu {
    func wantsBeforeMenu(_ event: NSEvent) -> Bool { KeysBeforeMenu.areWanted(event) }
}

enum KeysBeforeMenu {
    /// The commands of the menu bar that mean something else in such a window: search, back, forward, larger, smaller, its own statistics.
    static let withCommand: Set<String> = ["f", "[", "]", "+", "=", "-", "1"]

    /// Every key without Command, Control and Option, with or without Shift: a letter jumps to a title, and must not mute, record or enlarge a film in another window.
    static func areWanted(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.modifierFlags.intersection([.command, .control, .option]) {
        case []: return true
        case .command: return withCommand.contains(event.charactersIgnoringModifiers?.lowercased() ?? "")
        default: return false
        }
    }
}

/// Command-1 in the window in front, where that is no player.
@MainActor
protocol ShowsOwnStatistics: NSWindow {
    var showsStatistics: Bool { get set }
}
