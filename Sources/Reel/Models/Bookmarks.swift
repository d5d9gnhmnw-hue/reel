import CryptoKit
import Foundation

// Bookmarks and Go to Time: the pure parts (no player, no windows). A bookmark is a moment in one video with an optional short name; the list of a
// video is kept in time order, never longer than `BookmarkList.perVideoLimit`, and stored under a code for the video (a hash, never its name or
// path).

/// One marked moment.
struct Bookmark: Codable, Equatable, Identifiable, Sendable {
    var time: Double
    /// Nil: the bookmark has no name of its own and is shown by its time.
    var name: String?

    /// Bookmarks closer than `BookmarkList.minimumGap` seconds are the same place, so a millisecond is a fine identity.
    var id: Int { time.isFinite ? Int((min(max(0, time), TimeFormatting.maximumSeconds) * 1000).rounded()) : 0 }

    /// "0:42:10 — Name", or "0:42:10" alone.
    var title: String {
        let clock = TimeFormatting.clock(time, forceHours: true)
        guard let name, !name.isEmpty else { return clock }
        return "\(clock) — \(name)"
    }

    /// For VoiceOver and the hover preview: the name, or the time when it has none.
    var shownName: String { (name?.isEmpty == false ? name : nil) ?? TimeFormatting.clock(time, forceHours: true) }
}

enum BookmarkList {
    /// Most bookmarks kept for one video.
    static let perVideoLimit = 100
    /// Two bookmarks this close are one place.
    static let minimumGap = 1.0
    /// Longest name kept (a bookmark is a short note).
    static let nameLimit = 60
    /// Remove Bookmark takes the bookmark at the playhead or at most this long before it.
    static let removeWindow = 30.0
    /// Next Bookmark ignores one this close after the playhead (the one just jumped to); Previous Bookmark goes to the one before when the playhead
    /// is within this long after a bookmark.
    static let nearThreshold = 1.0

    enum AddOutcome: Equatable {
        case added(Bookmark)
        /// A bookmark was already there: it keeps its place, and takes the new name when one was given.
        case existing(Bookmark)
        case full
    }

