import CryptoKit
import Foundation
import NaturalLanguage

/// The text side of translating a subtitle track, with no translator in it: cues go in, a list of short texts to translate comes out, and the
/// translations are put back into the same cues, with the same times, in the same order. Everything here is pure and tested on its own.
///
/// What it does with a cue:
/// - Position tags and a whole-cue italic wrap are taken off before translating and put back after; other inline tags are dropped.
/// - Each line is split into a leading part (speaker dash, music note, opening bracket), the words, and a trailing part (note, closing
///   bracket). Only the words are translated, so "- Hello." stays a speaker line, "[door slams]" stays a bracketed sound note and a line of
///   music notes or a number is copied unchanged.
/// - A line that starts with a speaker dash is its own sentence; the lines after it without a dash continue it.
/// - One sentence split across several cues is translated as a whole (a translator needs the whole sentence) and the translation is cut
///   back across the same cues in proportion to how much of the sentence each one held. A cue never ends up empty, and when the
///   translation is too short to share, the cues of that sentence are translated one by one instead.
struct TranslatableCue: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
}

struct SubtitleTranslationPlan: Sendable {
    // MARK: Parsed cues

    /// One spoken line of a cue: what is translated and what is put back around it.
    struct Utterance: Equatable, Sendable {
        var prefix: String
        var core: String
        var suffix: String
        /// Whether there is anything to translate (a letter in the words).
        var isTranslatable: Bool { core.contains { $0.isLetter } }
    }

    struct ParsedCue: Equatable, Sendable {
        var leadingTags: String
        var italic: Bool
        var utterances: [Utterance]
    }

    /// Where a unit's text came from.
    struct Member: Equatable, Sendable {
        var cue: Int
        var utterance: Int
        /// How much of the sentence this part holds (characters), used to share the translation out again.
        var weight: Int
    }

    /// One request to the translator: a sentence, possibly spread over several cues.
    struct Unit: Equatable, Sendable {
        var id: Int
        var text: String
        var members: [Member]
        /// When the first of its cues appears.
        var start: Double
    }

    let cues: [TranslatableCue]
    let parsed: [ParsedCue]
    let units: [Unit]

    // MARK: Tuning

    struct Options: Equatable, Sendable {
        /// Cues are joined into one sentence only when the next starts within this many seconds of the one before ending.
        var mergeGap = 2.0
        var maxMergedCues = 4
        var maxMergedCharacters = 240
    }

    // MARK: Building the plan

    init(cues: [TranslatableCue], options: Options = Options()) {
        self.cues = cues
        let parsed = cues.map { Self.parse($0.text) }
        self.parsed = parsed
        var units: [Unit] = []
        var cue = 0
        while cue < cues.count {
            let p = parsed[cue]
            // A cue can start a merged sentence only when it is one plain line of words that does not end a sentence.
            if let first = Self.singleSentence(p), !Self.endsSentence(first.core) || Self.trailsOff(first.core) {
                var members = [Member(cue: cue, utterance: 0, weight: max(1, first.core.count))]
                var texts = [first.core]
                var length = first.core.count
                var next = cue + 1
                var lastEnd = cues[cue].end
                var previousCore = first.core
                while next < cues.count, members.count < options.maxMergedCues,
                      let following = Self.singleSentence(parsed[next]),
                      cues[next].start - lastEnd <= options.mergeGap, cues[next].start >= lastEnd - 0.5,
                      Self.continues(previousCore, with: following.core),
                      length + following.core.count + 1 <= options.maxMergedCharacters,
                      parsed[next].leadingTags.isEmpty || parsed[next].leadingTags == p.leadingTags {
                    members.append(Member(cue: next, utterance: 0, weight: max(1, following.core.count)))
                    texts.append(following.core)
                    length += following.core.count + 1
                    lastEnd = cues[next].end
                    previousCore = following.core
                    if Self.endsSentence(following.core), !Self.trailsOff(following.core) { next += 1; break }
                    next += 1
                }
                if members.count > 1 {
                    units.append(Unit(id: units.count, text: texts.joined(separator: " "), members: members, start: cues[cue].start))
                    cue = next
                    continue
                }
            }
            for (index, utterance) in p.utterances.enumerated() where utterance.isTranslatable {
                units.append(Unit(id: units.count, text: utterance.core, members: [Member(cue: cue, utterance: index, weight: max(1, utterance.core.count))], start: cues[cue].start))
            }
            cue += 1
        }
        self.units = units
    }

