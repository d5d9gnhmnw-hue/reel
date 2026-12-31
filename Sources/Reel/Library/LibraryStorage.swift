import CoreServices
import CryptoKit
import Foundation

/// Where the Library keeps its small files. The app's own folders normally; a throwaway folder (removed at exit) while a test or debug flag runs,
/// so nothing of the owner's is read or written.
enum LibraryPaths {
    static var supportDirectory: URL {
        if StateIsolation.isActive {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-library-support-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(url)
            return url
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Reel", isDirectory: true).appendingPathComponent("Library", isDirectory: true)
    }

    static var cacheDirectory: URL {
        if StateIsolation.isActive {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-library-cache-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(url)
            return url
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Reel", isDirectory: true).appendingPathComponent("Library", isDirectory: true)
    }
}

extension LibraryPaths {
    /// A state file that exists but cannot be read is moved aside (name.damaged-DATE) instead of being overwritten by the next save, so a
    /// person's list is never lost silently. Only the three newest copies are kept.
    static func setAsideDamaged(_ file: URL) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 0 else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let target = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).damaged-\(stamp.string(from: Date()))")
        try? fm.removeItem(at: target)
        guard (try? fm.moveItem(at: file, to: target)) != nil else { return }
        ReelLog.warning("Library", "\(file.lastPathComponent) could not be read; it was kept as \(target.lastPathComponent)")
        let prefix = file.lastPathComponent + ".damaged-"
        let old = ((try? fm.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted().dropLast(3)
        for name in old { try? fm.removeItem(at: file.deletingLastPathComponent().appendingPathComponent(name)) }
    }
}

/// The folders the owner added, kept as a small JSON file. Adding a folder is the only thing that makes Reel read it.
final class LibraryStore: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var started: [UUID: URL] = [:]
    private var releases: [UUID: Int] = [:]
    private var releasedAll = 0

    init(directory: URL = LibraryPaths.supportDirectory) {
        file = directory.appendingPathComponent("folders.json")
    }

    func load() -> [LibraryFolder] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: file) else { return [] }
        guard let folders = try? JSONDecoder().decode([LibraryFolder].self, from: data) else {
            LibraryPaths.setAsideDamaged(file)
            return []
        }
        return folders
    }

    func save(_ folders: [LibraryFolder]) {
        lock.lock(); defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(folders).write(to: file, options: .atomic)
        } catch {
            ReelLog.warning("Library", "The list of library folders could not be saved")
        }
    }

    /// A folder entry for a folder the owner picked (a security-scoped bookmark is kept so access survives a relaunch). The path is
    /// the real one (symbolic links followed), the one the file system watcher reports.
    func makeFolder(for url: URL, now: Date = Date()) -> LibraryFolder {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        let bookmark = try? resolved.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        return LibraryFolder(id: UUID(), path: resolved.path, bookmark: bookmark, added: now)
    }

    /// Opens access to the folder from its bookmark (when it has one) and keeps it open until `release`. Returns false when the folder is gone.
    @discardableResult
    func access(_ folder: inout LibraryFolder) -> Bool {
        // The lock is not held while the folder is looked for: a server that is not there can take a long time, and release must not wait.
        lock.lock()
        if started[folder.id] != nil { lock.unlock(); return true }
        let before = (releases[folder.id, default: 0], releasedAll)
        lock.unlock()
        if let bookmark = folder.bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) {
                _ = url.startAccessingSecurityScopedResource()
                folder.path = url.resolvingSymlinksInPath().standardizedFileURL.path
                if stale, let fresh = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) { folder.bookmark = fresh }
                lock.lock()
                // Released, or opened by someone else, while this one was waiting: this opening is given back.
                if before == (releases[folder.id, default: 0], releasedAll), started[folder.id] == nil { started[folder.id] = url } else { url.stopAccessingSecurityScopedResource() }
                lock.unlock()
                return FileManager.default.fileExists(atPath: folder.path)
            }
        }
        return FileManager.default.fileExists(atPath: folder.path)
    }

    func release(_ folder: LibraryFolder) {
        lock.lock(); defer { lock.unlock() }
        releases[folder.id, default: 0] += 1
        started.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
    }

    func releaseAll() {
        lock.lock(); defer { lock.unlock() }
        releasedAll += 1
        started.values.forEach { $0.stopAccessingSecurityScopedResource() }
        started = [:]
    }
}