    /// A name as it is kept: control characters and line breaks gone, runs of space made one, cut at `nameLimit`; nil when nothing is left.
    static func cleanName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
        let words = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > nameLimit ? String(words.prefix(nameLimit)).trimmingCharacters(in: .whitespaces) : words
    }

    /// A list as it can be trusted: finite times of zero or more (and inside the video once its length is known), in time order, one per place,
    /// cleaned names, no more than the limit. Anything read from storage goes through this first.
    static func normalized(_ raw: [Bookmark], duration: Double = 0) -> [Bookmark] {
        let known = duration.isFinite && duration > 0
        var items = raw.compactMap { item -> Bookmark? in
            guard item.time.isFinite else { return nil }
            let t = min(known ? min(max(0, item.time), duration) : max(0, item.time), TimeFormatting.maximumSeconds)
            return Bookmark(time: (t * 1000).rounded() / 1000, name: cleanName(item.name))
        }
        items = items.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
        var out: [Bookmark] = []
        for item in items {
            if let last = out.last, item.time - last.time < minimumGap {
                if last.name == nil, item.name != nil { out[out.count - 1].name = item.name }
                continue
            }
            out.append(item)
        }
        return Array(out.prefix(perVideoLimit))
    }

    /// The list with a bookmark added at `time` (clamped into the video).
    static func adding(time: Double, name: String?, to list: [Bookmark], duration: Double) -> (list: [Bookmark], outcome: AddOutcome) {
        guard time.isFinite else { return (list, .full) }
        let t = duration.isFinite && duration > 0 ? min(max(0, time), duration) : max(0, time)
        let rounded = (t * 1000).rounded() / 1000
        // The name box is offered the time when the moment has no chapter title: keeping it would show "0:42:10 — 0:42:10".
        let clean = cleanName(name).flatMap { $0 == TimeFormatting.clock(t, forceHours: true) || $0 == TimeFormatting.clock(rounded, forceHours: true) ? nil : $0 }
        if let index = list.firstIndex(where: { abs($0.time - rounded) < minimumGap }) {
            var out = list
            if let clean { out[index].name = clean }
            return (out, .existing(out[index]))
        }
        guard list.count < perVideoLimit else { return (list, .full) }
        let bookmark = Bookmark(time: rounded, name: clean)
        return (normalized(list + [bookmark], duration: duration), .added(bookmark))
    }

    /// The first bookmark after the playhead.
    static func next(after time: Double, in list: [Bookmark]) -> Bookmark? {
        list.first { $0.time > time + 0.5 }
    }

    /// The last bookmark before the playhead; right after a bookmark (within a second) it is the one before that.
    static func previous(before time: Double, in list: [Bookmark]) -> Bookmark? {
        list.last { $0.time < time - nearThreshold }
    }

    /// The bookmark at the playhead or just before it (at most `removeWindow` seconds), for Remove Bookmark.
    static func atOrBefore(_ time: Double, in list: [Bookmark]) -> Bookmark? {
        guard let found = list.last(where: { $0.time <= time + 0.5 }), time - found.time <= removeWindow else { return nil }
        return found
    }

    /// The bookmark within `tolerance` seconds of `time` (the closest), for the hover preview.
    static func near(_ time: Double, tolerance: Double, in list: [Bookmark]) -> Bookmark? {
        list.filter { abs($0.time - time) <= tolerance }.min { abs($0.time - time) < abs($1.time - time) }
    }

    /// The name offered when asking for one: the chapter's title when the playhead is inside a named chapter, otherwise the time.
    static func defaultName(at time: Double, chapters: [ChapterInfo]) -> String {
        if let index = ChapterList.index(at: time, in: chapters), let title = chapters[index].title, !title.isEmpty { return cleanName(title) ?? TimeFormatting.clock(time, forceHours: true) }
        return TimeFormatting.clock(time, forceHours: true)
    }

    /// x of each bookmark on a track `width` points wide, thinned so markers never sit closer than `minimumGap` points.
    static func markerPositions(_ list: [Bookmark], duration: Double, width: Double, minimumGap: Double = 5) -> [(x: Double, bookmark: Bookmark)] {
        guard duration > 0, width > 0 else { return [] }
        var out: [(Double, Bookmark)] = []
        var last = -Double.infinity
        for item in list {
            let x = width * min(1, max(0, item.time / duration))
            if x - last >= minimumGap { out.append((x, item)); last = x }
        }
        return out
    }
}

// MARK: - Time typed by the viewer

/// What Go to Time understands: `1:23:45`, `83:45`, `5025` (seconds), `1h23m`, `1h23m45s`, `90s`, `1.5m`, and a leading `+` or `-` for a jump from where
/// the playhead is.
enum TimeExpression: Equatable {
    case absolute(Double)
    case relative(Double)

    /// Longest text looked at (nothing sensible is longer).
    static let maximumLength = 24

