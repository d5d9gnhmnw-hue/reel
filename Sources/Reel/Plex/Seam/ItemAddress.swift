import CryptoKit
import Foundation

/// `reelplex://3f0c9a1b22d4e6f7/12345/0`: server, item, part. No host, no token, no title: it may be kept, logged and compared.
/// What really gets opened is made from it at the last moment (`SourceItems.openable`).
struct PlexItemAddress: Hashable, Sendable {
    static let scheme = "reelplex"

    let server: PlexServerKey
    let item: PlexItemID
    /// 0, or more for a film in several files.
    let part: Int

    init(server: PlexServerKey, item: PlexItemID, part: Int = 0) {
        self.server = server
        self.item = item
        self.part = max(0, part)
    }

    /// nil for everything that is not written exactly as `url` writes it, so that one title has one address.
    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme?.lowercased() == Self.scheme,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.percentEncodedQuery == nil, parts.percentEncodedFragment == nil,
              let host = parts.percentEncodedHost, let server = PlexServerKey(raw: host) else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 3, path[0].isEmpty, let raw = String(path[1]).removingPercentEncoding, let item = PlexItemID(raw),
              let part = Int(path[2]), (0...9_999).contains(part) else { return nil }
        self.init(server: server, item: item, part: part)
        guard self.url.absoluteString == url.absoluteString else { return nil }
    }

    var url: URL {
        // A ratingKey is an opaque string: whatever is in it stays inside its own place in the path.
        let id = item.raw.addingPercentEncoding(withAllowedCharacters: Self.plain) ?? "0"
        return URL(string: "\(Self.scheme)://\(server.raw)/\(id)/\(part)")!
    }

    private static let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
}

/// The first 16 hexadecimal digits of the SHA-256 of a server's `machineIdentifier`: the same at home, away and after a new certificate, and it names nobody.
struct PlexServerKey: Hashable, Codable, Sendable {
    let raw: String

    init(machineIdentifier: String) {
        raw = SHA256.hash(data: Data(machineIdentifier.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    init?(raw: String) {
        guard raw.utf8.count == 16, raw.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.raw = raw
    }
}

/// A `ratingKey`: an opaque string, never taken for a number.
struct PlexItemID: Hashable, Codable, Sendable {
    let raw: String

    /// nil for an empty one and for one that no server would send.
    init?(_ raw: String) {
        guard !raw.isEmpty, raw.utf8.count <= 200, !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        self.raw = raw
    }
}

extension URL {
    /// A title of a source that is not a plain address. Cheap, and takes no lock.
    var isSourceItem: Bool { !isFileURL && SourceItems.schemes.contains(scheme?.lowercased() ?? "") }

    /// What a person may read for this address: the title the source knows it by, else the last path component. A source item's own last component is the number of a file.
    var shownName: String { isSourceItem ? SourceItems.name(self) : lastPathComponent }

    /// The same without a file's suffix. (A title keeps its dots: "Dr. Strangelove" has no suffix.)
    var shownStem: String { isSourceItem ? SourceItems.name(self) : deletingPathExtension().lastPathComponent }

    /// The same as a whole file name, for code that cuts a suffix off.
    var shownFileName: String { isSourceItem ? fileStem + ".mkv" : lastPathComponent }

    /// The same as the beginning of a file's name.
    var fileStem: String { isSourceItem ? ConvertNaming.sanitized(SourceItems.name(self)) : deletingPathExtension().lastPathComponent }
}
