import Foundation

/// One remembered pick for a file. Stores identifiers that survive reopening: the engine's track id (stream
/// index for the extended engine, media-selection option index for the native one) plus language and title,
/// so a changed file (re-muxed, tracks reordered) can still be matched.
struct TrackChoice: Codable, Equatable {
    enum Kind: String, Codable { case off, track, external }
    var kind: Kind
    var id: String?
    var language: String?
    var title: String?
    /// The stream of the file it is. Only for a choice handed from one engine to the next: their ids and titles differ, this does not.
    var place: Int?
}

/// What is remembered for one file.
struct RememberedTracks: Codable, Equatable {
    var audio: TrackChoice?
    var subtitle: TrackChoice?
    /// The second subtitle track (Subtitles ▸ Second Subtitle Track); nil when none was chosen, kind `.off` when the viewer turned it off.
    var secondSubtitle: TrackChoice?
    /// Seconds the subtitles are shifted later (negative: earlier) for this file; nil when none.
    var subtitleDelay: Double?
    /// Seconds the audio is shifted later (negative: earlier) for this file; nil when none.
    var audioDelay: Double?
    /// How surround sound is folded for this file (DownmixMode raw value); nil for Automatic.
    var downmix: String?
    /// The file's integrated loudness in LUFS as Normalize Volume last measured or read it; nil when never measured.
    var loudness: Double?
    /// How the picture was framed (View ▸ Fill, Zoom, Aspect Ratio); nil for the default Fit.
    var framing: Framing?
    /// The Video menu's picture adjustments, rotation, flips, crop and deinterlacing for this file; nil when none were set.
    var video: VideoLook?
    /// A correction made by Subtitles ▸ Sync Subtitles to Sound… for one subtitle of this file (its offset is also in `subtitleDelay`).
    var subtitleSync: RememberedSync?
    /// Fields ("audioDelay", "subtitleDelay", "framing", "video") the viewer set back to their default on this file: nil in the entry means
    /// "nothing chosen", and the series memory may fill that in; a name here says the default was the choice, and it wins.
    var resetFields: [String]?
    /// The program (service number) of a transport stream with several programs, and the picture the viewer chose among several video streams.
    var program: Int?
    var videoTrack: TrackChoice?
}

struct RememberedSync: Codable, Equatable {
    /// Which subtitle: a file's name, a track inside the video, or a translation (PlayerModel.activeSubtitleSyncKey).
    var subtitle: String
    var offset: Double
    var rate: Double
    /// A code for the lines of that subtitle when it was synced (nil in entries from before it was kept): a subtitle file edited or replaced
    /// under the same name does not get the correction.
    var fingerprint: String?
    /// True when `offset` is the correction's own shift and the file's remembered delay is only the viewer's. Entries from before that (nil) have
    /// the offset inside the remembered delay as well; the player moves it out the first time it reads one.
    var split: Bool?
}

/// A track as the matching code sees it, independent of engine and window.
struct TrackCandidate: Equatable {
    var id: String
    var title: String
    var language: String?
    var isForced = false
    /// Channel count of an audio track (0 when the engine does not say) and the "for the deaf and hard of hearing" flag of a subtitle track:
    /// what the series memory (SeriesMemory.swift) matches on, besides language and title.
    var channels = 0
    var isHearingImpaired = false
    /// Captions the Mac makes itself from the sound (TrackOption.isMachineMade).
    var isMachineMade = false
    /// The stream of the file it is, where the engine can tell.
    var place: Int?
}

enum TrackMatching {
    /// What to do with the engine's current selection.
    enum Decision: Equatable {
        case keep
        case select(String)
        case off
        case external(String)
    }

    // MARK: Languages

    /// Languages offered in Settings: primary subtag, plus the three-letter codes files use for it.
    static let languages: [(code: String, alpha3: [String])] = [
        ("en", ["eng"]), ("de", ["deu", "ger"]), ("fr", ["fra", "fre"]), ("es", ["spa"]), ("it", ["ita"]),
        ("pt", ["por"]), ("nl", ["nld", "dut"]), ("sv", ["swe"]), ("no", ["nor", "nob", "nno", "nb", "nn"]),
        ("da", ["dan"]), ("fi", ["fin"]), ("pl", ["pol"]), ("ru", ["rus"]), ("tr", ["tur"]), ("ar", ["ara"]),
        ("hi", ["hin"]), ("ja", ["jpn"]), ("ko", ["kor"]), ("zh", ["zho", "chi", "cmn", "yue"]),
    ]

    /// "eng", "en-US", "en_GB", "ger" → "en", "en", "en", "de". Unknown codes come back lowercased; "und" is nil.
    static func normalizeLanguage(_ raw: String?) -> String? { LanguageCodes.normalize(raw) }

