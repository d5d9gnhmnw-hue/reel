import Foundation

/// What the server has not been told yet, one entry for each title and session. In memory at once (behind a lock, any thread), on disk when a send failed
/// and at quit, so that what was watched while the server slept is not lost. No token and no address is in it.
final class PlexOutbox: @unchecked Sendable {
    struct Entry: Codable, Sendable, Equatable {
        var server: String
        var item: String
        var session: String
        /// "playing", "paused", "buffering" or "stopped".
        var state: String
        var place: Double
        var length: Double
        /// When this happened here.
        var when: Date
        var ended = false
        var continuing = false
        /// It could not be sent once, or comes from an earlier run: the server may have something newer by now.
        var deferred = false
        /// Nothing has happened here since a pause the server knows of (`when` is still that of the pause): somebody may have gone on elsewhere meanwhile.
        var repeated = false
        /// Marked by hand while it stood paused: what the server has counts.
        var yields = false
        /// Another number with every change, so that an answer about an older state takes nothing newer away.
        var revision = 0
        /// The show this episode belongs to, when the player has said it (`belongs`): a mark on the show is a mark on it.
        var show: String? = nil

        var key: String { "\(server) \(item) \(session)" }

        /// The title itself, or an episode of the show.
        func isPart(of title: String) -> Bool { item == title || show == title }

        /// The film has not moved since `state` at `place`: a pause that lasts, or the stop after one.
        func stillStands(since state: String, at place: Double) -> Bool {
            !ended && self.state != "playing" && (state == "paused" || state == "buffering") && abs(self.place - place) < 1
        }
    }

    static let most = 500
    static let keptDays = 30.0

