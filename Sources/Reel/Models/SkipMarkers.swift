import Foundation

/// Chapters named like an intro, a recap or the credits (Skip Intro, Skip Recap, Skip Credits).
///
/// The name rule (also the list the tests check): the WHOLE chapter name, after lowercasing, folding accents and width, and turning
/// punctuation into spaces, must be one of the marker phrases below, optionally followed by a small number ("Intro 2", "OP1",
/// "Opening part 2"). A name that merely contains the letters never matches, so "Introduction to the Case", "Opening Scene",
/// "The Ending", "Ed's Diner" and "Credits Roll Confusion" are ordinary chapters. A few phrases open with a fixed lead-in followed by
/// the show's name ("Previously on Lost", "Précédemment dans …"), which is the one place a longer name is accepted.
enum SkipMarker: Equatable, Sendable {
    case intro, recap, credits

    /// The pill's text.
    var skipLabel: String {
        switch self {
        case .intro: "Skip Intro"
        case .recap: "Skip Recap"
        case .credits: "Skip Credits"
        }
    }

    /// The pill that undoes an automatic skip.
    var watchLabel: String {
        switch self {
        case .intro: "Watch Intro"
        case .recap: "Watch Recap"
        case .credits: "Watch Credits"
        }
    }

    /// "Skipped Intro" in the center message.
    var skippedText: String {
        switch self {
        case .intro: "Skipped Intro"
        case .recap: "Skipped Recap"
        case .credits: "Skipped Credits"
        }
    }

    /// What the spoken description says the pill does.
    var spokenTarget: String {
        switch self {
        case .intro: "the intro"
        case .recap: "the recap"
        case .credits: "the credits"
        }
    }

    /// Intros and recaps share one automatic setting; credits have their own.
    var isIntroOrRecap: Bool { self != .credits }

    // MARK: The name rule

    /// Whole-name phrases, already in folded form (lowercase, no accents, no punctuation). Longest-first matching is unnecessary: the
    /// whole name has to equal one of them.
    static let phrases: [SkipMarker: [String]] = [
        .intro: [
            "intro", "intro sequence", "opening", "opening credits", "opening titles", "opening sequence", "opening theme", "op",
            "title sequence", "main titles", "main title", "title song", "theme song",
            "vorspann", "titelsequenz", "titelmusik",
            "generique d ouverture", "generique de debut", "generique d intro",
            "creditos de apertura", "creditos iniciales", "apertura", "cabecera", "sintonia",
            "オープニング", "オープニングテーマ",
        ],
        .recap: [
            "recap", "previously", "previously on", "last time", "last time on", "the story so far", "story so far",
            "was bisher geschah", "zuvor", "ruckblick", "bisher",
            "precedemment", "resume precedent",
            "anteriormente", "previamente", "resumen",
            "前回のあらすじ", "前回", "あらすじ",
        ],
        .credits: [
            "credits", "end credits", "ending credits", "closing credits", "end titles", "closing titles", "roll credits", "rolling credits",
            "ending", "ed", "outro", "end card",
            "preview", "episode preview", "next time", "next episode", "next episode preview", "next on",
            "abspann", "nachspann", "vorschau",
            "generique de fin", "generique fin", "prochainement", "prochain episode", "bande annonce du prochain episode",
            "creditos", "creditos finales", "creditos de cierre", "avance", "proximo episodio", "proximamente",
            "エンディング", "エンディングテーマ", "スタッフロール", "次回予告", "次回",
        ],
    ]

    /// Lead-ins that are followed by the name of the show or of the episode: "Previously on Lost".
    private static let leadIns: [(prefix: String, kind: SkipMarker)] = [
        ("previously on ", .recap), ("last time on ", .recap), ("precedemment dans ", .recap), ("anteriormente en ", .recap),
        ("next time on ", .credits), ("next on ", .credits),
    ]

    /// Names that mean the opening titles in the first half of a file and the end credits in the second ("Générique").
    private static let ambiguous: Set<String> = ["generique"]

    /// The lookup table: folded phrase to kind.
    private static let table: [String: SkipMarker] = {
        var result: [String: SkipMarker] = [:]
        for (kind, list) in phrases { for phrase in list { result[fold(phrase)] = kind } }
        return result
    }()

