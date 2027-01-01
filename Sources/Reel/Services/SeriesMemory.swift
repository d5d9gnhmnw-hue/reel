import CryptoKit
import Foundation

/// Series memory: the choices made on one episode, carried to the next file opened from the same folder.
///
/// Per-video memory (TrackMemory.swift) remembers a file's own picks by track id, language and title. This remembers what the viewer
/// wanted in general, in terms that survive another file: the audio track by language, channel layout and title kind (never by index),
/// subtitles as off / language / forced / SDH, the two delays, the framing and, only if Settings says so, the playback speed. A new
/// file matches them to its own best equivalent track; with no equivalent the language preferences decide and nothing is said.
struct SeriesAudioChoice: Codable, Equatable {
    /// Normalized primary language ("en"), nil when the track had none.
    var language: String?
    /// Channel count, 0 when unknown.
    var channels: Int
    var title: String?
    /// A commentary or audio-description track: such a track is only ever chosen again when the previous choice was one.
    var isCommentary: Bool
}

struct SeriesSubtitleChoice: Codable, Equatable {
    enum Kind: String, Codable { case off, track, external, generated, translated }
    var kind: Kind
    /// For a translated choice: the language of the ORIGINAL track (the forced and SDH flags are the original's too).
    var language: String?
    var isForced: Bool
    var isHearingImpaired: Bool
    /// Only for `.translated`: the language it was translated into, and what the original was ("track", "external" or "generated").
    var target: String? = nil
    var sourceKind: String? = nil
    /// The captions the Mac makes itself were chosen; they are carried only then, and only to a file without a real track.
    var isMachineMade: Bool? = nil
    /// The track's name, or what a subtitle file's name has after the film's ("pt-br"): it decides between two of the same language and kind
    /// ("Signs & Songs" and "Dialogue", the Spanish of Spain and of Latin America).
    var title: String? = nil

    static let off = SeriesSubtitleChoice(kind: .off, language: nil, isForced: false, isHearingImpaired: false)
}

/// Everything carried for one folder. A field is nil until the viewer has made that choice.
struct SeriesChoices: Codable, Equatable {
    var audio: SeriesAudioChoice?
    var subtitle: SeriesSubtitleChoice?
    /// The second subtitle track's language, kept the same way as the main one.
    var secondSubtitle: SeriesSubtitleChoice?
    var audioDelay: Double?
    var subtitleDelay: Double?
    var framing: Framing?
    var rate: Double?
    /// When the last choice was made (seconds since 1970), and the code of the last file's series name (SeriesFolderKey.seriesCode). An entry
    /// without a date, or from the future, is not used; one older than `maxAge` is not used either.
    var updated: Double?
    var series: String?

    var isEmpty: Bool { audio == nil && subtitle == nil && secondSubtitle == nil && audioDelay == nil && subtitleDelay == nil && framing == nil && rate == nil }

    /// A folder's choices expire after this long without a new one (a folder watched again months later starts from the language settings).
    static let maxAge: TimeInterval = 30 * 24 * 3600

    /// Whether the entry may be used at `now`.
    func isFresh(at now: Date) -> Bool {
        guard let updated, updated.isFinite else { return false }
        let age = now.timeIntervalSince1970 - updated
        return age >= -3600 && age <= Self.maxAge
    }

    /// Only what is about the viewer's language: the audio track and the subtitles. Timing, picture size and speed belong to one file or
    /// one series and are not handed to an unrelated file from the same folder.
    var languageLevelOnly: SeriesChoices {
        var copy = SeriesChoices()
        copy.audio = audio
        copy.subtitle = subtitle
        copy.secondSubtitle = secondSubtitle
        return copy
    }
}

enum SeriesMatching {
    /// The language of a track as a normalized code: its tag ("eng", "en-US"), or, when the tag is missing, "und" or a language written
    /// out ("English"), the language named in the title.
    static func language(of track: TrackCandidate) -> String? {
        let tag = TrackMatching.normalizeLanguage(track.language)
        if let tag, tag.count <= 3 { return tag }
        return TrackMatching.languageFromTitle(track.language ?? "") ?? TrackMatching.languageFromTitle(track.title) ?? tag
    }

    // MARK: Describing a pick

    static func audioChoice(from track: TrackCandidate) -> SeriesAudioChoice {
        SeriesAudioChoice(language: language(of: track), channels: max(0, track.channels),
                          title: track.title.isEmpty ? nil : track.title, isCommentary: TrackMatching.isSecondary(track))
    }