    /// The app's own: in Application Support, which macOS does not empty. Memory only in tests and debug runs.
    static let shared = PlexOutbox(folder: StateIsolation.isActive ? nil : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.reel.app").appendingPathComponent("Plex"))

    private let lock = NSLock()
    private let file: URL?
    private var entries: [String: Entry] = [:]
    /// What went out last for a title, so that the same news twice in a moment is told once.
    private var told: [String: (state: String, place: Double, at: Date)] = [:]
    /// Titles (`key`) marked by hand: they say nothing more until they play again.
    private var marked: Set<String> = []
    /// Titles (server and title) taken out of Continue Watching: a stop that closes their session would bring them back.
    private var hidden: Set<String> = []
    private var revisions = 0
    /// Who sends for a server at the moment (`inLine`).
    private var lines: [String: Task<Void, Never>] = [:]
    /// Titles (server and title) a mark is on its way for: nothing is sent of them until it is there.
    private var holds: [String: Int] = [:]
    /// The show of each episode that was opened, by server and episode.
    private var shows: [String: String] = [:]
    /// Held while the file is written, so that writes keep their order. Never taken inside `lock`, which nobody holds while the disk works.
    private let writing = NSLock()

    /// How the file gets to the disk; tests put a slow one here.
    private let writeFile: @Sendable (Data, URL) throws -> Void

    init(folder: URL?, write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        writeFile = write
        file = folder?.appendingPathComponent("unsent.json")
        // (The size first: a file of gigabytes that something else left there is not taken into memory to find that out.)
        guard let file, let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 1 << 20,
              let data = try? Data(contentsOf: file), data.count < 1 << 20, let kept = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        for var entry in kept where Date().timeIntervalSince(entry.when) < Self.keptDays * 86_400 {
            entry.deferred = true
            entry.state = "stopped"   // (a Reel that ended without a word left what it was doing then)
            // (A time far ahead or a place that Reel never wrote: nothing in it can be believed, and it would go over what the server has.)
            guard entry.when.timeIntervalSinceNow < Self.keptDays * 86_400, (0...1e9).contains(entry.place) else { continue }
            entries[entry.key] = entry
        }
    }

    /// `state` nil: as it was last (a jump, a saved place).
    func put(server: String, item: String, session: String, state: String?, place: Double, length: Double, when: Date, ended: Bool, continuing: Bool) {
        lock.withLock {
            var entry = Entry(server: server, item: item, session: session, state: "playing", place: place, length: length, when: when, ended: ended, continuing: continuing)
            let old = entries[entry.key], last = told[entry.key]
            entry.state = state ?? old?.state ?? last?.state ?? "playing"
            if state == nil, entry.state == "stopped" { return }
            if state == "playing" || ended { marked.remove(entry.key); hidden.remove(server + " " + item) }
            entry.yields = marked.contains(entry.key)
            if entry.yields, entry.state != "stopped" { return }
            if old == nil, let last, last.state == entry.state, abs(last.place - place) < 1, abs(when.timeIntervalSince(last.at)) < 0.3, !ended { return }
            if let before = old.map({ (state: $0.state, place: $0.place, at: $0.when) }) ?? last, entry.stillStands(since: before.state, at: before.place) {
                entry.when = before.at
                entry.repeated = old?.repeated ?? true
            }
            revisions += 1
            entry.revision = revisions
            entry.deferred = old?.deferred ?? false
            entry.ended = ended || (old?.ended ?? false) && entry.state == "stopped"
            entry.show = shows[server + " " + item] ?? old?.show
            entries[entry.key] = entry
            while entries.count > Self.most, let oldest = entries.values.min(by: { $0.when < $1.when }) { entries[oldest.key] = nil }
        }
    }

    /// The oldest for this server. What the server `refused` lately comes after all others, the one that has waited longest first.
    func next(server: String, but passed: Set<String> = [], refused: [String: Date] = [:]) -> Entry? {
        lock.withLock {
            entries.values.filter { $0.server == server && !passed.contains($0.key) && !isHeld($0) }
                .min { (refused[$0.key] ?? .distantPast, $0.when) < (refused[$1.key] ?? .distantPast, $1.when) }
        }
    }

    private func isHeld(_ entry: Entry) -> Bool {
        holds[entry.server + " " + entry.item] != nil || entry.show.map { holds[entry.server + " " + $0] != nil } ?? false
    }

    /// A mark is on its way: what waits of this title, or of the episodes of this show, stays here. Each `hold` needs its `release`.
    func hold(server: String, item: String) { lock.withLock { holds[server + " " + item, default: 0] += 1 } }

    /// true: something of it waits and may go now.
    func release(server: String, item: String) -> Bool {
        lock.withLock {
            let key = server + " " + item, left = (holds[key] ?? 1) - 1
            holds[key] = left > 0 ? left : nil
            return left <= 0 && entries.values.contains { $0.server == server && $0.isPart(of: item) }
        }
    }

    func belongs(server: String, item: String, to show: String) { lock.withLock { shows[server + " " + item] = show } }

    /// The title, and the episodes Reel knows of the show it is.
    func titles(server: String, of item: String) -> [String] {
        lock.withLock {
            let prefix = server + " "
            return [item] + shows.filter { $0.value == item && $0.key.hasPrefix(prefix) }.map { String($0.key.dropFirst(prefix.count)) }
        }
    }

    /// The last that is unsent of a title.
    func last(server: String, item: String) -> Entry? { lock.withLock { entries.values.filter { $0.server == server && $0.item == item }.max { $0.when < $1.when } } }

    func count(server: String) -> Int { lock.withLock { entries.values.count { $0.server == server } } }
    var servers: Set<String> { lock.withLock { Set(entries.values.map(\.server)) } }
    var all: [Entry] { lock.withLock { entries.values.sorted { $0.when < $1.when } } }

    /// The server has it. Older news of the same title is of no use any more.
    func sent(_ entry: Entry) {
        lock.withLock {
            told[entry.key] = (entry.state, entry.place, entry.when)
            if var later = entries[entry.key] {
                let stands = later.stillStands(since: entry.state, at: entry.place)
                later.repeated = later.repeated || stands
                // (The same pause once more, said while the first was on its way, is no news.)
                entries[entry.key] = later.revision == entry.revision || stands && later.state != "stopped" ? nil : later
            }
            for (key, other) in entries where other.server == entry.server && other.item == entry.item && other.when < entry.when { entries[key] = nil }
        }
    }

    func drop(_ entry: Entry) { lock.withLock { if entries[entry.key]?.revision == entry.revision { entries[entry.key] = nil } } }

    func failed(_ entry: Entry) { lock.withLock { entries[entry.key]?.deferred = true } }

    /// A mark set by hand is newer than any place from before it, and it is the last word on a film that was closed before it had arrived.
    func forget(server: String, item: String, before: Date) {
        lock.withLock {
            for (key, var entry) in entries where entry.server == server && entry.isPart(of: item) && (entry.when <= before || entry.state == "stopped" && !entry.ended) {
                // (A stop still closes the session, which the server holds open: at the server's own place, which is the mark's.)
                if entry.state == "stopped", !entry.deferred {
                    (entry.yields, entry.ended) = (true, false)
                    entries[key] = entry
                } else {
                    entries[key] = nil
                }
            }
        }
    }

    /// Set by hand: from now on the server's word counts for a title that stands paused. The key of what was not marked yet, to take it back (`unmark`).
    func mark(server: String, item: String, session: String) -> String? {
        let key = Entry(server: server, item: item, session: session, state: "", place: 0, length: 0, when: .distantPast).key
        return lock.withLock {
            // (One that plays goes on, and counts again at once.)
            if (entries[key]?.state ?? told[key]?.state) == "playing" { return nil }
            return marked.insert(key).inserted ? key : nil
        }
    }
    func unmark(_ key: String) {
        lock.withLock {
            marked.remove(key)
            entries[key]?.yields = false
        }
    }

    func forget(session: String) { lock.withLock { for (key, entry) in entries where entry.session == session { entries[key] = nil } } }

    /// Taken out of Continue Watching, and known again to anybody who sends (a reporter after another sign-in too).
    func hide(server: String, item: String) { _ = lock.withLock { hidden.insert(server + " " + item) } }
    /// Whether the stop `entry`, at the server's own place, brings back what was taken out. (Another place than the one told from here: it was played on elsewhere since.)
    func isHidden(_ entry: Entry) -> Bool {
        lock.withLock { hidden.contains(entry.server + " " + entry.item) && told[entry.key].map { abs($0.place - entry.place) < 1 } ?? true }
    }

    /// Sign Out, and a new sign-in. (Which show an episode belongs to is kept: one may go on playing.)
    func removeAll() {
        lock.withLock { entries = [:]; told = [:]; marked = []; hidden = [] }
        save()
    }

    /// One after the other for each server, whoever sends: two reporters over one outbox would tell the same thing twice.
    func inLine(server: String, _ send: @escaping @Sendable () async -> Void) async {
        let mine = lock.withLock {
            let before = lines[server]
            let mine = Task { await before?.value; await send() }
            lines[server] = mine
            return mine
        }
        await mine.value
    }

    /// Writes what is unsent; with nothing unsent the file goes. It may wait for the disk; whoever only notes or asks does not.
    func save() {
        guard let file else { return }
        let manager = FileManager.default
        writing.withLock {
            // (Read once the turn has come: the write that comes last has the newest.)
            let kept = lock.withLock { Array(entries.values) }
            if kept.isEmpty { try? manager.removeItem(at: file); return }
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard let data = try? JSONEncoder().encode(kept) else { return }
            try? writeFile(data, file)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}

/// The session of each title that plays: one for a film, kept through every break, and a new one once the server has ended it.
enum PlexSessions {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ids: [String: String] = [:]

    private static func key(_ server: PlexServerKey, _ item: PlexItemID) -> String { server.raw + " " + item.raw }

    static func id(_ server: PlexServerKey, _ item: PlexItemID) -> String {
        lock.withLock {
            if let known = ids[key(server, item)] { return known }
            let new = UUID().uuidString
            ids[key(server, item)] = new
            return new
        }
    }

    /// nil: it has not been played.
    static func known(_ server: PlexServerKey, _ item: PlexItemID) -> String? { lock.withLock { ids[key(server, item)] } }

    static func renew(_ server: PlexServerKey, _ item: PlexItemID) { lock.withLock { ids[key(server, item)] = nil } }

    /// Sign Out.
    static func forget() { lock.withLock { ids = [:] } }
}
