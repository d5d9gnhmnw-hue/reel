import Foundation

/// What a video's file name says about it: title, year, season and episode, and the release tags (resolution, source, codec, group).
/// Only the NAME is used, never the folder path, so nothing about where the file lives is ever sent anywhere.
struct ParsedReleaseName: Equatable, Sendable {
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var tags: [String] = []
    var isEpisode: Bool { season != nil && episode != nil }
}

enum ReleaseNameParser {
    private static let tagWords: Set<String> = [
        "480p", "576p", "720p", "1080p", "1080i", "2160p", "4k", "uhd", "hdr", "hdr10", "hdr10plus", "dv", "dovi", "sdr",
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "remux", "webrip", "web-dl", "webdl", "web", "hdtv", "dvdrip", "dvd", "dvdscr", "hdrip", "cam", "ts", "pdtv",
        "x264", "x265", "h264", "h265", "h.264", "h.265", "hevc", "avc", "xvid", "divx", "av1", "vp9", "10bit", "8bit",
        "aac", "ac3", "eac3", "dd5", "dd+", "dts", "dts-hd", "truehd", "atmos", "flac", "mp3", "opus", "5.1", "7.1", "2.0",
        "proper", "repack", "extended", "unrated", "remastered", "imax", "internal", "limited", "multi", "dual", "subbed", "dubbed",
        "amzn", "nf", "dsnp", "hmax", "hulu", "atvp", "pcok", "itunes",
    ]

    /// Parses "The.Show.S02E05.1080p.WEB-DL.x265-GROUP.mkv", "Movie Name (2019) [1080p].mp4", "Show - 1x05 - Title.avi" and the like.
    static func parse(fileName: String) -> ParsedReleaseName {
        var name = (fileName as NSString).deletingPathExtension
        // A name that is only an extension, or empty.
        if name.isEmpty { name = fileName }
        var tags: [String] = []
        // Bracketed groups are tags ("[1080p]", "[GROUP]"), unless they are a year.
        var year: Int?
        let bracket = try? NSRegularExpression(pattern: #"[\[\(\{]([^\]\)\}]{0,60})[\]\)\}]"#)
        let full = NSRange(name.startIndex..., in: name)
        for match in (bracket?.matches(in: name, range: full) ?? []).reversed() {
            guard let r = Range(match.range, in: name), let inner = Range(match.range(at: 1), in: name) else { continue }
            let text = String(name[inner]).trimmingCharacters(in: .whitespaces)
            if year == nil, text.count == 4, let y = Int(text), (1900...2100).contains(y) { year = y }
            else if !text.isEmpty { tags.insert(text, at: 0) }
            name.replaceSubrange(r, with: " ")
        }
        let separators = CharacterSet(charactersIn: "._")
        var words = name.components(separatedBy: separators).joined(separator: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Season and episode: S02E05, s2e5, 2x05, "Season 2 Episode 5".
        var season: Int?, episode: Int?
        var cut = words.count
        for (i, word) in words.enumerated() {
            if let (s, e) = seasonEpisode(word) { season = s; episode = e; cut = min(cut, i); break }
        }
        if season == nil {
            for i in 0..<words.count where words[i].lowercased() == "season" && i + 3 < words.count + 1 {
                if i + 3 < words.count, let s = Int(words[i + 1]), words[i + 2].lowercased() == "episode", let e = Int(words[i + 3]) { season = s; episode = e; cut = min(cut, i); break }
            }
        }
        // The title ends at the first release tag or the episode marker; a year just before that ends it earlier (the last year-like word wins,
        // so "Blade Runner 2049 2017" keeps 2049 in the title).
        var limit = cut
        for (i, word) in words.enumerated() where i > 0 && i < limit {
            if tagWords.contains(word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-"))) { limit = i }
        }
        if let yearIndex = (1..<max(1, limit)).last(where: { i in i < words.count && words[i].count == 4 && Int(words[i]).map { (1900...2100).contains($0) } == true }) {
            if year == nil { year = Int(words[yearIndex]) }
            cut = yearIndex
        } else {
            cut = limit
        }
        let rest = Array(words[min(cut, words.count)...])
        for word in rest {
            let lower = word.lowercased()
            if tagWords.contains(lower) || lower.hasPrefix("x26") || word.contains("-") { tags.append(word) }
            else if year == nil, word.count == 4, let y = Int(word), (1900...2100).contains(y) { year = y }
        }
        words = Array(words[..<min(cut, words.count)])
        // "Show - 1x05 - Title": a trailing dash left from the cut.
        while let last = words.last, last == "-" || last == "–" { words.removeLast() }
        let title = words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " -–"))
        return ParsedReleaseName(title: title.isEmpty ? (fileName as NSString).deletingPathExtension : title, year: year, season: season, episode: episode, tags: tags)
    }

    /// "S02E05", "s2e5", "S02E05E06" (first episode), "2x05".
    private static func seasonEpisode(_ word: String) -> (Int, Int)? {
        let lower = word.lowercased()
        if lower.hasPrefix("s"), let eIndex = lower.firstIndex(of: "e") {
            let s = lower[lower.index(after: lower.startIndex)..<eIndex]
            let tail = lower[lower.index(after: eIndex)...].prefix(while: \.isNumber)
            if !s.isEmpty, s.count <= 3, s.allSatisfy(\.isNumber), !tail.isEmpty, tail.count <= 4, let sn = Int(s), let en = Int(tail) { return (sn, en) }
        }
        if let x = lower.firstIndex(of: "x"), x != lower.startIndex {
            let s = lower[..<x], e = lower[lower.index(after: x)...]
            if s.count <= 2, e.count >= 2, e.count <= 3, s.allSatisfy(\.isNumber), e.allSatisfy(\.isNumber), let sn = Int(s), let en = Int(e) { return (sn, en) }
        }
        return nil
    }
}

/// The 64-bit "movie hash" OpenSubtitles identifies a video by: the file size plus the sum of the first and the last 64 KB read as 64-bit numbers.
/// It sees 128 KB of the file and its size, nothing else.
enum OpenSubtitlesHash {
    static let chunk = 65_536

    /// Sixteen hex digits, or nil for a file smaller than 64 KB (too small to hash) or one that cannot be read.
    static func hash(of url: URL) -> (hash: String, size: UInt64)? {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end >= UInt64(chunk) else { return nil }
        func sum(at offset: UInt64) -> UInt64? {
            guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.read(upToCount: chunk), data.count == chunk else { return nil }
            var total: UInt64 = 0
            data.withUnsafeBytes { raw in
                for i in 0..<(chunk / 8) { total = total &+ UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) }
            }
            return total
        }
        guard let head = sum(at: 0), let tail = sum(at: end - UInt64(chunk)) else { return nil }
        let value = end &+ head &+ tail
        return (String(format: "%016llx", value), end)
    }
}
