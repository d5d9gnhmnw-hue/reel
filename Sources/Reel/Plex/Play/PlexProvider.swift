import CoreGraphics
import CryptoKit
import Foundation

/// What there is to reach one server. The client is made when it is first needed (it may look into the Keychain).
struct PlexLink: Sendable {
    let server: PlexServerKey
    let client: Task<any PlexServing, Never>
    let queries: any PlexQuerying
    let pictures: any PlexPictureSource
    let reports: any PlexReporting

    init(server: PlexServerKey, client: Task<any PlexServing, Never>, queries: any PlexQuerying, pictures: any PlexPictureSource, reports: any PlexReporting) {
        self.server = server
        self.client = client
        self.queries = queries
        self.pictures = pictures
        self.reports = reports
    }
}

/// The source of `reelplex://`: from a title to what an engine opens (`prepare`), and everything the player asks about it.
/// What is known of each title lives behind a lock; what belongs to a player lives on the main actor (PlexProvider+Player.swift).
final class PlexProvider: SourceItemProvider, @unchecked Sendable {
    struct Entry: Sendable {
        var address: PlexItemAddress
        var name: String
        var seriesKey: String?
        /// The start the person asked for; after the first picture the server's place counts.
        var ask = PlexStart.resume
        var duration = 0.0
        var media: OpenableMedia?
        /// Where this file begins in the whole film, and how long the whole is (a film in several files).
        var offset = 0.0
        var total = 0.0
        var parts = 1
        var resume: Double?
        /// The place lies in a later file of the film.
        var jump: Int?
        /// Only what was asked for with Play goes on in a later file: Previous leads to the first one, and stays there.
        var mayJump = false
        var tracks: SourceTracks?
        var serverChapters: [PlexChapter] = []
        var markers: [PlexMarker] = []
        var rows: [(String, String)] = []
        var curtain: PlexPictureKey?
        var artwork: PlexPictureKey?
        var outside: [PlexSubtitles.Outside] = []
        var error: PlexError?
        /// The server ended the session: nothing is reported until it is opened again.
        var endedByServer = false
        /// Given up for a later file of the same film: its place of nothing must not overwrite the server's.
        var muted = false
    }

    private let lock = NSLock()
    private var links: [PlexServerKey: PlexLink] = [:]
    private var entries: [URL: Entry] = [:]
    /// The version first chosen for a film, so that its other files and every reopening are the same one.
    private var versions: [String: Int] = [:]
    /// The version the person chose on a film's page, for as long as Reel runs.
    private var picked: [String: Int] = [:]
    let mac: MediaEngineFacts
    /// Seconds between two reports while a title is open (api.md 5.1; tests make it short).
    let clock: Double
    @MainActor var trackers: [ObjectIdentifier: PlexTracker] = [:]
    /// Films of which a file that is not the last has ended, and nothing has played since: their session is still open there.
    @MainActor var betweenFiles: [PlexItemAddress: (tracker: PlexTracker, entry: Entry, place: Double)] = [:]
    @MainActor var clockTimer: Timer?
    /// The one watch of the network and of waking is the house's: held while a title is open.
    @MainActor var holdsWatch = false
    @MainActor var watch: (hold: @MainActor () -> Void, release: @MainActor () -> Void) = ({ PlexHouse.shared.holdWatch() }, { PlexHouse.shared.releaseWatch() })
    /// A title of this server was closed or seen to its end, and the server knows it (or does not answer): what the pages show of it is old.
    @MainActor var wasPlayed: @MainActor (PlexServerKey) -> Void = { PlexHouse.shared.played(on: $0) }
    /// Which title it was: its mark is another one now.
    @MainActor var wasPlayedTitle: @MainActor (PlexItemID, Bool, PlexServerKey) -> Void = { PlexHouse.shared.renew($0, isEpisode: $1, on: $2) }
    /// What went wrong with a title may concern the whole window.
    @MainActor var wentWrong: @MainActor (PlexError, PlexServerKey) -> Void = { PlexHouse.shared.playerFailed($0, on: $1) }

    static let shared = PlexProvider()

    init(mac: MediaEngineFacts = PlexVersionChoice.thisMac(), clock: Double = 10) {
        self.mac = mac
        self.clock = clock
    }

    // MARK: What is known

    func connect(_ link: PlexLink) { lock.withLock { links[link.server] = link } }
    func link(_ server: PlexServerKey) -> PlexLink? { lock.withLock { links[server] } }
    var allLinks: [PlexLink] { lock.withLock { Array(links.values) } }
    func entry(_ item: URL) -> Entry? { lock.withLock { entries[item] } }
    @discardableResult
    func change(_ item: URL, _ body: (inout Entry) -> Void) -> Entry? {
        lock.withLock {
            guard var entry = entries[item] else { return nil }
            body(&entry)
            entries[item] = entry
            return entry
        }
    }

