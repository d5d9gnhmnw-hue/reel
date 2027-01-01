import Foundation

/// Text subtitle files that FFmpeg's readers do not take as they are. Each is rewritten from its decoded text into a form they do take.
enum SubtitleRepairs {
    // MARK: SubRip

    private static let timing = #"^\s*-?\d+:\d{1,2}:\d{1,2}([,.]\d+)?\s*-->"#
    private static func isTiming(_ line: Substring) -> Bool { line.contains("-->") && line.range(of: timing, options: .regularExpression) != nil }
    private static func isNumber(_ line: Substring) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t.allSatisfy { $0.isASCII && $0.isNumber }
    }
    /// FFmpeg's reader takes a line that begins with a number for the number of a block, whatever follows ("1.", "2)", "3 #"), but not "1:".
    private static func startsWithNumber(_ line: Substring) -> Bool { line.range(of: #"^\s*\+?[0-9]+(?![0-9:])"#, options: .regularExpression) != nil }
    /// The number of a block that stands alone in its line: "2", "2.", "2)" or "2:".
    private static func blockNumber(_ line: Substring) -> Int? {
        let t = line.trimmingCharacters(in: .whitespaces), digits = t.last.map { ".):".contains($0) } == true ? t.dropLast() : t[...]
        return isNumber(digits) ? Int(digits) : nil
    }
    private static func lines(_ text: String) -> [Substring] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if let first = lines.first, first.hasPrefix("\u{FEFF}") { lines[0] = first.dropFirst() }
        return lines
    }

    /// An SRT with text before its first number, or without numbers, written out in the usual way. Nil for a file that starts as it should (it is read as it
    /// is), for another format under this name and for one without any timing.
    static func subRip(_ text: String) -> String? {
        let all = lines(text)
        let filled = all.indices.filter { !all[$0].allSatisfy(\.isWhitespace) }
        guard let first = filled.first, !all[first].hasPrefix("WEBVTT") else { return nil }
        if startsWithNumber(all[first]), filled.count > 1, isTiming(all[filled[1]]) { return nil }
        let starts = all.indices.filter { isTiming(all[$0]) }
        guard !starts.isEmpty else { return nil }
        var out = ""
        for (number, start) in starts.enumerated() {
            let next = number + 1 < starts.count ? starts[number + 1] : all.count
            var said = all[(start + 1)..<next].filter { !$0.allSatisfy(\.isWhitespace) }
            // The number of the block after this one stands right above its times, alone or as the next one in order. Any other number is said.
            if next < all.count, next - 1 > start, let count = blockNumber(all[next - 1]),
               next - 2 <= start || all[next - 2].allSatisfy(\.isWhitespace) || count == number + 2 { said.removeLast() }
            out += "\(number + 1)\n\(all[start])\n\(said.joined(separator: "\n"))\n\n"
        }
        return out
    }

    // MARK: MPL2

    /// "[123][456]text", times in tenths of a second.
    private static let mpl2Line = try! NSRegularExpression(pattern: #"^\s*\[(\d{1,9})\]\[(\d{0,9})\](.*)$"#)

    private static func mpl2(line: Substring) -> (start: Int, end: Int?, text: String)? {
        let line = String(line), range = NSRange(line.startIndex..., in: line)
        guard let match = mpl2Line.firstMatch(in: line, range: range), let a = Range(match.range(at: 1), in: line), let b = Range(match.range(at: 2), in: line),
              let c = Range(match.range(at: 3), in: line), let start = Int(line[a]) else { return nil }
        return (start, Int(line[b]), String(line[c]))
    }

    static func isMPL2(_ text: String) -> Bool {
        lines(text).first { !$0.allSatisfy(\.isWhitespace) }.map { mpl2(line: $0) != nil } ?? false
    }

    /// An MPL2 file as SRT: "|" begins a new row, and a row that begins with "/" is in italics. Nil for any other text.
    static func mpl2AsSubRip(_ text: String) -> String? {
        guard isMPL2(text) else { return nil }
        let events = lines(text).compactMap { mpl2(line: $0) }
        func stamp(_ tenths: Int) -> String { String(format: "%02d:%02d:%02d,%03d", tenths / 36_000, tenths / 600 % 60, tenths / 10 % 60, tenths % 10 * 100) }
        var out = ""
        for (number, event) in events.enumerated() {
            // (A line without an end stays until the next one, two seconds at the end.)
            let end = event.end ?? (number + 1 < events.count ? events[number + 1].start : event.start + 20)
            let rows = event.text.split(separator: "|").map { row in row.hasPrefix("/") ? "<i>\(row.dropFirst())</i>" : String(row) }
            out += "\(number + 1)\n\(stamp(event.start)) --> \(stamp(end))\n\(rows.joined(separator: "\n"))\n\n"
        }
        return out
    }

    // MARK: SAMI

    /// One of the languages of a SAMI file: the class its paragraphs carry.
    struct SamiLanguage: Equatable {
        var className: String
        var language: String?
    }

    private static func captures(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    private static let paragraphClass = #"<P\b[^>]*?\bClass\s*=\s*["']?([A-Za-z0-9_-]+)"#

    /// The languages of a SAMI file in the order in which they first speak; empty unless its style sheet names at least two different ones.
    static func samiLanguages(_ text: String) -> [SamiLanguage] {
        var declared: [String: String] = [:]
        for found in captures(#"\.([A-Za-z0-9_-]+)\s*\{[^}]*?\blang\s*:\s*([A-Za-z]{2,3}(?:-[A-Za-z0-9]+)*)"#, in: text) { declared[found[0].lowercased()] = found[1] }
        guard Set(declared.values.map { $0.lowercased() }).count > 1 else { return [] }
        var seen = Set<String>(), languages: [SamiLanguage] = []
        for found in captures(paragraphClass, in: text) {
            let name = found[0].lowercased()
            guard let language = declared[name], !seen.contains(name) else { continue }
            seen.insert(name)
            languages.append(SamiLanguage(className: found[0], language: LanguageCodes.normalize(language)))
        }
        return Set(languages.map(\.language)).count > 1 ? languages : []
    }

    /// The file with the paragraphs of one of `languages` only; the moments that speak of the others alone go with them (they would end its lines).
    static func sami(_ text: String, only wanted: SamiLanguage, of languages: [SamiLanguage]) -> String {
        let others = Set(languages.map { $0.className.lowercased() }).subtracting([wanted.className.lowercased()])
        func split(_ text: String, before tag: String) -> [Substring] {
            var parts: [Substring] = [], from = text.startIndex, search = text.startIndex
            while let at = text.range(of: tag, options: [.regularExpression, .caseInsensitive], range: search..<text.endIndex) {
                parts.append(text[from..<at.lowerBound])
                from = at.lowerBound
                search = at.upperBound
            }
            parts.append(text[from...])
            return parts
        }
        var out = ""
        for (index, moment) in split(text, before: #"<SYNC\b"#).enumerated() {
            guard index > 0 else { out += moment; continue }
            let parts = split(String(moment), before: #"<P\b"#)
            let kept = parts.dropFirst().filter { part in !(captures(paragraphClass, in: String(part)).first.map { others.contains($0[0].lowercased()) } ?? false) }
            if parts.count > 1, kept.isEmpty { continue }
            out += parts[0] + kept.joined()
        }
        return out + "\n</BODY></SAMI>\n"
    }
}
