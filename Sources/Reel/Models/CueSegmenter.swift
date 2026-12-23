import Foundation

/// One transcribed word (or, for languages written without spaces, one run of characters) with the time it was spoken.
/// `text` is kept exactly as the transcriber gave it, including the space in front of it, its punctuation and capitals.
struct TimedWord: Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

/// One subtitle line group produced from speech: one or two lines (a "\n" between them).
struct GeneratedCue: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String

    var duration: Double { end - start }
    var lines: [String] { text.components(separatedBy: "\n") }
}

/// Turns the timed words of a transcript into readable cues.
///
/// Rules (all numbers are in `Options`): at most two lines of about 42 characters, 1 to 7 seconds on screen, a cue ends at a sentence end
/// or at a pause in the speech, never in the middle of a word, no two cues overlap and there is a small gap between them, a cue appears
/// when its first word starts (the timestamps are honored exactly) and stays a moment after the last word. Punctuation and capital
/// letters are the transcriber's own. A cue shorter than the minimum is stretched when the next cue is far enough away and otherwise
/// joined to a neighbor when the two fit together; when neither is possible it stays short (the speech really was that quick).
enum CueSegmenter {
    struct Options: Equatable, Sendable {
        var maxLineLength = 42
        var maxLines = 2
        var minDuration = 1.0
        var maxDuration = 7.0
        /// A silence this long between two words always ends a cue.
        var pauseBreak = 0.8
        /// A silence this long is a good place to end a cue that is getting long.
        var softPause = 0.3
        /// The cue stays on screen this long after the last word, space permitting.
        var tailHold = 0.35
        /// Smallest gap between one cue's end and the next one's start.
        var minGap = 0.05
        /// A sentence end only ends the cue when it already holds this many characters or lasts this long (so "Yes. No. Okay." is one cue).
        var sentenceBreakCharacters = 16
        var sentenceBreakSeconds = 1.6
    }

    // MARK: Entry point

    static func segment(_ input: [TimedWord], options: Options = Options()) -> [GeneratedCue] {
        let words = normalized(input)
        guard !words.isEmpty else { return [] }

        // 1. Group the words into cues.
        var groups: [[TimedWord]] = []
        var current: [TimedWord] = []
        func flush() { if !current.isEmpty { groups.append(current); current = [] } }

        func doesNotFit(_ candidate: [TimedWord]) -> Bool {
            candidate.last!.end - candidate[0].start > options.maxDuration || layout(candidate, options) == nil
        }

        for word in words {
            if let previous = current.last {
                let latestEnd = current.map(\.end).max() ?? previous.end
                let gap = word.start - latestEnd
                var mustBreak = gap >= options.pauseBreak
                if !mustBreak, endsSentence(previous.text) {
                    let chars = lineText(current).count
                    mustBreak = chars >= options.sentenceBreakCharacters || latestEnd - current[0].start >= options.sentenceBreakSeconds
                }
                if mustBreak {
                    flush()
                } else if doesNotFit(current + [word]) {
                    // Prefer to end at a comma or a short pause in the later half of the cue rather than exactly where it overflowed.
                    if let cut = softBreak(in: current, options: options) ?? balancedBreak(in: current) {
                        groups.append(Array(current[..<cut]))
                        current = Array(current[cut...])
                    } else {
                        flush()
                    }
                    if !current.isEmpty, doesNotFit(current + [word]) { flush() }
                } else if endsClause(previous.text), lineText(current).count >= Int(Double(options.maxLineLength * options.maxLines) * 0.6) {
                    flush()
                }
            }
            current.append(word)
        }
        flush()

        // 2. Times, then the joins and stretches the minimum duration asks for.
        var cues = groups.compactMap { group -> GeneratedCue? in
            guard let text = layout(group, options)?.joined(separator: "\n") ?? Optional(forcedLayout(group, options)) else { return nil }
            return GeneratedCue(start: group[0].start, end: group[group.count - 1].end, text: text)
        }
        cues = mergeShort(cues, groups: groups, options: options)
        return finishTimes(cues, options: options)
    }

    // MARK: Cleaning the input

