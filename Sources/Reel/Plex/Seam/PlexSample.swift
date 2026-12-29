#if DEBUG
// Compiled into debug builds only (tests, captures). Everything here is invented: no server, no title, no person exists.
import AppKit
import Foundation

/// An invented server in memory, so that a page can be built and tested without a network.
///
///     let desk = PlexSample.desk(films: 20_000)
///     PlexHouse.shared.desk = desk
///     PlexHouse.shared.libraries = PlexSample.libraries
///
/// For the player: `let provider = PlexSampleProvider(); SourceItems.register(provider); provider.offer(address, media)`.
enum PlexSample {
    static let token = "STAND-IN-TOKEN-1"
    static let machineIdentifier = "stand-in-machine-1"
    static let server = PlexServerInfo(id: PlexServerKey(machineIdentifier: machineIdentifier), name: "Den Server", isOwned: true, connections: [
        // (Nothing answers at port 1. Never the usual port: a real server may be running on this Mac.)
        PlexConnection(uri: URL(string: "https://127.0.0.1:1")!, address: "127.0.0.1", port: 1, reach: .home, isEncrypted: true),
    ])
    static let films = PlexLibrary(id: "1", title: "Movies", kind: .movie, changedAt: 1)
    static let shows = PlexLibrary(id: "2", title: "TV Shows", kind: .show, changedAt: 1)
    static let libraries = [films, shows]

    private static let firsts = ["The Quiet", "A Paper", "The Last", "North", "Old", "The Glass", "Winter", "The Second", "Blue", "A Distant"]
    private static let seconds = ["Harbor", "Lantern", "Orchard", "Signal", "Bridge", "Meadow", "Station", "Garden", "Island", "Letter"]

    static func id(_ number: Int) -> PlexItemID { PlexItemID(String(number))! }

    /// The same number is always the same film.
    static func film(_ number: Int) -> PlexTitle {
        let name = "\(firsts[number % 10]) \(seconds[number / 10 % 10])" + (number >= 100 ? " \(number / 100 + 1)" : "")
        let duration = Float(80 + number * 7 % 70) * 60
        let watched: PlexWatched = number % 3 == 0 ? .yes : number % 7 == 0 ? .partly(left: 0) : .no
        return PlexTitle(id: id(1_000 + number), kind: .movie, title: name, sortTitle: name.replacingOccurrences(of: "The ", with: "").replacingOccurrences(of: "A ", with: ""),
                         year: Int16(1950 + number * 13 % 75), addedAt: UInt32(1_760_000_000 + number * 3_600), updatedAt: UInt32(1_760_000_000 + number * 3_600),
                         duration: duration, place: number % 7 == 0 && number % 3 != 0 ? duration / 3 : 0, watched: watched,
                         picture: "/library/metadata/\(1_000 + number)/thumb/1", ground: UInt32(number &* 2_654_435 & 0xFFFFFF),
                         quality: number % 11 == 0 ? [PlexQualities(.uhd), PlexQualities(.hd1080)] : PlexQualities(PlexQuality.allCases[number % 4]))
    }

    static func show(_ number: Int) -> PlexTitle {
        PlexTitle(id: id(900_000 + number), kind: .show, title: "\(seconds[number % 10]) Street", sortTitle: "\(seconds[number % 10]) Street", year: Int16(2010 + number % 15),
                  addedAt: UInt32(1_760_000_000 + number * 7_200), watched: .partly(left: 9), picture: "/library/metadata/\(900_000 + number)/thumb/1",
                  quality: number % 2 == 0 ? [PlexQualities(.hd1080), PlexQualities(.hd720)] : PlexQualities(.uhd))
    }

    static func titles(in library: PlexLibrary, films count: Int) -> [PlexTitle] { library.kind == .show ? (0..<12).map(show) : (0..<count).map(film) }

    @MainActor static func desk(films count: Int = 200) -> PlexDesk {
        PlexDesk(server: server, queries: PlexSampleQueries(films: count), pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(titles(in: $0, films: count)) }
    }
}

