import Foundation

/// A saved search of the Library: a name and a few simple rules, matched against the files (all of them, or any one). The rules read only what
/// the Library already knows: watching marks from the resume data, the date added, the folder, and the facts of the file.
struct SmartFolder: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var matchAll: Bool
    var rules: [SmartRule]
    /// The ones that come with Reel: they can be used and copied but not edited or deleted.
    var isBuiltIn = false

    init(id: UUID = UUID(), name: String, matchAll: Bool = true, rules: [SmartRule], isBuiltIn: Bool = false) {
        self.id = id
        self.name = name
        self.matchAll = matchAll
        self.rules = rules
        self.isBuiltIn = isBuiltIn
    }

    /// Whether any rule needs facts from the file header (so the Library reads them while this folder is chosen).
    var needsFacts: Bool { activeRules.contains(where: \.needsFacts) }

    /// The rules that count: a rule whose text is empty is ignored (as if it were not there), whatever kind of text rule it is.
    var activeRules: [SmartRule] { rules.filter { !$0.isIgnored } }

    func matches(_ entry: LibraryEntry, now: Date = Date()) -> Bool {
        let active = activeRules
        guard !active.isEmpty else { return true }
        return matchAll ? active.allSatisfy { $0.matches(entry, now: now) } : active.contains { $0.matches(entry, now: now) }
    }

    func filter(_ entries: [LibraryEntry], now: Date = Date()) -> [LibraryEntry] {
        activeRules.isEmpty ? entries : entries.filter { matches($0, now: now) }
    }

    // MARK: Built in

    static let unwatched = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, name: "Unwatched", rules: [.watch(.unwatched)], isBuiltIn: true)
    static let inProgress = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!, name: "In Progress", rules: [.watch(.inProgress)], isBuiltIn: true)
    static let recentlyAdded = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, name: "Recently Added", rules: [.addedWithin(days: 30)], isBuiltIn: true)
    static let videos = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!, name: "Videos", rules: [.kind(.video)], isBuiltIn: true)
    static let music = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000005")!, name: "Music", rules: [.kind(.music)], isBuiltIn: true)
    static let fourK = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000006")!, name: "4K and Up", rules: [.resolution(.fourK)], isBuiltIn: true)
    static let hdr = SmartFolder(id: UUID(uuidString: "00000000-0000-4000-8000-000000000007")!, name: "HDR", rules: [.hdr], isBuiltIn: true)

    static let builtIn: [SmartFolder] = [unwatched, inProgress, recentlyAdded, videos, music, fourK, hdr]
}

enum SmartRule: Codable, Equatable, Sendable {
    enum Watch: String, Codable, CaseIterable, Sendable {
        case unwatched, inProgress, watched
        var label: String {
            switch self {
            case .unwatched: "Unwatched"
            case .inProgress: "In progress"
            case .watched: "Watched"
            }
        }
    }

    enum Kind: String, Codable, CaseIterable, Sendable {
        case video, music
        var label: String { self == .video ? "Video" : "Music" }
    }

    enum Resolution: String, Codable, CaseIterable, Sendable {
        case sd, hd720, hd1080, fourK
        var label: String {
            switch self {
            case .sd: "Any picture"
            case .hd720: "720p or more"
            case .hd1080: "1080p or more"
            case .fourK: "4K or more"
            }
        }
        /// The shorter side a picture needs, loosely (letterboxed films are wide and short, so the longer side counts too).
        func accepts(_ facts: LibraryFacts) -> Bool {
            guard facts.hasVideo else { return false }
            let longest = max(facts.width, facts.height)
            switch self {
            case .sd: return true
            case .hd720: return facts.height >= 700 || longest >= 1260
            case .hd1080: return facts.height >= 1000 || longest >= 1900
            case .fourK: return facts.height >= 2000 || longest >= 3800
            }
        }
    }

    case watch(Watch)
    case addedWithin(days: Int)
    case playedWithin(days: Int)
    case kind(Kind)
    case resolution(Resolution)
    case hdr
    case codec(String)
    case folder(String)