    /// Last resort for tracks without a language tag: find the language behind a localized name ("English", "Deutsch").
    static func languageFromTitle(_ title: String) -> String? {
        let lowered = title.lowercased()
        guard !lowered.isEmpty else { return nil }
        let locales = [Locale.current, Locale(identifier: "en")]
        for language in languages {
            for locale in locales + [Locale(identifier: language.code)] {
                if let name = locale.localizedString(forLanguageCode: language.code)?.lowercased(), !name.isEmpty, lowered.hasPrefix(name) { return language.code }
            }
        }
        return nil
    }

    // MARK: Remembered choices

    /// Finds the track a remembered choice meant: the one at its place in the file, where that is known. Else the same id with the same title or language is the normal case;
    /// otherwise the same title and language anywhere in the list; otherwise a language that only one track has.
    static func match(_ choice: TrackChoice, in candidates: [TrackCandidate]) -> TrackCandidate? {
        guard choice.kind == .track else { return nil }
        let language = normalizeLanguage(choice.language)
        func sameLanguage(_ c: TrackCandidate) -> Bool { language != nil && normalizeLanguage(c.language) == language }
        func sameTitle(_ c: TrackCandidate) -> Bool { choice.title != nil && c.title == choice.title }
        if let place = choice.place, let c = candidates.first(where: { $0.place == place && normalizeLanguage($0.language) == language }) { return c }
        if let id = choice.id, let c = candidates.first(where: { $0.id == id && (sameTitle($0) || sameLanguage($0)) }) { return c }
        if let c = candidates.first(where: { sameTitle($0) && (language == nil || sameLanguage($0)) }) { return c }
        // The same title but for the name of the format (the two engines do not both write it), when one track alone has it.
        let alike = candidates.filter { c in choice.title.map(bareTitle) == bareTitle(c.title) && (language == nil || sameLanguage(c)) }
        if alike.count == 1 { return alike[0] }
        let sameLang = candidates.filter(sameLanguage)
        // (Never the whole text for its forced lines: up to 2.0.8 an MP4 offered an empty "English Forced" beside every "English".)
        if sameLang.count == 1, choice.title?.localizedCaseInsensitiveContains("forced") != true || ForcedSubtitleRule.looksForced(sameLang[0]) { return sameLang[0] }
        return nil
    }

    /// The title without the name of the text format, which only one of the engines writes ("English · Timed Text" and "English").
    static func bareTitle(_ title: String) -> String {
        title.components(separatedBy: " · ").filter { !["SRT", "ASS", "WebVTT", "Timed Text"].contains($0) }.joined(separator: " · ")
    }

    /// Builds the choice to store for the track `id` (nil means "off").
    static func choice(for id: String?, in candidates: [TrackCandidate]) -> TrackChoice {
        guard let id else { return TrackChoice(kind: .off) }
        let c = candidates.first { $0.id == id }
        return TrackChoice(kind: .track, id: id, language: normalizeLanguage(c?.language), title: c?.title)
    }

    // MARK: Decisions

    static func languageMatch(_ preferred: String, in candidates: [TrackCandidate], avoidForced: Bool) -> TrackCandidate? {
        guard let wanted = normalizeLanguage(preferred) else { return nil }
        var matches = candidates.filter { normalizeLanguage($0.language) == wanted }
        // The main track beats a commentary or described-video track, whatever order the file lists them in.
        let main = matches.filter { !isSecondary($0) }
        if !main.isEmpty { matches = main }
        if avoidForced, let full = matches.first(where: { !$0.isForced }) { return full }
        return matches.first
    }

    /// Commentary and audio-description tracks, recognized by their title.
    static func isSecondary(_ c: TrackCandidate) -> Bool {
        let t = c.title.lowercased()
        return ["commentary", "audio description", "audio described", "descriptive", "described video", "visually impaired"].contains { t.contains($0) }
    }

    /// `preferred` is "" for System default.
    static func decideAudio(remembered: TrackChoice?, preferred: String, candidates: [TrackCandidate], currentID: String?) -> Decision {
        if let remembered, let found = match(remembered, in: candidates) {
            return found.id == currentID ? .keep : .select(found.id)
        }
        guard !preferred.isEmpty, let found = languageMatch(preferred, in: candidates, avoidForced: false) else { return .keep }
        return found.id == currentID ? .keep : .select(found.id)
    }

    /// Whether the track that shows is one the rule itself would pick, and not only kept because the rule found nothing better.
    static func isPick(_ currentID: String?, by decide: (String?) -> Decision) -> Bool {
        guard let currentID else { return false }
        return decide(nil) == .select(currentID)
    }

