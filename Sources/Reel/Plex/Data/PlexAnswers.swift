import Foundation

// What a server's answers hold, as far as Reel reads them (api.md 3 and 4), and what is made of it. A field that is written in another way is read where
// that is possible (PlexLoose) and taken as not there where not; a title without a key or a name is left out; every number and every text is cut to a sensible
// size here, once.

/// `{"MediaContainer": {...}}`
struct PlexAnswer: Decodable, Sendable {
    struct Container: Decodable, Sendable {
        var totalSize: Int?
        var items = PlexList<PlexItemAnswer>()
        var directories = PlexList<PlexDirectoryAnswer>()
        var hubs = PlexList<PlexHubAnswer>()

        private enum Key: String, CodingKey { case totalSize, Metadata, Directory, Hub }

        init() {}

        init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: Key.self)
            totalSize = box.whole(.totalSize)
            // One of the three that cannot be read is no reason to lose another. With nothing else in the answer it is.
            var bad: (any Error)?
            func list<Item: Decodable>(_ key: Key) -> PlexList<Item> {
                do { return try box.decodeIfPresent(PlexList<Item>.self, forKey: key) ?? PlexList() } catch { bad = error; return PlexList() }
            }
            items = list(.Metadata)
            directories = list(.Directory)
            hubs = list(.Hub)
            if let bad, items.items.isEmpty, directories.items.isEmpty, hubs.items.isEmpty { throw bad }
        }
    }

    let MediaContainer: Container
}

extension KeyedDecodingContainer {
    func number(_ key: Key, at most: Double = 4e12) -> Double {
        guard let value = amount(key), value.isFinite, value > 0 else { return 0 }
        return min(value, most)
    }

    func text(_ key: Key, _ limit: Int = PlexClean.longestTitle) -> String? { words(key).map { PlexClean.text($0, limit) } }

    func list<Value: Decodable>(_ type: Value.Type, _ key: Key) -> [Value] { ((try? decodeIfPresent(PlexList<Value>.self, forKey: key)) ?? nil)?.items ?? [] }
}

/// Words and keys from a server, made safe to show and to ask with.
enum PlexClean {
    static let longestTitle = 300
    static let longestSummary = 8_000

    /// One line of plain text: no control characters, nothing that turns the direction of the writing round.
    static func text(_ text: String, _ limit: Int = longestTitle) -> String {
        // (Most are plain and short: they stay the string they were.)
        if text.utf8.count <= limit, text.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(limit * 2) {
            switch scalar.value {
            case 0x202A...0x202E, 0x2066...0x2069: continue
            case 0..<0x20, 0x7F...0x9F, 0x2028, 0x2029: out.append(" ")
            default: out.append(scalar)
            }
        }
        return String(String(out).prefix(limit))
    }

    /// A key that can stand in a path without leading anywhere else.
    static func id(_ text: String?) -> PlexItemID? {
        guard let text, !text.hasPrefix("."), !text.utf8.contains(where: { "/\\?#%,:&= ".utf8.contains($0) }) else { return nil }
        return PlexItemID(text)
    }

    /// A path on the server, never an address of anything else.
    static func path(_ text: String?) -> String? {
        guard let text, text.hasPrefix("/"), !text.hasPrefix("//"), text.utf8.count <= 512, !text.contains("\\"), !text.contains("://"), !text.contains(".."),
              !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return text
    }
}

struct PlexDirectoryAnswer: Decodable, Sendable {
    var key = ""
    var title = ""
    var kind: PlexKind?
    var changedAt = 0

    private enum Key: String, CodingKey { case key, title, type, contentChangedAt }

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        guard let id = PlexClean.id(box.words(.key)) else { throw PlexError.notUnderstood(what: "library") }
        key = id.raw
        title = box.text(.title) ?? "Library"
        kind = box.words(.type).flatMap(PlexKind.init)
        changedAt = Int(box.number(.contentChangedAt))
    }
}

struct PlexHubAnswer: Decodable, Sendable {
    var items: [PlexItemAnswer] = []
    var type = ""

    private enum Key: String, CodingKey { case type, Metadata }

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        type = box.words(.type) ?? ""
        items = box.list(PlexItemAnswer.self, .Metadata)
    }
}

struct PlexTag: Decodable, Sendable {
    let tag: String
    private enum Key: String, CodingKey { case tag }
    init(from decoder: any Decoder) throws { guard let words = try decoder.container(keyedBy: Key.self).text(.tag) else { throw PlexError.notUnderstood(what: "tag") }; tag = words }
}

