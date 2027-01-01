import CoreGraphics
import Foundation

/// One subtitle event: text, or bitmaps positioned on a canvas the size of the video.
struct SubtitleCue: Identifiable, Equatable {
    struct Bitmap: Equatable {
        let image: CGImage
        /// Position and size on `canvasSize` (top-left origin).
        let rect: CGRect

        static func == (a: Bitmap, b: Bitmap) -> Bool { a.image === b.image && a.rect == b.rect }
    }

    let id = UUID()
    var start: Double
    /// `.infinity` until a later cue or clear event closes it.
    var end: Double
    /// `end` is where a later page or clear event was, not a length of its own: one that lies between the two ends it sooner.
    fileprivate(set) var endIsEvent = false
    var text: String?
    var bitmaps: [Bitmap] = []
    var canvasSize: CGSize?
    /// Closed captions only: the text as runs with the colors, italics and underline the broadcaster asked for (nil: plain text).
    var runs: [CaptionRun]? = nil
    /// A styled (ASS) line that was put at its own place in the picture: a sign, or one syllable of a song.
    var isPlaced = false
    /// The edge of the picture the author put the line at.
    var place = SubtitlePlace.bottom

    var isClear: Bool { (text ?? "").isEmpty && bitmaps.isEmpty }
    var isBitmap: Bool { !bitmaps.isEmpty }

    fileprivate func showsSamePictures(as other: SubtitleCue) -> Bool {
        bitmaps.elementsEqual(other.bitmaps) { $0.rect == $1.rect && $0.image.width == $1.image.width && $0.image.height == $1.image.height }
    }

    static func clear(at time: Double) -> SubtitleCue {
        SubtitleCue(start: time, end: time, text: nil)
    }

    func contains(_ time: Double) -> Bool { time >= start && time < end }
}

