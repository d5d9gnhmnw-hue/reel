import Foundation

/// What a file is apart from its address, kept beside each saved place and each Library mark so that both follow a film that was renamed, moved or
/// copied: its name, its size and, where the volume has them, the volume's code with the file's number on it (which survives a rename and a move there).
struct FileIdentity: Codable, Equatable, Sendable {
    var name: String
    var size: Int64
    var disk: String?

    static let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .fileIdentifierKey, .volumeUUIDStringKey]

    /// Asked about one address: is this what `earlier` was? (Not by the number on the disk: a USB stick may give new ones each time it is plugged in. But a file
    /// that kept its number and grew is a recording or a download that went on.)
    func isSameFile(as earlier: FileIdentity) -> Bool { name == earlier.name && (size == earlier.size || size > earlier.size && disk != nil && disk == earlier.disk) }

    static func disk(of values: URLResourceValues) -> String? {
        guard let volume = values.volumeUUIDString, let file = values.fileIdentifier else { return nil }
        return "\(volume)/\(file)"
    }

    /// Asks the drive: never on the main thread. Nil for a folder, an empty file and anything that cannot be looked at.
    static func of(_ url: URL) -> FileIdentity? {
        guard url.isFileURL, let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys), values.isRegularFile == true,
              let size = values.fileSize, size > 0 else { return nil }
        return FileIdentity(name: url.lastPathComponent, size: Int64(size), disk: disk(of: values))
    }

    /// Kept entries, arranged so that one file can be looked for among many.
    struct Index {
        private var byDisk: [String: [String]] = [:]
        private var byName: [String: [String]] = [:]
        private var volumes: [String: Substring] = [:]

        init(_ entries: [String: FileIdentity]) {
            for (key, entry) in entries {
                if let disk = entry.disk { volumes[key] = disk.prefix { $0 != "/" }; byDisk["\(entry.size)/\(disk)", default: []].append(key) }
                byName["\(entry.size)/\(entry.name.precomposedStringWithCanonicalMapping)", default: []].append(key)
            }
        }

        /// The one entry, other than `own`, that is this file. The file itself (renamed or moved on its volume) counts before a file of the same name
        /// and size; when two entries match, neither does.
        /// Name and size say nothing about another file on the same volume, nor about a DVD's parts (every full one has the same of both).
        func match(_ file: FileIdentity, excluding own: String) -> (key: String, sameFile: Bool)? {
            if let disk = file.disk {
                let same = (byDisk["\(file.size)/\(disk)"] ?? []).filter { $0 != own }
                if !same.isEmpty { return same.count == 1 ? (same[0], true) : nil }
            }
            if (file.name as NSString).pathExtension.lowercased() == "vob" { return nil }
            let volume = file.disk.map { $0.prefix { $0 != "/" } }
            let alike = (byName["\(file.size)/\(file.name.precomposedStringWithCanonicalMapping)"] ?? [])
                .filter { $0 != own && (volume == nil || volumes[$0] != volume) }
            return alike.count == 1 ? (alike[0], false) : nil
        }
    }
}
