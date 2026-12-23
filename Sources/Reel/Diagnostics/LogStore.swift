import CFFmpeg
import Foundation
import os

/// How serious a log line is. A viewer set to a level shows that level and everything more serious.
enum LogLevel: Int, CaseIterable, Comparable, Sendable {
    case error, warning, info, debug

    static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }

    /// The picker's words.
    var label: String {
        switch self {
        case .error: "Errors"
        case .warning: "Warnings"
        case .info: "Info"
        case .debug: "Debug"
        }
    }

    /// One short word per line ("ERROR", "WARN", "INFO", "DEBUG").
    var tag: String {
        switch self {
        case .error: "ERROR"
        case .warning: "WARN"
        case .info: "INFO"
        case .debug: "DEBUG"
        }
    }

    /// FFmpeg's levels: 0 panic, 8 fatal, 16 error, 24 warning, 32 info, 40 verbose, 48 debug, 56 trace.
    static func fromFFmpeg(_ level: Int32) -> LogLevel {
        switch level {
        case ..<17: .error
        case 17...24: .warning
        case 25...32: .info
        default: .debug
        }
    }

    /// The FFmpeg level that lets this level's lines through.
    var ffmpegLevel: Int32 {
        switch self {
        case .error: Int32(AV_LOG_ERROR)
        case .warning: Int32(AV_LOG_WARNING)
        case .info: Int32(AV_LOG_INFO)
        case .debug: Int32(AV_LOG_DEBUG)
        }
    }
}

struct LogLine: Identifiable, Equatable, Sendable {
    /// Counts up for the life of the process, so a line keeps its identity while older ones fall out of the ring.
    let id: Int
    let time: Date
    let level: LogLevel
    let subsystem: String
    let message: String
}