    /// Lowercase, no accents, narrow/wide forms unified, every run of punctuation or spaces a single space.
    static func fold(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var out = ""
        var pendingSpace = false
        for scalar in folded.unicodeScalars {
            let keep = CharacterSet.alphanumerics.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar) || scalar == "ー"
            if keep {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return out
    }

    /// A trailing small number ("2", "#2", "part 2", "OP1") is a running number, not part of the name.
    private static func withoutNumber(_ folded: String) -> String {
        var text = folded
        var digits = ""
        while let last = text.last, last.isASCII, last.isNumber, digits.count < 2 { digits.insert(last, at: digits.startIndex); text.removeLast() }
        guard !digits.isEmpty else { return folded }
        if text.last?.isNumber == true { return folded }   // three or more digits: a year or a title, not a number
        text = text.trimmingCharacters(in: .whitespaces)
        for tail in [" part", " pt", " no", " number", " teil", " partie", " parte"] where text.hasSuffix(tail) { text.removeLast(tail.count) }
        let base = text.trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? folded : base
    }

    /// What kind of marker the chapter name is, nil for an ordinary chapter. `position` (0 to 1: where in the file the chapter starts) settles
    /// the names that mean either ("Générique"); without it those names are not markers.
    static func classify(_ title: String?, position: Double? = nil) -> SkipMarker? {
        guard let title, !title.isEmpty, title.count <= 80 else { return nil }
        let folded = fold(title)
        guard !folded.isEmpty else { return nil }
        for candidate in [folded, withoutNumber(folded)] {
            if let kind = table[candidate] { return kind }
            if ambiguous.contains(candidate), let position { return position >= 0.5 ? .credits : .intro }
        }
        for (prefix, kind) in leadIns where folded.hasPrefix(prefix) && folded.count > prefix.count { return kind }
        return nil
    }

    // MARK: Markers of a chapter list

    /// Longest an intro or recap may be, and the share of the file it may take: a chapter that is most of the movie is not an intro.
    static let longestIntro: Double = 6 * 60
    static let longestIntroShare = 0.35
    /// Credits are an ending: they start in the second half and are not the whole of it.
    static let longestCredits: Double = 20 * 60
    static let creditsEarliestShare = 0.4

    /// Chapter index to marker for a normalized chapter list.
    static func markers(in chapters: [ChapterInfo], duration: Double) -> [Int: SkipMarker] {
        let known = duration.isFinite && duration > 0
        var result: [Int: SkipMarker] = [:]
        for (index, chapter) in chapters.enumerated() {
            let position = known ? chapter.start / duration : nil
            guard let kind = classify(chapter.title, position: position) else { continue }
            let length = chapter.end - chapter.start
            guard length > 0 else { continue }
            switch kind {
            case .intro, .recap:
                if length > longestIntro || (known && length > duration * longestIntroShare) { continue }
            case .credits:
                if length > longestCredits || (known && chapter.start < duration * creditsEarliestShare) { continue }
            }
            result[index] = kind
        }
        return result
    }
}

// MARK: - What the pill offers

/// One thing the pill can do right now.
struct SkipOffer: Equatable {
    enum Action: Equatable {
        case seek(Double)
        case nextEpisode
    }
    var kind: SkipMarker
    var chapterIndex: Int
    var action: Action

    /// "Skip Intro", or "Next Episode" for the credits that run to the end of a file with another one after it.
    var label: String { action == .nextEpisode ? "Next Episode" : kind.skipLabel }
}

/// What is drawn: the skip button, or for five seconds after an automatic skip the one that goes back.
struct SkipPillContent: Equatable {
    var kind: SkipMarker
    var label: String
    var isUndo: Bool
    var isNextEpisode: Bool

    var accessibilityHint: String {
        if isUndo { return "Goes back to the start of \(kind.spokenTarget)" }
        return isNextEpisode ? "Plays the next episode" : "Jumps to the end of \(kind.spokenTarget)"
    }
}

/// Follows the playhead through the marker chapters: when the pill is on offer, how long it stays on screen with the controls hidden, the
/// once-per-visit automatic skip and the undo for it. Pure (the clock is a parameter), so a timeline can be tested to the second.
struct SkipMarkerTracker {
    /// The pill stays on screen this long after the playhead reaches the chapter, with the controls hidden or not.
    static let showSeconds = 8.0
    /// An automatic skip happens only when playback enters the chapter: the playhead is within this long of its start.
    static let entrySeconds = 3.0
    /// The "Watch Intro" pill is there this long after an automatic skip.
    static let undoSeconds = 5.0
    /// A chapter whose end is this close has nothing left to skip.
    static let minimumRemaining = 1.0

    struct Undo: Equatable {
        var kind: SkipMarker
        var chapterIndex: Int
        var returnTo: Double
        var expires: Date
    }

    struct Step: Equatable {
        /// The skip on offer for the playhead's chapter, nil when it is not in a marker chapter (or a loop is running).
        var offer: SkipOffer?
        /// An automatic skip to carry out now.
        var autoSkip: SkipOffer?
    }

