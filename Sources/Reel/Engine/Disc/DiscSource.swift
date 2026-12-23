import CDisc
import Foundation

/// Where a disc comes from and how to hand it to the libraries.
struct DiscSource: Equatable, Codable {
    enum Origin: String, Codable { case folder, image, volume }

    /// What the user opened (a VIDEO_TS or BDMV folder, a folder holding one, an image, a mounted disc).
    var opened: URL
    /// What the libraries open: the folder that holds VIDEO_TS / BDMV, or the image file.
    var root: URL
    var origin: Origin
    /// nil for an image until its content was looked at (see `DiscSource.classify`).
    var kind: DiscKind?
    var name: String

    /// The identity used for resume positions, bookmarks and Continue Watching: stable across renames of the folder only
    /// as far as the volume label goes, so it is the standardized path of the root plus the kind.
    var identity: String { root.standardizedFileURL.path }

    /// A disc in a drive, where a second reader makes the head travel back and forth.
    var isInDrive: Bool { Self.isDrive(origin: origin, fileSystem: origin == .volume ? OpticalMedia.fileSystemType(of: root) : nil) }

    static func isDrive(origin: Origin, fileSystem: String?) -> Bool { origin == .volume && ["udf", "cd9660"].contains(fileSystem) }
}

enum DiscDetector {
    /// Image extensions that are checked by content. Other unknown extensions are only checked when the file begins like a disc.
    static let imageExtensions: Set<String> = ["iso", "img", "udf", "toast", "cdr"]

    private static func children(of folder: URL) -> [String: URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: []) else { return [:] }
        var map: [String: URL] = [:]
        for e in entries { map[e.lastPathComponent.lowercased()] = e }
        return map
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    /// DVD-Video: a VIDEO_TS folder holds VIDEO_TS.IFO. Blu-ray and AVCHD: a BDMV folder holds index.bdmv (or a PLAYLIST folder).
    private static func folderKind(_ folder: URL) -> DiscKind? {
        let entries = children(of: folder)
        if entries["video_ts.ifo"] != nil || entries["video_ts.bup"] != nil { return .dvd }
        if entries["index.bdmv"] != nil || entries["playlist"] != nil || entries["index.bdm"] != nil { return .bluray }
        return nil
    }

    /// The disc a URL stands for, judged from file names and the first sectors only: nothing in a hostile image is parsed here.
    /// An image comes back with `kind == nil` (see `classify`).
    static func detect(_ url: URL) -> DiscSource? {
        guard url.isFileURL else { return nil }
        DriveQuestions.looking(at: url)
        let path = url.standardizedFileURL
        if isDirectory(path) {
            let lower = path.lastPathComponent.lowercased()
            let parent = path.deletingLastPathComponent()
            if lower == "video_ts", folderKind(path) == .dvd {
                return DiscSource(opened: url, root: parent, origin: originOfFolder(parent), kind: .dvd, name: displayName(parent))
            }
            if lower == "bdmv", folderKind(path) == .bluray {
                return DiscSource(opened: url, root: parent, origin: originOfFolder(parent), kind: .bluray, name: displayName(parent))
            }
            let entries = children(of: path)
            if let ts = entries["video_ts"], isDirectory(ts), folderKind(ts) == .dvd {
                return DiscSource(opened: url, root: path, origin: originOfFolder(path), kind: .dvd, name: displayName(path))
            }
            if let bd = entries["bdmv"], isDirectory(bd), folderKind(bd) == .bluray {
                return DiscSource(opened: url, root: path, origin: originOfFolder(path), kind: .bluray, name: displayName(path))
            }
            // A DVD copied without its VIDEO_TS wrapper: the IFO files sit right here.
            if entries["video_ts.ifo"] != nil {
                return DiscSource(opened: url, root: path, origin: originOfFolder(path), kind: .dvd, name: displayName(path))
            }
            return nil
        }
        // Only a regular file is ever opened to look inside: a pipe (FIFO) can be opened once, and a device may block.
        var info = stat()
        guard stat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, FileManager.default.isReadableFile(atPath: path.path) else { return nil }
        let ext = path.pathExtension.lowercased()
        if imageExtensions.contains(ext) || (!MediaTypes.all.contains(ext) && !MediaTypes.isSubtitle(path) && looksLikeDiscImage(path)) {
            guard looksLikeDiscImage(path) else { return nil }
            return DiscSource(opened: url, root: path, origin: .image, kind: nil, name: path.deletingPathExtension().lastPathComponent)
        }
        return nil
    }