    /// The only utterance of a cue that is plain spoken words with no speaker dash or bracket, else nil.
    private static func singleSentence(_ cue: ParsedCue) -> Utterance? {
        guard cue.utterances.count == 1, let u = cue.utterances.first, u.isTranslatable,
              !u.prefix.contains(where: { "-–—♪♫♬♩#[({".contains($0) }), !u.suffix.contains(where: { "♪♫♬♩#])}".contains($0) }) else { return nil }
        return u
    }

    private static let sentenceEnders: Set<Character> = [".", "!", "?", "…", "。", "！", "？", "؟", "।", "。"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", "»", ")", "]", "」", "』", "”"]

    /// Whether the text ends with a full stop, question mark or the like (ignoring closing quotes and brackets).
    static func endsSentence(_ text: String) -> Bool {
        var chars = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = chars.last, closers.contains(last) { chars = chars.dropLast() }
        guard let last = chars.last else { return false }
        return sentenceEnders.contains(last)
    }

    static func trailsOff(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasSuffix("...") || trimmed.hasSuffix("…")
    }

    /// Whether `next` carries on the sentence that `previous` leaves open.
    private static func continues(_ previous: String, with next: String) -> Bool {
        let trimmed = previous.trimmingCharacters(in: .whitespaces)
        // A trailing ellipsis is a pause or a trailing off: the next cue continues it only when it starts with a lowercase letter.
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") {
            guard let first = next.first(where: { $0.isLetter }) else { return false }
            return first.isLowercase
        }
        return true
    }

    // MARK: Parsing a cue

    /// Splits a cue's text into its tags, lines and the parts of each line.
    static func parse(_ text: String) -> ParsedCue {
        var body = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Position and style overrides at the very start ({\an8}) are put back untouched.
        var leading = ""
        while body.hasPrefix("{\\"), let close = body.firstIndex(of: "}") {
            leading += body[...close]
            body = String(body[body.index(after: close)...])
        }
        var italic = false
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("<i>"), trimmed.lowercased().hasSuffix("</i>"), trimmed.lowercased().components(separatedBy: "<i>").count == 2 {
            italic = true
            body = String(trimmed.dropFirst(3).dropLast(4))
        } else if let unwrapped = italicLines(trimmed) {
            // Every line has its own italic wrapper ("<i>One</i>\n<i>Two</i>"): the whole cue is italic.
            italic = true
            body = unwrapped
        }
        body = stripTags(body)
        var utterances: [Utterance] = []
        for rawLine in body.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = splitLine(line)
            let startsSpeaker = parts.prefix.contains { "-–—".contains($0) }
            if startsSpeaker || utterances.isEmpty {
                utterances.append(parts)
            } else if var last = utterances.popLast() {
                // A line with no dash after a dashed line continues that speaker. Without any dash at all the whole cue is one sentence.
                last.core += (last.core.isEmpty ? "" : " ") + parts.core
                last.suffix = parts.suffix
                utterances.append(last)
            }
        }
        return ParsedCue(leadingTags: leading, italic: italic, utterances: utterances)
    }

    /// The lines with their italic wrappers removed when every non-empty line is one whole italic piece, else nil.
    private static func italicLines(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count > 1 else { return nil }
        var inner: [String] = []
        for line in lines {
            let lower = line.lowercased()
            guard lower.hasPrefix("<i>"), lower.hasSuffix("</i>"), lower.components(separatedBy: "<i>").count == 2, lower.components(separatedBy: "</i>").count == 2 else { return nil }
            inner.append(String(line.dropFirst(3).dropLast(4)))
        }
        return inner.joined(separator: "\n")
    }

    private static let leadingSet: Set<Character> = [" ", "\t", "-", "–", "—", "♪", "♫", "♬", "♩", "#"]
    private static let trailingSet: Set<Character> = [" ", "\t", "♪", "♫", "♬", "♩", "#"]
    private static let pairs: [Character: Character] = ["[": "]", "(": ")", "{": "}"]

    /// "- [door slams] ♪" is prefix "- [", words "door slams", suffix "] ♪".
    static func splitLine(_ line: String) -> Utterance {
        var chars = Array(line)
        var prefix = ""
        while let first = chars.first, leadingSet.contains(first) { prefix.append(first); chars.removeFirst() }
        var suffix = ""
        while let last = chars.last, trailingSet.contains(last) { suffix.insert(last, at: suffix.startIndex); chars.removeLast() }
        if let open = chars.first, let close = pairs[open], chars.last == close, chars.count >= 2,
           !chars.dropFirst().dropLast().contains(close), !chars.dropFirst().dropLast().contains(open) {
            prefix.append(open)
            suffix.insert(close, at: suffix.startIndex)
            chars = Array(chars.dropFirst().dropLast())
        }
        return Utterance(prefix: prefix, core: String(chars).trimmingCharacters(in: .whitespaces), suffix: suffix)
    }

    /// Removes HTML-like tags (<i>, <b>, <font color=...>) and ASS overrides ({\i1}) from the text.
    static func stripTags(_ text: String) -> String {
        var out = ""
        var index = text.startIndex
        // Each closing character is searched for only while there can still be one, so a flood of openers stays quick.
        var angleCloses = true, braceCloses = true
        while index < text.endIndex {
            let c = text[index]
            // Whether it is a tag shows from how it starts, so the end is only looked for after that.
            if c == "<", angleCloses, isTag(text[text.index(after: index)...]) {
                if let close = text[index...].firstIndex(of: ">") {
                    index = text.index(after: close)
                    continue
                }
                angleCloses = false
            }
            if c == "{", braceCloses, text[text.index(after: index)...].hasPrefix("\\") {
                if let close = text[index...].firstIndex(of: "}") {
                    index = text.index(after: close)
                    continue
                }
                braceCloses = false
            }
            out.append(c)
            index = text.index(after: index)
        }
        return out
    }

    private static func isTag(_ inner: Substring) -> Bool {
        var body = inner
        if body.hasPrefix("/") { body = body.dropFirst() }
        guard let first = body.first, first.isLetter else { return false }
        // No tag name is longer than this.
        let name = body.prefix(8).prefix { $0.isLetter || $0.isNumber }.lowercased()
        return ["i", "b", "u", "s", "em", "strong", "font", "c", "v", "lang", "ruby", "rt", "br"].contains(name)
    }

    // MARK: Order and batches

    /// The unit numbers in the order to translate them: from the unit being shown at `playhead` to the end, then the ones before it.
    func order(from playhead: Double) -> [Int] {
        guard let firstAhead = units.firstIndex(where: { $0.start + 0.0 >= playhead - 0.001 || cues[$0.members.last!.cue].end > playhead }) else { return units.map(\.id) }
        return Array(firstAhead..<units.count) + Array(0..<firstAhead)
    }

    // MARK: Putting translations back

    struct Assembled: Equatable, Sendable {
        /// The cues that are complete, in order: same times as the source, translated text.
        var cues: [Int: TranslatableCue]
        /// Units whose translation could not be shared over their cues (too few words); these need to be translated cue by cue.
        var needsPieces: [Int]
    }

    /// The finished cues for the units translated so far. `texts[unitID]` is the translation of one unit; `pieces[member]` (keyed
    /// "unit.member") holds a translation of one part of a split sentence made on its own.
    func assemble(texts: [Int: String], pieces: [String: String] = [:]) -> Assembled {
        var done: [Int: [Int: String]] = [:]     // cue -> utterance -> translated core
        var needs: [Int] = []
        for unit in units {
            if unit.members.count == 1 {
                if let t = texts[unit.id] ?? pieces["\(unit.id).0"] { done[unit.members[0].cue, default: [:]][unit.members[0].utterance] = t }
                continue
            }
            if let whole = texts[unit.id] {
                if let parts = Self.share(whole, weights: unit.members.map(\.weight)) {
                    for (member, part) in zip(unit.members, parts) { done[member.cue, default: [:]][member.utterance] = part }
                    continue
                }
                needs.append(unit.id)
            }
            for (i, member) in unit.members.enumerated() {
                if let t = pieces["\(unit.id).\(i)"] { done[member.cue, default: [:]][member.utterance] = t }
            }
        }
        var out: [Int: TranslatableCue] = [:]
        for (index, cue) in cues.enumerated() {
            let parsed = self.parsed[index]
            guard !parsed.utterances.isEmpty else { out[index] = cue; continue }
            var lines: [String] = []
            var complete = true
            for (u, utterance) in parsed.utterances.enumerated() {
                if utterance.isTranslatable {
                    guard let t = done[index]?[u] else { complete = false; break }
                    lines.append(utterance.prefix + t + utterance.suffix)
                } else {
                    lines.append(utterance.prefix + utterance.core + utterance.suffix)
                }
            }
            guard complete else { continue }
            var text = lines.joined(separator: "\n")
            if parsed.italic { text = "<i>" + text + "</i>" }
            out[index] = TranslatableCue(start: cue.start, end: cue.end, text: parsed.leadingTags + text)
        }
        // Cues with nothing to translate (music, numbers) belong to the result from the start.
        return Assembled(cues: out, needsPieces: needs)
    }

    /// The pieces of a split sentence that must be translated on their own: (unit, member index, text).
    func pieceRequests(for unitIDs: [Int]) -> [(unit: Int, member: Int, text: String)] {
        var out: [(Int, Int, String)] = []
        for id in unitIDs {
            let unit = units[id]
            for (i, member) in unit.members.enumerated() {
                out.append((id, i, parsed[member.cue].utterances[member.utterance].core))
            }
        }
        return out
    }

    // MARK: Sharing a translation over several cues

    /// Cuts `text` into `weights.count` non-empty parts, each about as long as its weight says, at word boundaries (at each character when the
    /// text has no spaces, as in Japanese or Chinese), preferring a cut after a comma or other mark. Nil when there are fewer pieces than parts.
    static func share(_ text: String, weights: [Int]) -> [String]? {
        let parts = weights.count
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard parts > 0 else { return [] }
        guard parts > 1 else { return clean.isEmpty ? nil : [clean] }
        let words = clean.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let spaced = words.count >= parts
        // Text with too few words is cut at each character only when it is written without spaces (Japanese, Chinese, Thai); a short
        // European sentence is never cut inside a word.
        guard spaced || isMostlyUnspacedScript(clean) else { return nil }
        // Without spaces the cut falls between words as the system finds them, or between characters when it finds too few.
        var tokens: [String] = spaced ? words : unspacedWords(clean.filter { !$0.isWhitespace })
        if !spaced, tokens.count < parts { tokens = clean.filter { !$0.isWhitespace }.map { String($0) } }
        guard tokens.count >= parts else { return nil }
        let joiner = spaced ? " " : ""
        // Character position after each token.
        var position = [0]
        for token in tokens { position.append(position.last! + token.count + (spaced ? 1 : 0)) }
        let total = Double(position.last!)
        let weightTotal = Double(max(1, weights.reduce(0, +)))
        var cuts: [Int] = []                         // token index where each part after the first starts
        var cumulative = 0
        var previous = 0
        for i in 0..<(parts - 1) {
            cumulative += weights[i]
            let ideal = total * Double(cumulative) / weightTotal
            let lowest = previous + 1
            let highest = tokens.count - (parts - 1 - i)
            var best = lowest
            var bestScore = Double.infinity
            for boundary in lowest...max(lowest, highest) where boundary <= tokens.count - 1 {
                var score = abs(Double(position[boundary]) - ideal)
                if let last = tokens[boundary - 1].last, ",;:.!?、。，！？；：…".contains(last) { score -= total * 0.06 }
                if score < bestScore { bestScore = score; best = boundary }
            }
            cuts.append(best)
            previous = best
        }
        var out: [String] = []
        var start = 0
        for cut in cuts + [tokens.count] {
            out.append(tokens[start..<cut].joined(separator: joiner))
            start = cut
        }
        return out.allSatisfy({ !$0.isEmpty }) ? out : nil
    }

    /// The words of a text written without spaces (Japanese, Chinese, Thai) as the system's tokenizer finds them, with the punctuation around a
    /// word kept with the word before it. The pieces always join back to exactly the text.
    private static func unspacedWords(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var starts: [String.Index] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            starts.append(range.lowerBound)
            return true
        }
        guard !starts.isEmpty else { return [text] }
        starts[0] = text.startIndex
        var out: [String] = []
        for (i, start) in starts.enumerated() { out.append(String(text[start..<(i + 1 < starts.count ? starts[i + 1] : text.endIndex)])) }
        return out
    }

    /// More than half of the letters belong to a script written without spaces between words.
    static func isMostlyUnspacedScript(_ text: String) -> Bool {
        var unspaced = 0, letters = 0
        for scalar in text.unicodeScalars where CharacterSet.letters.contains(scalar) {
            letters += 1
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xAC00...0xD7AF, 0x0E00...0x0E7F, 0x0E80...0x0EFF, 0x1780...0x17FF, 0x20000...0x2FA1F: unspaced += 1
            default: break
            }
        }
        return letters > 0 && unspaced * 2 > letters
    }

    // MARK: Identity of a source track

    /// A short code for the exact lines of a source track: the same cues give the same code, any change gives another one.
    static func fingerprint(of cues: [TranslatableCue]) -> String {
        var hasher = SHA256()
        for cue in cues {
            hasher.update(data: Data(String(format: "%.2f|%.2f|%@\n", cue.start, min(cue.end, 9_999_999), cue.text).utf8))
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
