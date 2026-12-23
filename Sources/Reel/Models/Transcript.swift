import Foundation

/// One line of the transcript panel: a subtitle cue as plain text with its start and end time on the video's own clock
/// (the subtitle delay is not applied here; callers add it).
struct TranscriptLine: Identifiable, Equatable, Sendable {
    /// Position in the list; stable while the list only grows at the end or is replaced as a whole.
    let id: Int
    var start: Double
    var end: Double
    /// The text with markup removed and line breaks turned into single spaces.
    var text: String
}

/// The text lines of a subtitle track, in time order, with the lookups the panel needs. Pure arithmetic and string matching:
/// the views only draw what this answers.
struct Transcript: Equatable, Sendable {
    private(set) var lines: [TranscriptLine]
    /// Folded text per line (case, accents and width removed), built when the first search needs it.
    private var folded: [String]?

    init(lines: [TranscriptLine] = []) { self.lines = lines }

    var isEmpty: Bool { lines.isEmpty }
    var count: Int { lines.count }

    // MARK: Building

    /// Text cues only (bitmaps and clear events are dropped), sorted by start, duplicates removed, markup stripped.
    static func build(from cues: [SubtitleCue]) -> Transcript {
        var out: [TranscriptLine] = []
        out.reserveCapacity(cues.count)
        var previousKey: String?
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            guard let raw = cue.text, !cue.isBitmap else { continue }
            let text = plain(raw)
            guard !text.isEmpty, cue.start.isFinite else { continue }
            let key = "\(cue.start)|\(text)"
            if key == previousKey { continue }
            previousKey = key
            let end = cue.end.isFinite && cue.end >= cue.start ? cue.end : (cue.end == .infinity ? .infinity : cue.start)
            out.append(TranscriptLine(id: out.count, start: max(0, cue.start), end: end, text: text))
        }
        return Transcript(lines: out)
    }

    /// Markup and line breaks out: "<i>Hi</i>\nthere" reads "Hi there". Text without markup is returned without any scan.
    static func plain(_ raw: String) -> String {
        var text = raw
        if text.contains(where: { "{<&\\".contains($0) }) { text = SubtitleText.stripMarkup(text, htmlTags: false) }
        if text.contains(where: \.isNewline) || text.contains("  ") {
            text = text.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Current line

    /// The line being spoken at `time` (the video clock minus the subtitle delay): the latest line that has started and not ended.
    /// Nil between lines.
    func activeIndex(at time: Double) -> Int? {
        guard let last = lastStartedIndex(at: time) else { return nil }
        // Lines are sorted by start; an earlier long line may still be running when a later short one is over.
        var i = last
        var steps = 0
        while i >= 0, steps < 64 {
            if time < lines[i].end { return i }
            i -= 1; steps += 1
        }
        return nil
    }

    /// The latest line that has started by `time`, whether or not it is over (what the panel keeps in view between lines).
    func lastStartedIndex(at time: Double) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }

    /// Where a click on `index` seeks: the line's start plus the subtitle delay (a delayed subtitle shows later), never before the start of the video.
    func seekTime(for index: Int, delay: Double, rate: Double = 1) -> Double? {
        guard lines.indices.contains(index) else { return nil }
        return max(0, lines[index].start * rate + delay)
    }

    // MARK: Search

    /// Text compared without case, accents (and Arabic vowel marks) or width differences.
    static func fold(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        guard folded.unicodeScalars.contains(where: isVowelMark) else { return folded }
        var scalars = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars where !isVowelMark(scalar) { scalars.append(scalar) }
        return String(scalars)
    }

    /// Arabic vowel and Quran marks and Hebrew points: written above or below the letters, and left out of everyday text, so a search
    /// without them must find the text with them (the system's diacritic option only knows the Latin ones).
    private static func isVowelMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7...0x06E8, 0x06EA...0x06ED: return true
        case 0x0591...0x05BD, 0x05BF, 0x05C1...0x05C2, 0x05C4...0x05C5, 0x05C7: return true
        default: return false
        }
    }

    private mutating func ensureFolded() {
        if folded == nil { folded = lines.map { Self.fold($0.text) } }
    }

    /// Indices of the lines that contain `query`, in order. A blank query matches nothing.
    mutating func matches(for query: String) -> [Int] {
        let needle = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        ensureFolded()
        guard let folded else { return [] }
        var result: [Int] = []
        let bytes = Array(needle.utf8)
        for (i, text) in folded.enumerated() where Self.contains(text, bytes) { result.append(i) }
        return result
    }

    /// Whether `text` holds the UTF-8 `needle`. Byte for byte on text that is already folded, so a waving hand finds the waving hand with a skin
    /// tone (String.contains compares whole characters, and the two are different characters) and nothing is a pattern.
    static func contains(_ text: String, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return false }
        var copy = text
        return copy.withUTF8 { haystack in
            guard haystack.count >= needle.count, let base = haystack.baseAddress else { return false }
            return needle.withUnsafeBufferPointer { memmem(base, haystack.count, $0.baseAddress, $0.count) != nil }
        }
    }

    /// The range of the first match of `query` in `text` (for drawing the highlight), found the same way.
    static func highlight(of query: String, in text: String) -> Range<String.Index>? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) { return range }
        // A match that only the vowel-mark folding found (Arabic, Hebrew): the whole line is the highlight.
        return contains(fold(text), Array(fold(needle).utf8)) ? text.startIndex..<text.endIndex : nil
    }

    /// The match after (or before) `index` in `matches`, wrapping around at the ends. With `from` nil, the first match at or after `anchor`.
    static func nextMatch(in matches: [Int], after index: Int?, anchor: Int, forward: Bool) -> Int? {
        guard !matches.isEmpty else { return nil }
        if let index, let position = matches.firstIndex(of: index) {
            let next = forward ? position + 1 : position - 1
            return matches[(next + matches.count) % matches.count]
        }
        if forward { return matches.first { $0 >= anchor } ?? matches.first }
        return matches.last { $0 <= anchor } ?? matches.last
    }

    // MARK: Appending

    /// Where a line of an older reading of the same track is now (lines may have arrived before it), found by its start and its text.
    func index(of line: TranscriptLine) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start < line.start { low = mid + 1 } else { high = mid }
        }
        var i = low
        while i < lines.count, lines[i].start == line.start {
            if lines[i].text == line.text { return i }
            i += 1
        }
        return nil
    }

    /// True when `other` holds the same lines as this one with more at the end (a track still being filled in): the view then keeps its scroll position.
    func isPrefix(of other: Transcript) -> Bool {
        guard lines.count <= other.lines.count else { return false }
        return lines.indices.allSatisfy { lines[$0].start == other.lines[$0].start && lines[$0].text == other.lines[$0].text }
    }

    // MARK: Text

    /// "0:01:12  Hello" per line; what Copy Transcript puts on the pasteboard.
    /// With a subtitle delay and speed in force the times are when the lines are shown (the same as where a click on a line jumps to).
    func plainText(withTimes: Bool, delay: Double = 0, rate: Double = 1) -> String {
        let speed = rate > 0 ? rate : 1
        return lines.map { line in withTimes ? "\(TimeFormatting.clock(max(0, line.start * speed + delay), forceHours: true))  \(line.text)" : line.text }.joined(separator: "\n")
    }
}

