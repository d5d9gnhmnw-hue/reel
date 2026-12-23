import Foundation

/// The two disc formats Reel opens, from a folder, an image or a disc in a drive.
enum DiscKind: String, Codable, Equatable {
    case dvd, bluray

    /// "DVD (libdvdnav)" / "Blu-ray (libbluray)": the name shown in the statistics panel and the info sheet.
    var libraryLabel: String { self == .dvd ? "DVD (libdvdnav)" : "Blu-ray (libbluray)" }
    var shortLabel: String { self == .dvd ? "DVD" : "Blu-ray" }
    /// The container the disc's byte stream is demuxed as.
    var containerName: String { self == .dvd ? "mpeg" : "mpegts" }
}

/// One title of a disc: a DVD title, or a Blu-ray playlist worth offering.
struct DiscTitle: Codable, Equatable, Identifiable {
    /// 1-based title number (DVD) or position in the offered list (Blu-ray); what the Disc ▸ Titles menu shows and selects.
    var id: Int
    /// Blu-ray playlist number (the 00000 of 00000.mpls); nil for DVD.
    var playlist: Int?
    var duration: Double
    var chapterCount: Int
    var angleCount: Int
    /// The title Play Main Title chooses.
    var isMain = false
    /// Why the title is probably not the feature (a "fake" playlist that repeats itself, a short menu loop); nil when it looks real.
    var caution: String?

    var label: String { playlist.map { String(format: "Playlist %05d", $0) } ?? "Title \(id)" }

    /// "Playlist 00001 · 1:52:03 · 28 chapters · 2 angles · Main": what the Titles menu and the picker show for it.
    var detailLine: String {
        var parts = [label, PlayerModel.discDurationLabel(duration)]
        parts.append("\(chapterCount) chapter\(chapterCount == 1 ? "" : "s")")
        if angleCount > 1 { parts.append("\(angleCount) angles") }
        if isMain { parts.append("Main") }
        return parts.joined(separator: " · ")
    }
}

/// What the player needs to know about one elementary stream before the first packet is read.
struct DiscStreamSpec: Codable, Equatable {
    enum Kind: String, Codable { case video, audio, subtitle }
    var kind: Kind
    /// FFmpeg codec name ("mpeg2video", "ac3", "dvd_subtitle", "hevc", "hdmv_pgs_subtitle").
    var codec: String
    /// Program-stream id (DVD) or transport-stream PID (Blu-ray).
    var streamID: Int
    /// ISO 639-1 where it exists ("en"), else the three-letter code.
    var language: String?
    var title: String?
    var channels = 0
    var sampleRate = 0
    var width = 0
    var height = 0
    var frameRate = 0.0
    var aspectWide = false
    var isForced = false
    var isDefault = false
    /// "hdr10", "dolbyvision" or nil (SDR / unknown), from the disc's own tables.
    var dynamicRange: String?
}

struct DiscChapterSpec: Codable, Equatable {
    var start: Double
    var end: Double
    var title: String?
}

/// Everything known about one opened title.
struct DiscLayout: Equatable {
    var kind: DiscKind
    var discName: String
    var title: DiscTitle
    var streams: [DiscStreamSpec]
    var chapters: [DiscChapterSpec]
    var duration: Double { title.duration }
    /// Palette of the DVD subpicture streams as 16 YCrCb words (libdvdnav's CLUT), when known.
    var subpicturePalette: [UInt32] = []
    /// "NTSC" / "PAL" for a DVD.
    var videoStandard: String?
}

/// The plain sentences the player shows when a disc cannot be played.
enum DiscError: LocalizedError, Equatable {
    case copyProtected
    case notADisc(String)
    case damaged(String)
    case noPlayableTitle
    case menusOnly(String)
    case helperFailed(String)

    var errorDescription: String? {
        switch self {
        case .copyProtected: "This disc is copy-protected. Reel plays only unprotected discs."
        case .notADisc(let name): "\(name) is not a DVD or Blu-ray disc."
        case .damaged(let detail): "This disc could not be read: \(detail)"
        case .noPlayableTitle: "This disc has no title Reel can play."
        case .menusOnly(let why): why
        case .helperFailed(let why): "This disc image could not be checked: \(why)"
        }
    }
}

/// Diagnostics from libdvdread, libdvdnav and libbluray: the last lines are kept for the failure message and the statistics panel.
final class DiscLog: @unchecked Sendable {
    static let shared = DiscLog()
    private let lock = NSLock()
    private var lines: [String] = []
    /// Where the reading of the current disc stands, for the statistics panel.
    func add(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        lines.append(trimmed)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }
    var recent: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    var lastError: String? { recent.last(where: { $0.lowercased().contains("error") || $0.lowercased().contains("can't") || $0.lowercased().contains("could not") }) }
    func reset() { lock.lock(); lines.removeAll(); lock.unlock() }
}
