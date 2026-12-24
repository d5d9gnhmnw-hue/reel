import Foundation

/// A folder the owner added to the library. Nothing in it is read until it is added, and it can be removed again (which forgets it;
/// no file is touched). The bookmark keeps access to the folder across launches.
struct LibraryFolder: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var path: String
    var bookmark: Data?
    var added: Date

    var name: String { (path as NSString).lastPathComponent }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

/// One media file of the library, as the scan found it.
struct LibraryFile: Hashable, Sendable, Identifiable {
    let path: String
    let folderID: UUID
    /// The folder the file sits in, relative to the library folder ("" for the folder itself, "Season 1", "Show/Season 2").
    let relativeDirectory: String
    let name: String
    let size: Int64
    let modified: Date
    let added: Date
    /// The volume's code and the file's number on it (FileIdentity), by which its marks are found again after a rename.
    var disk: String? = nil

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    /// A DVD or Blu-ray folder (the scan lists it as one item with no size). It is never probed here: a second reader on a disc competes with the player.
    var isDisc: Bool { size == 0 && DiscDetector.detect(url) != nil }
    /// "Episode 12" for "Episode 12.mkv".
    var title: String { (name as NSString).deletingPathExtension }
}

/// What the Library window shows for one file: the file plus what Reel knows about watching it.
struct LibraryEntry: Identifiable, Equatable, Sendable {
    enum Progress: Equatable, Sendable {
        case unwatched
        /// 0 to 1.
        case partway(Double)
        case watched
    }

    let file: LibraryFile
    var duration: Double?
    var progress: Progress
    var lastPlayed: Date?
    /// What the file header says (picture size, codec, tags); nil until it has been read.
    var facts: LibraryFacts?
    /// The file was not found when it was last looked for (deleted behind the Library's back), or its folder is offline.
    var isMissing = false

    var id: String { file.path }

    /// "Episode 3, 24 minutes, watched", for VoiceOver.
    var accessibilityLabel: String {
        var parts = [file.relativeDirectory.isEmpty ? file.title : "\(file.title) in \(file.relativeDirectory.replacingOccurrences(of: "/", with: " ▸ "))"]
        if let duration, duration > 0 { parts.append(LibraryText.durationWords(duration)) }
        switch progress {
        case .unwatched: break
        case .partway(let f): parts.append("\(Int((f * 100).rounded())) percent watched")
        case .watched: parts.append("watched")
        }
        if isMissing { parts.append("missing, the file or its folder cannot be reached") }
        return parts.joined(separator: ", ")
    }
}

struct LibraryGroup: Identifiable, Equatable, Sendable {
    let id: String
    let folderID: UUID
    let title: String
    /// The folder on disk the group shows (for Show in Finder).
    let path: String
    var items: [LibraryEntry]
}

enum LibrarySort: String, CaseIterable, Identifiable, Sendable {
    case name, dateAdded, recentlyPlayed, duration
    case size, resolution, codec, artist, album, track, year, genre

    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: "Name"
        case .dateAdded: "Date Added"
        case .recentlyPlayed: "Recently Played"
        case .duration: "Duration"
        case .size: "Size"
        case .resolution: "Resolution"
        case .codec: "Codec"
        case .artist: "Artist"
        case .album: "Album"
        case .track: "Track"
        case .year: "Year"
        case .genre: "Genre"
        }
    }

    /// The four the grid's Sort menu offers; the list's column headers offer them all.
    static let menuCases: [LibrarySort] = [.name, .dateAdded, .recentlyPlayed, .duration, .size]

    /// Whether the order needs facts read from the files' headers.
    var needsFacts: Bool {
        switch self {
        case .resolution, .codec, .artist, .album, .track, .year, .genre: true
        default: false
        }
    }

    /// The direction a first click on this sort uses: names and tags A to Z, dates, lengths and sizes biggest or newest first.
    var firstDirectionAscending: Bool {
        switch self {
        case .name, .codec, .artist, .album, .track, .genre: true
        default: false
        }
    }
}