    /// `preferred` is "" for System default and "off" for Off. Forced tracks the engine picked stay selected under Off.
    static func decideSubtitle(remembered: TrackChoice?, preferred: String, candidates: [TrackCandidate], currentID: String?,
                               forced: ForcedSubtitleRule.Pick? = nil, externalAvailable: (String) -> Bool = { _ in true }) -> Decision {
        if let remembered {
            switch remembered.kind {
            case .off:
                return currentID == nil ? .keep : .off
            case .external:
                if let id = remembered.id, externalAvailable(id) { return .external(id) }
            case .track:
                if let found = match(remembered, in: candidates) { return found.id == currentID ? .keep : .select(found.id) }
            }
        }
        // The forced-subtitle rule (ForcedSubtitleRule.swift) comes after anything chosen for this video and before the language preference.
        if let forced { return forced.trackID == currentID ? .keep : .select(forced.trackID) }
        if preferred.isEmpty { return .keep }
        if preferred == "off" {
            guard let currentID, let current = candidates.first(where: { $0.id == currentID }) else { return .keep }
            return current.isForced ? .keep : .off
        }
        // Captions the Mac makes itself are nobody's preferred subtitles: they would hide the subtitle file beside the video.
        guard let found = languageMatch(preferred, in: candidates.filter { !$0.isMachineMade }, avoidForced: true) else { return .keep }
        return found.id == currentID ? .keep : .select(found.id)
    }
}

/// Player window frames: clamping onto a visible screen and fitting the height to the video.
enum WindowFrameMemory {
    static let minSize = CGSize(width: 320, height: 200)

    /// The smallest content size the normal player window may have for a picture of shape `aspect` (zero: no picture, any shape): 320 x 200, and for
    /// a shape that does not fit in that, the smallest of that shape that is at least as wide and as high. Never more than `screen`.
    static func leastSize(aspect: CGSize, screen: CGSize) -> CGSize {
        guard aspect.width > 0, aspect.height > 0, aspect.width.isFinite, aspect.height.isFinite else {
            return CGSize(width: min(minSize.width, screen.width), height: min(minSize.height, screen.height))
        }
        let ratio = aspect.width / aspect.height
        let width = max(minSize.width, minSize.height * ratio)
        let height = width / ratio
        let scale = min(1, screen.width / width, screen.height / height)
        return CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
    }

    /// `size` raised to the least size, keeping the shape when there is one.
    static func raised(_ size: CGSize, aspect: CGSize, screen: CGSize) -> CGSize {
        let least = leastSize(aspect: aspect, screen: screen)
        guard aspect.width > 0, aspect.height > 0 else { return CGSize(width: max(size.width, least.width), height: max(size.height, least.height)) }
        // Half a point of rounding is no reason to move a window.
        return size.width < least.width - 1 || size.height < least.height - 1 ? least : size
    }

    /// Puts `frame` on the screen it overlaps most (never larger than that screen); with no overlap, centers it on `main`.
    static func clamp(_ frame: CGRect, screens: [CGRect], main: CGRect) -> CGRect {
        var best: CGRect?
        var bestArea: CGFloat = 0
        for screen in screens {
            let overlap = screen.intersection(frame)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > bestArea { best = screen; bestArea = area }
        }
        // Mostly off every screen (less than a thumbnail visible) counts as a vanished screen.
        guard let screen = best, bestArea >= 100 * 100 else { return centered(frame.size, on: main) }
        return inside(frame, screen: screen)
    }

    static func centered(_ size: CGSize, on screen: CGRect) -> CGRect {
        let fitted = limited(size, to: screen)
        return CGRect(x: screen.midX - fitted.width / 2, y: screen.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
    }

    /// Keeps the width and the top-left corner, sets the height to the video's aspect ratio, and keeps the result on screen.
    /// `chrome` is the window height beyond the video (0 with a full-size content view).
    static func fitHeight(_ frame: CGRect, aspect: CGSize, chrome: CGFloat, screen: CGRect) -> CGRect {
        guard aspect.width > 0, aspect.height > 0 else { return inside(frame, screen: screen) }
        var width = max(minSize.width, min(frame.width, screen.width))
        var height = width * aspect.height / aspect.width + chrome
        if height > screen.height {
            height = screen.height
            width = max(minSize.width, (height - chrome) * aspect.width / aspect.height)
        }
        return inside(CGRect(x: frame.minX, y: frame.maxY - height, width: width, height: height), screen: screen)
    }

    private static func limited(_ size: CGSize, to screen: CGRect) -> CGSize {
        CGSize(width: max(min(minSize.width, screen.width), min(size.width, screen.width)),
               height: max(min(minSize.height, screen.height), min(size.height, screen.height)))
    }

    private static func inside(_ frame: CGRect, screen: CGRect) -> CGRect {
        let size = limited(frame.size, to: screen)
        let x = max(screen.minX, min(frame.minX, screen.maxX - size.width))
        let y = max(screen.minY, min(frame.minY, screen.maxY - size.height))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}
