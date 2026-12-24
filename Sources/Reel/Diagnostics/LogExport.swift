import SwiftUI

/// What Export Log… writes: the diagnostic header, then the lines the window shows (at the chosen level, subsystem and search), limited to
/// how far back the owner asked. File names stay out unless the owner ticks "Include file names", and web addresses never carry their
/// tokens: user names, passwords, query strings and fragments are cut in every case.
enum LogExport {
    enum Range: String, CaseIterable, Identifiable {
        case all, lastHour, lastTenMinutes
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: "Everything in the log"
            case .lastHour: "The last hour"
            case .lastTenMinutes: "The last 10 minutes"
            }
        }
        var seconds: TimeInterval? {
            switch self {
            case .all: nil
            case .lastHour: 3600
            case .lastTenMinutes: 600
            }
        }
    }

    static func text(lines: [LogLine], level: LogLevel, subsystem: String?, query: String, range: Range, includeFileNames: Bool, header: String, now: Date) -> String {
        var chosen = LogFormat.filter(lines, level: level, subsystem: subsystem, query: query)
        if let seconds = range.seconds { chosen = chosen.filter { now.timeIntervalSince($0.time) <= seconds } }
        var out = header.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
        var detail = "Log export: \(chosen.count) lines, level \(level.label)"
        if let subsystem { detail += ", subsystem \(subsystem)" }
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { detail += ", search \"\(query)\"" }
        detail += ", \(range.label.lowercased()), file names \(includeFileNames ? "included" : "left out")"
        out += detail + "\n\n"
        for line in chosen {
            let message = includeFileNames ? LogRedaction.redactAddressSecrets(line.message) : LogRedaction.withoutFileNames(line.message)
            out += "\(LogFormat.time(line.time))  \(line.level.tag.padding(toLength: 5, withPad: " ", startingAt: 0))  \(line.subsystem)  \(message)\n"
        }
        return out
    }
}

extension LogRedaction {
    /// A quoted path, to the last such quote in the line: an apostrophe in a name ("Nobody's Film.mkv") does not end it.
    private static let quotedPath = try! NSRegularExpression(pattern: #"(['"])/[^\n]*\1"#)
    private static let quotedName = try! NSRegularExpression(pattern: #"(['"])([^'"\n]*\.[A-Za-z0-9]{1,5}|/[^'"\n]*)\1"#)
    private static let anyPath = try! NSRegularExpression(pattern: #"(?<![\w:/])(?:~|\.{1,2})?/(?:[^\s'"/]+/)*[^\s'"/]*"#)
    private static let mediaToken = try! NSRegularExpression(pattern: #"(?<![^\s'"/()\[\]])[^\s'"/()\[\]]{1,120}\.(?:mkv|mp4|m4v|mov|avi|webm|ts|m2ts|mts|wmv|flv|ogv|mpg|mpeg|mp3|m4a|flac|wav|ogg|oga|opus|aac|ac3|dts|srt|ass|ssa|vtt|sub|idx|cue|lrc)\b"#, options: .caseInsensitive)

    /// What an exported log says when the owner did not tick "Include file names": web addresses keep only scheme and host, and every path, quoted name
    /// and word that ends in a media or subtitle extension becomes "<file>". Best effort for free text: of a name with spaces and no quotes around it
    /// only the last word goes, so a line that is to be recorded quotes its names or leaves them out (`withoutName`).
    static func withoutFileNames(_ text: String) -> String {
        guard text.contains("/") || text.contains(".") else { return text }
        var result = redactAddressSecrets(text)
        // Web addresses: host only.
        result = replaceAll(webAddressForExport, in: result) { match, string in
            let scheme = string.substring(with: match.range(at: 1)), host = string.substring(with: match.range(at: 2))
            return scheme == "file" ? "<file>" : "\(scheme)://\(host)/…"
        }
        result = replaceAll(quotedPath, in: result) { match, string in "\(string.substring(with: match.range(at: 1)))<file>\(string.substring(with: match.range(at: 1)))" }
        result = replaceAll(quotedName, in: result) { match, string in "\(string.substring(with: match.range(at: 1)))<file>\(string.substring(with: match.range(at: 1)))" }
        result = replaceAll(anyPath, in: result) { _, _ in "<file>" }
        result = replaceAll(mediaToken, in: result) { _, _ in "<file>" }
        return result
    }

    /// A system error's own text without the folder and the name of `file` (and of a file named after it), so that the code stays readable.
    static func withoutName(of file: URL, in text: String) -> String {
        let folder = file.deletingLastPathComponent(), stem = file.deletingPathExtension().lastPathComponent
        var result = text
        // The system writes the names of the file and of its folder in curly quotes: “Movies”.
        for part in [file.path, folder.path, file.lastPathComponent, stem, "“\(folder.lastPathComponent)”"] where part.count > 3 { result = result.replacingOccurrences(of: part, with: "<file>") }
        return result
    }

    private static let webAddressForExport = try! NSRegularExpression(pattern: #"\b([a-zA-Z][a-zA-Z0-9+.-]*)://(?:[^/\s'"@]*@)?([^/\s'"?#]*)[^\s'"]*"#)

    private static func replaceAll(_ regex: NSRegularExpression, in text: String, with make: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += make(match, ns)
            cursor = match.range.location + match.range.length
        }
        return out + ns.substring(from: cursor)
    }

    private static let address = try! NSRegularExpression(pattern: #"\b([a-zA-Z][a-zA-Z0-9+.-]*)://(?:[^/\s'"@]*@)?([^/\s'"?#]*)([^\s'"?#]*)(?:[?#][^\s'"]*)?"#)

    /// Web addresses with their secrets cut: no user name or password before the host, no query string, no fragment. The path stays.
    static func redactAddressSecrets(_ text: String) -> String {
        guard text.contains("://") else { return text }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in address.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let scheme = ns.substring(with: match.range(at: 1))
            let host = ns.substring(with: match.range(at: 2))
            let path = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3))
            let whole = ns.substring(with: match.range)
            let hadSecret = whole.contains("?") || whole.contains("#") || whole.dropFirst(scheme.count + 3).prefix(while: { $0 != "/" }).contains("@")
            out += "\(scheme)://\(host)\(path)\(hadSecret ? "…" : "")"
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }
}

/// The two choices of the export panel.
@MainActor
final class LogExportChoices {
    var range: LogExport.Range = .all
    var includeFileNames = false
}

struct LogExportAccessory: View {
    let choices: LogExportChoices
    @State private var range: LogExport.Range = .all
    @State private var includeFileNames = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Include", selection: $range) {
                ForEach(LogExport.Range.allCases) { Text($0.label).tag($0) }
            }
            .hdrControl()
            .frame(width: 330)
            .onChange(of: range) { _, value in choices.range = value }
            Toggle("Include file names", isOn: $includeFileNames)
                .onChange(of: includeFileNames) { _, value in choices.includeFileNames = value }
        }
        .padding(8)
        .frame(width: 420, alignment: .leading)
    }
}