    static func parse(_ text: String) -> TimeExpression? {
        var s = fold(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard !s.isEmpty, s.count <= maximumLength else { return nil }
        var sign = 0.0
        if let first = s.first, first == "+" || first == "-" || first == "−" {
            sign = first == "+" ? 1 : -1
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty, let seconds = seconds(in: s), seconds.isFinite, seconds <= TimeFormatting.maximumSeconds else { return nil }
        return sign == 0 ? .absolute(seconds) : .relative(sign * seconds)
    }

    /// What was typed with another keyboard: full-width forms (１２：３０), digits of other scripts (١٢٣, १२३) and a decimal comma (1,5m) become the plain
    /// ASCII forms the parser knows. A comma counts as the decimal point only when it is the only one and there is no point.
    static func fold(_ text: String) -> String {
        var out = ""
        for scalar in text.precomposedStringWithCompatibilityMapping.unicodeScalars {
            if scalar.properties.numericType == .decimal, let value = scalar.properties.numericValue, value >= 0, value <= 9 {
                out.append(String(Int(value)))
            } else if scalar == "\u{066B}" || scalar == "\u{060C}" {
                out.append(",")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        if out.filter({ $0 == "," }).count == 1, !out.contains(".") { out = out.replacingOccurrences(of: ",", with: ".") }
        return out
    }

    private static func seconds(in s: String) -> Double? {
        if s.contains(":") { return clockSeconds(s) }
        if s.contains(where: { "hms".contains($0) }) { return unitSeconds(s) }
        return number(s)
    }

    /// A plain non-negative number: digits with at most one point.
    private static func number(_ s: String) -> Double? {
        guard !s.isEmpty, s.count <= 12, s.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }), s.filter({ $0 == "." }).count <= 1, s.contains(where: \.isNumber) else { return nil }
        return Double(s)
    }

    /// `h:mm:ss`, `m:ss` (the first part may be more than 59), seconds may have a fraction; the later parts are two digits at most and below 60.
    private static func clockSeconds(_ s: String) -> Double? {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (i, part) in parts.enumerated() {
            guard let value = number(part) else { return nil }
            if i > 0 {
                guard value < 60, part.split(separator: ".").first.map({ $0.count <= 2 }) ?? false else { return nil }
                if i < parts.count - 1, part.contains(".") { return nil }
            } else if part.contains(".") { return nil }
            total = total * 60 + value
        }
        return total
    }

    /// `1h23m45s`, `1h`, `23m`, `90s`, `1.5m`: each unit at most once, in order, a number before each.
    private static func unitSeconds(_ s: String) -> Double? {
        var total = 0.0
        var number = ""
        var lastRank = 0
        let ranks: [Character: (Int, Double)] = ["h": (1, 3600), "m": (2, 60), "s": (3, 1)]
        for ch in s {
            if ch.isASCII, ch.isNumber || ch == "." { number.append(ch); continue }
            if ch == " " { continue }
            guard let (rank, factor) = ranks[ch], rank > lastRank, let value = Self.number(number) else { return nil }
            total += value * factor
            lastRank = rank
            number = ""
        }
        // A trailing bare number after units ("1h30") is minutes after an hour, seconds after minutes: left out on purpose, it is ambiguous.
        return number.isEmpty && lastRank > 0 ? total : nil
    }

    /// Where this goes from `current` in a video of `duration` seconds (0 when the length is not known): never before the start or after the end.
    func target(from current: Double, duration: Double) -> Double {
        let raw: Double
        switch self {
        case .absolute(let t): raw = t
        case .relative(let d): raw = (current.isFinite ? current : 0) + d
        }
        guard raw.isFinite else { return 0 }
        let clamped = max(0, raw)
        return duration.isFinite && duration > 0 ? min(clamped, duration) : clamped
    }

    /// The one-line hint under the field.
    static let hint = "Try 1:23:45, 83:45, 5025, 1h23m or +30"
    static let invalidHint = "Not a time. Try 1:23:45, 83:45 or 1h23m"
}

// MARK: - Storage

/// The bookmarks of every video, kept in the app's own settings (in memory for tests and debug runs) under a code for the video. A video's list is
/// replaced whole; the videos are kept in the order they were last changed and the oldest are dropped beyond `videoLimit`.
@MainActor
struct BookmarkStore {
    /// Most videos remembered.
    static let videoLimit = 100
    /// Largest stored list that is read, in bytes.
    static let largestList = 256 * 1024

    let defaults: UserDefaults
    private let dataKey = "bookmarks"
    private let orderKey = "bookmarksOrder"

    init(defaults: UserDefaults) { self.defaults = defaults }

    private var all: [String: Data] { defaults.dictionary(forKey: dataKey) as? [String: Data] ?? [:] }

    var videoCount: Int { all.count }

    func load(key: String, duration: Double = 0) -> [Bookmark] {
        // A list of a hundred short names is a few kilobytes; anything far bigger is damaged, and decoding it would hold up the window.
        guard let data = all[key], data.count <= Self.largestList, let list = try? JSONDecoder().decode([Bookmark].self, from: data) else { return [] }
        return BookmarkList.normalized(list, duration: duration)
    }

    /// Stores `list` for the video (an empty list forgets the video).
    func save(_ list: [Bookmark], key: String) {
        var map = all
        var order = defaults.stringArray(forKey: orderKey) ?? []
        let clean = BookmarkList.normalized(list)
        if clean.isEmpty {
            map.removeValue(forKey: key)
            order.removeAll { $0 == key }
        } else if let data = try? JSONEncoder().encode(clean) {
            Preferences.insertCapped(key: key, value: data, into: &map, order: &order, cap: Self.videoLimit)
        }
        defaults.set(map, forKey: dataKey)
        defaults.set(order, forKey: orderKey)
    }

    /// A code for a video that is not a file on this Mac: a hash of its address (the address itself is never stored).
    nonisolated static func key(forAddress url: URL) -> String {
        let digest = SHA256.hash(data: Data("reel-bookmarks-address|\(stableAddress(url))".utf8))
        return "u" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Query parts that change from one visit to the next (a signature, an expiry, a session token); they say who may watch, not what is watched.
    private nonisolated static let volatileParameters: Set<String> = ["token", "access_token", "auth", "auth_token", "authorization", "signature", "sig", "expires", "expire",
                                                                      "expiry", "exp", "policy", "key-pair-id", "hdnts", "hmac"]

    /// The address without what changes between visits: no fragment, no signing parameters, the rest in a fixed order.
    nonisolated static func stableAddress(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.queryItems != nil else { return url.absoluteString }
        parts.fragment = nil
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        let kept = (parts.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return !volatileParameters.contains(name) && !name.hasPrefix("x-amz-") && !name.hasPrefix("x-goog-")
        }.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.string ?? url.absoluteString
    }

    /// The code for a video: a hash of a file's size and three samples of its content (it survives renaming and moving), or of a network address.
    /// Nil for something that has no identity (an unreadable file). Reads a few kilobytes of a file: call it off the main thread.
    nonisolated static func key(for url: URL) -> String? {
        if !url.isFileURL { return url.scheme == nil ? nil : key(forAddress: url) }
        return GeneratedSubtitleStore.key(for: url).map(key(forFileCode:))
    }

    nonisolated static func key(forFileCode code: String) -> String {
        let digest = SHA256.hash(data: Data("reel-bookmarks-file|\(code)".utf8))
        return "f" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Export

enum BookmarkExport {
    /// A chapters-style text file (the format of OGM chapter files: `CHAPTER01=00:42:10.000` and `CHAPTER01NAME=…`), or CSV when `csv` is true.
    static func text(_ list: [Bookmark], csv: Bool) -> String {
        if csv {
            var lines = ["Time,Seconds,Name"]
            for item in list {
                let name = spreadsheetText(item.name ?? "").replacingOccurrences(of: "\"", with: "\"\"")
                lines.append("\(TimeFormatting.clock(item.time, forceHours: true)),\(String(format: "%.3f", item.time)),\"\(name)\"")
            }
            return lines.joined(separator: "\n") + "\n"
        }
        var lines: [String] = []
        for (i, item) in list.enumerated() {
            let n = String(format: "%02d", i + 1)
            lines.append("CHAPTER\(n)=\(stamp(item.time))")
            lines.append("CHAPTER\(n)NAME=\(item.name ?? TimeFormatting.clock(item.time, forceHours: true))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A name as a spreadsheet cell that is text and nothing else: a name can come from a chapter title inside a video, and a cell that begins like a
    /// formula would be worked out by the spreadsheet that opens the file. An apostrophe in front is the spreadsheets' own sign for "this is text".
    static func spreadsheetText(_ name: String) -> String {
        guard let first = name.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return name }
        return "'" + name
    }

    /// 00:42:10.000
    static func stamp(_ seconds: Double) -> String {
        let ms = Int((min(max(0, seconds), TimeFormatting.maximumSeconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}
