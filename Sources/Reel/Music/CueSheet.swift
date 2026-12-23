import Foundation

/// A CUE sheet: the track list of an album ripped to one big file (or several). Self-contained parser: no dependency on the
/// player, bounded input, tolerant of the odd files rippers write (any line ending, quotes or none, legacy text encodings).
struct CueSheet: Equatable {
    struct Track: Equatable {
        var number: Int
        var title: String?
        var performer: String?
        /// Where the track's sound starts in its file (INDEX 01), seconds.
        var start: Double
        /// INDEX 00, the pregap before it, when the sheet has one.
        var pregap: Double?
        /// Name of the file this track is in (the last FILE line before it).
        var file: String
    }

    var title: String?
    var performer: String?
    var date: String?
    var genre: String?
    var tracks: [Track] = []
    /// ReplayGain and other REM lines by key, lower case ("replaygain_album_gain").
    var rem: [String: String] = [:]

    /// The distinct files in the order the sheet names them.
    var files: [String] {
        var seen = Set<String>(), result: [String] = []
        for track in tracks where seen.insert(track.file).inserted { result.append(track.file) }
        return result
    }

    static let maxBytes = 2 * 1024 * 1024
    static let maxTracks = 999
    /// Frames per second of a CUE time stamp (mm:ss:ff).
    static let framesPerSecond = 75.0

    // MARK: Reading