    /// Sorted by start time, without empty words, with each end at or after its start and nothing negative or not-a-number.
    static func normalized(_ input: [TimedWord]) -> [TimedWord] {
        var words = input.filter { $0.start.isFinite && $0.end.isFinite && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for i in words.indices {
            words[i].start = max(0, words[i].start)
            words[i].end = max(words[i].start, words[i].end)
        }
        // Stable: words that start together keep the order they came in.
        var sorted = words.enumerated().sorted { $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start }.map(\.element)
        // Every word after the first carries the space that separates it from the one before (a result's first word often has none).
        for i in sorted.indices.dropFirst() where needsSpace(between: sorted[i - 1].text, and: sorted[i].text) { sorted[i].text = " " + sorted[i].text }
        return sorted
    }

    /// Whether `next`, which has no space of its own, is a separate word from `previous`: not closing punctuation or an apostrophe ending ("'s"),
    /// and not between characters of a script written without spaces.
    private static func needsSpace(between previous: String, and next: String) -> Bool {
        guard let first = next.first, !first.isWhitespace, let last = previous.last, !last.isWhitespace else { return false }
        if ".,;:!?…)]}»”’%‰、。，！？：；".contains(first) { return false }
        return !(isCJK(first) || isCJK(last))
    }

    // MARK: Text

    /// The words joined as the transcriber wrote them (a word without a space in front is attached to the one before: "dog" "." or Japanese runs).
    static func lineText(_ words: [TimedWord]) -> String {
        var text = ""
        for word in words {
            if text.isEmpty { text = trimLeading(word.text) } else { text += word.text }
        }
        return collapseSpaces(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func trimLeading(_ s: String) -> String { String(s.drop { $0.isWhitespace }) }

    private static func collapseSpaces(_ s: String) -> String {
        var out = ""
        var lastWasSpace = false
        for ch in s {
            if ch.isWhitespace {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out
    }

    private static let closers = CharacterSet(charactersIn: "\"'”’»)]}›")
    private static let sentenceMarks: Set<Character> = [".", "?", "!", "…", "。", "！", "？", "‥", "؟", "।"]
    private static let clauseMarks: Set<Character> = [",", ";", ":", "，", "、", "；", "：", "،"]
    /// Words whose final period does not end a sentence ("Mr. Smith", "etc.", "p.m.").
    private static let abbreviations: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "inc", "ltd", "co", "no", "mt", "gen", "col", "lt", "sgt", "capt",
                                                     "fig", "approx", "dept", "est", "e.g", "i.e", "a.m", "p.m", "u.s", "u.k", "z.b", "bzw", "ca", "usw", "d.h", "sra", "sr.", "sra."]

    /// The last meaningful character of a word, looking through closing quotes and brackets.
    private static func trailingMark(_ text: String) -> (mark: Character, core: String)? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.unicodeScalars.last, closers.contains(last) { trimmed.removeLast() }
        guard let mark = trimmed.last else { return nil }
        return (mark, String(trimmed.dropLast()))
    }

    static func endsSentence(_ text: String) -> Bool {
        guard let (mark, core) = trailingMark(text), sentenceMarks.contains(mark) else { return false }
        guard mark == "." else { return true }
        // "3." "10." (ordinals), "Mr.", "p.m.", a lone capital initial ("J. Smith") and "..." inside a word do not end a sentence.
        let lower = core.lowercased()
        if core.isEmpty { return true }
        // "10." is an ordinal in several languages; four digits are a year, which can end a sentence.
        if core.allSatisfy({ $0.isNumber }) { return core.count >= 4 }
        if abbreviations.contains(lower) { return false }
        if core.count == 1, core.first!.isUppercase { return false }
        if core.contains("."), core.split(separator: ".").allSatisfy({ $0.count == 1 }) { return false }
        return true
    }

    static func endsClause(_ text: String) -> Bool {
        guard let (mark, _) = trailingMark(text) else { return false }
        return clauseMarks.contains(mark)
    }

    // MARK: Layout in lines

    /// Splits the words into at most `maxLines` lines of at most `maxLineLength` characters, balancing the lines. Nil when they do not fit.
    /// A single word longer than a line takes a line to itself (words are never split).
    static func layout(_ words: [TimedWord], _ options: Options) -> [String]? {
        let units = words.enumerated().map { (index, word) in index == 0 ? trimLeading(word.text) : word.text }
        let whole = collapseSpaces(units.joined().trimmingCharacters(in: .whitespacesAndNewlines))
        if whole.count <= options.maxLineLength { return [whole] }
        guard options.maxLines >= 2 else { return nil }
        // One break point for two lines; the best is the most even split that keeps both lines short enough.
        // Text between words that carry their own leading space is where a line may end.
        var best: (first: String, second: String)?
        var bestScore = Int.max
        var prefix = ""
        for i in 0..<(units.count - 1) {
            prefix += units[i]
            let next = units[(i + 1)...].joined()
            // A line only ends where the next word starts a new token: it has a space in front of it, or no word is cut.
            guard units[i + 1].first?.isWhitespace == true || isSpaceless(units[i], units[i + 1]) else { continue }
            let first = collapseSpaces(prefix.trimmingCharacters(in: .whitespacesAndNewlines))
            let second = collapseSpaces(next.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !first.isEmpty, !second.isEmpty, first.count <= options.maxLineLength, second.count <= options.maxLineLength else { continue }
            var score = abs(first.count - second.count)
            // Ending the first line at punctuation reads better than ending it mid-phrase.
            if endsClause(units[i]) || endsSentence(units[i]) { score -= 6 }
            if score < bestScore { bestScore = score; best = (first, second) }
        }
        if let best { return [best.first, best.second] }
        return nil
    }

    /// Languages written without spaces (Japanese, Chinese, Thai): any run boundary may end a line.
    private static func isSpaceless(_ a: String, _ b: String) -> Bool {
        guard let l = a.last, let f = b.first, !l.isWhitespace, !f.isWhitespace else { return false }
        return isCJK(l) || isCJK(f)
    }

    private static func isCJK(_ c: Character) -> Bool {
        c.unicodeScalars.contains { s in
            (0x3040...0x30FF).contains(s.value) || (0x3400...0x9FFF).contains(s.value) || (0xF900...0xFAFF).contains(s.value) ||
                (0xAC00...0xD7AF).contains(s.value) || (0x0E00...0x0E7F).contains(s.value) || (0xFF00...0xFFEF).contains(s.value) || (0x3000...0x303F).contains(s.value)
        }
    }

    /// The layout of a group that does not fit in the options (a lone word wider than the lines): its text on as many lines as it takes,
    /// still broken only between words.
    private static func forcedLayout(_ group: [TimedWord], _ options: Options) -> String {
        if let laid = layout(group, options) { return laid.joined(separator: "\n") }
        // Two lines at the most even break, ignoring the length limit (a very long single word or token).
        let units = group.enumerated().map { (i, w) in i == 0 ? trimLeading(w.text) : w.text }
        var bestIndex = 0, bestDiff = Int.max
        var prefix = ""
        for i in 0..<max(0, units.count - 1) {
            prefix += units[i]
            let rest = units[(i + 1)...].joined()
            let diff = abs(prefix.count - rest.count)
            if diff < bestDiff { bestDiff = diff; bestIndex = i }
        }
        if units.count < 2 { return collapseSpaces(units.joined()) }
        let first = collapseSpaces(units[0...bestIndex].joined().trimmingCharacters(in: .whitespacesAndNewlines))
        let second = collapseSpaces(units[(bestIndex + 1)...].joined().trimmingCharacters(in: .whitespacesAndNewlines))
        return first + "\n" + second
    }

    // MARK: Break points

    /// Where to cut an overlong cue: after the last comma or noticeable pause in its second half, as an index into `words` (words from there on
    /// start the next cue). Nil when there is no such place.
    private static func softBreak(in words: [TimedWord], options: Options) -> Int? {
        guard words.count >= 4 else { return nil }
        let earliest = words.count / 2
        var index = words.count - 1
        while index >= earliest {
            // Cut after words[index - 1] (index is the first word of the next cue).
            let before = words[index - 1], after = words[index]
            if endsClause(before.text) || after.start - before.end >= options.softPause { return index }
            index -= 1
        }
        return nil
    }

    /// Words a new clause usually starts with: a cut before one of them reads naturally.
    private static let clauseOpeners: Set<String> = ["and", "but", "or", "so", "because", "that", "which", "when", "while", "if", "then", "where", "who", "although", "though", "since",
                                                     "und", "aber", "oder", "weil", "dass", "wenn", "et", "mais", "ou", "parce", "que", "y", "pero", "porque", "e", "ma", "perché"]

    /// Where to cut when the cue is full and nothing in it is a comma or a pause: before a word that opens a clause if there is one in the
    /// later part, otherwise near two thirds, so the next cue does not start with a single orphaned word.
    private static func balancedBreak(in words: [TimedWord]) -> Int? {
        guard words.count >= 4 else { return nil }
        let target = Double(words.count) * 0.65
        var best: Int?, bestScore = Double.infinity
        for index in max(2, words.count / 2)..<words.count {
            var score = abs(Double(index) - target)
            let opener = words[index].text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
            if clauseOpeners.contains(opener) { score -= 2.5 }
            if score < bestScore { bestScore = score; best = index }
        }
        return best
    }

    // MARK: Minimum duration

    /// Joins a cue that lasts less than the minimum to its neighbor when the two fit together (the nearer one first).
    private static func mergeShort(_ cues: [GeneratedCue], groups: [[TimedWord]], options: Options) -> [GeneratedCue] {
        guard cues.count > 1 else { return cues }
        var cues = cues
        var groups = groups
        var i = 0
        while i < cues.count {
            let cue = cues[i]
            let spoken = cue.end - cue.start
            // It can be stretched into the space before the next cue: nothing to join.
            let room = i + 1 < cues.count ? cues[i + 1].start - options.minGap - cue.start : Double.infinity
            if spoken + options.tailHold >= options.minDuration || room >= options.minDuration { i += 1; continue }
            var merged = false
            // Join with the next cue when they are close in time and fit together.
            if i + 1 < cues.count, cues[i + 1].start - cue.end < options.pauseBreak {
                let combined = groups[i] + groups[i + 1]
                if combined[combined.count - 1].end - combined[0].start <= options.maxDuration, let laid = layout(combined, options) {
                    cues[i] = GeneratedCue(start: cue.start, end: combined[combined.count - 1].end, text: laid.joined(separator: "\n"))
                    groups[i] = combined
                    cues.remove(at: i + 1); groups.remove(at: i + 1)
                    merged = true
                }
            }
            if !merged { i += 1 }
        }
        return cues
    }

    /// Final end times: the tail hold, the minimum and maximum duration, and a gap before the next cue. Cues never overlap.
    private static func finishTimes(_ input: [GeneratedCue], options: Options) -> [GeneratedCue] {
        var cues = input
        for i in cues.indices {
            let nextStart = i + 1 < cues.count ? cues[i + 1].start : Double.infinity
            let latest = nextStart - options.minGap
            var end = cues[i].end + options.tailHold
            end = max(end, cues[i].start + options.minDuration)
            end = min(end, cues[i].start + options.maxDuration)
            end = min(end, latest)
            // A cue is never shorter than the speech itself, unless the next one begins before the speech ends (overlapping input).
            end = max(end, min(cues[i].end, latest))
            cues[i].end = max(end, cues[i].start)
        }
        // Zero-length leftovers (two words that started at the same instant after cleaning) carry no time on screen.
        return cues.filter { $0.end > $0.start }
    }
}

// MARK: - Writing subtitle files

/// WebVTT and SRT text for a list of cues.
enum SubtitleExport {
    /// "WEBVTT - Reel generated en-US" then the cues. The first line carries the language so the saved copy can say what it is.
    static func webVTT(_ cues: [GeneratedCue], language: String? = nil) -> String {
        var out = "WEBVTT" + (language.map { " - Reel generated \($0)" } ?? "") + "\n\n"
        for (i, cue) in cues.enumerated() {
            out += "\(i + 1)\n\(vttTime(cue.start)) --> \(vttTime(cue.end))\n\(escapedVTT(cue.text))\n\n"
        }
        return out
    }

    static func srt(_ cues: [GeneratedCue]) -> String {
        var out = ""
        for (i, cue) in cues.enumerated() {
            out += "\(i + 1)\n\(srtTime(cue.start)) --> \(srtTime(cue.end))\n\(cue.text)\n\n"
        }
        return out
    }

    static func vttTime(_ seconds: Double) -> String { clock(seconds, separator: ".") }
    static func srtTime(_ seconds: Double) -> String { clock(seconds, separator: ",") }

    private static func clock(_ seconds: Double, separator: String) -> String {
        // A time that is not a finite number (or absurdly large) is written as zero or as the longest time the format can hold, never trapped on.
        let clamped = seconds.isFinite ? min(max(0, seconds), 359_999) : (seconds == .infinity ? 359_999 : 0)
        let total = Int((clamped * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, separator, total % 1000)
    }

    /// In WebVTT cue text, "&" and "<" start entities and tags.
    private static func escapedVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// The language written on the first line of a file made by `webVTT(_:language:)`, nil for any other file.
    static func generatedLanguage(inVTT text: String) -> String? {
        guard let first = text.prefix(200).components(separatedBy: "\n").first else { return nil }
        let marker = " - Reel generated "
        guard first.hasPrefix("WEBVTT"), let range = first.range(of: marker) else { return nil }
        let language = first[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return language.isEmpty ? nil : language
    }
}
