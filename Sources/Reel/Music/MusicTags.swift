import Foundation

/// The tags of a music file as the Now Playing view and the album ordering use them, read from `MediaInfo.tags`
/// (FFmpeg gives every container's names in one vocabulary: ID3, Vorbis comments, MP4 atoms, APE tags).
struct MusicTags: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var year: String?
    var genre: String?
    var composer: String?
    var track: Int?
    var trackTotal: Int?
    var disc: Int?
    var discTotal: Int?
    /// Lyrics stored in the file (plain or with [mm:ss.xx] stamps).
    var lyrics: String?
    /// An embedded CUE sheet (a FLAC "cuesheet" tag written by some rippers).
    var cueSheet: String?
    var replayGain = ReplayGainInfo()

    var isEmpty: Bool { title == nil && artist == nil && album == nil }

    init(_ tags: [String: String]) {
        func first(_ keys: String...) -> String? {
            for key in keys { if let v = tags[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v } }
            return nil
        }
        title = first("title")
        artist = first("artist", "author", "performer")
        album = first("album")
        albumArtist = first("album_artist", "albumartist", "album artist")
        year = Self.year(from: first("date", "year", "originaldate", "originalyear", "tdrc"))
        genre = first("genre")
        composer = first("composer")
        (track, trackTotal) = Self.pair(first("track", "tracknumber", "trck"), total: first("tracktotal", "totaltracks"))
        (disc, discTotal) = Self.pair(first("disc", "discnumber", "tpos"), total: first("disctotal", "totaldiscs"))
        lyrics = first("lyrics", "unsyncedlyrics", "uslt", "lyrics-eng", "unsynced lyrics")
            ?? tags.first(where: { $0.key.hasPrefix("lyrics") })?.value
        cueSheet = first("cuesheet")
        replayGain = ReplayGainInfo(trackGain: Self.decibels(first("replaygain_track_gain")), trackPeak: Self.number(first("replaygain_track_peak")),
                                    albumGain: Self.decibels(first("replaygain_album_gain")), albumPeak: Self.number(first("replaygain_album_peak")))
    }

    /// "3/12" → (3, 12); "3" with a separate total → (3, total); anything else → nils.
    static func pair(_ text: String?, total: String?) -> (Int?, Int?) {
        guard let text else { return (nil, total.flatMap { Int($0) }) }
        let parts = text.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let number = parts.first.flatMap { Int($0) }
        let count = parts.count > 1 ? Int(parts[1]) : total.flatMap { Int($0) }
        return (number, count)
    }

    /// "2024", "2024-05-01" or "2024-05-01T10:00:00" → "2024".
    static func year(from text: String?) -> String? {
        guard let text, text.count >= 4 else { return nil }
        let prefix = String(text.prefix(4))
        return prefix.allSatisfy(\.isNumber) ? prefix : nil
    }

    /// "-6.48 dB" / "+3.2" / "-6,48 dB" → -6.48.
    static func decibels(_ text: String?) -> Double? {
        guard let text else { return nil }
        let cleaned = text.lowercased().replacingOccurrences(of: "db", with: "").replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        return Double(cleaned).flatMap { $0.isFinite ? $0 : nil }
    }

    static func number(_ text: String?) -> Double? {
        guard let text else { return nil }
        return Double(text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// "Track 3 of 9 · Disc 1 of 2 · 2024" for the Now Playing view; nil when there is nothing to say.
    var detailLine: String? {
        var parts: [String] = []
        if let track { parts.append(trackTotal.map { "Track \(track) of \($0)" } ?? "Track \(track)") }
        if let disc, (discTotal ?? 1) > 1 || disc > 1 { parts.append(discTotal.map { "Disc \(disc) of \($0)" } ?? "Disc \(disc)") }
        if let year { parts.append(year) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// ReplayGain tags of one file. The normalization feature (Audio ▸ Normalize Volume) reads them through `ReplayGainSource`;
/// nothing here depends on that feature.
struct ReplayGainInfo: Equatable {
    var trackGain: Double?
    var trackPeak: Double?
    var albumGain: Double?
    var albumPeak: Double?

    var isEmpty: Bool { trackGain == nil && albumGain == nil }

    /// The range a gain may take whatever a tag says (the ReplayGain reference level puts real files between about -20 and +10 dB).
    static let maxGainDB = 20.0
    static let minGainDB = -30.0

    enum Mode: String, CaseIterable {
        case track, album
        var title: String { self == .track ? "Each song's own loudness (track gain)" : "The whole album's loudness (album gain)" }
        static let explanation = "Track gain levels every song to the same loudness. Album gain keeps the differences between the songs of an album, so a quiet song stays quiet. A song without the chosen tag uses the other one."
    }

    /// The gain in decibels for `mode` (the other kind when the preferred one is missing), nil when the file has neither.
    func gainDB(for mode: Mode) -> Double? {
        switch mode {
        case .track: trackGain ?? albumGain
        case .album: albumGain ?? trackGain
        }
    }

    /// The linear factor to apply: the gain, lowered so that the file's peak does not pass full scale (when the tag has one).
    func linearGain(for mode: Mode, preventClipping: Bool = true) -> Double? {
        guard let db = gainDB(for: mode) else { return nil }
        var factor = pow(10, min(Self.maxGainDB, max(Self.minGainDB, db)) / 20)
        let peak = (mode == .album ? albumPeak ?? trackPeak : trackPeak ?? albumPeak)
        if preventClipping, let peak, peak * factor > 1 { factor = 1 / peak }
        return factor
    }
}

/// What a volume-normalization feature asks the player for: the gain tags of what is playing. No other coupling.
@MainActor
protocol ReplayGainSource: AnyObject {
    /// The ReplayGain tags of the file that is playing now (empty when it has none).
    var replayGain: ReplayGainInfo { get }
}
