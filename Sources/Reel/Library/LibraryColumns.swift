import Foundation

/// The columns of the Library's list view. Each has one fixed width (the name takes the rest), so a click never moves anything.
enum LibraryColumn: String, CaseIterable, Identifiable, Codable, Sendable {
    case name, duration, resolution, codec, dateAdded, lastPlayed, size, state
    case artist, album, track, year, genre

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "Name"
        case .duration: "Duration"
        case .resolution: "Resolution"
        case .codec: "Codec"
        case .dateAdded: "Date Added"
        case .lastPlayed: "Last Played"
        case .size: "Size"
        case .state: "Watched"
        case .artist: "Artist"
        case .album: "Album"
        case .track: "Track"
        case .year: "Year"
        case .genre: "Genre"
        }
    }

    var width: CGFloat {
        switch self {
        case .name: 0
        case .duration: 74
        case .resolution: 92
        case .codec: 78
        case .dateAdded: 108
        case .lastPlayed: 108
        case .size: 74
        case .state: 84
        case .artist: 130
        case .album: 150
        case .track: 52
        case .year: 52
        case .genre: 96
        }
    }

    var isRightAligned: Bool {
        switch self {
        case .duration, .size, .track, .year: true
        default: false
        }
    }

    /// The sort a click on this column's header chooses (nil: the column cannot be sorted).
    var sort: LibrarySort? {
        switch self {
        case .name: .name
        case .duration: .duration
        case .resolution: .resolution
        case .codec: .codec
        case .dateAdded: .dateAdded
        case .lastPlayed: .recentlyPlayed
        case .size: .size
        case .state: nil
        case .artist: .artist
        case .album: .album
        case .track: .track
        case .year: .year
        case .genre: .genre
        }
    }

    /// Whether the column shows what comes from the header of the file (read in the background).
    var needsFacts: Bool {
        switch self {
        case .resolution, .codec, .artist, .album, .track, .year, .genre: true
        default: false
        }
    }

    static let video: [LibraryColumn] = [.name, .duration, .resolution, .codec, .dateAdded, .lastPlayed, .size]
    static let musicSet: [LibraryColumn] = [.name, .artist, .album, .track, .year, .genre, .duration]
    static let defaults = video

    /// The text of a cell. Empty when the fact is not known (yet).
    /// Formatters are built once: making one per cell cost more than the rest of a row when scrolling the list. Used on the main thread only.
    @MainActor private static let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("yMMMd"); return f
    }()
    @MainActor private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()
    @MainActor static func dateText(_ date: Date) -> String { dateFormatter.string(from: date) }
    @MainActor static func sizeText(_ bytes: Int64) -> String { sizeFormatter.string(fromByteCount: bytes) }

    @MainActor func text(for entry: LibraryEntry, now: Date = Date()) -> String {
        switch self {
        case .name: return entry.file.title
        case .duration: return entry.duration.map { LibraryText.duration($0) } ?? ""
        case .resolution: return entry.facts?.resolutionText ?? ""
        case .codec: return entry.facts?.codec ?? ""
        case .dateAdded: return Self.dateText(entry.file.added)
        case .lastPlayed: return entry.lastPlayed.map { Self.dateText($0) } ?? ""
        case .size: return Self.sizeText(entry.file.size)
        case .state:
            if entry.isMissing { return "Missing" }
            switch entry.progress {
            case .unwatched: return ""
            case .partway(let f): return "\(Int((f * 100).rounded())) %"
            case .watched: return "Watched"
            }
        case .artist: return entry.facts?.artist ?? ""
        case .album: return entry.facts?.album ?? ""
        case .track: return (entry.facts?.track ?? 0) > 0 ? "\(entry.facts?.track ?? 0)" : ""
        case .year: return (entry.facts?.year ?? 0) > 0 ? "\(entry.facts?.year ?? 0)" : ""
        case .genre: return entry.facts?.genre ?? ""
        }
    }
}

/// Which columns are shown, in which order; remembered in the preferences as a comma list. The name column is always first and always there.
enum LibraryColumnChoice {
    static let key = "libraryColumns"

    static func decode(_ text: String?) -> [LibraryColumn] {
        guard let text else { return LibraryColumn.defaults }
        var seen = Set<LibraryColumn>()
        var columns: [LibraryColumn] = []
        for part in text.split(separator: ",") {
            guard let column = LibraryColumn(rawValue: String(part)), column != .name, seen.insert(column).inserted else { continue }
            columns.append(column)
        }
        return [.name] + columns
    }

    static func encode(_ columns: [LibraryColumn]) -> String {
        columns.filter { $0 != .name }.map(\.rawValue).joined(separator: ",")
    }

    /// The width the name column gets: what is left after the others, never less than 160.
    static func nameWidth(total: CGFloat, columns: [LibraryColumn]) -> CGFloat {
        let others = columns.filter { $0 != .name }.reduce(0) { $0 + $1.width }
        return max(160, total - others - 2 * LibraryLayout.horizontalPadding)
    }
}