/// Thread-safe, time-ordered store of cues. Decoders add as they go; the UI asks
/// what is on screen at a time.
final class SubtitleTrack {
    private var cues: [SubtitleCue] = []
    private let lock = NSLock()

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return cues.count
    }

    var all: [SubtitleCue] {
        lock.lock(); defer { lock.unlock() }
        return cues
    }

    /// Goes up by one whenever the cues change (added, closed, removed), so a reader can tell cheaply whether to read `all` again.
    var revision: Int {
        lock.lock(); defer { lock.unlock() }
        return changes
    }
    private var changes = 0

    /// Cues still waiting for a clear event to end them (bitmap subtitles work this way).
    private var openEndedCount = 0
    /// Longest finished cue, and earliest start among cues still open: how far back a lookup must reach.
    private var longestFiniteSpan = 0.0
    private var earliestOpenStart = Double.infinity
    /// When pictures were taken off the screen. Two readers of one file hand their pages over in any order, so a page can come after its end.
    private var clears: [Double] = []
    /// Without a picture there is none to end sooner: a track of text with many clear events (captions) is not searched for one.
    private var holdsPictures = false
    /// A feature film has a few thousand cues; anything beyond this is garbage in.
    static let maximumCues = 500_000
    static let maximumCuesPerStart = 1_000

    func add(_ incoming: [SubtitleCue]) {
        guard !incoming.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        changes += 1
        for cue in incoming {
            // The same page from another reader of the file: its picture is another object at the same place.
            if cue.isBitmap, cues[insertionIndex(before: cue.start)..<insertionIndex(after: cue.start)].contains(where: { $0.showsSamePictures(as: cue) }) { continue }
            // A new bitmap cue or an explicit clear closes anything still open-ended. Those are
            // the most recent cues, so the walk back from the end is short.
            if (cue.isClear || cue.isBitmap) && openEndedCount > 0 {
                var i = cues.count - 1
                while i >= 0 && openEndedCount > 0 {
                    // A clear stamped at the very instant a cue starts belongs to the page before it (after a seek the two can be read in either order).
                    if cues[i].end == .infinity && (cue.isClear ? cues[i].start < cue.start : cues[i].start <= cue.start) {
                        cues[i].end = cue.start
                        cues[i].endIsEvent = true
                        longestFiniteSpan = max(longestFiniteSpan, cues[i].end - cues[i].start)
                        openEndedCount -= 1
                        if openEndedCount == 0 { earliestOpenStart = .infinity }
                    }
                    i -= 1
                }
            }
            // The page before may have been ended by something later that came first.
            if holdsPictures, cue.isClear || cue.isBitmap, let page = cues[..<insertionIndex(before: cue.start)].lastIndex(where: \.isBitmap), cues[page].endIsEvent, cues[page].end > cue.start {
                cues[page].end = cue.start
            }
            if cue.isClear {
                let at = clears.lastIndex { $0 <= cue.start }.map { $0 + 1 } ?? 0
                if at == 0 || clears[at - 1] < cue.start { clears.insert(cue.start, at: at) }
                continue
            }
            // A camera or a station left on for days: the oldest quarter of the finished lines makes room for what is said now.
            if cues.count >= Self.maximumCues {
                var left = Self.maximumCues / 4
                cues.removeAll { guard left > 0, $0.end != .infinity else { return false }; left -= 1; return true }
                guard cues.count < Self.maximumCues else { continue }
            }
            let at = insertionIndex(after: cue.start)
            // Duplicates (re-decoded after a seek) share the start time and sit just before `at`.
            var j = at - 1
            var isDuplicate = false
            // No real file shows a thousand lines at one instant, and comparing each with all before it would hold up the window.
            if j >= Self.maximumCuesPerStart - 1, cues[j - (Self.maximumCuesPerStart - 1)].start == cue.start { continue }
            while j >= 0 && cues[j].start == cue.start {
                if cues[j].text == cue.text && cues[j].bitmaps == cue.bitmaps && cues[j].place == cue.place {
                    isDuplicate = true
                    // The first read may not have reached the cue's end (it stays open until something closes it); a read that knows the end closes it.
                    if cues[j].end == .infinity, cue.end.isFinite, cue.end > cue.start {
                        cues[j].end = cue.end
                        longestFiniteSpan = max(longestFiniteSpan, cue.end - cue.start)
                        openEndedCount = max(0, openEndedCount - 1)
                        earliestOpenStart = openEndedCount == 0 ? .infinity : cues.filter { $0.end == .infinity }.map(\.start).min() ?? .infinity
                    }
                    break
                }
                j -= 1
            }
            if isDuplicate { continue }
            var cue = cue
            // What ends this page may be here already.
            if cue.isBitmap, cue.end == .infinity, let end = [cues[at...].first(where: \.isBitmap)?.start, clears.first { $0 > cue.start }].compactMap({ $0 }).min() {
                cue.end = end
                cue.endIsEvent = true
            }
            cues.insert(cue, at: at)
            if cue.isBitmap { holdsPictures = true }
            if cue.end == .infinity {
                openEndedCount += 1
                earliestOpenStart = min(earliestOpenStart, cue.start)
            } else {
                longestFiniteSpan = max(longestFiniteSpan, cue.end - cue.start)
            }
        }
    }

    /// First index whose cue does not start before `time`.
    private func insertionIndex(before time: Double) -> Int {
        var i = insertionIndex(after: time)
        while i > 0, cues[i - 1].start == time { i -= 1 }
        return i
    }

    /// First index whose cue starts after `time` (binary search; the array stays sorted by start).
    private func insertionIndex(after time: Double) -> Int {
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Picture cues hold a full image each: the ones long gone are let go, so a long film or a live channel does not keep them all.
    func dropPictures(endedBefore time: Double) {
        lock.lock(); defer { lock.unlock() }
        let before = cues.count
        cues.removeAll { $0.isBitmap && $0.end < time }
        clears.removeAll { $0 < time }
        if cues.count != before { changes += 1 }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        changes += 1
        cues.removeAll()
        clears.removeAll()
        holdsPictures = false
        openEndedCount = 0
        longestFiniteSpan = 0
        earliestOpenStart = .infinity
    }

    /// Forgets the cues nothing has ended yet (their decoder is about to forget them); finished cues stay. Returns when the newest of them started.
    @discardableResult
    func removeOpenCues() -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard openEndedCount > 0 else { return nil }
        let newest = cues.last { $0.end == .infinity }?.start
        changes += 1
        cues.removeAll { $0.end == .infinity }
        openEndedCount = 0
        earliestOpenStart = .infinity
        return newest
    }

    func cues(at time: Double) -> [SubtitleCue] {
        lock.lock(); defer { lock.unlock() }
        guard !cues.isEmpty else { return [] }
        // First cue starting after `time`, then walk back through the few that could still be showing.
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        var result: [SubtitleCue] = []
        var i = low - 1
        // Starts are sorted, so nothing earlier than the longest cue's reach (or an open cue's start) can still be showing.
        let floor = min(time - longestFiniteSpan, openEndedCount > 0 ? earliestOpenStart : .infinity)
        while i >= 0 && cues[i].start >= floor {
            if cues[i].contains(time) { result.append(cues[i]) }
            i -= 1
        }
        return Self.readable(result.reversed())
    }

    /// Placed lines are drawn as plain text like all others, one below the other. A few signs can be read that way; a song whose syllables are each placed
    /// by themselves would be a wall of text over the picture and the spoken line. So more than three placed lines are left out while somebody speaks, and
    /// more than six in any case.
    private static func readable(_ showing: [SubtitleCue]) -> [SubtitleCue] {
        guard showing.count > 3 else { return showing }
        let others = showing.filter { !$0.isPlaced }
        return showing.count - others.count > (others.isEmpty ? 6 : 3) ? others : showing
    }
}