    static func subtitleChoice(from track: TrackCandidate) -> SeriesSubtitleChoice {
        SeriesSubtitleChoice(kind: .track, language: language(of: track),
                             isForced: track.isForced, isHearingImpaired: track.isHearingImpaired || track.title.localizedCaseInsensitiveContains("SDH"),
                             isMachineMade: track.isMachineMade ? true : nil, title: track.title.isEmpty ? nil : track.title)
    }

    // MARK: Finding the equivalent

    /// Surround or stereo-and-below: 5.1 and 7.1 are both "surround" for a fallback when the exact layout is missing.
    private static func layoutClass(_ channels: Int) -> Int { channels <= 0 ? 0 : (channels <= 2 ? 1 : 2) }

    /// The track of `candidates` that is the best equivalent of `previous`: the same language, the same kind (a commentary is only matched to
    /// a commentary, a main track only to a main track), then the same channel layout, then the same title. Nil when no track has the language.
    static func audio(_ previous: SeriesAudioChoice, in candidates: [TrackCandidate]) -> TrackCandidate? {
        let wanted = TrackMatching.normalizeLanguage(previous.language)
        var pool = candidates.filter { TrackMatching.isSecondary($0) == previous.isCommentary }
        if let wanted {
            pool = pool.filter { language(of: $0) == wanted }
        } else {
            // A track without a language is only recognized by its exact title.
            guard let title = previous.title else { return nil }
            pool = pool.filter { $0.title.caseInsensitiveCompare(title) == .orderedSame }
        }
        guard !pool.isEmpty else { return nil }
        func score(_ c: TrackCandidate) -> Int {
            var points = 0
            if previous.channels > 0, c.channels > 0 {
                if c.channels == previous.channels { points += 4 } else if layoutClass(c.channels) == layoutClass(previous.channels) { points += 2 }
            }
            if let title = previous.title, c.title.caseInsensitiveCompare(title) == .orderedSame { points += 3 }
            return points
        }
        // The first of the best: stable in the file's own order.
        var best = pool[0], bestScore = score(pool[0])
        for c in pool.dropFirst() where score(c) > bestScore { best = c; bestScore = score(c) }
        return best
    }

    enum SubtitleOutcome: Equatable {
        /// Subtitles off.
        case off
        case select(TrackCandidate)
        /// Nothing to carry: no equivalent track, or the previous pick was a subtitle file (each episode has its own).
        case none
    }

    /// Off stays off. A language is matched with the same kind of subtitle: forced (foreign parts only) with forced, full with full, and
    /// among those the same SDH-ness first. A full subtitle is never swapped for a forced one, or the other way round.
    static func subtitle(_ previous: SeriesSubtitleChoice, in candidates: [TrackCandidate]) -> SubtitleOutcome {
        switch previous.kind {
        case .off: return .off
        case .external, .generated, .translated: return .none
        case .track:
            guard let wanted = TrackMatching.normalizeLanguage(previous.language) else { return .none }
            var sameKind = candidates.filter { language(of: $0) == wanted && $0.isForced == previous.isForced }
            let real = sameKind.filter { !$0.isMachineMade }
            if !real.isEmpty || previous.isMachineMade != true { sameKind = real }
            guard !sameKind.isEmpty else { return .none }
            func sdh(_ c: TrackCandidate) -> Bool { c.isHearingImpaired || c.title.localizedCaseInsensitiveContains("SDH") }
            let sameHearing = sameKind.filter { sdh($0) == previous.isHearingImpaired }
            if let title = previous.title, let same = sameHearing.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) { return .select(same) }
            return .select(sameHearing.first ?? sameKind[0])
        }
    }

    // MARK: Words for the message

    static func languageName(_ code: String?) -> String? {
        guard let code else { return nil }
        return Locale(identifier: "en_US").localizedString(forLanguageCode: code)
    }

    static func channelText(_ channels: Int) -> String? {
        switch channels {
        case ..<1: nil
        case 1: "mono"
        case 2: "stereo"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(channels) channels"
        }
    }

    /// "English 5.1", "English stereo", "English" (channels unknown), "the commentary".
    static func audioText(_ track: TrackCandidate) -> String {
        if TrackMatching.isSecondary(track) { return "the " + (languageName(language(of: track)).map { "\($0) " } ?? "") + "commentary" }
        let language = languageName(language(of: track)) ?? "the same audio"
        return [language, channelText(track.channels)].compactMap { $0 }.joined(separator: " ")
    }

    /// "English subtitles", "English forced subtitles", "English SDH subtitles".
    static func subtitleText(_ track: TrackCandidate) -> String {
        let language = languageName(language(of: track)) ?? "the same"
        var parts = [language]
        if track.isForced { parts.append("forced") }
        if track.isHearingImpaired || track.title.localizedCaseInsensitiveContains("SDH") { parts.append("SDH") }
        parts.append("subtitles")
        return parts.joined(separator: " ")
    }

    /// What was carried to this file, in the order it is told. Nil when nothing was.
    struct Carried: Equatable {
        var audio: String?
        var subtitle: String?
        /// Delays, framing or speed were carried too.
        var settings = false

        var isEmpty: Bool { audio == nil && subtitle == nil && !settings }

        /// "Using English 5.1 and English subtitles from the last episode".
        var message: String? {
            var parts = [audio, subtitle].compactMap { $0 }
            if settings { parts.append("your timing and picture settings") }
            guard !parts.isEmpty else { return nil }
            let list = parts.count <= 2 ? parts.joined(separator: " and ") : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
            return "Using \(list) from the last episode"
        }
    }
}