actor PlexSampleStore: PlexTitleStoring {
    private var titles: [PlexTitle]
    private var listeners: [AsyncStream<Void>.Continuation] = []

    init(_ titles: [PlexTitle]) { self.titles = titles }

    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement {
        let left = titles.filter { title in
            switch show {
            case .everything: true
            case .unwatched: title.watched == .no
            case .inProgress: if case .partly = title.watched { true } else { false }
            }
        }
        let sorted = left.sorted {
            switch sort {
            case .title: ($0.sortTitle, $0.id.raw) < ($1.sortTitle, $1.id.raw)
            case .added: ($1.addedAt, $0.id.raw) < ($0.addedAt, $1.id.raw)
            case .year: ($1.year, $0.sortTitle) < ($0.year, $1.sortTitle)
            case .duration: ($0.duration, $0.id.raw) < ($1.duration, $1.id.raw)
            case .quality: ($1.quality.rank, $0.sortTitle, $0.id.raw) < ($0.quality.rank, $1.sortTitle, $1.id.raw)
            }
        }
        return PlexArrangement(titles: sorted, keys: sorted.map { PlexArrangement.folded($0.title) })
    }

    func changes() async -> AsyncStream<Void> { AsyncStream { listeners.append($0) } }
    func loadAgain() async throws(PlexError) { for listener in listeners { listener.yield() } }

    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {
        for index in titles.indices where items.contains(titles[index].id) { titles[index].watched = watched; titles[index].place = place }
        for listener in listeners { listener.yield() }
    }
}

struct PlexSampleQueries: PlexQuerying {
    let films: Int
    /// Every question fails with this (a server that sleeps, a sign-in that ended).
    var failure: PlexError?

    private func check() throws(PlexError) { if let failure { throw failure } }

    func libraries() async throws(PlexError) -> [PlexLibrary] { try check(); return PlexSample.libraries }

    func started(limit: Int) async throws(PlexError) -> [PlexDetails] {
        try check()
        return (0..<films).map(PlexSample.film).filter { $0.place > 0 }.prefix(limit).map(Self.details)
    }

    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] {
        try check()
        return Array(PlexSample.titles(in: library, films: films).sorted { $0.addedAt > $1.addedAt }.prefix(limit))
    }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        try check()
        guard let number = Int(item.raw), (1_000..<1_000 + films).contains(number) else { throw .gone }
        return Self.details(of: PlexSample.film(number - 1_000))
    }

    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] {
        try check()
        return (0..<24).map { number in
            let episode = PlexTitle(id: PlexSample.id(2_000_000 + number), kind: .episode, title: "Part \(number + 1)", sortTitle: "Part \(number + 1)", duration: 3_000,
                                    place: number == 7 ? 900 : 0, watched: number < 7 ? .yes : number == 7 ? .partly(left: 0) : .no)
            return PlexDetails(title: episode, summary: "What happens in part \(number + 1).", episode: PlexEpisodePlace(show: show, showTitle: "Harbor Street", season: number / 8 + 1, number: number % 8 + 1))
        }
    }

    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] {
        try check()
        let key = PlexArrangement.folded(text)
        return (library.map { [$0] } ?? PlexSample.libraries).flatMap { PlexSample.titles(in: $0, films: films) }.filter { PlexArrangement.folded($0.title).contains(key) }
    }

    static func details(of film: PlexTitle) -> PlexDetails {
        PlexDetails(title: film, summary: "Somebody comes back to a small town and finds a letter that was never opened.", contentRating: "PG-13", genres: ["Drama"],
                    directors: ["A. Name"], cast: ["B. Name", "C. Name"], wide: "/library/metadata/\(film.id.raw)/art/1",
                    versions: [PlexVersion(id: 1, index: 0, container: "mkv", width: 3840, height: 2160, bitrate: 62_000, videoCodec: "hevc", profile: "main 10", bitDepth: 10, range: .hdr10,
                                           audioCodec: "truehd", audioChannels: 8, parts: [.init(id: 1, key: "/library/parts/\(film.id.raw)/1/file.mkv", size: 40_000_000_000, duration: Double(film.duration))])],
                    markers: [PlexMarker(kind: .credits, start: Double(film.duration) - 300, end: Double(film.duration))])
    }
}

/// Draws a plain picture for every path: its ground says which one it is.
final class PlexSamplePictures: PlexPictureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [PlexPictureKey: CGImage] = [:]

    func ready(_ key: PlexPictureKey) -> CGImage? { lock.withLock { made[key] } }

    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        if let known = ready(key) { return known }
        guard let image = Self.picture(key.path, size: key.size.pixels) else { return nil }
        lock.withLock { made[key] = image }
        return image
    }

    func leave(_ key: PlexPictureKey) {}

    static func picture(_ name: String, size: (width: Int, height: Int)) -> CGImage? {
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        let hash = name.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) }
        func part(_ shift: UInt32) -> CGFloat { 0.15 + 0.6 * CGFloat(hash >> shift & 0xFF) / 255 }
        context.setFillColor(red: part(0), green: part(8), blue: part(16), alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        context.setFillColor(red: part(16), green: part(0), blue: part(8), alpha: 1)
        context.fillEllipse(in: CGRect(x: size.width / 6, y: size.height / 3, width: size.width * 2 / 3, height: size.width * 2 / 3))
        return context.makeImage()
    }
}