    /// A text rule with nothing typed in it (or only spaces): it is ignored, so the same empty rule never matches nothing in one kind and everything in another.
    var isIgnored: Bool {
        switch self {
        case .codec(let text), .folder(let text): text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }

    var needsFacts: Bool {
        switch self {
        case .resolution, .hdr: true
        case .codec: !isIgnored
        default: false
        }
    }

    func matches(_ entry: LibraryEntry, now: Date = Date()) -> Bool {
        if isIgnored { return true }
        switch self {
        case .watch(let state):
            switch (state, entry.progress) {
            case (.unwatched, .unwatched), (.inProgress, .partway), (.watched, .watched): return true
            default: return false
            }
        case .addedWithin(let days):
            return entry.file.added >= now.addingTimeInterval(-Double(max(days, 0)) * 86_400)
        case .playedWithin(let days):
            guard let played = entry.lastPlayed else { return false }
            return played >= now.addingTimeInterval(-Double(max(days, 0)) * 86_400)
        case .kind(let kind):
            return (kind == .music) == entry.file.isAudio
        case .resolution(let minimum):
            guard let facts = entry.facts else { return false }
            return minimum.accepts(facts)
        case .hdr:
            return entry.facts?.isHDR == true
        case .codec(let name):
            guard let facts = entry.facts else { return false }
            return facts.codec.localizedCaseInsensitiveContains(name.trimmingCharacters(in: .whitespaces))
        case .folder(let text):
            let needle = text.trimmingCharacters(in: .whitespaces)
            return needle.isEmpty || entry.file.relativeDirectory.localizedStandardContains(needle) || entry.file.path.localizedStandardContains(needle)
        }
    }

    /// The rule in words, for the editor and for VoiceOver.
    var summary: String {
        if isIgnored { return "is ignored until you type something" }
        return described
    }

    private var described: String {
        switch self {
        case .watch(let state): "is \(state.label.lowercased())"
        case .addedWithin(let days): "was added in the last \(days) \(days == 1 ? "day" : "days")"
        case .playedWithin(let days): "was played in the last \(days) \(days == 1 ? "day" : "days")"
        case .kind(let kind): "is \(kind.label.lowercased())"
        case .resolution(let resolution): "has a picture of \(resolution.label.lowercased())"
        case .hdr: "is HDR"
        case .codec(let name): "has the codec \(name)"
        case .folder(let text): "is in a folder named \(text)"
        }
    }
}

/// The saved smart folders (not the built-in ones), a small JSON file in the Library's support folder.
final class SmartFolderStore: @unchecked Sendable {
    static let limit = 100
    static let maximumRules = 12

    private let file: URL
    private let lock = NSLock()

    init(directory: URL = LibraryPaths.supportDirectory) { file = directory.appendingPathComponent("smartfolders.json") }

    func load() -> [SmartFolder] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: file) else { return [] }
        // A file that exists but cannot be read is kept aside (name.damaged-DATE), never overwritten by the next save.
        guard data.count < 1_048_576, let folders = try? JSONDecoder().decode([SmartFolder].self, from: data) else { LibraryPaths.setAsideDamaged(file); return [] }
        return folders.prefix(Self.limit).map { folder in
            var copy = folder
            copy.isBuiltIn = false
            copy.rules = Array(copy.rules.prefix(Self.maximumRules))
            copy.name = String(copy.name.prefix(80))
            return copy
        }
    }

    func save(_ folders: [SmartFolder]) {
        lock.lock(); defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(folders.filter { !$0.isBuiltIn }).write(to: file, options: .atomic)
        } catch {
            ReelLog.warning("Library", "The smart folders could not be saved")
        }
    }
}

/// Files the owner took out of the Library with Remove from Library. Only the paths are kept; the files are never touched.
final class LibraryExclusions: @unchecked Sendable {
    static let limit = 50_000

    private let file: URL
    private let lock = NSLock()
    private var paths: Set<String>

    init(directory: URL = LibraryPaths.supportDirectory) {
        file = directory.appendingPathComponent("removed.json")
        paths = []
        if let data = try? Data(contentsOf: file) {
            if data.count < 8_000_000, let loaded = try? JSONDecoder().decode([String].self, from: data) { paths = Set(loaded.prefix(Self.limit)) } else { LibraryPaths.setAsideDamaged(file) }
        }
    }

    var snapshot: Set<String> { lock.lock(); defer { lock.unlock() }; return paths }
    var count: Int { lock.lock(); defer { lock.unlock() }; return paths.count }

    func add(_ new: [String]) {
        lock.lock()
        for path in new where paths.count < Self.limit { paths.insert(path) }
        lock.unlock()
        save()
    }

    func removeAll() {
        lock.lock(); paths = []; lock.unlock()
        save()
    }

    private func save() {
        lock.lock(); let list = paths.sorted(); lock.unlock()
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(list).write(to: file, options: .atomic)
        } catch {
            ReelLog.warning("Library", "The list of removed files could not be saved")
        }
    }
}

/// A scan that can be paused, resumed and stopped, and says how many files it has found so far. Shared by the scans of every folder.
final class LibraryScanControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _paused = false
    private var _stopped = false
    private var counts: [UUID: Int] = [:]

    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return _paused }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return _stopped }
    private var _unreadable = 0
    /// Folders the scan could not open (no permission, gone while reading).
    var unreadable: Int { lock.lock(); defer { lock.unlock() }; return _unreadable }
    func noteUnreadable() { lock.lock(); _unreadable += 1; lock.unlock() }
    var found: Int { lock.lock(); defer { lock.unlock() }; return counts.values.reduce(0, +) }

    func pause() { lock.lock(); _paused = true; lock.unlock() }
    func resume() { lock.lock(); _paused = false; lock.unlock() }
    func stop() { lock.lock(); _stopped = true; _paused = false; lock.unlock() }
    func reset() { lock.lock(); _stopped = false; _paused = false; counts = [:]; _unreadable = 0; lock.unlock() }
    func note(_ count: Int, for folder: UUID) { lock.lock(); counts[folder] = count; lock.unlock() }
    func finish(_ folder: UUID) { lock.lock(); counts.removeValue(forKey: folder); lock.unlock() }

    /// Blocks while paused (sleeping in small steps); returns true when the scan should stop.
    func waitWhilePaused(extraCancel: () -> Bool) -> Bool {
        while isPaused, !isStopped, !extraCancel() { Thread.sleep(forTimeInterval: 0.05) }
        return isStopped || extraCancel()
    }
}