/// How the groups of the window are made: by the folder each file sits in, or (for music) by the album its tags name.
enum LibraryGrouping: String, CaseIterable, Identifiable, Sendable {
    case folder, album
    var id: String { rawValue }
    var label: String { self == .folder ? "By Folder" : "By Album" }
}

enum LibraryViewMode: String, CaseIterable, Identifiable, Sendable {
    case grid, list
    var id: String { rawValue }
    var label: String { self == .grid ? "Grid" : "List" }
}

enum LibraryText {
    /// "24 min", "1 h 5 min", "2 h", "45 s".
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(min(seconds, TimeFormatting.maximumSeconds).rounded())
        if total < 60 { return "\(total) s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) h" : "\(hours) h \(rest) min"
    }

    static func durationWords(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "" }
        let total = Int(min(max(0, seconds), TimeFormatting.maximumSeconds).rounded())
        if total < 60 { return "\(total) seconds" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) minutes" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) hours" : "\(hours) hours \(rest) minutes"
    }
}

/// Everything that turns scanned files into what the window shows: search, sort, grouping by folder with natural episode order. Pure,
/// so the rules are tested without files or a window, and it runs off the main thread for large libraries.
enum LibraryOrdering {
    static func natural(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }

    /// Whether a file matches a search: every word must appear in the file's name or its folder's name, ignoring case and accents.
    static func matches(_ file: LibraryFile, words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        return words.allSatisfy { file.name.localizedStandardContains($0) || file.relativeDirectory.localizedStandardContains($0) }
    }