/// What was played and what was finished, kept for the Library's marks. Only a path and a date per file, at most `limit` files, in a small
/// JSON file (nothing at all in tests and debug runs).
final class LibraryHistory: @unchecked Sendable {
    static let shared = LibraryHistory()
    static let limit = 20_000

    private struct Saved: Codable {
        var played: [String: Date] = [:]
        var finished: [String: Date] = [:]
        /// Which file each path was (absent in a history written by an earlier version).
        var facts: [String: FileIdentity]?
        /// Marked as unwatched by hand and not opened since: these take no other entry's marks or place.
        var cleared: [String: Date]?
    }

    private let file: URL?
    private let lock = NSLock()
    private var saved = Saved()
    private var pendingSave = false

    init(directory: URL? = nil) {
        if let directory {
            file = directory.appendingPathComponent("history.json")
        } else if StateIsolation.isActive {
            file = nil
        } else {
            file = LibraryPaths.supportDirectory.appendingPathComponent("history.json")
        }
        if let file, let data = try? Data(contentsOf: file) {
            if let loaded = try? JSONDecoder().decode(Saved.self, from: data) { saved = loaded } else { LibraryPaths.setAsideDamaged(file) }
        }
    }

    /// Writes what is waiting to be written, now (quitting).
    func saveNow() {
        guard let file else { return }
        lock.lock()
        let data = pendingSave ? try? JSONEncoder().encode(saved) : nil
        lock.unlock()
        guard let data else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// `file`: what the drive said the file is; with it, the marks of a film that was renamed or moved come along.
    func noteOpened(_ url: URL, file: FileIdentity? = nil, at date: Date = Date()) {
        guard url.isFileURL else { return }
        lock.lock()
        if let file {
            let path = url.path
            var facts = saved.facts ?? [:]
            if saved.played[path] == nil, saved.finished[path] == nil, saved.cleared?[path] == nil, let found = FileIdentity.Index(facts.filter { $0.value.size == file.size }).match(file, excluding: path) {
                saved.finished[path] = saved.finished[found.key]
                if found.sameFile { saved.played[found.key] = nil; saved.finished[found.key] = nil; facts[found.key] = nil }
            }
            facts[path] = file
            saved.facts = facts
        }
        saved.played[url.path] = date
        saved.cleared?[url.path] = nil
        Self.trim(&saved.played)
        saved.facts = saved.facts?.filter { saved.played[$0.key] != nil || saved.finished[$0.key] != nil }
        lock.unlock()
        scheduleSave()
    }

    func noteFinished(_ url: URL, at date: Date = Date()) {
        guard url.isFileURL else { return }
        lock.lock()
        saved.finished[url.path] = date
        Self.trim(&saved.finished)
        lock.unlock()
        scheduleSave()
    }

    /// Edit Details put a new file in the place of the one at `url`: its marks stay, and say which file it is now.
    func fileWasRewritten(_ file: FileIdentity, at url: URL) {
        lock.lock()
        let isKept = saved.played[url.path] != nil || saved.finished[url.path] != nil
        if isKept { saved.facts = (saved.facts ?? [:]).merging([url.path: file]) { _, new in new } }
        lock.unlock()
        if isKept { scheduleSave() }
    }

    /// Mark as Watched and Mark as Unwatched, for any number of files at once.
    /// With what the drive said each file is, the mark follows a rename, and one that came along from the file's old address goes with it.
    func setFinished(_ paths: [String], _ finished: Bool, files: [String: FileIdentity] = [:], at date: Date = Date()) {
        lock.lock()
        var facts = saved.facts ?? [:], cleared = saved.cleared ?? [:]
        let index = FileIdentity.Index(facts)
        for path in paths {
            if let file = files[path] {
                if let found = index.match(file, excluding: path), found.sameFile {
                    if saved.played[path] == nil { saved.played[path] = saved.played[found.key] }
                    saved.played[found.key] = nil; saved.finished[found.key] = nil; facts[found.key] = nil
                }
                facts[path] = file
            }
            saved.finished[path] = finished ? date : nil
            cleared[path] = finished ? nil : date
        }
        Self.trim(&saved.finished)
        Self.trim(&cleared)
        saved.cleared = cleared
        saved.facts = facts.filter { saved.played[$0.key] != nil || saved.finished[$0.key] != nil }
        lock.unlock()
        scheduleSave()
    }

    func lastPlayed(_ path: String) -> Date? { lock.lock(); defer { lock.unlock() }; return saved.played[path] }
    func isFinished(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return saved.finished[path] != nil }

    /// Copies for a background pass over thousands of files (one lock, no per-file calls).
    func snapshot() -> (played: [String: Date], finished: Set<String>, facts: [String: FileIdentity], cleared: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        return (saved.played, Set(saved.finished.keys), saved.facts ?? [:], Set((saved.cleared ?? [:]).keys))
    }

    private static func trim(_ dates: inout [String: Date]) {
        guard dates.count > limit else { return }
        for key in dates.sorted(by: { $0.value < $1.value }).prefix(dates.count - limit).map(\.key) { dates.removeValue(forKey: key) }
    }

    private func scheduleSave() {
        guard let file else { return }
        lock.lock()
        if pendingSave { lock.unlock(); return }
        pendingSave = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [self] in
            lock.lock()
            let now = saved
            pendingSave = false
            lock.unlock()
            guard let data = try? JSONEncoder().encode(now) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// Finds the media files under a folder, and looks at single paths when the watcher reports a change.
enum LibraryScanner {
    static let maxFiles = 100_000
    static let keys: [URLResourceKey] = [.fileIdentifierKey, .volumeUUIDStringKey, .isDirectoryKey, .isRegularFileKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey, .creationDateKey]

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// The scan on a background thread that stops when the calling task is cancelled. (A detached task has its own cancel flag, so asking
    /// `Task.isCancelled` inside one never sees the caller's cancel: closing the window used to leave a big scan running to the end.)
    static func scanCancellable(_ folder: LibraryFolder, subtree: URL? = nil, control: LibraryScanControl? = nil) async -> [LibraryFile] {
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { scan(folder, subtree: subtree, cancelled: { flag.isSet }, control: control) }.value
        } onCancel: { flag.set() }
    }

    /// All media files below `subtree` (the folder itself when nil). `cancelled` is asked now and then so a long scan can be abandoned.
    static func scan(_ folder: LibraryFolder, subtree: URL? = nil, cancelled: () -> Bool = { false }, control: LibraryScanControl? = nil) -> [LibraryFile] {
        let root = folder.url
        let start = subtree ?? root
        guard let walker = FileManager.default.enumerator(at: start, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in
            control?.noteUnreadable()
            return true
        }) else { return [] }
        var files: [LibraryFile] = []
        var visited = 0
        for case let url as URL in walker {
            visited += 1
            if visited % 64 == 0 {
                control?.note(files.count, for: folder.id)
                if let control { if control.waitWhilePaused(extraCancel: cancelled) { return files } } else if cancelled() { return files }
            }
            // A disc (DVD-Video or Blu-ray folder) is one item: the folder that holds VIDEO_TS or BDMV, never its dozens of VOB or m2ts parts.
            if let disc = discRoot(at: url, in: folder) {
                walker.skipDescendants()
                if !files.contains(where: { $0.path == disc.path }) { files.append(disc) }
                continue
            }
            // A DVD copied without its VIDEO_TS folder: its IFO and VOB files sit in one folder and are one item.
            if url.lastPathComponent.lowercased() == "video_ts.ifo", let disc = looseDiscRoot(containing: url, in: folder) {
                if !files.contains(where: { $0.path == disc.path }) { files.append(disc) }
                continue
            }
            guard MediaTypes.isMedia(url), let file = file(at: url, in: folder) else { continue }
            files.append(file)
            if files.count >= maxFiles { break }
        }
        return files
    }

    /// The disc folder a VIDEO_TS or BDMV folder belongs to, as one library item (nil for any other path). Only folders with those two names
    /// are looked at, so a big library costs nothing extra.
    static func discRoot(at url: URL, in folder: LibraryFolder) -> LibraryFile? {
        let name = url.lastPathComponent.lowercased()
        guard name == "video_ts" || name == "bdmv", DiscDetector.detect(url) != nil else { return nil }
        return discItem(root: url.deletingLastPathComponent(), in: folder)
    }

    /// The folder of a DVD whose VIDEO_TS.IFO sits right in it (no VIDEO_TS wrapper), as one item.
    static func looseDiscRoot(containing ifo: URL, in folder: LibraryFolder) -> LibraryFile? {
        let root = ifo.deletingLastPathComponent()
        guard DiscDetector.detect(root) != nil else { return nil }
        return discItem(root: root, in: folder)
    }

    /// True for a part (IFO, BUP, VOB) of a DVD that has no VIDEO_TS wrapper: such a part is never a file of its own.
    static func isLooseDiscPart(_ url: URL) -> Bool {
        guard ["vob", "ifo", "bup"].contains(url.pathExtension.lowercased()) else { return false }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.lowercased() == "video_ts.ifo" }
    }

