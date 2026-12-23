import Foundation

/// A short description of what is on a disc folder or image, to tell "the same disc" from "another disc that now sits at the same path"
/// (a volume name or image name is reused all the time). Folders: the names and sizes of the disc's own structure files (not dates: a copy
/// changes those; not what Finder or a media manager puts beside them). Images: the size and a checksum of the first 80 KB (the volume
/// descriptor lives at 32 KB). What people have stored for a disc hangs on this, so anything that cannot be read makes it nil, never different.
enum DiscFingerprint {
    /// nil when there is nothing to look at (the path is gone, it is not a disc layout, or a part of it cannot be read): nothing is then compared.
    static func of(_ root: URL) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? folder(root) : image(root)
    }

    /// Whether `was` is surely another disc than `now`. Up to 1.0.3 the code of a folder ("f:") counted every file in it, also the ones Finder
    /// adds and changes, so a difference from such a code says nothing.
    static func isAnother(_ was: String?, than now: String?) -> Bool {
        guard let was, let now else { return false }
        return was != now && !was.hasPrefix("f:")
    }

    private static let structureFiles: Set<String> = ["ifo", "bup", "vob", "bdmv", "bdm", "mpls", "mpl", "clpi", "cpi"]

    /// The structure files of one folder with their sizes, empty when the folder is not there, nil when it cannot be read.
    private static func files(in dir: URL) -> [(name: String, size: Int64)]? {
        var info = stat()
        guard stat(dir.path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? [] : nil }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return [] }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        var found: [(String, Int64)] = []
        for name in names.filter({ !$0.hasPrefix(".") && structureFiles.contains(($0 as NSString).pathExtension.lowercased()) }).sorted().prefix(400) {
            guard stat(dir.appendingPathComponent(name).path, &info) == 0 else {
                if errno == ENOENT { continue }
                return nil
            }
            if (info.st_mode & S_IFMT) == S_IFREG { found.append((name.lowercased(), Int64(info.st_size))) }
        }
        return found
    }

    private static func folder(_ root: URL) -> String? {
        var parts: [String] = []
        for sub in ["VIDEO_TS", "BDMV", "BDMV/PLAYLIST", "BDMV/CLIPINF"] {
            guard let found = files(in: root.appendingPathComponent(sub)) else { return nil }
            parts += found.map { "\(sub)/\($0.name):\($0.size)" }
        }
        // A DVD copied without its VIDEO_TS wrapper: the files sit in the folder itself.
        if parts.isEmpty {
            guard let found = files(in: root) else { return nil }
            parts = found.filter { $0.name.hasSuffix(".ifo") }.map { "\($0.name):\($0.size)" }
        }
        return parts.isEmpty ? nil : "d:" + hash(Array(parts.joined(separator: "|").utf8))
    }

    private static func image(_ file: URL) -> String? {
        var info = stat()
        guard stat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 80 * 1024), head.count == min(80 * 1024, Int(info.st_size)) else { return nil }
        return "i:\(info.st_size):" + hash(Array(head))
    }

    /// FNV-1a, 64 bit: enough to tell two discs apart, not a security check.
    private static func hash(_ bytes: [UInt8]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}