    static func words(_ query: String) -> [String] {
        query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    static func groups(items: [LibraryEntry], folders: [LibraryFolder], query: String, sort: LibrarySort, reversed: Bool = false,
                       grouping: LibraryGrouping = .folder) -> [LibraryGroup] {
        let words = words(query)
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        if grouping == .album { return albumGroups(items: items.filter { matches($0.file, words: words) }, byID: byID, sort: sort, reversed: reversed) }
        var buckets: [String: (folder: LibraryFolder, relative: String, items: [LibraryEntry])] = [:]
        for item in items where matches(item.file, words: words) {
            guard let folder = byID[item.file.folderID] else { continue }
            let key = folder.id.uuidString + "|" + item.file.relativeDirectory
            buckets[key, default: (folder, item.file.relativeDirectory, [])].items.append(item)
        }
        var groups: [LibraryGroup] = buckets.map { key, bucket in
            let title = bucket.relative.isEmpty ? bucket.folder.name : bucket.folder.name + " / " + bucket.relative.replacingOccurrences(of: "/", with: " / ")
            let path = bucket.relative.isEmpty ? bucket.folder.path : (bucket.folder.path as NSString).appendingPathComponent(bucket.relative)
            return LibraryGroup(id: key, folderID: bucket.folder.id, title: title, path: path, items: sorted(bucket.items, by: sort, reversed: reversed))
        }
        groups.sort { a, b in
            guard sort != .name, let x = a.items.first, let y = b.items.first else { return reversed ? natural(b.title, a.title) : natural(a.title, b.title) }
            // Groups follow their best file, so the newest or most recently played shows first; ties fall back to the name.
            return before(x, y, sort, reversed: reversed) ?? natural(a.title, b.title)
        }
        return groups
    }

    /// Music grouped by the album its tags name ("Album · Artist"); files with no album tag go into one group at the end, per folder.
    private static func albumGroups(items: [LibraryEntry], byID: [UUID: LibraryFolder], sort: LibrarySort, reversed: Bool) -> [LibraryGroup] {
        var buckets: [String: (title: String, first: LibraryEntry, items: [LibraryEntry])] = [:]
        for item in items {
            guard byID[item.file.folderID] != nil else { continue }
            let album = item.facts?.album ?? ""
            let artist = item.facts?.artist ?? ""
            let key: String, title: String
            if album.isEmpty {
                key = "~|" + item.file.folderID.uuidString + "|" + item.file.relativeDirectory
                title = item.file.isAudio ? "No album" : "Videos"
            } else {
                key = "a|" + album.lowercased() + "|" + artist.lowercased()
                title = artist.isEmpty ? album : "\(album) · \(artist)"
            }
            buckets[key, default: (title, item, [])].items.append(item)
        }
        var groups: [LibraryGroup] = buckets.map { key, bucket in
            // Inside an album the order is the track number, then the name; the chosen sort applies to the tag-less groups and to the albums themselves.
            let inside = bucket.items.sorted { a, b in
                let x = a.facts?.track ?? 0, y = b.facts?.track ?? 0
                if x != y { return x == 0 ? false : (y == 0 ? true : x < y) }
                return natural(a.file.name, b.file.name)
            }
            let folderID = bucket.first.file.folderID
            let directory = bucket.first.file.url.deletingLastPathComponent().path
            return LibraryGroup(id: key, folderID: folderID, title: bucket.title, path: directory, items: sort == .album || sort == .track || sort == .artist ? inside : sorted(bucket.items, by: sort, reversed: reversed))
        }
        groups.sort { a, b in
            let aLoose = a.id.hasPrefix("~"), bLoose = b.id.hasPrefix("~")
            if aLoose != bLoose { return bLoose }
            let order = natural(a.title, b.title)
            return reversed ? (natural(b.title, a.title)) : order
        }
        return groups
    }

    /// nil when the two are equal for this sort. `reversed` flips the sort's first direction (the second click on a column header); entries with
    /// no value for the sort (no duration known, no tag) stay at the end in either direction.
    private static func before(_ a: LibraryEntry, _ b: LibraryEntry, _ sort: LibrarySort, reversed: Bool = false) -> Bool? {
        func flip(_ value: Bool?) -> Bool? { reversed ? value.map { !$0 } : value }
        func text(_ x: String, _ y: String) -> Bool? {
            switch (x.isEmpty, y.isEmpty) {
            case (true, true): return nil
            case (true, false): return false
            case (false, true): return true
            default: return x == y ? nil : flip(natural(x, y))
            }
        }
        func number(_ x: Int, _ y: Int, ascending: Bool) -> Bool? {
            switch (x == 0, y == 0) {
            case (true, true): return nil
            case (true, false): return false
            case (false, true): return true
            default: return x == y ? nil : flip(ascending ? x < y : x > y)
            }
        }
        switch sort {
        case .name: return a.file.name == b.file.name ? nil : flip(natural(a.file.name, b.file.name))
        case .size: return a.file.size == b.file.size ? nil : flip(a.file.size > b.file.size)
        case .resolution:
            func key(_ e: LibraryEntry) -> Int { (e.facts?.height ?? 0) * 10_000 + (e.facts?.width ?? 0) / 10 }
            return number(key(a), key(b), ascending: false)
        case .codec: return text(a.facts?.codec ?? "", b.facts?.codec ?? "")
        case .artist: return text(a.facts?.artist ?? "", b.facts?.artist ?? "")
        case .album: return text(a.facts?.album ?? "", b.facts?.album ?? "")
        case .genre: return text(a.facts?.genre ?? "", b.facts?.genre ?? "")
        case .track: return number(a.facts?.track ?? 0, b.facts?.track ?? 0, ascending: true)
        case .year: return number(a.facts?.year ?? 0, b.facts?.year ?? 0, ascending: false)
        case .dateAdded: return a.file.added == b.file.added ? nil : flip(a.file.added > b.file.added)
        case .recentlyPlayed:
            switch (a.lastPlayed, b.lastPlayed) {
            case let (x?, y?): return x == y ? nil : flip(x > y)
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return nil
            }
        case .duration:
            switch (a.duration, b.duration) {
            case let (x?, y?): return x == y ? nil : flip(x > y)
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return nil
            }
        }
    }

    static func sorted(_ items: [LibraryEntry], by sort: LibrarySort, reversed: Bool = false) -> [LibraryEntry] {
        items.sorted { a, b in before(a, b, sort, reversed: reversed) ?? natural(a.file.name, b.file.name) }
    }
}

/// The window's rows: a header per group, then rows of posters. Every row has a fixed height, so where a row sits is plain arithmetic and only
/// the rows in sight are built (as in the transcript panel).
struct LibraryLayout: Equatable, Sendable {
    enum Row: Equatable, Sendable {
        case header(group: Int)
        case posters(group: Int, range: Range<Int>)
        /// One file as a line of the list view.
        case file(group: Int, index: Int)
    }

