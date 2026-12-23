import Foundation

/// The hidden files conversions and Edit Details are writing right now. A crash, a power cut or a quit that could not wait leaves one behind, as large as the new file,
/// where nobody sees it: each is listed while it is being written, and at the next start the ones whose process is gone are removed. Only listed files are
/// ever touched; no folder is searched.
enum PartialFiles {
    private static let key = "export.partialFiles"
    private static let lock = NSLock()
    /// Replaced in tests.
    nonisolated(unsafe) static var defaults: UserDefaults = StateIsolation.defaults

    static func add(_ url: URL, process: Int32 = getpid()) {
        change { list in
            list.append(["path": url.path, "process": String(process)])
            if list.count > 100 { list.removeFirst(list.count - 100) }
        }
    }

    static func remove(_ url: URL) { change { list in list.removeAll { $0["path"] == url.path } } }

    static var paths: [String] { lock.lock(); defer { lock.unlock() }; return read().compactMap { $0["path"] } }

    /// Removes the listed files left by processes that are gone. Touches disks, which may not answer: not for the main thread.
    static func sweep() {
        lock.lock(); let listed = read(); lock.unlock()
        var done: [String] = []
        for entry in listed {
            guard let path = entry["path"], let process = entry["process"].flatMap(Int32.init) else { continue }
            if process == getpid() || kill(process, 0) == 0 || errno == EPERM { continue }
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

    static func isPartialName(_ name: String) -> Bool {
        // A conversion's hidden file, or the hidden copy Edit Details writes.
        name.hasPrefix(".") && name.range(of: #"\.(reel-partial-[0-9A-F]{8}|reel-edit-[0-9A-F]{8}\.[^.]+)$"#, options: .regularExpression) != nil
    }

    private static func read() -> [[String: String]] { defaults.array(forKey: key) as? [[String: String]] ?? [] }

    private static func change(_ body: (inout [[String: String]]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var list = read()
        body(&list)
        defaults.set(list, forKey: key)
    }
}