/// Keeps what it was told.
final class PlexSampleReports: PlexReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []
    var told: [String] { lock.withLock { kept } }
    private func keep(_ line: String) { lock.withLock { kept.append(line) } }

    func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) { keep("\(event) \(item.item.raw)") }
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) { keep("\(watched ? "watched" : "unwatched") \(items.map(\.raw).joined(separator: ","))") }
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) { keep("out \(item.raw)") }
    func sendWaiting() async {}
    func waiting() async -> Int { 0 }
}

/// A provider for tests. What an item opens is known only after `prepare`, as with a real server; every question and event is written down in its order.
final class PlexSampleProvider: SourceItemProvider, @unchecked Sendable {
    /// What the server knows about one item.
    struct Item {
        var media: OpenableMedia
        var name: String?
        var place: Double?
        var seriesKey: String?
        var tracks: SourceTracks?
        var chapters: [ChapterInfo] = []
        var rows: [(String, String)] = [(PlexFeature.shortName, "Original file · not converted"), ("Reached", "At home · encrypted")]
    }

    private let lock = NSLock()
    private var items: [URL: Item] = [:]
    private var prepared: [URL: Item] = [:]
    private var log: [String] = []
    private var seen: [PlaybackEvent] = []
    private var errors: [Error] = []
    private var refusal: Error?
    private var reply: @Sendable (Error) -> SourceAnswer = { _ in .ordinary }
    private var shownCard: SourceCard?
    private var picture: CGImage?
    private var wait = 0.0
    private var onPrepare: (@Sendable (URL, Bool) -> Void)?

    /// Names of what was called, in order: "prepare", "prepare again", "resumePlace", "curtain" (repeats of `openable`, `name` and `statisticsRows` are left out).
    var calls: [String] { lock.withLock { log } }
    var events: [PlaybackEvent] { lock.withLock { seen } }
    var failures: [Error] { lock.withLock { errors } }

    func offer(_ url: URL, _ item: Item) { lock.withLock { items[url] = item } }
    func change(_ url: URL, _ body: (inout Item) -> Void) { lock.withLock { if var item = items[url] { body(&item); items[url] = item } } }
    /// What `prepare` throws from now on; nil: it works again.
    func refuse(with error: Error?) { lock.withLock { refusal = error } }
    func answer(_ reply: @escaping @Sendable (Error) -> SourceAnswer) { lock.withLock { self.reply = reply } }
    func show(card: SourceCard?) { lock.withLock { shownCard = card } }
    func show(curtain: CGImage?) { lock.withLock { picture = curtain } }
    func takesTime(_ seconds: Double) { lock.withLock { wait = seconds } }
    /// Called in the middle of `prepare`, before what it found counts.
    func whilePreparing(_ body: (@Sendable (URL, Bool) -> Void)?) { lock.withLock { onPrepare = body } }

    private func write(_ line: String) { lock.withLock { log.append(line) } }
    private func known(_ url: URL) -> Item? { lock.withLock { prepared[url] } }

    func openable(_ item: URL) -> OpenableMedia? { known(item)?.media }
    func resumePlace(_ item: URL) -> Double? { write("resumePlace"); return known(item)?.place }
    /// (The title is known from the page, before anything is prepared.)
    func name(_ item: URL) -> String? { lock.withLock { items[item]?.name } }
    func seriesKey(_ item: URL) -> String? { lock.withLock { items[item]?.seriesKey } }
    func serverTracks(_ item: URL) -> SourceTracks? { known(item)?.tracks }
    func curtain(_ item: URL) -> CGImage? { lock.withLock { picture } }
    func chapters(_ item: URL, fromFile: [ChapterInfo], duration: Double) -> [ChapterInfo] { fromFile + (known(item)?.chapters ?? []) }
    func statisticsRows(_ item: URL) -> [(String, String)] { known(item)?.rows ?? [] }

    func prepare(_ item: URL, again: Bool, interrupt: IOInterruptToken) async throws {
        write(again ? "prepare again" : "prepare")
        let (seconds, body, refusal) = lock.withLock { (wait, onPrepare, self.refusal) }
        if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
        body?(item, again)
        if interrupt.isCancelled { throw PlexError.canceled }
        if let refusal { throw refusal }
        try lock.withLock {
            guard let found = items[item] else { throw PlexError.gone }
            prepared[item] = found
        }
    }

    func artwork(_ item: URL) async -> CGImage? { lock.withLock { picture } }

    @MainActor func note(_ event: PlaybackEvent, of item: URL, in model: PlayerModel) { lock.withLock { seen.append(event) } }
    @MainActor func answer(to error: Error, of item: URL, in model: PlayerModel) -> SourceAnswer {
        lock.withLock { errors.append(error) }
        return lock.withLock { reply }(error)
    }
    @MainActor func card(_ item: URL) -> SourceCard? { lock.withLock { shownCard } }
    func flush(within seconds: Double) { write("flush") }
}
#endif
