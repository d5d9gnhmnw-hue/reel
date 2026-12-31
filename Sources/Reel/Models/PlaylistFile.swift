import Foundation

/// The playlist file formats Reel opens and writes.
enum PlaylistFormat: String, CaseIterable, Identifiable, Sendable {
    case m3u8, m3u, pls, xspf
    var id: String { rawValue }

    var fileExtension: String { rawValue }
    var title: String {
        switch self {
        case .m3u8: "M3U8 playlist (UTF-8)"
        case .m3u: "M3U playlist"
        case .pls: "PLS playlist"
        case .xspf: "XSPF playlist"
        }
    }

    /// The extensions the app opens as playlists.
    static let extensions: Set<String> = ["m3u", "m3u8", "pls", "xspf"]

    static func format(forExtension ext: String) -> PlaylistFormat? { PlaylistFormat(rawValue: ext.lowercased()) }
}

/// One line of a playlist file, as far as it could be understood.
struct PlaylistEntry: Equatable, Sendable {
    /// The text as written (trimmed), kept for messages.
    var location: String
    /// Where it plays from: a file on this Mac or a stream address. Nil when the entry may not be played (see `blocked`).
    var url: URL?
    var title: String?
    var duration: Double?
    /// A file on this Mac that is not there (kept in the list, shown as missing).
    var isMissing = false
    var blocked: Block?

    enum Block: Equatable, Sendable {
        /// A playlist that came from a web address named a file on this Mac (`file:` or a path): never followed.
        case localFileFromRemotePlaylist
        /// A scheme Reel does not play (ftp, smb, javascript, data …).
        case unsupportedAddress
        /// Empty or not a usable path.
        case unreadable
    }
}

struct ParsedPlaylist: Equatable, Sendable {
    var format: PlaylistFormat
    var entries: [PlaylistEntry] = []
    var title: String?
    /// More entries than the limit: the rest were left out.
    var truncated = false
    /// How the text was read (nil for XML, which names its own).
    var encoding: SubtitleTextEncoding?
    /// Playlists inside this one that were opened and added (local files only).
    var nestedExpanded = 0
    /// Playlists inside this one that were left out (a cycle, nested too deep, unreadable).
    var skippedNested = 0
    /// Entries that were refused (see `PlaylistEntry.Block`).
    var blockedCount: Int { entries.filter { $0.blocked != nil }.count }
    var playable: [PlaylistEntry] { entries.filter { $0.url != nil } }
}

enum PlaylistFileError: Error, Equatable, LocalizedError {
    case tooLarge
    case notAPlaylist
    case isStreamManifest
    case unreadable

    var errorDescription: String? {
        switch self {
        case .tooLarge: "This file is too large to be a playlist."
        case .notAPlaylist: "This file is not a playlist Reel understands."
        case .isStreamManifest: "This is a stream description, not a list of files."
        case .unreadable: "The playlist could not be read."
        }
    }
}

/// Reading and writing M3U, M3U8, PLS and XSPF playlist files. Everything here is bounded: the file size, the entries, the nesting.
enum PlaylistFile {
    /// Both are what the list itself holds (20,000 tracks and more): what Reel saves it has to read back.
    static let maximumBytes = 16 * 1024 * 1024
    static let maximumEntries = 30_000
    static let maximumNesting = 3
    /// Most files one playlist may pull in through playlists inside playlists.
    static let maximumNestedFiles = 1000
    /// Most trailing-folder readings tried for one Windows path that is not there.
    static let maximumWindowsReadings = 16
    /// Titles and locations longer than this are cut (nobody's file name is longer; a hostile playlist's could be a megabyte).
    static let maximumFieldLength = 2048

    /// Streams Reel plays from a playlist entry (the demuxer's remote whitelist decides the rest at play time).
    static let streamSchemes: Set<String> = ["http", "https", "rtsp", "rtmp", "rtmps", "rtp", "srtp", "udp"]

    // MARK: Telling an HLS stream description from a list of files

