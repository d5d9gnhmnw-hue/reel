import CryptoKit
import Foundation

/// Every index file of a DVD (.IFO) has a copy on the disc (.BUP). libdvdread goes to the copy by itself, with two exceptions in the title list of
/// VIDEO_TS.IFO: a file that ends there crashes it, and one that cannot be read there gives a disc without titles. For a folder or a mounted disc with such a
/// file, both libraries get a folder of links instead, in which the damaged file's name leads to its copy. Images are read by sectors and are left alone.
enum DVDBackupFiles {
    /// The path to give to libdvdread and libdvdnav for the disc at `root`: the same one, unless an index file is damaged and its copy is whole. Then it is
    /// never the disc's own, which the library may not survive: without a place for the links the path leads nowhere, and the disc is refused.
    static func readablePath(_ root: String, links: URL = FileManager.default.temporaryDirectory, read: (URL) -> Data? = { try? Data(contentsOf: $0) }) -> String {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: root)
        guard let inside = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
              case let video = inside.first(where: { $0.lastPathComponent.uppercased() == "VIDEO_TS" }) ?? folder,   // or the files right in the folder
              let files = try? fm.contentsOfDirectory(at: video, includingPropertiesForKeys: [.fileSizeKey]) else { return root }
        let byName = Dictionary(files.map { ($0.lastPathComponent.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var replaced: [URL: URL] = [:]
        for (name, file) in byName where name.hasSuffix(".IFO") {
            guard let backup = byName[String(name.dropLast(3)) + "BUP"], let size = length(of: file), let whole = length(of: backup), whole > 0 else { continue }
            // Shorter than its copy is not enough: a disc may have new, shorter files beside old copies. Only the main file is read to its end.
            guard (size < whole && size < ownLength(of: file)) || (name == "VIDEO_TS.IFO" && (read(file)?.count ?? 0) < size) else { continue }
            guard let copy = read(backup), copy.count == whole, copy.starts(with: header) else { continue }
            replaced[file] = backup
        }
        return replaced.isEmpty ? root : folderOfLinks(to: files, replacing: replaced, in: links)
    }

    private static let header = Data("DVDVIDEO-".utf8)

    private static func length(of file: URL) -> Int? { (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }

    /// How long the file says it is: the number of its last sector stands at byte 28, in VIDEO_TS.IFO and VTS_xx_0.IFO alike.
    private static func ownLength(of file: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .max }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 32), head.count == 32, head.starts(with: header) else { return .max }
        return (head[28..<32].reduce(0) { $0 << 8 | Int($1) } + 1) * 2048
    }

    /// One folder per state of the disc, in the temporary folder: opening a disc asks for it several times, from two processes.
    private static func folderOfLinks(to files: [URL], replacing: [URL: URL], in temporary: URL) -> String {
        let fm = FileManager.default
        let links = files.map { "\($0.path)\n\((replacing[$0] ?? $0).path)" }.sorted()
        let digest = SHA256.hash(data: Data(links.joined(separator: "\n").utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let place = temporary.appendingPathComponent("reel-dvd-\(digest)", isDirectory: true)
        func isWhole() -> Bool { (try? fm.contentsOfDirectory(atPath: place.appendingPathComponent("VIDEO_TS").path))?.count == files.count }
        if isWhole() { return place.path }
        let draft = temporary.appendingPathComponent("reel-dvd-\(UUID().uuidString)", isDirectory: true)
        let video = draft.appendingPathComponent("VIDEO_TS", isDirectory: true)
        do {
            try fm.createDirectory(at: video, withIntermediateDirectories: true)
            for file in files { try fm.createSymbolicLink(at: video.appendingPathComponent(file.lastPathComponent), withDestinationURL: replacing[file] ?? file) }
        } catch {
            try? fm.removeItem(at: draft)
            return isWhole() ? place.path : draft.path   // which is not there
        }
        // There is never a moment without the folder: another reader may be about to open it.
        if renamex_np(draft.path, place.path, UInt32(RENAME_EXCL)) == 0 { return place.path }
        guard isWhole() || renamex_np(draft.path, place.path, UInt32(RENAME_SWAP)) == 0 else { return draft.path }
        try? fm.removeItem(at: draft)   // another reader was faster, or macOS had cleared a part of the old folder
        return place.path
    }
}