    static let cellWidth: CGFloat = 168
    static let cellSpacing: CGFloat = 14
    static let horizontalPadding: CGFloat = 20
    static let headerHeight: CGFloat = 44
    static let posterRowHeight: CGFloat = 142
    /// One line of the list view.
    static let listRowHeight: CGFloat = 26
    static let listHeaderHeight: CGFloat = 34
    static let topInset: CGFloat = 8
    static let bottomInset: CGFloat = 24
    /// Rows built above and below the ones in sight.
    static let buffer = 2

    let columns: Int
    let isList: Bool
    let rows: [Row]
    /// Where each row starts (and one more entry: the end of the last row).
    let offsets: [CGFloat]

    static func columns(forWidth width: CGFloat) -> Int {
        guard width.isFinite else { return 1 }
        let usable = width - 2 * horizontalPadding
        return max(1, Int(((usable + cellSpacing) / (cellWidth + cellSpacing)).rounded(.down)))
    }

    init(groupSizes: [Int], columns: Int, list: Bool = false) {
        let columns = max(1, columns)
        self.columns = list ? 1 : columns
        self.isList = list
        var rows: [Row] = []
        var offsets: [CGFloat] = []
        var y = Self.topInset
        for (group, size) in groupSizes.enumerated() where size > 0 {
            rows.append(.header(group: group))
            offsets.append(y)
            y += list ? Self.listHeaderHeight : Self.headerHeight
            if list {
                for index in 0..<size {
                    rows.append(.file(group: group, index: index))
                    offsets.append(y)
                    y += Self.listRowHeight
                }
                continue
            }
            var start = 0
            while start < size {
                let end = min(size, start + columns)
                rows.append(.posters(group: group, range: start..<end))
                offsets.append(y)
                y += Self.posterRowHeight
                start = end
            }
        }
        offsets.append(y)
        self.rows = rows
        self.offsets = offsets
    }

    var contentHeight: CGFloat { (offsets.last ?? Self.topInset) + Self.bottomInset }

    /// The rows to build for a scroll offset and a viewport height.
    func window(offset: CGFloat, viewport: CGFloat) -> Range<Int> {
        guard !rows.isEmpty else { return 0..<0 }
        let top = offset.isFinite ? max(0, offset) : 0
        let bottom = top + (viewport.isFinite ? max(viewport, 1) : 600)
        let first = rowIndex(at: top)
        let last = rowIndex(at: bottom)
        return max(0, first - Self.buffer)..<min(rows.count, last + 1 + Self.buffer)
    }

    /// The row holding a vertical position (binary search over the row starts).
    func rowIndex(at y: CGFloat) -> Int {
        var low = 0, high = rows.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The vertical position of a file, for scrolling it into view.
    func offset(ofGroup group: Int, index: Int) -> CGFloat? {
        for (i, row) in rows.enumerated() {
            if case .posters(let g, let range) = row, g == group, range.contains(index) { return offsets[i] }
            if case .file(let g, let at) = row, g == group, at == index { return offsets[i] }
        }
        return nil
    }
}

/// A file that is only in the cloud (iCloud Drive, Dropbox, OneDrive): reading any of it makes macOS download all of it.
enum CloudFile {
    /// The file's flags; tests stand in for it, since only the system can make such a file.
    nonisolated(unsafe) static var flags: (String) -> UInt32 = { path in var info = stat(); return stat(path, &info) == 0 ? info.st_flags : 0 }
    static func isAway(_ path: String) -> Bool { flags(path) & UInt32(SF_DATALESS) != 0 }
}