    private static func originOfFolder(_ folder: URL) -> DiscSource.Origin {
        folder.path.hasPrefix("/Volumes/") ? .volume : .folder
    }

    private static func displayName(_ folder: URL) -> String {
        let name = folder.lastPathComponent
        return name.isEmpty ? "Disc" : name
    }

    /// An ISO 9660 or UDF image has "CD001" (or "BEA01", "NSR02", "NSR03") in one of the volume descriptors from sector 16 on.
    static func looksLikeDiscImage(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= 0x8000 + 4 * 2048 else { return false }
        for sector in 16..<24 {
            try? handle.seek(toOffset: UInt64(sector * 2048))
            guard let data = try? handle.read(upToCount: 8), data.count == 8 else { return false }
            let tag = String(decoding: data[1..<6], as: UTF8.self)
            if ["CD001", "BEA01", "NSR02", "NSR03", "TEA01"].contains(tag) { return true }
        }
        return false
    }

    /// Looks into an image with libudfread and says whether it is a DVD-Video or a Blu-ray disc, plus its volume label.
    /// Parses the image: call it from the guarded helper (see DiscGuard), not from the interface.
    static func classify(image: URL) -> (kind: DiscKind, label: String)? {
        guard let udf = udfread_init() else { return nil }
        defer { udfread_close(udf) }
        guard udfread_open(udf, image.path) == 0 else { return nil }
        let label = udfread_get_volume_id(udf).map { String(cString: $0) } ?? ""
        func exists(_ path: String) -> Bool {
            guard let file = udfread_file_open(udf, path) else { return false }
            udfread_file_close(file)
            return true
        }
        if exists("/VIDEO_TS/VIDEO_TS.IFO") { return (.dvd, label) }
        if exists("/BDMV/index.bdmv") || exists("/BDMV/INDEX.BDM") || exists("/BDMV/PLAYLIST") { return (.bluray, label) }
        if let dir = udfread_opendir(udf, "/BDMV") { udfread_closedir(dir); return (.bluray, label) }
        if let dir = udfread_opendir(udf, "/VIDEO_TS") { udfread_closedir(dir); return (.dvd, label) }
        return nil
    }
}

/// Reads sectors of DVD data without involving libdvdread, to tell a scrambled disc from a clear one.
enum DiscProtectionCheck {
    /// True when sectors of `vob` (a plain file, or an image with the VOB at `firstSector`) carry the scrambling bits.
    static func isScrambled(file: URL, firstSector: Int64 = 0, sectors: Int64) -> Bool {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard sectors > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: Int(REEL_DVD_BLOCK) * 4)
        // A few samples across the file: the beginning, the middle, and a spot near the end.
        let spots: [Int64] = [0, sectors / 3, sectors / 2, (sectors * 5) / 6].map { max(0, min($0, sectors - 4)) }
        var checked = 0, scrambled = 0
        for spot in Set(spots).sorted() {
            let got = reel_pread_sectors(fd, firstSector + spot, 4, &buffer)
            guard got > 0 else { continue }
            for i in 0..<Int(got) {
                let sector = Array(buffer[i * Int(REEL_DVD_BLOCK)..<(i + 1) * Int(REEL_DVD_BLOCK)])
                // Navigation packs (private stream 2 right after the system header) are never scrambled.
                if sector.count > 41, sector[38] == 0, sector[39] == 0, sector[40] == 1, sector[41] == 0xBF { continue }
                guard sector.count > 0x14, sector[0] == 0, sector[1] == 0, sector[2] == 1, sector[3] == 0xBA else { continue }
                checked += 1
                if reel_dvd_sector_is_scrambled(sector) != 0 { scrambled += 1 }
            }
        }
        return checked > 0 && scrambled * 2 >= checked
    }
}