/// One `Metadata` entry, in a list or on its own.
struct PlexItemAnswer: Decodable, Sendable {
    var title: PlexTitle
    var lastViewedAt = 0.0
    var summary = ""
    var contentRating: String?
    var genres: [String] = []
    var directors: [String] = []
    var cast: [String] = []
    var wide: String?
    var episode: PlexEpisodePlace?
    var media: [PlexMediaAnswer] = []
    var chapters: [PlexChapter] = []
    var markers: [PlexMarker] = []

    private enum Key: String, CodingKey {
        case ratingKey, type, title, titleSort, year, addedAt, updatedAt, duration, viewOffset, viewCount, lastViewedAt, leafCount, viewedLeafCount, thumb, art, grandparentArt
        case summary, contentRating, Genre, Director, Role, Media, Chapter, Marker, grandparentRatingKey, grandparentTitle, parentIndex, index
    }

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        guard let id = PlexClean.id(box.words(.ratingKey)), let name = box.text(.title) else { throw PlexError.notUnderstood(what: "title") }
        let sortName = box.text(.titleSort)
        let type = box.words(.type) ?? "movie"
        guard let kind = PlexKind(rawValue: type) else { throw PlexError.notUnderstood(what: "kind") }
        var made = PlexTitle(id: id, kind: kind, title: name, sortTitle: sortName.map { $0 == name || $0.isEmpty ? name : $0 } ?? name)
        made.year = Int16(box.number(.year, at: 9_999))
        made.addedAt = UInt32(box.number(.addedAt, at: Double(UInt32.max)))
        made.updatedAt = UInt32(box.number(.updatedAt, at: Double(UInt32.max)))
        made.duration = Float(box.number(.duration, at: 1e9) / 1000)
        made.place = Float(box.number(.viewOffset, at: 1e9) / 1000)
        if kind == .show || kind == .season {
            let all = Int(box.number(.leafCount, at: 1e6)), seen = Int(box.number(.viewedLeafCount, at: 1e6))
            made.watched = all > 0 && seen >= all ? .yes : seen > 0 && all > 0 ? .partly(left: all - seen) : .no
        } else {
            made.watched = made.place > 0 ? .partly(left: 0) : box.number(.viewCount) > 0 ? .yes : .no
        }
        made.picture = PlexClean.path(box.words(.thumb))
        title = made
        lastViewedAt = box.number(.lastViewedAt)

        summary = box.text(.summary, PlexClean.longestSummary) ?? ""
        contentRating = box.text(.contentRating, 40)
        genres = box.list(PlexTag.self, .Genre).prefix(20).map(\.tag)
        directors = box.list(PlexTag.self, .Director).prefix(20).map(\.tag)
        cast = box.list(PlexTag.self, .Role).prefix(100).map(\.tag)
        wide = PlexClean.path(box.words(.art)) ?? PlexClean.path(box.words(.grandparentArt))
        if kind == .episode, let show = PlexClean.id(box.words(.grandparentRatingKey)) {
            episode = PlexEpisodePlace(show: show, showTitle: box.text(.grandparentTitle) ?? "", season: Int(box.number(.parentIndex, at: 1e5)), number: Int(box.number(.index, at: 1e6)))
        }
        media = box.list(PlexMediaAnswer.self, .Media)
        title.quality = media.reduce(into: []) { found, one in if let quality = one.quality { found.insert(PlexQualities(quality)) } }
        chapters = box.list(PlexSpanAnswer.self, .Chapter).prefix(500).compactMap { $0.end > $0.start ? PlexChapter(start: $0.start, end: $0.end, title: $0.tag) : nil }
        markers = box.list(PlexSpanAnswer.self, .Marker).prefix(100).compactMap { span in
            // (The documentation writes "credit" in its list and "credits" in its example.)
            let kind: PlexMarker.Kind? = switch span.type { case "intro": .intro; case "credit", "credits": .credits; case "commercial": .commercial; default: nil }
            return kind.flatMap { span.end > span.start ? PlexMarker(kind: $0, start: span.start, end: span.end) : nil }
        }
    }

    var details: PlexDetails {
        var made = PlexDetails(title: title)
        made.summary = summary
        made.contentRating = contentRating
        made.genres = genres
        made.directors = directors
        made.cast = cast
        made.wide = wide
        made.episode = episode
        made.versions = media.enumerated().map { $0.element.version(at: $0.offset) }
        made.chapters = chapters
        made.markers = markers
        return made
    }
}

