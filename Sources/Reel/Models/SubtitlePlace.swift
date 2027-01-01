import Foundation

/// Where the author of a line put it: ordinary lines at the bottom, and those of {\an7} to {\an9} or {\a5} to {\a7}, of an ASS style with alignment 7 to 9 and
/// of a WebVTT "line" near the top at the top. Left and right stay centered.
enum SubtitlePlace: Equatable {
    case bottom, middle, top

    /// The number of the numpad (\an, and the styles of an ASS file): 1 to 3 at the bottom, 4 to 6 in the middle, 7 to 9 at the top.
    private static func numpad(_ n: Int) -> SubtitlePlace? {
        switch n {
        case 1...3: .bottom
        case 4...6: .middle
        case 7...9: .top
        default: nil
        }
    }

    /// The older numbering (\a, and the styles of an SSA file): 1 to 3 at the bottom, 5 to 7 at the top, 9 to 11 in the middle.
    private static func legacy(_ n: Int) -> SubtitlePlace? {
        switch n {
        case 1...3: .bottom
        case 5...7: .top
        case 9...11: .middle
        default: nil
        }
    }

    /// The first alignment tag of the override blocks in `text`, as the renderers of ASS take it; nil when there is none.
    static func ofTags(in text: String) -> SubtitlePlace? {
        guard text.contains("\\a") else { return nil }
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            var block = rest[open..<close]
            while let at = block.range(of: "\\a") {
                block = block[at.upperBound...]
                // (Not \alpha: a number must follow at once.)
                let isNumpad = block.first == "n"
                let digits = (isNumpad ? block.dropFirst() : block).prefix { $0.isASCII && $0.isNumber }
                if let n = Int(digits), let place = isNumpad ? numpad(n) : legacy(n) { return place }
            }
            rest = rest[rest.index(after: close)...]
        }
        return nil
    }

    /// The styles of an ASS or SSA header by their names.
    static func ofStyles(inHeader header: String) -> [String: SubtitlePlace] {
        var places: [String: SubtitlePlace] = [:]
        var older = false, columns: [String] = [], inStyles = false
        for raw in header.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inStyles = line.lowercased().hasSuffix("styles]")
                older = line.lowercased() == "[v4 styles]"
            } else if inStyles, line.hasPrefix("Format:") {
                columns = line.dropFirst(7).split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } else if inStyles, line.hasPrefix("Style:") {
                let values = line.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                guard let name = columns.firstIndex(of: "name"), let alignment = columns.firstIndex(of: "alignment"), values.indices.contains(name),
                      values.indices.contains(alignment), let n = Int(values[alignment]) else { continue }
                places[styleName(values[name])] = (older ? legacy(n) : numpad(n)) ?? .bottom
            }
        }
        return places
    }

    /// The name of the style of an event line as FFmpeg's decoders give it ("ReadOrder,Layer,Style,…").
    static func styleName(ofASSLine line: String) -> String {
        let fields = line.split(separator: ",", maxSplits: 4, omittingEmptySubsequences: false)
        let at = line.hasPrefix("Dialogue:") ? 3 : 2
        return fields.indices.contains(at) ? styleName(String(fields[at])) : ""
    }

    private static func styleName(_ name: String) -> String { String(name.trimmingCharacters(in: .whitespaces).drop { $0 == "*" }) }

    /// The settings of a WebVTT cue: "line:0" and "line:" up to 30 percent are at the top.
    static func ofWebVTT(settings: String) -> SubtitlePlace {
        for setting in settings.split(whereSeparator: \.isWhitespace) where setting.hasPrefix("line:") {
            let value = setting.dropFirst(5).prefix { $0 != "," }
            if value == "0" { return .top }
            if value.hasSuffix("%"), let percent = Double(value.dropLast()), percent >= 0, percent <= 30 { return .top }
        }
        return .bottom
    }
}