/// The app's messages and FFmpeg's, in a fixed-size ring (the oldest line falls out when it is full, so it never grows).
///
/// Recording is cheap and takes a lock for a few instructions; nothing here runs on a timer. FFmpeg's own level stays at
/// Warnings (what the app has always logged) until a viewer asks for more with `setViewerLevel`, so a closed log window costs nothing
/// beyond the rare warning line.
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    /// Lines kept.
    static let capacity = 4000
    /// The longest message kept; longer ones are cut with an ellipsis.
    static let maxMessageLength = 600

    private var lock = os_unfair_lock()
    private var ring: [LogLine?]
    private var head = 0          // index of the oldest line
    private var filled = 0
    private var nextID = 0
    private var changeCount = 0
    private var droppedLines = 0

    init(capacity: Int = LogStore.capacity) {
        ring = Array(repeating: nil, count: max(1, capacity))
    }

    var capacity: Int { ring.count }

    /// Bumps with every change, so a viewer knows whether anything is new without copying the lines.
    var generation: Int { withLock { changeCount } }
    var count: Int { withLock { filled } }
    /// Lines that fell out of the ring since the last `clear`.
    var dropped: Int { withLock { droppedLines } }

    private func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    func record(_ level: LogLevel, _ subsystem: String, _ message: String, at time: Date = Date()) {
        // Whatever a message quotes (FFmpeg writes the address it opens), a login or a secret query value never reaches the log window or the report.
        let safe = NetworkSource.mayHoldSecrets(message) ? NetworkSource.redactLogLine(message) : message
        let text = safe.count > Self.maxMessageLength ? String(safe.prefix(Self.maxMessageLength)) + "…" : safe
        withLock {
            let line = LogLine(id: nextID, time: time, level: level, subsystem: subsystem, message: text)
            nextID += 1
            if filled < ring.count {
                ring[(head + filled) % ring.count] = line
                filled += 1
            } else {
                ring[head] = line
                head = (head + 1) % ring.count
                droppedLines += 1
            }
            changeCount += 1
        }
    }

    /// Oldest first.
    func snapshot() -> [LogLine] {
        withLock { (0..<filled).compactMap { ring[(head + $0) % ring.count] } }
    }

    func clear() {
        withLock {
            for i in ring.indices { ring[i] = nil }
            head = 0
            filled = 0
            droppedLines = 0
            changeCount += 1
        }
    }

    // MARK: FFmpeg

    private static let installOnce: Void = {
        // FFmpeg has one log callback, and this is the only one Reel installs: the stderr line, the reconnect count and the log all come from here.
        reel_log_install { level, subsystem, message in
            guard let message else { return }
            let text = String(cString: message)
            // Said on the thread that is reading the stream, which is how the count finds its stream (ReconnectLog).
            if level <= AV_LOG_WARNING, text.contains("Will reconnect") { ReconnectLog.bump() }
            let name = subsystem.map { String(cString: $0) } ?? "ffmpeg"
            // FFmpeg's messages can quote an address; a login or token in it must not reach the terminal or the system's logs.
            fputs("[\(name)] \(NetworkSource.mayHoldSecrets(text) ? NetworkSource.redactLogLine(text) : text)\n", stderr)
            guard !LogStore.isQuietThread else { return }
            LogStore.shared.record(LogLevel.fromFFmpeg(level), "FFmpeg/" + name, text)
        }
    }()

    private static let quietKey = "reel.log.quiet"

    /// Whether the calling thread asked for FFmpeg's messages to be left out of the log (bulk header reads of files the owner never opened).
    static var isQuietThread: Bool { Thread.current.threadDictionary[quietKey] != nil }

    /// Runs `body` with FFmpeg's messages from this thread dropped. Other threads, and playback, are not affected.
    static func quietly<T>(_ body: () -> T) -> T {
        let previous = Thread.current.threadDictionary[quietKey]
        Thread.current.threadDictionary[quietKey] = true
        defer { if let previous { Thread.current.threadDictionary[quietKey] = previous } else { Thread.current.threadDictionary.removeObject(forKey: quietKey) } }
        return body()
    }

    /// Starts collecting FFmpeg's messages (once). FFmpeg's level is left where it is.
    static func installFFmpegCapture() { _ = installOnce }

    /// FFmpeg lines of `level` and more serious ones are produced while a viewer shows that level; never less than Warnings.
    static func setViewerLevel(_ level: LogLevel?) {
        let wanted = max(level ?? .warning, .warning)
        reel_configure_logging(wanted.ffmpegLevel)
    }
}

/// The app's own notices ("Dolby audio falls back to PCM"): one line each, with a subsystem.
enum ReelLog {
    static func error(_ subsystem: String, _ message: String) { LogStore.shared.record(.error, subsystem, message) }
    static func warning(_ subsystem: String, _ message: String) { LogStore.shared.record(.warning, subsystem, message) }
    static func info(_ subsystem: String, _ message: String) { LogStore.shared.record(.info, subsystem, message) }
    static func debug(_ subsystem: String, _ message: String) { LogStore.shared.record(.debug, subsystem, message) }

    /// Which part of the app a notice came from, read from its words ("Reel: video renderer failed" is Video).
    static func subsystem(forNotice text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("audio") || lower.contains("dolby audio") { return "Audio" }
        if lower.contains("video") || lower.contains("videotoolbox") || lower.contains("dolby vision") { return "Video" }
        if lower.contains("thread") || lower.contains("feeder") || lower.contains("session") { return "Engine" }
        return "App"
    }
}

/// The app's `NSLog` calls land in the log window too. This shadows Foundation's function inside the module (same signature, the
/// module's own declaration wins), so the call sites stay as they are; the message still goes to the system log first, as before.
func NSLog(_ format: String, _ args: CVarArg...) {
    let message = withVaList(args) { NSString(format: format, arguments: $0) as String }
    Foundation.NSLog("%@", message)
    var text = message
    if text.hasPrefix("Reel: ") { text.removeFirst(6) }
    ReelLog.warning(ReelLog.subsystem(forNotice: text), text)
}