/// A chapter or a marker. not documented: the field names are those of open source (python-plexapi, api.md 4.6).
struct PlexSpanAnswer: Decodable, Sendable {
    var start = 0.0, end = 0.0, tag: String?, type = ""
    private enum Key: String, CodingKey { case startTimeOffset, endTimeOffset, tag, type }
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        start = box.number(.startTimeOffset, at: 1e9) / 1000
        end = box.number(.endTimeOffset, at: 1e9) / 1000
        tag = box.text(.tag)
        type = box.words(.type) ?? ""
    }
}

struct PlexStreamAnswer: Decodable, Sendable {
    var stream: PlexVersion.Stream
    var bitDepth = 8, chroma = "4:2:0", trc = "", dolby = false

    private enum Key: String, CodingKey { case id, streamType, codec, languageCode, displayTitle, selected, forced, key, bitDepth, chromaSubsampling, colorTrc, DOVIPresent }

    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        let kind: PlexVersion.Stream.Kind
        switch box.whole(.streamType) {
        case 1: kind = .video
        case 2: kind = .audio
        case 3: kind = .subtitle
        default: throw PlexError.notUnderstood(what: "stream")
        }
        stream = PlexVersion.Stream(id: Int(box.number(.id)), kind: kind, codec: box.text(.codec, 40) ?? "")
        stream.language = box.text(.languageCode, 40)
        stream.title = box.text(.displayTitle)
        stream.isSelected = box.yes(.selected) ?? false
        stream.isForced = box.yes(.forced) ?? false   // not documented: python-plexapi
        stream.key = PlexClean.path(box.words(.key))
        let depth = Int(box.number(.bitDepth, at: 64))
        if depth > 0 { bitDepth = depth }
        chroma = box.text(.chromaSubsampling, 10) ?? chroma
        trc = box.words(.colorTrc) ?? ""
        dolby = box.yes(.DOVIPresent) ?? false   // not documented: python-plexapi
    }
}

struct PlexPartAnswer: Decodable, Sendable {
    var id = 0, key = "", size: Int64 = 0, duration = 0.0, streams: [PlexStreamAnswer] = []
    private enum Key: String, CodingKey { case id, key, size, duration, Stream }
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        guard let key = PlexClean.path(box.words(.key)) else { throw PlexError.notUnderstood(what: "part") }
        self.key = key
        id = Int(box.number(.id))
        size = Int64(box.number(.size, at: 1e15))
        duration = box.number(.duration, at: 1e9) / 1000
        streams = Array(box.list(PlexStreamAnswer.self, .Stream).prefix(200))
    }
}

struct PlexMediaAnswer: Decodable, Sendable {
    var id = 0, container = "", width = 0, height = 0, bitrate = 0, videoCodec = "", profile = "", audioCodec = "", audioChannels = 0, parts: [PlexPartAnswer] = []
    var quality: PlexQuality?
    private enum Key: String, CodingKey { case id, container, width, height, videoResolution, bitrate, videoCodec, videoProfile, audioCodec, audioChannels, Part }
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        id = Int(box.number(.id))
        container = box.text(.container, 40) ?? ""
        width = Int(box.number(.width, at: 1e5))
        height = Int(box.number(.height, at: 1e5))
        quality = PlexQuality(width: width, height: height) ?? box.words(.videoResolution).flatMap { PlexQuality(word: $0) }
        bitrate = Int(box.number(.bitrate, at: 1e9))
        videoCodec = box.text(.videoCodec, 40) ?? ""
        profile = box.text(.videoProfile, 40) ?? ""
        audioCodec = box.text(.audioCodec, 40) ?? ""
        audioChannels = Int(box.number(.audioChannels, at: 128))
        parts = Array(box.list(PlexPartAnswer.self, .Part).prefix(50))
    }

    func version(at index: Int) -> PlexVersion {
        var made = PlexVersion(id: id, index: index)
        (made.container, made.width, made.height, made.bitrate) = (container, width, height, bitrate)
        (made.videoCodec, made.profile, made.audioCodec, made.audioChannels) = (videoCodec, profile, audioCodec, audioChannels)
        made.parts = parts.map { .init(id: $0.id, key: $0.key, size: $0.size, duration: $0.duration) }
        made.streams = parts.first?.streams.map(\.stream) ?? []
        if let video = parts.first?.streams.first(where: { $0.stream.kind == .video }) {
            made.bitDepth = video.bitDepth
            made.chroma = video.chroma
            made.range = video.dolby ? .dolbyVision : video.trc == "smpte2084" ? .hdr10 : video.trc == "arib-std-b67" ? .hlg : .sdr
        }
        return made
    }
}
