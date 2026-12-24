import Darwin
import Foundation

/// Questions to a drive on the way into a file (is it there, is it an alias, a disc, a cue sheet), asked away from the main thread. A drive that is awake
/// answers in well under a millisecond, and the caller goes on in the same turn (`DriveAnswer.now`). One that sleeps, or a share that went away, can take
/// a minute: the caller is told later (`DriveAnswer.later`), and the window never waits for it.
enum DriveQuestions {
    /// The longest the main thread waits for an answer, once: a drive that owes an answer already gets no wait at all.
    nonisolated(unsafe) static var shortWait: TimeInterval = 0.15
    /// The same for the Mac's own disk. It is always there: an answer that takes long means a busy Mac.
    nonisolated(unsafe) static var ownDiskWait: TimeInterval = 1
    /// After this long without an answer the drive counts as not answering. A sleeping disk needs up to about 15 seconds.
    nonisolated(unsafe) static var limit: TimeInterval = 30
    /// Tests: called in the background before a file is looked at (a drive that does not answer is imitated here).
    nonisolated(unsafe) static var beforeLook: (@Sendable (URL) -> Void)?
    /// Tests: the name of a folder that counts as a drive of its own (it lies on the Mac's own disk).
    nonisolated(unsafe) static var folderAsDrive: String?
    /// Threads that may wait for one drive at the same time; further questions stand in line.
    static let threadsPerDrive = 4
    /// The same for the Mac's own disk. It does not go away itself, but a link or an alias on it can lead to a share that did, and the files that hang there
    /// must not keep every other file of the disk waiting.
    static let threadsForOwnDisk = 32

    /// `path` names the drive; `work` runs in the background, unless the question was called off before its turn came.
    static func ask<T: Sendable>(about path: String, _ work: @escaping @Sendable () -> T) -> DriveAnswer<T> {
        let name = drive(of: path)
        let answer = DriveAnswer<T>(patience: patience(with: name)) { lock.withLock { drives[name]?.lastSign } }
        run(on: name) { if answer.isWanted { answer.give(work()) } }
        return answer
    }

    /// Called before each file of a question that looks at several: the drive has answered up to here.
    static func looking(at url: URL) {
        if let beforeLook { beforeLook(url) }
        guard let name = Thread.current.threadDictionary[driveKey] as? String else { return }
        lock.withLock { drives[name]?.lastSign = Date() }
    }

    // MARK: Drives

    private static let lock = NSLock()
    nonisolated(unsafe) private static var drives: [String: Drive] = [:]
    private static let driveKey = "ReelDriveQuestion"

    private struct Drive {
        var running = 0
        /// When the drive last gave an answer (or was first asked).
        var lastSign = Date()
        var line: [@Sendable () -> Void] = []
    }

    private static func isOwnDisk(_ name: String) -> Bool { name == "/" || name.hasPrefix("/System/Volumes/") }

    private static func patience(with name: String) -> TimeInterval {
        let usual = isOwnDisk(name) ? ownDiskWait : shortWait
        let silent = lock.withLock { drives[name].map { $0.running > 0 ? Date().timeIntervalSince($0.lastSign) : 0 } ?? 0 }
        guard silent > usual else { return usual }
        // What hangs on the own disk leads elsewhere: the disk still answers at once for every other file.
        return isOwnDisk(name) ? min(usual, shortWait) : 0
    }

    private static func run(on name: String, _ job: @escaping @Sendable () -> Void) {
        let starts = lock.withLock { () -> Bool in
            var drive = drives[name] ?? Drive()
            defer { drives[name] = drive }
            if drive.running == 0 { drive.lastSign = Date() }
            guard drive.running < (isOwnDisk(name) ? threadsForOwnDisk : threadsPerDrive) else { drive.line.append(job); return false }
            drive.running += 1
            return true
        }
        guard starts else { return }
        // A queue of the system, not Swift's own few threads: one that is stuck in the drive must not be missed there.
        DispatchQueue.global(qos: .userInteractive).async {
            Thread.current.threadDictionary[driveKey] = name
            defer { Thread.current.threadDictionary.removeObject(forKey: driveKey) }
            var next: (@Sendable () -> Void)? = job
            while let current = next {
                current()
                next = lock.withLock {
                    drives[name]?.lastSign = Date()
                    if let first = drives[name]?.line.first { drives[name]?.line.removeFirst(); return first }
                    drives[name]?.running -= 1
                    if drives[name]?.running == 0 { drives[name] = nil }
                    return nil
                }
            }
        }
    }

    /// Where the drive that holds `path` is mounted. Only the system's own list is read, no drive is asked. Everything in /Volumes counts as a drive of its own.
    static func drive(of path: String) -> String {
        if let folderAsDrive, path.contains(folderAsDrive) { return folderAsDrive }
        let parts = path.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: true)
        if parts.count > 1, parts[0] == "Volumes" || parts[0] == "net" { return "/\(parts[0])/\(parts[1])" }
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        guard count > 0, let list else { return "/" }
        var best = "/"
        for i in 0..<Int(count) {
            let place = withUnsafePointer(to: &list[i].f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            if place.utf8.count > best.utf8.count, path == place || path.hasPrefix(place + "/") { best = place }
        }
        return best
    }
}