/// Keeps file names out of log lines: a path shows only its last component, a web address only its host. The Debug level shows
/// everything as written.
enum LogRedaction {
    private static let quotedPath = try! NSRegularExpression(pattern: #"(['"])(/[^'"\n]*)\1"#)
    private static let webAddress = try! NSRegularExpression(pattern: #"\b([a-zA-Z][a-zA-Z0-9+.-]*)://([^/\s'"?#]*)[^\s'"]*"#)
    private static let barePath = try! NSRegularExpression(pattern: #"(?<![\w/.:~-])/(?:[^\s/'"]+/)+([^\s'"]*)"#)
    private static let homePath = try! NSRegularExpression(pattern: #"(?<![\w/.:~-])~/(?:[^\s/'"]+/)*([^\s'"]*)"#)

    static func reducePaths(_ text: String) -> String {
        guard text.contains("/") else { return text }
        var result = text
        // Quoted paths may hold spaces: they end at the closing quote.
        result = replace(quotedPath, in: result) { match, string in
            let quote = string.substring(match.range(at: 1))
            let path = string.substring(match.range(at: 2))
            return quote + lastComponent(path) + quote
        }
        // Web addresses keep the scheme and host (the part that says what failed), never the path or the query (tokens live there).
        result = replace(webAddress, in: result) { match, string in
            let scheme = string.substring(match.range(at: 1))
            let host = string.substring(match.range(at: 2))
            let whole = string.substring(match.range)
            return scheme == "file" ? lastComponent(whole) : "\(scheme)://\(host)/…"
        }
        result = replace(barePath, in: result) { match, string in string.substring(match.range(at: 1)) }
        result = replace(homePath, in: result) { match, string in string.substring(match.range(at: 1)) }
        return result
    }

    private static func lastComponent(_ path: String) -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with make: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += make(match, ns)
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }
}

private extension NSString {
    func substring(_ range: NSRange) -> String { range.location == NSNotFound ? "" : substring(with: range) }
}

/// What the log window shows and copies: the lines at or above a level, matching a search, as text.
enum LogFormat {
    /// The part of a subsystem name before a slash ("FFmpeg/matroska,webm" is in the family "FFmpeg").
    static func family(of subsystem: String) -> String {
        subsystem.firstIndex(of: "/").map { String(subsystem[..<$0]) } ?? subsystem
    }

    /// The families present in `lines`, sorted, for the subsystem menu.
    static func families(in lines: [LogLine]) -> [String] {
        Array(Set(lines.map { family(of: $0.subsystem) })).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// `subsystem` is a family ("FFmpeg" matches every "FFmpeg/…" line) or a full name; nil shows every subsystem.
    static func filter(_ lines: [LogLine], level: LogLevel, subsystem: String? = nil, query: String) -> [LogLine] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return lines.filter { line in
            guard line.level <= level else { return false }
            if let subsystem, line.subsystem != subsystem, family(of: line.subsystem) != subsystem { return false }
            if needle.isEmpty { return true }
            return line.message.localizedCaseInsensitiveContains(needle) || line.subsystem.localizedCaseInsensitiveContains(needle)
        }
    }

    static func message(of line: LogLine, level: LogLevel) -> String {
        level == .debug ? line.message : LogRedaction.reducePaths(line.message)
    }

    static func time(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        return String(format: "%02d:%02d:%02d.%03d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, (c.nanosecond ?? 0) / 1_000_000)
    }

    static func text(_ line: LogLine, level: LogLevel) -> String {
        "\(time(line.time))  \(line.level.tag.padding(toLength: 5, withPad: " ", startingAt: 0))  \(line.subsystem)  \(message(of: line, level: level))"
    }

    static func text(_ lines: [LogLine], level: LogLevel) -> String {
        lines.map { text($0, level: level) }.joined(separator: "\n")
    }
}