// MARK: - The folder key

enum SeriesFolderKey {
    /// A code for the series name of a file: the leading words of its name, up to the first episode or part number (S01E02, 1x02, "Episode 3",
    /// "Part 2", "- 04 -"), lowercased with punctuation removed, hashed. Nil for a name without such a number: a film and its extras have none,
    /// so nothing marks them as parts of one sequence. Years (four digits) and sizes such as 1080p or x264 are not episode numbers.
    static func seriesCode(for url: URL) -> String? {
        let name = url.deletingPathExtension().lastPathComponent
        guard let cut = episodeNumberStart(in: name) else { return nil }
        let words = name[..<cut].lowercased().filter { $0.isLetter || $0.isNumber }
        // "Episode 3" and "Part 2": the word in front of the number is the marker, not part of the name.
        var prefix = String(words)
        for marker in ["episode", "part", "chapter"] where prefix.hasSuffix(marker) && prefix.count > marker.count + 1 { prefix.removeLast(marker.count); break }
        return SHA256.hash(data: Data(("reel-series-name|" + prefix).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Where the episode number starts in a file name. Numbering that names an episode on its own (S01E02, 1x02, E05, Ep 5) comes first, wherever it is;
    /// failing that the first bare number, with a version tag allowed after it ("05v2"). A bare number at the very start of the name ("24 S01E05",
    /// "9-1-1 S01E02") is part of the show's name and only counts when nothing else does ("01 - Pilot"). Four-digit numbers count as episodes
    /// ("One Piece - 1002") unless they look like a year (1900 to 2099) or a picture size (1080, 1440, 2160, 4320).
    private static func episodeNumberStart(in name: String) -> String.Index? {
        let strong = [#"[Ss]\d{1,3}[ ._-]?[Ee]\d{1,4}"#, #"(?<![0-9A-Za-z])\d{1,2}[xX]\d{1,3}(?![0-9A-Za-z])"#,
                      #"(?<![0-9A-Za-z])[Ee][Pp]?[ ._]{0,2}\d{1,4}(?:[vV]\d)?(?![0-9A-Za-z])"#]
        var best: String.Index?
        for pattern in strong {
            if let range = name.range(of: pattern, options: .regularExpression), best == nil || range.lowerBound < best! { best = range.lowerBound }
        }
        if let best { return best }
        var fallback: String.Index?
        var from = name.startIndex
        while let range = name.range(of: #"(?<![0-9A-Za-z])\d{1,4}(?:[vV]\d)?(?![0-9A-Za-z])"#, options: .regularExpression, range: from..<name.endIndex) {
            from = range.upperBound
            let digits = name[range].prefix { $0.isNumber }
            if digits.count == 4, let value = Int(digits), (1900...2099).contains(value) || [1080, 1440, 2160, 4320].contains(value) { continue }
            if fallback == nil { fallback = range.lowerBound }
            if name[..<range.lowerBound].contains(where: { $0.isLetter || $0.isNumber }) { return range.lowerBound }
        }
        return fallback
    }

    /// A hash of the folder's path: the store never holds a folder or file name. Files only (a stream has no folder); nil otherwise.
    /// A title of a source has the key its source gives the show, under the address of the source (so that signing out can forget it: `Preferences.forgetEntries`).
    static func key(for url: URL) -> String? {
        if let show = SourceItems.provider(for: url)?.seriesKey(url) { return "\(PlexItemAddress.scheme)://series/\(show)" }
        guard url.isFileURL else { return nil }
        let folder = url.deletingLastPathComponent().standardizedFileURL.path
        guard !folder.isEmpty else { return nil }
        return SHA256.hash(data: Data(("reel-series|" + folder).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
