import Foundation

/// The hidden files conversions and Edit Details are writing right now. A crash, a power cut or a quit that could not wait leaves one behind, as large as the new file,
/// where nobody sees it: each is listed while it is being written, and at the next start the ones whose process is gone are removed. Only listed files are
/// ever touched; no folder is searched. A file that could not be taken away (its drive was pulled) stays listed, marked as left over.
enum PartialFiles {
    private static let key = "export.partialFiles"
    private static let lock = NSLock()
    /// Replaced in tests.
    nonisolated(unsafe) static var defaults: UserDefaults = StateIsolation.defaults

    static func add(_ url: URL, process: Int32 = getpid()) {
        var entry = ["path": url.path, "process": String(process)]
        entry["folder"] = TargetFolder.Identity(path: url.deletingLastPathComponent().path)?.text
        change { list in
            list.append(entry)
            if list.count > 100 { list.removeFirst(list.count - 100) }
        }
    }

    /// The writer is done with `url` (`now`: where it is, when its folder got a new name). The entry goes when the file is surely gone: not there, in
    /// the very folder it was written in. Otherwise (the drive was pulled, or the file would not go) it stays, marked for a later sweep. Touches the disk.
    static func remove(_ url: URL, now: URL? = nil) {
        lock.lock(); let entry = read().first { $0["path"] == url.path }; lock.unlock()
        guard let entry else { return }
        let file = now ?? url
        var status = stat()
        var gone = lstat(file.path, &status) != 0 && errno == ENOENT
        if gone {
            let folder = TargetFolder.Identity(path: file.deletingLastPathComponent().path)
            gone = folder != nil && (entry["folder"] == nil || entry["folder"] == folder?.text)
        }
        change { list in
            if gone { list.removeAll { $0["path"] == url.path }; return }
            for i in list.indices where list[i]["path"] == url.path {
                list[i]["path"] = file.path
                list[i]["left"] = "yes"
            }
        }
    }

    static var paths: [String] { lock.lock(); defer { lock.unlock() }; return read().compactMap { $0["path"] } }

    /// Removes the listed files that were left over, and those of processes that are gone. Touches disks, which may not answer: not for the main thread.
    static func sweep() {
        lock.lock(); let listed = read(); lock.unlock()
        sweep(listed)
    }

    /// Before a new file is written into `folder`: the left-over files listed for it. Only this folder's path, whose disk has just answered:
    /// the others are compared as text, because a URL made from a path asks its disk, and a share that dropped would hold the new job.
    static func sweepLeft(in folder: URL) {
        lock.lock(); let listed = read(); lock.unlock()
        sweep(listed.filter { $0["left"] != nil && $0["path"].map { ($0 as NSString).deletingLastPathComponent } == folder.path })
    }

    private static func sweep(_ listed: [[String: String]]) {
        var done: [String] = []
        for entry in listed {
            guard let path = entry["path"], let process = entry["process"].flatMap(Int32.init) else { continue }
            // A left-over file has no writer any more, whatever process listed it.
            if entry["left"] == nil, process == getpid() || kill(process, 0) == 0 || errno == EPERM { continue }
            let url = URL(fileURLWithPath: path)
            guard isPartialName(url.lastPathComponent) else { done.append(path); continue }
            // A disk that is not there now keeps its entry, for another start.
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue { try? FileManager.default.removeItem(at: url) }
            if !FileManager.default.fileExists(atPath: path) { done.append(path) }
        }
        if !done.isEmpty { change { list in list.removeAll { done.contains($0["path"] ?? "") } } }
    }

    /// Takes the lock and the access list off a hidden file of ours: with either it could be neither moved nor removed.
    static func unlock(_ file: URL) {
        _ = chflags(file.path, 0)
        if let empty = acl_init(0) {
            _ = acl_set_file(file.path, ACL_TYPE_EXTENDED, empty)
            acl_free(UnsafeMutableRawPointer(empty))
        }
    }

    static func isPartialName(_ name: String) -> Bool {
        // A conversion's hidden file, or the hidden copy Edit Details writes.
        name.hasPrefix(".") && name.range(of: #"\.(reel-partial-[0-9A-F]{8}|reel-edit-[0-9A-F]{8}\.[^.]+)$"#, options: .regularExpression) != nil
    }

    private static func read() -> [[String: String]] { defaults.array(forKey: key)?.compactMap { $0 as? [String: String] } ?? [] }

    private static func change(_ body: (inout [[String: String]]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var list = read()
        body(&list)
        defaults.set(list, forKey: key)
    }
}