    /// Text of a sheet from its bytes: UTF-8 (with or without a byte-order mark), UTF-16 with a mark, else the system's detection
    /// among the encodings sheets really come in (Windows-1252, Shift JIS, GBK, Big5, EUC-KR), else Windows-1252.
    static func text(from data: Data) -> String? {
        guard data.count <= maxBytes else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let candidates: [String.Encoding] = [.windowsCP1252, .shiftJIS, .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))),
                                             .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))),
                                             .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))]
        var converted: NSString?
        var lossy = ObjCBool(false)
        let detected = NSString.stringEncoding(for: data, encodingOptions: [.suggestedEncodingsKey: candidates.map(\.rawValue), .allowLossyKey: false],
                                               convertedString: &converted, usedLossyConversion: &lossy)
        if detected != 0, !lossy.boolValue, let converted { return converted as String }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    static func parse(data: Data) -> CueSheet? {
        guard let text = text(from: data) else { return nil }
        return parse(text)
    }

    /// Parses the sheet's text. Nil when it has no track with a usable time.
    static func parse(_ text: String) -> CueSheet? {
        var sheet = CueSheet()
        var file = ""
        var current: Track?
        func flush() {
            if let track = current, track.start.isFinite { sheet.tracks.append(track) }
            current = nil
        }
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).prefix(20_000) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let (command, rest) = split(line) else { continue }
            switch command.uppercased() {
            case "REM":
                if let (key, value) = split(rest) { sheet.rem[key.lowercased()] = unquoted(value)
                    switch key.uppercased() {
                    case "DATE": sheet.date = unquoted(value)
                    case "GENRE": sheet.genre = unquoted(value)
                    default: break
                    }
                }
            case "FILE":
                flush()
                file = fileName(from: rest)
            case "TRACK":
                flush()
                guard sheet.tracks.count < maxTracks else { break }
                let parts = rest.split(separator: " ")
                // Only audio tracks: a data track (MODE1/2352) has no sound to play.
                if parts.count >= 2, parts[1].uppercased() != "AUDIO" { current = nil; continue }
                current = Track(number: parts.first.flatMap { Int($0) } ?? sheet.tracks.count + 1, title: nil, performer: nil, start: .nan, pregap: nil, file: file)
            case "TITLE":
                if current != nil { current?.title = unquoted(rest) } else { sheet.title = unquoted(rest) }
            case "PERFORMER":
                if current != nil { current?.performer = unquoted(rest) } else { sheet.performer = unquoted(rest) }
            case "INDEX":
                let parts = rest.split(separator: " ")
                guard parts.count >= 2, let index = Int(parts[0]), let seconds = time(String(parts[1])) else { continue }
                if index == 1 { current?.start = seconds } else if index == 0 { current?.pregap = seconds }
            default:
                break
            }
        }
        flush()
        sheet.tracks = sheet.tracks.filter { !$0.file.isEmpty }
        return sheet.tracks.isEmpty ? nil : sheet
    }

    /// "mm:ss:ff" → seconds (75 frames to the second); nil for anything else (a sheet's times stay below a thousand hours).
    static func time(_ text: String) -> Double? {
        let parts = text.split(separator: ":").map { Int($0) }
        guard parts.count == 3, let m = parts[0], let s = parts[1], let f = parts[2], (0..<60_000).contains(m), (0..<60).contains(s), (0..<75).contains(f) else { return nil }
        return Double(m * 60 + s) + Double(f) / framesPerSecond
    }

    private static func split(_ line: String) -> (String, String)? {
        guard let space = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return line.isEmpty ? nil : (line, "") }
        return (String(line[..<space]), line[line.index(after: space)...].trimmingCharacters(in: .whitespaces))
    }

    private static func unquoted(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\""), let close = value.dropFirst().lastIndex(of: "\"") { value = String(value[value.index(after: value.startIndex)..<close]) }
        return value.isEmpty ? nil : value
    }

    /// `"Album.flac" WAVE` or `Album.flac WAVE` → Album.flac.
    private static func fileName(from rest: String) -> String {
        if rest.hasPrefix("\""), let close = rest.dropFirst().firstIndex(of: "\"") { return String(rest[rest.index(after: rest.startIndex)..<close]) }
        let parts = rest.split(separator: " ")
        return parts.count > 1 ? parts.dropLast().joined(separator: " ") : rest
    }

    // MARK: Using it

    /// The tracks of `file` as chapters of that file (the last one runs to `duration`). Tracks that start at or after the end are dropped.
    func chapters(forFile file: String? = nil, duration: Double) -> [ChapterInfo] {
        let mine = tracks.filter { file == nil || $0.file == file }
        var list: [ChapterInfo] = []
        for (i, track) in mine.enumerated() {
            let end = i + 1 < mine.count ? mine[i + 1].start : duration
            list.append(ChapterInfo(start: track.start, end: max(track.start, end), title: Self.label(for: track, performerOf: self)))
        }
        return list
    }

    /// The sheet's track that a chapter (made from the sheet, then sorted and merged by `ChapterList`) stands for: the one of `file` that starts there.
    static func track(forChapterStart start: Double, in sheet: CueSheet, file: String?) -> Track? {
        sheet.tracks.first { (file == nil || $0.file == file) && abs($0.start - start) < 0.05 }
    }

    /// "03  Title" or "03  Artist – Title" when the track's artist differs from the album artist.
    static func label(for track: Track, performerOf sheet: CueSheet) -> String {
        let number = String(format: "%02d", track.number)
        let title = track.title ?? "Track \(track.number)"
        if let performer = track.performer, performer != sheet.performer { return "\(number)  \(performer) – \(title)" }
        return "\(number)  \(title)"
    }

    /// The sheet beside `audio` with the same base name (album.cue for album.flac), when it exists and names that file.
    static func sidecar(for audio: URL) -> URL? {
        let candidate = audio.deletingPathExtension().appendingPathExtension("cue")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Where the sheet's files are: next to the sheet, matched by name first, then by name ignoring the extension (rippers
    /// leave "Album.wav" in a sheet whose audio was converted to "Album.flac").
    func resolvedFiles(besides sheetURL: URL) -> [String: URL] {
        let folder = sheetURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var result: [String: URL] = [:]
        for name in files {
            // A sheet ripped on Windows may name its file with a full path and backslashes.
            let leaf = ((name.split(separator: "\\").last.map(String.init) ?? name) as NSString).lastPathComponent
            if let exact = entries.first(where: { $0.lastPathComponent.caseInsensitiveCompare(leaf) == .orderedSame }) { result[name] = exact; continue }
            let stem = (leaf as NSString).deletingPathExtension.lowercased()
            if let near = entries.first(where: { MediaTypes.audio.contains($0.pathExtension.lowercased()) && $0.deletingPathExtension().lastPathComponent.lowercased() == stem }) { result[name] = near }
        }
        return result
    }
}