    private(set) var visitIndex: Int?
    private(set) var visitStart: Date?
    private(set) var undo: Undo?
    /// The chapter the viewer went back into with "Watch Intro": it is not skipped again until the playhead has been through it and out.
    private var suppressed: (index: Int, seenInside: Bool)?
    /// The chapter an automatic skip was just made from (the engine may report the old position once or twice more).
    private var autoFired: Int?

    mutating func reset() { self = SkipMarkerTracker() }

    /// One look at the playhead. `markers` come from `SkipMarker.markers`. `playing` is false while paused or scrubbing (no automatic skip then).
    mutating func update(time: Double, chapters: [ChapterInfo], markers: [Int: SkipMarker], duration: Double, hasNext: Bool, loopActive: Bool,
                         playing: Bool, autoIntros: Bool, autoCredits: Bool, now: Date) -> Step {
        if let undo, now >= undo.expires { self.undo = nil }
        let index = ChapterList.index(at: time, in: chapters)
        if let fired = autoFired, index != fired { autoFired = nil }
        if let s = suppressed {
            if index == s.index { suppressed = (s.index, true) } else if s.seenInside { suppressed = nil }
        }
        guard !loopActive, let index, let kind = markers[index], chapters.indices.contains(index) else {
            visitIndex = nil
            visitStart = nil
            return Step(offer: nil, autoSkip: nil)
        }
        let chapter = chapters[index]
        if visitIndex != index {
            visitIndex = index
            visitStart = now
        }
        guard let offer = Self.offer(kind: kind, index: index, chapter: chapter, time: time, duration: duration, hasNext: hasNext) else {
            return Step(offer: nil, autoSkip: nil)
        }
        var auto: SkipOffer?
        let entering = time - chapter.start < Self.entrySeconds && time >= chapter.start - 0.05
        let wanted = kind.isIntroOrRecap ? autoIntros : autoCredits
        if wanted, playing, entering, suppressed?.index != index, undo?.chapterIndex != index, autoFired != index {
            auto = offer
            autoFired = index
            if case .seek = offer.action {
                undo = Undo(kind: kind, chapterIndex: index, returnTo: chapter.start, expires: now.addingTimeInterval(Self.undoSeconds))
            }
        }
        return Step(offer: offer, autoSkip: auto)
    }

    /// The offer for a chapter, nil when there is nothing to skip (the chapter is nearly over, or it is the credits at the end of the last file).
    static func offer(kind: SkipMarker, index: Int, chapter: ChapterInfo, time: Double, duration: Double, hasNext: Bool) -> SkipOffer? {
        guard chapter.end - time > minimumRemaining else { return nil }
        let reachesEnd = duration > 0 && chapter.end >= duration - minimumRemaining
        if reachesEnd {
            // Skipping the credits at the very end of a file means the next file; without one there is nothing to skip to.
            guard kind == .credits, hasNext else { return nil }
            return SkipOffer(kind: kind, chapterIndex: index, action: .nextEpisode)
        }
        return SkipOffer(kind: kind, chapterIndex: index, action: .seek(chapter.end))
    }

    /// What to draw, given whether the controls are on screen: the undo pill while it lasts, otherwise the skip pill during its first
    /// seconds in the chapter and whenever the controls are shown.
    func pill(for offer: SkipOffer?, controlsShown: Bool, now: Date) -> SkipPillContent? {
        if let undo, now < undo.expires {
            return SkipPillContent(kind: undo.kind, label: undo.kind.watchLabel, isUndo: true, isNextEpisode: false)
        }
        guard let offer else { return nil }
        let recent = visitStart.map { now.timeIntervalSince($0) < Self.showSeconds } ?? false
        guard controlsShown || recent else { return nil }
        return SkipPillContent(kind: offer.kind, label: offer.label, isUndo: false, isNextEpisode: offer.action == .nextEpisode)
    }

    /// "Watch Intro" pressed: the place to go back to; the chapter is left alone until the playhead has left it again.
    mutating func performUndo(now: Date) -> Double? {
        guard let undo, now < undo.expires else { return nil }
        self.undo = nil
        suppressed = (undo.chapterIndex, false)
        return undo.returnTo
    }

    /// When something about the pill changes next without the playhead moving (the undo pill ends, the first seconds end).
    func nextChange(now: Date) -> Date? {
        var dates: [Date] = []
        if let undo, undo.expires > now { dates.append(undo.expires) }
        if let visitStart {
            let end = visitStart.addingTimeInterval(Self.showSeconds)
            if end > now { dates.append(end) }
        }
        return dates.min()
    }
}
