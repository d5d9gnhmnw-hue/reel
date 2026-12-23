import Foundation

/// An Audio CD as macOS mounts it: a volume holding one AIFF file per track ("1 Audio Track.aiff" …) and a hidden `.TOC.plist` with the disc's table of
/// contents (track numbers, where each starts, how long the disc is). Opened as an album: the tracks in order, with the titles the disc itself offers.
enum AudioCD {
    static let maxTracks = 99
    private static let audioExtensions: Set<String> = ["aiff", "aif", "aifc"]

    static func detect(_ folder: URL) -> OpticalDisc? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let tocURL = folder.appendingPathComponent(".TOC.plist")
        let isCDFileSystem = OpticalMedia.fileSystemType(of: folder) == "cddafs"
        // A real disc says so by its file system; a copy of one in a folder says so by keeping the table of contents.
        let toc = parseTOC(tocURL)
        guard isCDFileSystem || toc != nil else { return nil }
        var files: [(number: Int?, url: URL, stem: String)] = []
        for name in names where !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            guard audioExtensions.contains(url.pathExtension.lowercased()), OpticalMedia.isPlainFile(url) else { continue }
            files.append((OpticalMedia.leadingNumber(name), url, url.deletingPathExtension().lastPathComponent))
        }
        guard !files.isEmpty else { return nil }
        // Track order: by the number in the name, then by name; files without a number go last.
        files.sort {
            switch ($0.number, $1.number) {
            case let (a?, b?): return a != b ? a < b : $0.stem.localizedStandardCompare($1.stem) == .orderedAscending
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.stem.localizedStandardCompare($1.stem) == .orderedAscending
            }
        }
        files = Array(files.prefix(maxTracks))
        var tracks: [OpticalDisc.Track] = []
        var named = 0
        var used = Set<Int>()
        for (index, file) in files.enumerated() {
            let number = file.number ?? index + 1
            let tocEntry = toc?.tracks.first { $0.number == number }
            var title: String?
            if let name = tocEntry?.name, !isGeneric(name) { title = name }
            if title == nil { title = titleFromFileName(file.stem, number: file.number) }
            if title != nil { named += 1 }
            // Track numbers are the rows' identities: two files that start with the same number (or a numberless file after a numbered one) must not share one.
            var unique = number
            if used.contains(unique) { unique = index + 1; while used.contains(unique) { unique += 1 } }
            used.insert(unique)
            tracks.append(.init(number: unique,
                                title: OpticalMedia.displayText(title ?? "Track \(number)", fallback: "Track \(number)"),
                                url: file.url, seconds: tocEntry?.seconds))
        }
        let source = named == 0 ? "numbered tracks (the disc gave no titles)" : toc?.tracks.contains(where: { $0.name.map { !isGeneric($0) } ?? false }) == true ? "table of contents" : "file names"
        let name = OpticalMedia.displayText(folder.lastPathComponent, fallback: "Audio CD")
        return OpticalDisc(kind: .audioCD, root: folder, name: name, tracks: tracks, titleSource: source)
    }

    /// "1 Audio Track", "Audio Track 03", "Track 4": what macOS and rippers call a track that has no title.
    static func isGeneric(_ text: String) -> Bool {
        let lowered = text.lowercased().trimmingCharacters(in: .whitespaces)
        let stripped = lowered.filter { !$0.isNumber && $0 != " " && $0 != "-" && $0 != "_" && $0 != "." }
        return stripped.isEmpty || stripped == "audiotrack" || stripped == "track" || stripped == "audio"
    }

    /// "03 Bohemian Rhapsody" → "Bohemian Rhapsody"; "3 - Song" → "Song"; "1 Audio Track" → nil.
    static func titleFromFileName(_ stem: String, number: Int?) -> String? {
        var rest = Substring(stem)
        if number != nil { rest = rest.drop { $0.isNumber } }
        rest = rest.drop { $0 == " " || $0 == "-" || $0 == "_" || $0 == "." }
        let text = String(rest)
        return text.isEmpty || isGeneric(text) ? (isGeneric(stem) ? nil : (number == nil ? stem : nil)) : text
    }

    struct TOC {
        struct Entry { var number: Int; var name: String?; var startBlock: Int?; var seconds: Double? }
        var tracks: [Entry]
        var leadout: Int?
    }

    /// The table of contents, defensively: a hostile property list gives nothing rather than a crash. At most 1 MB is read.
    static func parseTOC(_ url: URL) -> TOC? {
        guard OpticalMedia.isPlainFile(url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let sessions = plist["Sessions"] as? [[String: Any]] else { return nil }
        var entries: [TOC.Entry] = []
        var leadout: Int?
        for session in sessions.prefix(8) {
            if let l = (session["Leadout Block"] as? NSNumber)?.intValue, l >= 0 { leadout = l }
            for item in (session["Track Array"] as? [[String: Any]] ?? []).prefix(maxTracks) {
                if let data = (item["Data"] as? NSNumber)?.boolValue, data { continue }      // a data track has no AIFF file
                guard let point = (item["Point"] as? NSNumber)?.intValue, (1...maxTracks).contains(point) else { continue }
                let start = (item["Start Block"] as? NSNumber)?.intValue
                entries.append(.init(number: point, name: (item["Name"] as? String), startBlock: start.flatMap { $0 >= 0 ? $0 : nil }, seconds: nil))
            }
        }
        guard !entries.isEmpty else { return nil }
        entries.sort { $0.number < $1.number }
        for i in entries.indices {
            let end = i + 1 < entries.count ? entries[i + 1].startBlock : leadout
            if let s = entries[i].startBlock, let e = end, e > s { entries[i].seconds = Double(e - s) / 75 }
        }
        return TOC(tracks: entries, leadout: leadout)
    }
}
