import CryptoKit
import Foundation

/// What of the servers is kept on this Mac (design 15, PLAN.md 2.7), in the caches: one folder for each server, private, not in backups.
/// Every name is a hash, and no file holds a server's name, address or token. After `forget` nothing made before may write again.
final class PlexDisk: @unchecked Sendable {
    static let pictureLimit = 400 << 20
    static let titlesLimit = 64 << 20
    static let titlesLimitEach = 12 << 20
    static let pagesLimit = 2 << 20

    /// Tests and debug runs have a folder of their own.
    static let shared = PlexDisk(root: {
        if StateIsolation.isActive {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReelPlexCache-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(url)
            return url
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.reel.app", isDirectory: true).appendingPathComponent("Plex", isDirectory: true)
    }())

    enum Kind: String, CaseIterable { case titles = "titles", picture = "pic", page = "seen" }

    let root: URL
    private let limits: (pictures: Int, titles: Int)
    /// Held while files are written, counted and removed: never by the main thread.
    private let lock = NSLock()
    /// Guards the two numbers under it and is never held for longer than they take to read: a page asks for them on the main thread.
    private let numbers = NSLock()
    private var all = 0
    private var forgotten: [PlexServerKey: Int] = [:]
    private var mainThread = 0
    /// The size of all pictures, counted once and then kept up to date.
    private var pictureBytes: Int?
    private var written = 0

    init(root: URL, pictureLimit: Int = PlexDisk.pictureLimit, titlesLimit: Int = PlexDisk.titlesLimit) {
        self.root = root
        limits = (pictureLimit, titlesLimit)
    }

    /// Goes up with every `forget` of this server: what was made before writes nothing any more.
    func generation(_ server: PlexServerKey) -> Int { numbers.withLock { all + (forgotten[server] ?? 0) } }
    /// How often a file was read, written or removed on the main thread: never (tests).
    var onMainThread: Int { numbers.withLock { mainThread } }
    private func note() { if Thread.isMainThread { numbers.withLock { mainThread += 1 } } }
    /// Files written (tests).
    var writes: Int { lock.withLock { written } }

    static func name(_ parts: [String]) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func folder(_ server: PlexServerKey) -> URL { root.appendingPathComponent(Self.name([server.raw]), isDirectory: true) }

    func url(_ server: PlexServerKey, _ name: String, _ kind: Kind) -> URL { folder(server).appendingPathComponent("\(name).\(kind.rawValue)") }

    /// nil: not there, or larger than anything that was written here. `seen`: it counts as looked at now.
    func read(_ server: PlexServerKey, _ name: String, _ kind: Kind, limit: Int, seen: Bool = false) -> Data? {
        note()
        let file = url(server, name, kind)
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { return nil }
        guard size <= limit, let data = try? Data(contentsOf: file) else { remove(server, name, kind); return nil }
        // (Not on every look: an hour is exact enough to say what goes first.)
        if seen, -(values.contentModificationDate ?? .distantPast).timeIntervalSinceNow > 3_600 {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        }
        return data
    }

    @discardableResult
    func write(_ data: Data, _ server: PlexServerKey, _ name: String, _ kind: Kind, generation: Int) -> Bool {
        let limit = kind == .titles ? PlexDisk.titlesLimitEach : kind == .page ? PlexDisk.pagesLimit : 16 << 20
        guard data.count <= limit else { return false }
        note()
        return lock.withLock {
            guard generation == self.generation(server) else { return false }
            let manager = FileManager.default, folder = folder(server), file = url(server, name, kind)
            do {
                if !manager.fileExists(atPath: folder.path) {
                    try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    var hidden = root
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? hidden.setResourceValues(values)
                }
                let before = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                try data.write(to: file, options: .atomic)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                written += 1
                if kind == .picture {
                    pictureBytes = pictureBytes.map { $0 + data.count - before } ?? files(.picture).reduce(0) { $0 + $1.size }
                    if pictureBytes! > limits.pictures { pictureBytes = prune(.picture, to: limits.pictures / 10 * 9, keeping: file) }
                } else if kind == .titles {
                    _ = prune(.titles, to: limits.titles, keeping: file)
                }
                return true
            } catch {
                return false
            }
        }
    }

    func remove(_ server: PlexServerKey, _ name: String, _ kind: Kind) {
        note()
        let file = url(server, name, kind)
        lock.withLock {
            guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, (try? FileManager.default.removeItem(at: file)) != nil else { return }
            if kind == .picture { pictureBytes = pictureBytes.map { max(0, $0 - size) } }
        }
    }

    /// Signing out: everything of one server.
    func forget(_ server: PlexServerKey) {
        note()
        numbers.withLock { forgotten[server, default: 0] += 1 }
        lock.withLock {
            pictureBytes = nil
            try? FileManager.default.removeItem(at: folder(server))
        }
    }

    /// Signing out: everything of every server, the certificate files too.
    func forgetAll() {
        note()
        numbers.withLock { all += 1 }
        lock.withLock {
            pictureBytes = nil
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Clear: pictures, titles and last pages go, and whoever is signed in goes on and may write again.
    /// (The certificate files stay: a film that plays may need its own at the next connection.)
    func clear() {
        note()
        lock.withLock {
            pictureBytes = nil
            for kind in Kind.allCases { for file in files(kind) { try? FileManager.default.removeItem(at: file.url) } }
        }
    }

    func bytes(_ kind: Kind) -> Int {
        note()
        return lock.withLock { files(kind).reduce(0) { $0 + $1.size } }
    }

    private func files(_ kind: Kind) -> [(url: URL, size: Int, seen: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        return walk.compactMap { found in
            guard let url = found as? URL, url.pathExtension == kind.rawValue, let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
    }

    /// The least recently seen go first. Returns what is left.
    private func prune(_ kind: Kind, to limit: Int, keeping: URL) -> Int {
        let all = files(kind)
        var total = all.reduce(0) { $0 + $1.size }
        guard total > limit else { return total }
        for old in all.sorted(by: { $0.seen < $1.seen }) where old.url.lastPathComponent != keeping.lastPathComponent {
            if (try? FileManager.default.removeItem(at: old.url)) != nil { total -= old.size }
            if total <= limit { break }
        }
        return total
    }
}