/// The answer of a drive to one question: there at once, later, or never.
final class DriveAnswer<T: Sendable>: DriveQuestion, @unchecked Sendable {
    private let lock = NSCondition()
    private var value: T?
    private var wanted = true
    private var waiter: CheckedContinuation<T?, Never>?
    let patience: TimeInterval
    private let asked = Date()
    private let lastSign: () -> Date?

    init(patience: TimeInterval, lastSign: @escaping () -> Date?) { self.patience = patience; self.lastSign = lastSign }

    var isWanted: Bool { lock.lock(); defer { lock.unlock() }; return wanted }

    func give(_ answer: T) {
        lock.lock()
        value = answer
        let waiting = waiter
        waiter = nil
        lock.broadcast()
        lock.unlock()
        waiting?.resume(returning: answer)
    }

    /// The answer when it comes at once, nil when the drive takes its time. `end`: when the caller goes on at the latest (several questions share one wait).
    func now(by end: Date = .distantFuture) -> T? {
        let end = min(end, Date().addingTimeInterval(patience))
        lock.lock(); defer { lock.unlock() }
        while value == nil, patience > 0, lock.wait(until: end) {}
        return value
    }

    /// The answer when it comes; nil when the question is called off, or the drive gave no sign of life for `limit` seconds (a slow one that is asked about
    /// many files has all the time it needs).
    func later(within limit: TimeInterval) async -> T? {
        watch(limit)
        return await withCheckedContinuation { continuation in
            lock.lock()
            if value != nil || !wanted {
                let answer = wanted ? value : nil
                lock.unlock()
                continuation.resume(returning: answer)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    private func watch(_ limit: TimeInterval) {
        lock.lock()
        let over = value != nil || !wanted
        lock.unlock()
        if over { return }
        let left = limit - Date().timeIntervalSince(max(asked, lastSign() ?? asked))
        if left <= 0 { callOff(); return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + left) { [weak self] in self?.watch(limit) }
    }

    func callOff() {
        lock.lock()
        wanted = false
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(returning: nil)
    }
}

extension URL {
    /// The same address, made by Swift. One that comes from the system (the Finder, the Open panel, a drag) has an NSURL behind it, and that one asks the drive
    /// each time its path is put into standard form, on whatever thread that is.
    var ownAddress: URL { isFileURL ? URL(string: absoluteString) ?? self : self }
}

/// A question that can be called off, whatever its answer is.
protocol DriveQuestion: AnyObject {
    func callOff()
}

/// What a drive says about a file that is to be opened, looked up in one go.
struct FileLook: Sendable {
    /// The file itself: what a Finder alias points at.
    var url: URL
    /// The disc the address stands for (a folder, a drive, an image), and what is on it (DiscFingerprint).
    var disc: DiscSource?
    var fingerprint: String?
    /// A .cue file that names files beside it.
    var cue: Cue?
    /// The file's name, size and number on its volume (nil for a folder or a disc).
    var identity: FileIdentity?

    struct Cue: Sendable {
        var sheet: CueSheet
        var name: String
        var files: [URL]
        /// The look at the first of them (an array because a look cannot hold a look).
        var first: [FileLook]
    }

    /// Whether something is at the address that was asked about.
    var isThere = true

    /// An address about which nothing needs to be asked.
    init(plain url: URL) { self.url = url }

    /// Asks the drive: never on the main thread.
    /// `cues` false: for the files a sheet names, which are never sheets themselves.
    static func of(_ requested: URL, cues: Bool = true) -> FileLook {
        guard requested.isFileURL else { return FileLook(plain: requested) }
        var look = FileLook(plain: requested)
        DriveQuestions.looking(at: requested)
        guard FileManager.default.fileExists(atPath: requested.path) else { look.isThere = false; return look }
        look.url = MediaTypes.resolvingAlias(requested).ownAddress
        if cues, let cue = cue(look.url) { look.cue = cue; return look }
        look.disc = DiscDetector.detect(look.url)
        if look.disc == nil { look.identity = FileIdentity.of(look.url) }
        look.fingerprint = look.disc.flatMap { DiscFingerprint.of($0.root) }
        return look
    }

    /// Nil when `url` is not a sheet that names a file next to it (it is then opened as anything else).
    private static func cue(_ url: URL) -> Cue? {
        guard url.pathExtension.lowercased() == "cue", !Demuxer.isUnreadableSpecialFile(url),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), let sheet = CueSheet.parse(data: data) else { return nil }
        let resolved = sheet.resolvedFiles(besides: url)
        let files = sheet.files.compactMap { resolved[$0] }
        guard let first = files.first else { return nil }
        return Cue(sheet: sheet, name: url.lastPathComponent, files: files, first: [of(first, cues: false)])
    }

    /// Whether opening `requested` is an ordinary open of exactly that address.
    func isPlain(_ requested: URL) -> Bool { url == requested && disc == nil && cue == nil }
}