/// Whether the panel follows the playing line or has been scrolled away by hand. The clock is passed in, so tests drive time.
struct TranscriptFollow: Equatable, Sendable {
    /// How long after the last manual scroll the panel waits before it follows again.
    static let resumeDelay: TimeInterval = 4

    private(set) var pausedAt: TimeInterval?

    /// The viewer scrolled by hand (a drag, the wheel, a flick that is still coasting).
    mutating func userScrolled(at now: TimeInterval) { pausedAt = now }

    /// The Follow button.
    mutating func resume() { pausedAt = nil }

    /// Following, as of `now`; an elapsed pause turns itself off.
    mutating func isFollowing(at now: TimeInterval) -> Bool {
        guard let pausedAt else { return true }
        if now - pausedAt >= Self.resumeDelay { self.pausedAt = nil; return true }
        return false
    }

    /// Whether the Follow button is shown, without changing anything.
    func isPaused(at now: TimeInterval) -> Bool {
        guard let pausedAt else { return false }
        return now - pausedAt < Self.resumeDelay
    }
}

/// Which rows of a long transcript are alive in the view. The rows have one fixed height, so the rows in sight follow from the scroll offset by
/// arithmetic; only those (plus a buffer, rounded to whole steps so the set changes rarely) are built, and the rest of the height is padding.
/// A jump across 20,000 lines costs the same as one across 20.
enum TranscriptWindow {
    /// Rows kept above and below the ones in sight.
    static let buffer = 4
    /// The window's ends move in steps of this many rows.
    static let step = 2

    static func rows(offset: CGFloat, viewport: CGFloat, count: Int, rowHeight: CGFloat, inset: CGFloat) -> Range<Int> {
        guard count > 0, rowHeight > 0 else { return 0..<0 }
        let (top, height) = clamped(offset: offset, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset)
        let first = max(0, Int(((top - inset) / rowHeight).rounded(.down)))
        let last = max(first, Int(((top - inset + height) / rowHeight).rounded(.up)))
        let lower = min(count, max(0, first - buffer) / step * step)
        let upper = min(count, (last + buffer + step - 1) / step * step)
        return lower..<max(lower, upper)
    }