/// Text handling for ASS/SSA event lines and simple markup.
enum SubtitleText {
    /// FFmpeg emits decoded ASS events as "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text"
    /// (or full "Dialogue:" lines). Returns the text with override tags stripped.
    static func plainText(fromASSLine line: String) -> String { read(assLine: line).text }

    /// The same, and whether the line says where in the picture it belongs (\pos, \move, \org).
    static func read(assLine line: String) -> (text: String, isPlaced: Bool) {
        var body = line
        var skip = 8
        if body.hasPrefix("Dialogue:") {
            body = String(body.dropFirst("Dialogue:".count))
            skip = 9
        }
        for _ in 0..<skip {
            guard let comma = body.firstIndex(of: ",") else { break }
            body = String(body[body.index(after: comma)...])
        }
        // ASS has no HTML tags: whatever sits in angle brackets here is the viewer's text ("<Name>: hello"). FFmpeg's SRT and
        // WebVTT readers already turned their real tags into override blocks before this line was made.
        let placed = body.contains("\\") && body.range(of: #"\{[^}]*\\(?:pos|move|org)\s*\("#, options: .regularExpression) != nil
        return (stripMarkup(body, htmlTags: false), placed)
    }

    /// Tags an HTML-flavored subtitle really has; in ASS text only these are removed, so "<Name>:" and "<tag>" stay.
    private static let knownTags = "</?(?:b|i|u|s|em|strong|strike|br|p|center|sup|sub|big|small|tt|ruby|rt|rp|font|c|v|lang|span|a|div)(?:[\\s.][^<>\\r\\n]*)?/?>"

    static func stripMarkup(_ text: String, htmlTags: Bool = true) -> String {
        var out = ""
        var drawing = false
        var rest = Substring(text)
        // Once no "}" is left, none is looked for again: a line full of "{" would otherwise be searched to its end once for each.
        var canClose = true
        while let ch = rest.first {
            var closing: Substring.Index?
            if ch == "{", canClose { closing = rest.firstIndex(of: "}"); canClose = closing != nil }
            if let close = closing {
                // Override block. `\p1` (or any nonzero number) starts vector-drawing mode, whose "text" is path
                // commands; `\p0` ends it. `\pos` and friends have no digit after the p, so they do not match.
                let block = rest[rest.index(after: rest.startIndex)..<close]
                var scan = block
                while let at = scan.range(of: "\\p") {
                    let digits = scan[at.upperBound...].prefix { $0.isASCII && $0.isNumber }
                    if !digits.isEmpty { drawing = digits.contains { $0 != "0" } }
                    scan = scan[at.upperBound...]
                }
                rest = rest[rest.index(after: close)...]
                continue
            }
            if !drawing { out.append(ch) }
            rest = rest.dropFirst()
        }
        out = out.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: "\u{00A0}")
        // Only things shaped like tags: "<i>", "</font>", "<font color=...>". A bare "<3" or "x < y" is text.
        out = out.replacingOccurrences(of: htmlTags ? "</?[A-Za-z][^>]*>" : knownTags, with: "", options: [.regularExpression, .caseInsensitive])
        // &amp; last, so "&amp;lt;" reads "&lt;" rather than "<".
        out = out.replacingOccurrences(of: "&nbsp;", with: "\u{00A0}").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