    func items(of address: PlexItemAddress) -> [URL] {
        lock.withLock { entries.filter { $0.value.address.server == address.server && $0.value.address.item == address.item }.map(\.key) }
    }

    /// nil: the best one again.
    func pick(_ version: Int?, _ server: PlexServerKey, _ item: PlexItemID) { lock.withLock { picked[server.raw + " " + item.raw] = version } }

    /// The addresses of the titles, one for each file, with what the person asked for the first.
    func offer(_ titles: [PlexPlayable], server: PlexServerKey, start: PlexStart) -> [(url: URL, title: PlexPlayable)] {
        var offered: [(URL, PlexPlayable)] = []
        for (number, title) in titles.enumerated() {
            for part in 0..<min(max(1, title.parts), 50) {
                let address = PlexItemAddress(server: server, item: title.item, part: part)
                let url = address.url, show = Self.seriesKey(server: server, title: title.title)
                lock.withLock {
                    if part == 0 { versions[server.raw + " " + title.item.raw] = nil }
                    // What is known of a title stays until the server has answered anew: it may be open, and its last report needs the length and where its file begins.
                    var entry = entries[url] ?? Entry(address: address, name: "")
                    (entry.name, entry.seriesKey, entry.duration) = (title.title, show, title.duration)
                    entry.ask = number == 0 ? start : .resume
                    (entry.resume, entry.jump, entry.error) = (nil, nil, nil)
                    entry.mayJump = part == 0
                    entries[url] = entry
                }
                offered.append((address.url, title))
            }
        }
        return offered
    }