    private static func discItem(root rawRoot: URL, in folder: LibraryFolder) -> LibraryFile? {
        let root = rawRoot.standardizedFileURL
        let rootPath = folder.path.hasSuffix("/") ? String(folder.path.dropLast()) : folder.path
        // The library folder may itself be the disc (then it is the one item, with no folder above it).
        guard root.path == rootPath || root.path.hasPrefix(rootPath + "/"), !root.path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        let relative = root.path == rootPath ? root.lastPathComponent : String(root.path.dropFirst(rootPath.count + 1))
        let modified = (try? root.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        return LibraryFile(path: root.path, folderID: folder.id, relativeDirectory: (relative as NSString).deletingLastPathComponent, name: root.lastPathComponent,
                           size: 0, modified: modified, added: modified)
    }

    /// The library file for a path, or nil when it is not a (visible) media file in the folder. A part of a disc is never a file of its own.
    static func file(at url: URL, in folder: LibraryFolder) -> LibraryFile? {
        if url.pathComponents.contains(where: { ["video_ts", "bdmv"].contains($0.lowercased()) }) { return nil }
        if isLooseDiscPart(url) { return nil }
        guard MediaTypes.isMedia(url), let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
        let rootPath = folder.path.hasSuffix("/") ? String(folder.path.dropLast()) : folder.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return nil }
        let relative = String(path.dropFirst(rootPath.count + 1))
        // Hidden files and folders (and what sits inside them) stay out, as in the scan.
        if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return nil }
        let dir = (relative as NSString).deletingLastPathComponent
        let modified = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        return LibraryFile(path: path, folderID: folder.id, relativeDirectory: dir, name: url.lastPathComponent, size: Int64(values.fileSize ?? 0), modified: modified,
                           added: values.addedToDirectoryDate ?? values.creationDate ?? modified, disk: FileIdentity.disk(of: values))
    }

    /// What a batch of changed paths does to the library: files to add or replace, paths (files or whole folders) that are gone.
    struct Changes: Equatable {
        var upserts: [LibraryFile] = []
        var removedPrefixes: [String] = []
        /// The folder itself is gone (an ejected disk, a renamed parent): its files are kept as they were, marked offline, and nothing is dropped.
        var folderOffline = false
        var isEmpty: Bool { upserts.isEmpty && removedPrefixes.isEmpty && !folderOffline }
    }

    /// Whether the folder the owner added can be reached right now.
    static func isOnline(_ folder: LibraryFolder) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func changes(for paths: [String], in folder: LibraryFolder, cancelled: () -> Bool = { false }) -> Changes {
        var result = Changes()
        let rootPath = folder.path
        // An ejected disk reports its folder as gone; that is not "every file was deleted".
        guard isOnline(folder) else { result.folderOffline = true; return result }
        var seen = Set<String>()
        for raw in paths {
            var path = (raw as NSString).standardizingPath
            guard path == rootPath || path.hasPrefix(rootPath + "/") else { continue }
            path = discFolder(of: path, under: rootPath)
            guard seen.insert(path).inserted else { continue }
            let url = URL(fileURLWithPath: path)
            var isDirectory: ObjCBool = false
            // On a disk that ignores case, the old name of a file renamed only in case still "exists": it is gone all the same.
            if !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) || isOldSpelling(path, under: rootPath) {
                result.removedPrefixes.append(path)
            } else if isDirectory.boolValue {
                // A folder that appeared or changed: only that folder is read again.
                result.removedPrefixes.append(path)
                result.upserts.append(contentsOf: scan(folder, subtree: url, cancelled: cancelled))
            } else if let file = file(at: url, in: folder) {
                result.upserts.append(file)
            }
        }
        return result
    }

    /// Whether a name below the library folder is on disk with other upper and lower case than asked. Accents written as one or two
    /// characters compare equal.
    private static func isOldSpelling(_ path: String, under root: String) -> Bool {
        guard let real = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath else { return false }
        let asked = (path as NSString).pathComponents, actual = (real as NSString).pathComponents
        let depth = asked.count - (root as NSString).pathComponents.count
        guard depth > 0, actual.count >= depth else { return false }
        return zip(asked.suffix(depth), actual.suffix(depth)).contains { $0 != $1 && $0.caseInsensitiveCompare($1) == .orderedSame }
    }

    /// A change inside a disc's VIDEO_TS or BDMV folder is a change of the disc: the folder that holds it is what gets looked at.
    private static func discFolder(of path: String, under root: String) -> String {
        let parts = (path as NSString).pathComponents, base = (root as NSString).pathComponents.count
        guard parts.count > base, let at = parts[base...].firstIndex(where: { ["video_ts", "bdmv"].contains($0.lowercased()) }) else { return path }
        return NSString.path(withComponents: Array(parts[..<at]))
    }

    static func apply(_ changes: Changes, to files: [LibraryFile]) -> [LibraryFile] {
        var result = files
        if !changes.removedPrefixes.isEmpty {
            // Looked up by name, the file's own and those of the folders above it: thousands can go at once, and this runs on the main thread.
            // (Depth is counted in folders, not in bytes: an accent written as one or two characters is the same name with another length.)
            let gone = Set(changes.removedPrefixes.map { path in var path = path[...]; path.makeContiguousUTF8(); return path })
            let slash = UInt8(ascii: "/")
            func depth(_ path: Substring) -> Int { path.utf8.reduce(0) { $1 == slash ? $0 + 1 : $0 } }
            let least = gone.map(depth).min() ?? 0
            result.removeAll { file in
                var path = file.path[...], left = depth(path)
                while left >= least {
                    if gone.contains(path) { return true }
                    guard let at = path.utf8.lastIndex(of: slash) else { return false }
                    path = path[..<at]
                    left -= 1
                }
                return false
            }
        }
        if !changes.upserts.isEmpty {
            let incoming = Dictionary(changes.upserts.map { ($0.path, $0) }, uniquingKeysWith: { _, new in new })
            result.removeAll { incoming[$0.path] != nil }
            result.append(contentsOf: incoming.values)
        }
        return result
    }
}

