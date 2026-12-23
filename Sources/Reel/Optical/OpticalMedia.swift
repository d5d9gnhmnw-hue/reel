import Darwin
import Foundation

/// A mounted Audio CD or Video CD (or a copy of one in a folder), looked at as a list of things to play.
struct OpticalDisc: Equatable {
    enum Kind: Equatable {
        case audioCD
        case videoCD(VideoCDVariant)
        var label: String {
            switch self {
            case .audioCD: "Audio CD"
            case .videoCD(let v): v.label
            }
        }
    }

    struct Track: Equatable, Identifiable {
        var number: Int
        var title: String
        /// The file to play: an AIFF track, or an AVSEQ file.
        var url: URL
        var seconds: Double?
        var id: Int { number }
    }

    var kind: Kind
    var root: URL
    var name: String
    var tracks: [Track]
    /// Where the titles came from, for the report: "table of contents", "file names", "numbered".
    var titleSource: String
}

enum VideoCDVariant: String, Equatable {
    case vcd, svcd
    var label: String { self == .vcd ? "Video CD" : "Super Video CD" }
    var folder: String { self == .vcd ? "MPEGAV" : "MPEG2" }
}

/// Titles Reel gives to files that have none of their own (CD tracks): looked up by the playlist rows and the window title.
final class OpticalTitles: @unchecked Sendable {
    static let shared = OpticalTitles()
    private let lock = NSLock()
    private var titles: [String: String] = [:]
    private static let limit = 4000

    func set(_ discs: OpticalDisc) {
        lock.lock(); defer { lock.unlock() }
        if titles.count > Self.limit { titles.removeAll() }
        for t in discs.tracks { titles[t.url.standardizedFileURL.path] = t.title }
        // Rows already drawn took the file name; they take the disc's track name now.
        Task { @MainActor in PlaylistMetadata.shared.refreshTitles() }
    }

    func title(for url: URL) -> String? {
        guard url.isFileURL else { return nil }
        lock.lock(); defer { lock.unlock() }
        return titles[url.ownAddress.standardizedFileURL.path]
    }

    func removeAll() { lock.lock(); titles.removeAll(); lock.unlock() }
}

enum OpticalMedia {
    /// What a folder or volume is, judged from names and the table of contents only (no track is opened).
    static func detect(_ url: URL) -> OpticalDisc? {
        guard url.isFileURL, isDirectory(url) else { return nil }
        if let cd = AudioCD.detect(url) { return cd }
        return VideoCD.detect(url)
    }

    static func isDirectory(_ url: URL) -> Bool {
        DriveQuestions.looking(at: url)
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    /// A name that is safe to show: no control characters or line breaks, at most 120 characters.
    static func displayText(_ raw: String, fallback: String) -> String {
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "\u{2028}" && $0 != "\u{2029}" && $0 != "\u{202E}" })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(120))
    }

    /// True for a regular file that is not a link (a link on a disc could point anywhere on this Mac).
    static func isPlainFile(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return v.isRegularFile == true && v.isSymbolicLink != true
    }

    /// The leading number of a file name ("12 Audio Track.aiff" → 12, "AVSEQ03.DAT" is not handled here).
    static func leadingNumber(_ name: String) -> Int? {
        let digits = name.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        return Int(digits)
    }

    /// Mounted file systems of Audio CDs are "cddafs".
    static func fileSystemType(of url: URL) -> String? {
        var s = statfs()
        guard statfs(url.path, &s) == 0 else { return nil }
        return withUnsafePointer(to: &s.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) } }
    }
}