    /// The offset and viewport as finite numbers inside the list (a bad value from outside never reaches an integer conversion).
    private static func clamped(offset: CGFloat, viewport: CGFloat, count: Int, rowHeight: CGFloat, inset: CGFloat) -> (top: CGFloat, height: CGFloat) {
        let content = CGFloat(count) * rowHeight + 2 * inset
        let height = viewport.isFinite ? min(max(viewport, rowHeight * 8), max(content, rowHeight * 8)) : rowHeight * 8
        let top = min(max(0, offset.isFinite ? offset : 0), content)
        return (top, height)
    }

    /// The rows to build for a jump to `offset`, in the order of the frames they are built in, each holding the one before: the lines around the middle of
    /// the view (the one jumped to), then everything in sight, then the usual buffer. A new row costs about a millisecond, so building 20 of them in one
    /// update holds the main thread up longer than a frame; spread over three, no update does.
    static func stages(offset: CGFloat, viewport: CGFloat, count: Int, rowHeight: CGFloat, inset: CGFloat, focus: Int? = nil) -> [Range<Int>] {
        let full = rows(offset: offset, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset)
        guard !full.isEmpty else { return [full] }
        let (top, height) = clamped(offset: offset, viewport: viewport, count: count, rowHeight: rowHeight, inset: inset)
        // The line jumped to when it is known (near the ends of the list it is not at the middle of the view), else the middle row.
        let middle = focus ?? Int(((top - inset + height / 2) / rowHeight).rounded(.down))
        let first = max(0, Int(((top - inset) / rowHeight).rounded(.down)))
        let last = max(first, Int(((top - inset + height) / rowHeight).rounded(.up)))
        let centerLower = max(full.lowerBound, middle - 1)
        let center = centerLower..<max(centerLower, min(full.upperBound, middle + 2))
        let sightLower = max(full.lowerBound, first)
        let inSight = (center.isEmpty ? sightLower : min(center.lowerBound, sightLower))..<max(center.upperBound, min(full.upperBound, last + 1))
        var out: [Range<Int>] = []
        for stage in [center, inSight, full] where !stage.isEmpty && out.last != stage { out.append(stage) }
        return out.isEmpty ? [full] : out
    }
}

/// The bookkeeping of a jump that builds its rows over several frames (see `TranscriptWindow.stages`): whether one is under way, and which one is the
/// newest, so a jump that was overtaken stops applying its steps.
struct TranscriptStaging: Equatable, Sendable {
    private(set) var isStaging = false
    private(set) var token = 0

    /// A jump starts; returns its token.
    mutating func begin(stageCount: Int) -> Int {
        token += 1
        isStaging = stageCount > 1
        return token
    }

    func isCurrent(_ token: Int) -> Bool { self.token == token }

    /// The viewer scrolled by hand while the steps were still coming.
    mutating func cancel() { token += 1; isStaging = false }

    /// The jump with this token ran out of steps.
    mutating func finish(_ token: Int) { if self.token == token { isStaging = false } }
}

/// Why the panel has no list, in words for the empty state.
enum TranscriptEmptyReason: Equatable, Sendable, CaseIterable {
    /// Nothing is open.
    case noVideo
    /// The video has no subtitle track at all.
    case noSubtitles
    /// There are tracks but none is selected.
    case noneSelected
    /// The selected track is pictures (DVD, Blu-ray).
    case pictures
    /// The selected track's lines are not readable as text by Reel (the system player draws it).
    case notReadable
    /// A track that is still being made or is empty so far.
    case waiting

    var title: String {
        switch self {
        case .noVideo: "No Video Open"
        case .noSubtitles: "No Subtitles"
        case .noneSelected: "No Subtitle Track Selected"
        case .pictures: "Subtitles Are Pictures"
        case .notReadable: "Lines Not Available"
        case .waiting: "Waiting for the First Lines"
        }
    }

    var detail: String {
        switch self {
        case .noVideo: "Open a video to read its subtitles here."
        case .noSubtitles: "This video has no subtitles. Reel can write them from the sound, on your Mac."
        case .noneSelected: "Choose a track in the Subtitles menu to read it here."
        case .pictures: "This track is made of pictures, as on DVD and Blu-ray discs, so there is no text to list."
        case .notReadable: "The system player draws this track itself, so Reel cannot list its lines. Another text track can be listed."
        case .waiting: "Lines appear here as they are read or made."
        }
    }

    var offersGenerate: Bool { self == .noSubtitles }
}