/// Durations found so far, kept beside the poster pictures so a library of thousands of files is not opened again to sort by length.
/// A file's entry counts only while its size and modification time are the ones it was measured at.
final class LibraryDurations: @unchecked Sendable {
    private struct Entry: Codable { var size: Int64; var modified: Double; var seconds: Double }

    private let file: URL
    var directory: URL { file.deletingLastPathComponent() }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var pendingSave = false

    init(directory: URL = LibraryPaths.cacheDirectory) {
        file = directory.appendingPathComponent("durations.json")
        if let data = try? Data(contentsOf: file), let loaded = try? JSONDecoder().decode([String: Entry].self, from: data) { entries = loaded }
    }

    func duration(for file: LibraryFile) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[file.path], e.size == file.size, e.modified == file.modified.timeIntervalSince1970 else { return nil }
        return e.seconds
    }

    func store(_ seconds: Double, for file: LibraryFile) {
        guard seconds.isFinite, seconds > 0 else { return }
        lock.lock()
        entries[file.path] = Entry(size: file.size, modified: file.modified.timeIntervalSince1970, seconds: seconds)
        let schedule = !pendingSave
        pendingSave = true
        lock.unlock()
        if schedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [self] in save() }
        }
    }

    /// Forgets the files below one folder that are not in `paths`; the other folders' entries stay.
    func forget(under folder: String, keeping paths: Set<String>) {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        lock.lock()
        entries = entries.filter { !$0.key.hasPrefix(prefix) && $0.key != folder || paths.contains($0.key) }
        lock.unlock()
    }

    /// Forgets files that are no longer in the library.
    func keep(only paths: Set<String>) {
        lock.lock()
        entries = entries.filter { paths.contains($0.key) }
        lock.unlock()
    }

    func save() {
        lock.lock()
        let data = try? JSONEncoder().encode(entries)
        pendingSave = false
        lock.unlock()
        guard let data else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}

/// Reports changes under the library folders while the Library window is open: the system's file event stream (local to this Mac, no
/// network), merged for a second, one callback per batch with the paths that changed.
final class LibraryWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "reel.library.watch", qos: .utility)
    private let handler: @Sendable ([String]) -> Void

    init(handler: @escaping @Sendable ([String]) -> Void) { self.handler = handler }

    var isRunning: Bool { stream != nil }

    func start(paths: [String], latency: TimeInterval = 1.0) {
        stop()
        guard !paths.isEmpty else { return }
        // The stream keeps the watcher alive: a report that has begun when `stop` returns still finds it. `stop` releases the stream, and so this hold.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: { info in
            guard let info else { return nil }
            _ = Unmanaged<LibraryWatcher>.fromOpaque(info).retain()
            return info
        }, release: { info in
            guard let info else { return }
            Unmanaged<LibraryWatcher>.fromOpaque(info).release()
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<LibraryWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.handler(Array(list.prefix(count)))
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