    /// The same for all episodes of a show, and known before the first is opened: from the show's name in "Show · S2 E5 · Title".
    static func seriesKey(server: PlexServerKey, title: String) -> String? {
        guard let at = title.range(of: #" · S\d+ E\d+( · |$)"#, options: .regularExpression) else { return nil }
        let show = PlexArrangement.folded(String(title[..<at.lowerBound]))
        return SHA256.hash(data: Data((server.raw + "\n" + show).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A further file of a film whose title is known already.
    func add(_ entry: Entry) { lock.withLock { entries[entry.address.url] = entry } }

    /// Signed out: no way to a server is left, and of the titles only the names of those a window still shows (`shown`), until it closes.
    func forgetAll(but shown: Set<URL>) {
        lock.withLock {
            links = [:]
            versions = [:]
            picked = [:]
            entries = entries.filter { shown.contains($0.key) }.mapValues { Entry(address: $0.address, name: $0.name, error: .notSignedIn) }
        }
    }

    func forget(_ item: URL) { _ = lock.withLock { entries.removeValue(forKey: item) } }

    // MARK: Asked from anywhere, answered from memory

    func openable(_ item: URL) -> OpenableMedia? { entry(item)?.media }
    func resumePlace(_ item: URL) -> Double? { entry(item).flatMap { $0.media == nil ? nil : $0.resume } }
    func name(_ item: URL) -> String? { entry(item)?.name }
    func seriesKey(_ item: URL) -> String? { entry(item)?.seriesKey }
    func serverTracks(_ item: URL) -> SourceTracks? { entry(item)?.tracks }
    func statisticsRows(_ item: URL) -> [(String, String)] { entry(item)?.rows ?? [] }

    func curtain(_ item: URL) -> CGImage? {
        guard let entry = entry(item), let key = entry.curtain else { return nil }
        return link(entry.address.server)?.pictures.ready(key)
    }

    func chapters(_ item: URL, fromFile: [ChapterInfo], duration: Double) -> [ChapterInfo] {
        guard let entry = entry(item) else { return fromFile }
        return PlexMarks.chapters(fromFile: fromFile, server: entry.serverChapters, markers: entry.markers, offset: entry.offset, duration: duration)
    }

    func artwork(_ item: URL) async -> CGImage? {
        guard let entry = entry(item), let key = entry.artwork, let link = link(entry.address.server) else { return nil }
        return await link.pictures.load(key, urgency: .inView)
    }

    // MARK: Opening

    func prepare(_ item: URL, again: Bool, interrupt: IOInterruptToken) async throws {
        do throws(PlexError) {
            try await ready(item, interrupt: interrupt)
        } catch {
            // (One that was given up says nothing: the title may be open again already.)
            if !interrupt.isCancelled { change(item) { $0.error = error; $0.media = nil } }
            throw error
        }
    }

    /// The film as the server has it now: a version, the server's yes to the original file, then the file.
    private func ready(_ item: URL, interrupt: IOInterruptToken) async throws(PlexError) {
        guard let address = PlexItemAddress(item) else { throw .notSignedIn }
        func wanted() throws(PlexError) { if interrupt.isCancelled { throw .canceled } }
        var way = link(address.server)
        if way == nil { way = try await PlexPlayer.way(to: address.server, for: self) }
        guard let link = way else { throw .notSignedIn }
        try wanted()
        if entry(item) == nil { add(Entry(address: address, name: "")) }   // (from a list of last time)
        guard let before = entry(item) else { throw .notSignedIn }
        let reporter = link.reports as? PlexReporter, unsent = reporter?.unsent(address.item)
        // (The first request: it also renews a token that was refused.)
        let details = try await link.queries.details(address.item)
        try wanted()
        if let show = details.episode?.show { reporter?.belongs(address.item, to: show) }
        // A place that has not reached the server yet is the newer one.
        var place = Double(details.title.place)
        if before.ask == .resume, let unsent, let kept = await reporter?.place(of: unsent) { place = kept }
        let chosenKey = address.server.raw + " " + address.item.raw
        let known = lock.withLock { picked[chosenKey] ?? versions[chosenKey] }
        let connectionBefore = await link.client.value.connection()
        guard let version = details.versions.first(where: { $0.id == known && !$0.parts.isEmpty })
                ?? PlexVersionChoice.best(of: details.versions, mac: mac, link: connectionBefore?.reach ?? .home),
              version.parts.indices.contains(address.part) else { throw .gone }
        lock.withLock { versions[chosenKey] = version.id }
        let part = version.parts[address.part]
        let session = PlexSessions.id(address.server, address.item)
        let client = await link.client.value
        if await client.connection() == nil { _ = try await client.send(PlexRequest<PlexNothing>(path: "/identity")) }
        try wanted()

        var request = PlexRequest<PlexDecision>(path: "/video/:/transcode/universal/decision", query: [
            ("path", "/library/metadata/\(address.item.raw)"), ("mediaIndex", String(version.index)), ("partIndex", String(address.part)),
            ("protocol", "http"), ("directPlay", "1"), ("directStream", "0"), ("hasMDE", "1"),
            ("location", await client.connection()?.reach == .home ? "lan" : "wan"),
        ])
        request.headers = [("X-Plex-Session-Identifier", session), ("X-Plex-Client-Profile-Name", "Generic")]
        let decision = try await client.send(request)
        try wanted()
        if let refusal = decision.refusal { throw refusal }

        let media = try await client.openable(path: part.key, session: session)
        try wanted()
        let connection = await client.connection()
        try wanted()
        let offset = version.parts.prefix(address.part).reduce(0) { $0 + max(0, $1.duration) }
        let total = version.parts.reduce(0) { $0 + max(0, $1.duration) }
        let wide = details.wide.map { PlexPictureKey(server: address.server, path: $0, size: .wide(1920)) }
        let poster = details.title.picture.map { PlexPictureKey(server: address.server, path: $0, size: .standard) }
        if let wide, link.pictures.ready(wide) == nil { Task { _ = await link.pictures.load(wide, urgency: .inView) } }

        change(item) { entry in
            entry.media = media
            entry.error = nil
            entry.endedByServer = false
            entry.muted = false
            if entry.name.isEmpty { entry.name = details.title.title }
            entry.offset = offset
            entry.total = total > 0 ? total : Double(details.title.duration)
            entry.parts = version.parts.count
            entry.resume = nil
            entry.jump = nil
            if entry.ask == .resume, place > offset {
                // (With less than ten seconds left the player starts a file over: a film that stopped where its first file ends goes on in the next one.)
                let end = offset + part.duration, joint = entry.mayJump ? 10.0 : 0
                if part.duration <= 0 || place < end - joint || address.part == version.parts.count - 1 {
                    entry.resume = place - offset
                } else if entry.mayJump {
                    var start = 0.0
                    entry.jump = version.parts.firstIndex { one in start += max(0, one.duration); return place < start - joint } ?? version.parts.count - 1
                }
            }
            entry.tracks = Self.tracks(of: version)
            entry.serverChapters = details.chapters
            entry.markers = details.markers
            entry.outside = PlexSubtitles.outside(of: version)
            entry.curtain = wide
            entry.artwork = wide ?? poster
            entry.rows = PlexStatistics.rows(version: (details.versions.firstIndex { $0.id == version.id } ?? 0) + 1, of: details.versions.count,
                                             reach: connection?.reach, encrypted: connection?.isEncrypted ?? false, bitrate: version.bitrate)
        }
    }

    /// What is selected on the server; only read. (With streams and none selected, subtitles are off there.)
    static func tracks(of version: PlexVersion) -> SourceTracks? {
        guard !version.streams.isEmpty else { return nil }
        let audio = version.streams.first { $0.kind == .audio && $0.isSelected }
        let subtitle = version.streams.first { $0.kind == .subtitle && $0.isSelected }
        return SourceTracks(audioLanguage: audio?.language, subtitleLanguage: subtitle?.language, subtitlesOff: subtitle == nil, forcedOnly: subtitle?.isForced ?? false)
    }
}
