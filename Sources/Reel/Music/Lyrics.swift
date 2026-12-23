import Foundation

/// Lyrics in the .lrc format (and the same text stored in a file's lyrics tag): "[mm:ss.xx] line", several stamps per line,
/// "[offset:±ms]", enhanced "<mm:ss.xx>" word stamps (dropped), header tags like [ar:], [ti:], [al:]. Text with no stamps at all
/// is plain lyrics: shown as a scrolling page instead of line by line.
struct Lyrics: Equatable {
    struct Line: Equatable { var time: Double; var text: String }

    var lines: [Line]
    /// True when at least one line carries a time.
    var isSynced: Bool
    /// The plain text for a page (stamps removed), one line per row.
    var plain: String

    static let maxCharacters = 200_000

    static func parse(_ raw: String) -> Lyrics {
        let text = String(raw.prefix(maxCharacters))
        var offset = 0.0
        var lines: [Line] = []
        var plainRows: [String] = []
        let stamp = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
        let word = try! NSRegularExpression(pattern: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#)
        let header = try! NSRegularExpression(pattern: #"^\[([A-Za-z#]+):(.*)\]\s*$"#)
        for row in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            let line = String(row)
            let range = NSRange(line.startIndex..., in: line)
            let matches = stamp.matches(in: line, range: range)
            if matches.isEmpty {
                if let h = header.firstMatch(in: line, range: range), let key = Range(h.range(at: 1), in: line), let value = Range(h.range(at: 2), in: line) {
                    if line[key].lowercased() == "offset", let ms = Double(line[value].trimmingCharacters(in: .whitespaces)) { offset = ms / 1000 }
                    continue
                }
                plainRows.append(line.trimmingCharacters(in: .whitespaces))
                continue
            }
            // Text is what follows the last stamp at the start of the line.
            let lastEnd = matches.last.flatMap { Range($0.range, in: line)?.upperBound } ?? line.startIndex
            var body = String(line[lastEnd...])
            body = word.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "").trimmingCharacters(in: .whitespaces)
            for match in matches {
                guard let m = Range(match.range(at: 1), in: line), let s = Range(match.range(at: 2), in: line),
                      let minutes = Double(line[m]), let seconds = Double(line[s]) else { continue }
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound, let f = Range(match.range(at: 3), in: line) {
                    let digits = String(line[f])
                    fraction = (Double(digits) ?? 0) / pow(10, Double(digits.count))
                }
                lines.append(Line(time: minutes * 60 + seconds + fraction, text: body))
            }
            plainRows.append(body)
        }
        let synced = !lines.isEmpty
        // The offset tag moves every stamp: a positive value shows the lines earlier.
        lines = lines.map { Line(time: max(0, $0.time - offset), text: $0.text) }
        lines.sort { $0.time < $1.time }
        var page = plainRows.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        while page.contains("\n\n\n") { page = page.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return Lyrics(lines: lines, isSynced: synced, plain: page)
    }

    /// One cue per line, each lasting until the next line starts (the last for `lastDuration`, and no line longer than `maxDuration`).
    /// Empty lines are instrumental breaks: they end the line before and show nothing.
    func cues(lastDuration: Double = 6, maxDuration: Double = 20, trackDuration: Double? = nil) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for (i, line) in lines.enumerated() where !line.text.isEmpty {
            let next = i + 1 < lines.count ? lines[i + 1].time : nil
            var end = next ?? (line.time + lastDuration)
            end = min(end, line.time + maxDuration)
            if let trackDuration { end = min(end, max(line.time + 0.5, trackDuration)) }
            cues.append(SubtitleCue(start: line.time, end: max(end, line.time + 0.5), text: line.text))
        }
        return cues
    }

    /// Index of the line that is current at `time` (the last one that has started and has text), nil before the first.
    func currentLine(at time: Double) -> Int? {
        var found: Int?
        for (i, line) in lines.enumerated() { if line.time <= time + 0.01 { found = i } else { break } }
        guard let found else { return nil }
        return lines[found].text.isEmpty ? nil : found
    }
}