    /// An `.m3u8` is a stream description (HLS) when it carries HLS tags; those files play as streams, not as lists.
    static func isHLSManifest(_ text: String) -> Bool {
        var lines = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            lines += 1
            if lines > 400 { break }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("#EXT-X-") { return true }
        }
        return false
    }

    static func isHLSManifest(_ data: Data) -> Bool {
        isHLSManifest(String(decoding: data.prefix(64 * 1024), as: UTF8.self))
    }

    // MARK: Detecting the format

    static func detectFormat(_ data: Data, fileExtension ext: String) -> PlaylistFormat? {
        let head = String(decoding: data.prefix(2048), as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}").union(.whitespacesAndNewlines))
        let lowered = head.lowercased()
        if lowered.hasPrefix("[playlist]") { return .pls }
        if lowered.hasPrefix("<?xml") || lowered.hasPrefix("<playlist") { return lowered.contains("<playlist") ? .xspf : nil }
        if lowered.hasPrefix("#extm3u") { return ext.lowercased() == "m3u" ? .m3u : .m3u8 }
        return PlaylistFormat.format(forExtension: ext)
    }

    // MARK: Parsing

    /// Reads a playlist file's bytes. `base` is the playlist's own address: relative entries resolve against it. `remote` is true when it came from a web address,
    /// which may only name other web addresses. `exists` says whether a local file is there (tests pass their own).
    static func parse(_ data: Data, fileExtension ext: String, base: URL, remote: Bool, languages: [String] = [],
                      exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) throws -> ParsedPlaylist {
        guard data.count <= maximumBytes else { throw PlaylistFileError.tooLarge }
        guard let format = detectFormat(data, fileExtension: ext) else { throw PlaylistFileError.notAPlaylist }
        var parsed: ParsedPlaylist
        switch format {
        case .m3u, .m3u8:
            let decoded = SubtitleEncodingDetector.decode(data, languages: languages)
            if isHLSManifest(decoded.text) { throw PlaylistFileError.isStreamManifest }
            parsed = parseM3U(decoded.text, format: format, base: base, remote: remote, exists: exists)
            parsed.encoding = decoded.encoding
        case .pls:
            let decoded = SubtitleEncodingDetector.decode(data, languages: languages)
            parsed = parsePLS(decoded.text, base: base, remote: remote, exists: exists)
            parsed.encoding = decoded.encoding
        case .xspf:
            parsed = try parseXSPF(data, base: base, remote: remote, exists: exists)
        }
        return parsed
    }

    private static func clip(_ text: String) -> String { text.count > maximumFieldLength ? String(text.prefix(maximumFieldLength)) : text }

    static func parseM3U(_ text: String, format: PlaylistFormat, base: URL, remote: Bool, exists: (URL) -> Bool) -> ParsedPlaylist {
        var result = ParsedPlaylist(format: format)
        var pendingTitle: String?, pendingDuration: Double?
        var count = 0
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            if count >= maximumEntries { result.truncated = true; break }
            let line = raw.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}\0")))
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let upper = line.uppercased()
                if upper.hasPrefix("#EXTINF:") {
                    let body = String(line.dropFirst("#EXTINF:".count))
                    // "123 tvg-id="x" group-title="y",Title": the duration is the first number, the title is after the last comma outside quotes.
                    let comma = lastCommaOutsideQuotes(in: body)
                    let head = comma.map { String(body[..<$0]) } ?? body
                    let title = comma.map { String(body[body.index(after: $0)...]).trimmingCharacters(in: .whitespaces) }
                    let first = head.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
                    if let seconds = Double(first), seconds.isFinite, seconds >= 0, seconds < 1_000_000 { pendingDuration = seconds } else { pendingDuration = nil }
                    pendingTitle = title.flatMap { $0.isEmpty ? nil : clip($0) }
                } else if upper.hasPrefix("#PLAYLIST:") {
                    result.title = clip(String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespaces))
                }
                continue
            }
            var entry = resolve(line, base: base, remote: remote, exists: exists)
            entry.title = pendingTitle
            entry.duration = pendingDuration
            pendingTitle = nil; pendingDuration = nil
            result.entries.append(entry)
            count += 1
        }
        return result
    }

    /// The comma that starts the title: the first comma outside quotes after the last quoted attribute value (`key="…"`; a quote elsewhere belongs to the
    /// title), else the first comma. With quotes that do not add up, the last comma outside quotes. Two passes (a hostile line of a million commas and a closing
    /// quote once took minutes, when every comma looked ahead for a quote).
    static func lastCommaOutsideQuotes(in text: String) -> String.Index? {
        var lastQuote: String.Index?
        var open = false, before: Character = " "
        for i in text.indices {
            let ch = text[i]
            if ch == "\"" {
                if open { open = false; lastQuote = i } else if before == "=" { open = true }
            }
            before = ch
        }
        var inQuotes = false
        var last: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\"" { inQuotes.toggle() } else if ch == ",", !inQuotes {
                last = i
                if lastQuote == nil || i > lastQuote! { return i }
            }
            i = text.index(after: i)
        }
        return last
    }

    static func parsePLS(_ text: String, base: URL, remote: Bool, exists: (URL) -> Bool) -> ParsedPlaylist {
        var files: [Int: String] = [:], titles: [Int: String] = [:], lengths: [Int: Double] = [:]
        var lines = 0
        var cut = false
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            lines += 1
            if lines > maximumEntries * 4 { cut = true; break }
            guard let equals = raw.firstIndex(of: "=") else { continue }
            let key = raw[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = raw[raw.index(after: equals)...].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}\0")))
            func number(after prefix: String) -> Int? {
                guard key.hasPrefix(prefix), let n = Int(key.dropFirst(prefix.count)), n >= 1, n <= 99_999 else { return nil }
                return n
            }
            if let n = number(after: "file") { if files.count < maximumEntries || files[n] != nil { files[n] = value } else { cut = true } }
            else if let n = number(after: "title") { titles[n] = clip(value) }
            else if let n = number(after: "length"), let seconds = Double(value), seconds >= 0, seconds < 1_000_000 { lengths[n] = seconds }
        }
        var result = ParsedPlaylist(format: .pls)
        for n in files.keys.sorted() {
            guard let location = files[n], !location.isEmpty else { continue }
            var entry = resolve(location, base: base, remote: remote, exists: exists)
            entry.title = titles[n].flatMap { $0.isEmpty ? nil : $0 }
            entry.duration = lengths[n]
            result.entries.append(entry)
        }
        result.truncated = cut
        return result
    }

    static func parseXSPF(_ data: Data, base: URL, remote: Bool, exists: (URL) -> Bool) throws -> ParsedPlaylist {
        let reader = XSPFReader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = reader
        guard parser.parse() || reader.tracks.count > 0 else { throw PlaylistFileError.notAPlaylist }
        var result = ParsedPlaylist(format: .xspf)
        result.title = reader.title.flatMap { $0.isEmpty ? nil : clip($0) }
        for track in reader.tracks.prefix(maximumEntries) {
            guard let location = track.location, !location.isEmpty else { continue }
            var entry = resolve(location, base: reader.base ?? base, remote: remote, exists: exists)
            entry.title = track.title.flatMap { $0.isEmpty ? nil : clip($0) }
            entry.duration = track.durationMilliseconds.flatMap { $0 > 0 && $0 < 1e9 ? $0 / 1000 : nil }
            result.entries.append(entry)
        }
        result.truncated = reader.tracks.count > maximumEntries
        return result
    }

    /// `standardizedFileURL` drops the "#title=2" of a disc title; a disc's choice is part of what the entry means.
    static func standardizedKeepingDiscChoice(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard let fragment = url.fragment, DiscSelection.choice(from: url) != nil, var parts = URLComponents(url: standardized, resolvingAgainstBaseURL: false) else { return standardized }
        parts.fragment = fragment
        return parts.url ?? standardized
    }

    // MARK: Turning a written location into somewhere to play from

    static func resolve(_ written: String, base: URL, remote: Bool, exists: (URL) -> Bool) -> PlaylistEntry {
        let text = clip(written.trimmingCharacters(in: .whitespacesAndNewlines))
        var entry = PlaylistEntry(location: text)
        guard !text.isEmpty, !text.contains("\0") else { entry.blocked = .unreadable; return entry }
        let lowered = text.lowercased()

        // A file beside a list on this Mac that is named exactly as written ("AC\DC.mp3", "Mission: Impossible.mkv") is that file,
        // whatever else the text could be read as. Never for a list from the web.
        func asWritten() -> PlaylistEntry? {
            guard !remote, !text.hasPrefix("/"), !text.hasPrefix("~"), !text.hasPrefix("\\\\"), !text.contains("://") else { return nil }
            let file = URL(fileURLWithPath: text, relativeTo: base.deletingLastPathComponent()).absoluteURL.standardizedFileURL
            guard exists(file) else { return nil }
            var found = entry
            found.url = file
            return found
        }
        if text.contains("\\"), let found = asWritten() { return found }

        // An address with a scheme (two or more letters before the colon: "C:\" is a drive, not a scheme).
        if let colon = text.firstIndex(of: ":"), text.distance(from: text.startIndex, to: colon) >= 2,
           text[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }), text[..<colon].first?.isLetter == true {
            let scheme = String(text[..<colon]).lowercased()
            if scheme == "file" {
                // A playlist from the web may not point at the disk (it could read any file the viewer can).
                guard !remote, let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""), url.isFileURL else {
                    entry.blocked = remote ? .localFileFromRemotePlaylist : .unreadable
                    return entry
                }
                let standardized = standardizedKeepingDiscChoice(url)
                entry.url = standardized
                entry.isMissing = !exists(standardized)
                return entry
            }
            guard streamSchemes.contains(scheme), let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(CharacterSet(charactersIn: "%#"))) ?? "") else {
                // Only a name that ends like a file Reel plays: "javascript:…" and the like stay refused.
                let named = URL(fileURLWithPath: text)
                if !streamSchemes.contains(scheme), MediaTypes.isMedia(named) || PlaylistFormat.extensions.contains(named.pathExtension.lowercased()), let found = asWritten() { return found }
                entry.blocked = .unsupportedAddress
                return entry
            }
            // A stream address names a host; "http:" alone or "http:///x" does not.
            guard url.host?.isEmpty == false else { entry.blocked = .unreadable; return entry }
            entry.url = url
            return entry
        }

        if remote {
            // Relative to the playlist's own web address ("/live/a.ts" is on the same host). Never a path on this Mac.
            guard let url = URL(string: text, relativeTo: base)?.absoluteURL ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "", relativeTo: base)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), streamSchemes.contains(scheme), url.host?.isEmpty == false else {
                entry.blocked = lowered.hasPrefix("/") || lowered.hasPrefix("~") || lowered.contains("..") ? .localFileFromRemotePlaylist : .unsupportedAddress
                return entry
            }
            entry.url = url
            return entry
        }

        // A path on this Mac: Windows separators and drive letters, "~/", relative to the playlist's folder, or absolute.
        let folder = base.deletingLastPathComponent()
        var path = text
        var windows = false
        if path.contains("\\") && !path.contains("/") || path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil || path.hasPrefix("\\\\") {
            windows = true
            path = path.replacingOccurrences(of: "\\", with: "/")
        }
        var drive = false
        if windows, path.range(of: #"^[A-Za-z]:/"#, options: .regularExpression) != nil { path = String(path.dropFirst(2)); drive = true }
        if path.hasPrefix("//") { path = String(path.drop(while: { $0 == "/" })); drive = true }   // \\server\share\file
        let variants = [path, path.removingPercentEncoding].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        var candidates: [URL] = []
        for variant in variants {
            if variant.hasPrefix("~/") { candidates.append(URL(fileURLWithPath: NSString(string: variant).expandingTildeInPath)) }
            else if variant.hasPrefix("/"), !drive { candidates.append(URL(fileURLWithPath: variant)) }
            else {
                let relative = variant.hasPrefix("/") ? String(variant.dropFirst()) : variant
                candidates.append(URL(fileURLWithPath: relative, relativeTo: folder).absoluteURL)
            }
        }
        if drive || windows {
            // A Windows path that does not exist here: look for the same trailing folders (and finally just the file name) beside the playlist.
            let parts = path.split(separator: "/").map(String.init)
            for start in max(0, parts.count - maximumWindowsReadings)..<parts.count { candidates.append(URL(fileURLWithPath: parts[start...].joined(separator: "/"), relativeTo: folder).absoluteURL) }
        }
        for candidate in candidates {
            let standard = candidate.standardizedFileURL
            if exists(standard) { entry.url = standard; return entry }
        }
        // Not there: keep the first reading, so it is listed as missing under the name it was written with.
        guard let first = candidates.first else { entry.blocked = .unreadable; return entry }
        entry.url = first.standardizedFileURL
        entry.isMissing = true
        return entry
    }

    // MARK: Opening nested playlists (local files only)

    /// The playable entries of the playlist at `url` with the local playlists inside it opened too (to `maximumNesting` levels, `maximumEntries` in all,
    /// each file once). `budget` is what may still be added and comes back less what this list added. `readFile` returns a file's bytes (bounded).
    static func expand(_ url: URL, languages: [String] = [], depth: Int = 0, visited: inout Set<String>, budget: inout Int,
                       readFile: (URL) -> Data? = { readBounded($0) },
                       exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) throws -> ParsedPlaylist {
        let key = url.standardizedFileURL.path
        visited.insert(key)
        guard let data = readFile(url) else { throw PlaylistFileError.unreadable }
        var parsed = try parse(data, fileExtension: url.pathExtension, base: url, remote: false, languages: languages, exists: exists)
        var flat: [PlaylistEntry] = []
        let allowed = max(0, budget)
        for entry in parsed.entries {
            if flat.count >= allowed { parsed.truncated = true; break }
            if let entryURL = entry.url, entryURL.isFileURL, !entry.isMissing, PlaylistFormat.extensions.contains(entryURL.pathExtension.lowercased()) {
                let nestedKey = entryURL.standardizedFileURL.path
                let alreadyIn = visited.contains(nestedKey)
                if depth < maximumNesting, visited.count <= maximumNestedFiles, !alreadyIn, let nestedData = readFile(entryURL) {
                    // A stream description on disk is media, not a list: it stays an entry and plays as a stream.
                    if isHLSManifest(nestedData) { flat.append(entry); continue }
                    var room = allowed - flat.count
                    if let nested = try? expand(entryURL, languages: languages, depth: depth + 1, visited: &visited, budget: &room, readFile: readFile, exists: exists) {
                        flat.append(contentsOf: nested.entries)
                        parsed.nestedExpanded += 1 + nested.nestedExpanded
                        parsed.skippedNested += nested.skippedNested
                        parsed.truncated = parsed.truncated || nested.truncated
                        continue
                    }
                }
                // A list that is nested too deep, over the limit or not readable: left out, and counted. One that is already in loses nothing.
                if !alreadyIn { parsed.skippedNested += 1 }
                continue
            }
            flat.append(entry)
        }
        if flat.count > allowed { parsed.truncated = true }
        parsed.entries = Array(flat.prefix(allowed))
        budget = allowed - parsed.entries.count
        return parsed
    }

    /// The file's bytes, at most `maximumBytes + 1` (one more than allowed, so a file over the limit is told from one at it); nil when unreadable or not a regular file.
    static func readBounded(_ url: URL) -> Data? {
        guard url.isFileURL, !Demuxer.isUnreadableSpecialFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maximumBytes + 1)) ?? nil
    }

    /// Whether the file at `url` is a playlist of files (not an HLS stream description): the extension says it may be one, the content decides.
    static func isPlaylistFile(_ url: URL) -> Bool {
        guard url.isFileURL, PlaylistFormat.extensions.contains(url.pathExtension.lowercased()) else { return false }
        DriveQuestions.looking(at: url)
        guard !Demuxer.isUnreadableSpecialFile(url),
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        // The format and the HLS tags are told from the head; the size is asked, not read.
        guard let size = try? handle.seekToEnd(), size <= UInt64(maximumBytes), (try? handle.seek(toOffset: 0)) != nil,
              let data = try? handle.read(upToCount: 64 * 1024) else { return false }
        return detectFormat(data, fileExtension: url.pathExtension) != nil && !isHLSManifest(data)
    }

    // MARK: Writing

    struct Item: Equatable {
        var url: URL
        var title: String?
        var duration: Double?
    }

    /// The text of a playlist file. Files inside `relativeTo`'s folder are written as relative paths (so the folder can be moved); everything else absolute.
    static func write(_ items: [Item], format: PlaylistFormat, title: String? = nil, relativeTo playlistLocation: URL?) -> Data {
        switch format {
        case .m3u8, .m3u:
            var out = "#EXTM3U\n"
            if let title, !title.isEmpty { out += "#PLAYLIST:\(oneLine(title))\n" }
            for item in items {
                let seconds = item.duration.map { String(Int($0.rounded())) } ?? "-1"
                out += "#EXTINF:\(seconds),\(oneLine(item.title ?? PlaylistRow.title(for: item.url)))\n"
                out += location(of: item.url, relativeTo: playlistLocation, encoded: format == .m3u8 && !item.url.isFileURL) + "\n"
            }
            return format == .m3u8 ? Data(out.utf8) : (out.data(using: .isoLatin1) ?? Data(out.utf8))
        case .pls:
            var out = "[playlist]\n"
            for (i, item) in items.enumerated() {
                out += "File\(i + 1)=\(location(of: item.url, relativeTo: playlistLocation, encoded: false))\n"
                out += "Title\(i + 1)=\(oneLine(item.title ?? PlaylistRow.title(for: item.url)))\n"
                out += "Length\(i + 1)=\(item.duration.map { String(Int($0.rounded())) } ?? "-1")\n"
            }
            out += "NumberOfEntries=\(items.count)\nVersion=2\n"
            return Data(out.utf8)
        case .xspf:
            var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\">\n"
            if let title, !title.isEmpty { out += "  <title>\(xmlEscape(title))</title>\n" }
            out += "  <trackList>\n"
            for item in items {
                out += "    <track>\n      <location>\(xmlEscape(item.url.isFileURL ? standardizedKeepingDiscChoice(item.url).absoluteString : item.url.absoluteString))</location>\n"
                out += "      <title>\(xmlEscape(item.title ?? PlaylistRow.title(for: item.url)))</title>\n"
                if let duration = item.duration { out += "      <duration>\(Int((duration * 1000).rounded()))</duration>\n" }
                out += "    </track>\n"
            }
            out += "  </trackList>\n</playlist>\n"
            return Data(out.utf8)
        }
    }

    private static func oneLine(_ text: String) -> String {
        // Every character a reader splits lines at (also U+2028, U+2029, U+0085, vertical tab and form feed), not only CR and LF.
        String(text.map { $0.isNewline ? " " : $0 })
    }

    /// A path written into a line-based playlist: the characters that would end the line become %XX (the reader tries the decoded form too), and a
    /// relative path that would be read as something else gets "./" in front: a name that starts with "#" (a comment), with a space, or whose first
    /// folder has a colon ("Show:Pilot.mkv" would read as the address show:).
    private static func lineSafe(_ path: String, relative: Bool) -> String {
        var out = ""
        for ch in path {
            if ch.isNewline { for byte in String(ch).utf8 { out += String(format: "%%%02X", byte) } } else { out.append(ch) }
        }
        guard relative, let first = out.first else { return out }
        let firstFolder = out.prefix { $0 != "/" }
        if first == "#" || first == ";" || first.isWhitespace || first == "~" || firstFolder.contains(":") { return "./" + out }
        return out
    }

    private static func location(of url: URL, relativeTo playlist: URL?, encoded: Bool) -> String {
        guard url.isFileURL else { return url.absoluteString }
        // A disc title ("#title=2") is more than a path: the address keeps the title number.
        if url.fragment != nil, DiscSelection.choice(from: url) != nil { return standardizedKeepingDiscChoice(url).absoluteString }
        let path = url.standardizedFileURL.path
        if let playlist {
            let folder = playlist.deletingLastPathComponent().standardizedFileURL.path
            let prefix = folder.hasSuffix("/") ? folder : folder + "/"
            if path.hasPrefix(prefix) { return lineSafe(String(path.dropFirst(prefix.count)), relative: true) }
        }
        return lineSafe(path, relative: false)
    }

    static func xmlEscape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                // Characters XML 1.0 does not allow at all are dropped.
                if scalar.value < 0x20, scalar != "\n", scalar != "\t", scalar != "\r" { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// Reads XSPF with the system's XML parser: no external entities; text fields and element depth bounded.
private final class XSPFReader: NSObject, XMLParserDelegate {
    struct Track { var location: String?; var title: String?; var durationMilliseconds: Double? }
    var tracks: [Track] = []
    var title: String?
    var base: URL?
    private var path: [String] = []
    private var current: Track?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(elementName.lowercased())
        text = ""
        if path.count > 24 || tracks.count > PlaylistFile.maximumEntries * 2 { parser.abortParsing(); return }
        if path.last == "track", path.count >= 2, path[path.count - 2] == "tracklist" { current = Track() }
        if path.last == "playlist", let b = attributeDict["xml:base"], let url = URL(string: b) { base = url }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if text.utf8.count < 64 * 1024 { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer { _ = path.popLast() }
        let name = elementName.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if current != nil, path.count >= 3, path[path.count - 2] == "track" {
            switch name {
            case "location": if current?.location == nil { current?.location = value }
            case "title": current?.title = value
            case "duration": current?.durationMilliseconds = Double(value)
            default: break
            }
        } else if name == "title", path.count == 2, path[0] == "playlist" { title = value }
        if name == "track", let track = current { tracks.append(track); current = nil }
        text = ""
    }
}
