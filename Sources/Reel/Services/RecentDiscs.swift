import AppKit
import Foundation
import Observation

/// File ▸ Open Other ▸ Recent Discs: the last discs opened (a folder, an image or a mounted disc), newest first, at most 10, each with the title it was left at and
/// the place it will resume from. Only the path and name are kept; a disc that is gone (an image moved, a volume not mounted) is left out of the list.
final class RecentDiscs: @unchecked Sendable {
    static let shared = RecentDiscs()
    static let limit = 10
    /// Tests: told about every look at a disc's files (true: on the main thread).
    nonisolated(unsafe) static var fileCheckObserver: ((Bool) -> Void)?
    /// Tests: called during a background look, with the disc's path: stage 0 before it is looked for, 1 before it is compared.
    nonisolated(unsafe) static var lookSeam: ((String, Int) -> Void)?
    private let defaults: UserDefaults
    private let lock = NSLock()
    private let key = "recentDiscs"

    init(defaults: UserDefaults = StateIsolation.defaults) { self.defaults = defaults }

    struct Entry: Equatable, Identifiable {
        /// What was opened (the folder, image or volume), as a path.
        var path: String
        var name: String
        var kind: DiscKind
        /// The title it was last at, as the URL with its #title fragment (nil when only the whole disc was opened).
        var lastTitleURL: URL?
        var id: String { path }
        var url: URL { URL(fileURLWithPath: path) }

        /// "Title 2" / "Playlist 00001" from the fragment, or nil.
        var titleLabel: String? {
            guard let fragment = lastTitleURL?.fragment, fragment.hasPrefix("title=") else { return nil }
            let value = String(fragment.dropFirst("title=".count))
            if value == "main" { return "Main title" }
            return kind == .dvd ? "Title \(value)" : "Title \(value)"
        }
    }

    private struct Stored: Codable { var path: String; var name: String; var kind: DiscKind; var lastTitle: String?; var fingerprint: String? }

    private var stored: [Stored] {
        guard let data = defaults.data(forKey: key), let list = try? JSONDecoder().decode([Stored].self, from: data) else { return [] }
        return list
    }

    /// `fingerprint`: what is on the disc, when that is known already (or known to be unreadable).
    func note(_ source: DiscSource, titleURL: URL?, fingerprint: String?? = nil) {
        guard let kind = source.kind else { return }
        let path = source.opened.standardizedFileURL.path
        let print = fingerprint ?? DiscFingerprint.of(source.root)   // outside the lock: the menu's list is read under it
        lock.lock()
        var list = stored.filter { $0.path != path }
        list.insert(Stored(path: path, name: source.name, kind: kind, lastTitle: titleURL?.absoluteString, fingerprint: print), at: 0)
        if let data = try? JSONEncoder().encode(Array(list.prefix(Self.limit))) { defaults.set(data, forKey: key) }
        lock.unlock()
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    static let changed = Notification.Name("ReelRecentDiscsDidChange")

    /// The stored list as it is, without a look at any disc (no titles either): what the menu shows until the first check is back.
    func listed() -> [Entry] {
        snapshot().map { Entry(path: $0.path, name: $0.name, kind: $0.kind, lastTitleURL: nil) }
    }

    private func snapshot() -> [Stored] {
        lock.lock(); defer { lock.unlock() }
        return Array(stored.prefix(Self.limit))
    }

    /// `entries()` for a list that may name a share that no longer answers: each disc is looked at on its own, and after `timeout` seconds
    /// the answer is what is known by then (a disc found but not yet compared is listed without its title). Each look that comes back
    /// after that calls `late` by itself. `busy` holds what earlier looks found and the paths still being looked at: no second look
    /// is started for those.
    func checked(timeout: TimeInterval, busy: PathsInUse, late: (@Sendable () -> Void)? = nil) -> [Entry] {
        let group = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var timedOut = false
        for item in snapshot() where busy.take(item.path) {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    busy.free(item.path); group.leave()
                    // Each late answer is published by itself: a disc that never answers must not hold the others back.
                    lock.lock(); let tooLate = timedOut; lock.unlock()
                    if tooLate { late?() }
                }
                Self.fileCheckObserver?(Thread.isMainThread)
                Self.lookSeam?(item.path, 0)
                guard FileManager.default.fileExists(atPath: item.path) else { busy.forget(item.path); return }
                var entry = Entry(path: item.path, name: item.name, kind: item.kind, lastTitleURL: nil)
                busy.found(entry, replace: false)
                Self.lookSeam?(item.path, 1)
                let now = item.fingerprint == nil ? nil : DiscFingerprint.of(URL(fileURLWithPath: item.path))
                if !DiscFingerprint.isAnother(item.fingerprint, than: now) { entry.lastTitleURL = item.lastTitle.flatMap(URL.init(string:)) }
                busy.found(entry, replace: true)
            }
        }
        if group.wait(timeout: .now() + timeout) == .timedOut { lock.lock(); timedOut = true; lock.unlock() }
        return known(busy)
    }

    /// The stored discs that a look has found, in the stored order.
    func known(_ busy: PathsInUse) -> [Entry] {
        snapshot().compactMap { busy.entry($0.path) }
    }

    final class PathsInUse: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []
        private var entries: [String: Entry] = [:]
        func take(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return paths.insert(path).inserted }
        func free(_ path: String) { lock.lock(); paths.remove(path); lock.unlock() }
        func found(_ entry: Entry, replace: Bool) { lock.lock(); if replace || entries[entry.path] == nil { entries[entry.path] = entry }; lock.unlock() }
        func forget(_ path: String) { lock.lock(); entries[path] = nil; lock.unlock() }
        func entry(_ path: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return entries[path] }
    }

    /// The discs still there, newest first. `exists` stands in for the file check in tests.
    /// A disc that is there but no longer looks like the one that was noted (another disc under the same path) loses its remembered title.
    func entries(exists: (String) -> Bool = { RecentDiscs.fileCheckObserver?(Thread.isMainThread); return FileManager.default.fileExists(atPath: $0) }, fingerprint: (String) -> String? = { DiscFingerprint.of(URL(fileURLWithPath: $0)) }) -> [Entry] {
        return snapshot().filter { exists($0.path) }.map { item in
            let same = item.fingerprint == nil || !DiscFingerprint.isAnother(item.fingerprint, than: fingerprint(item.path))
            return Entry(path: item.path, name: item.name, kind: item.kind, lastTitleURL: same ? item.lastTitle.flatMap(URL.init(string:)) : nil)
        }
    }

    func clear() {
        lock.lock(); defaults.removeObject(forKey: key); lock.unlock()
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    /// "Movie Night · Title 2 · resumes at 0:42:10" (parts that are not known are left out). `resume` is the saved position of the title, if any.
    static func menuText(_ entry: Entry, resume: Double?) -> String {
        var parts = [entry.name, entry.kind.shortLabel]
        if let title = entry.titleLabel { parts.append(title) }
        if let resume, resume >= 1 { parts.append("resumes at " + PlayerModel.discDurationLabel(resume)) }
        return parts.joined(separator: " · ")
    }
}

/// What File ▸ Open Other ▸ Recent Discs lists. Building the menu bar (which happens at every play and pause) only reads this list; the discs themselves
/// are looked at in the background: at first use, when the list changes, when Reel comes to the front and when a volume comes or goes.
@MainActor
@Observable
final class RecentDiscsMenu {
    static let shared = RecentDiscsMenu(source: .shared)
    private(set) var entries: [RecentDiscs.Entry]
    @ObservationIgnored private let source: RecentDiscs
    @ObservationIgnored private let busy = RecentDiscs.PathsInUse()
    @ObservationIgnored private var checking = false
    @ObservationIgnored private var again = false

    @ObservationIgnored private let timeout: TimeInterval

    init(source: RecentDiscs, timeout: TimeInterval = 3) {
        self.timeout = timeout
        self.source = source
        entries = source.listed()
        let center = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        for (hub, name) in [(center, RecentDiscs.changed), (center, NSApplication.didBecomeActiveNotification),
                            (workspace, NSWorkspace.didMountNotification), (workspace, NSWorkspace.didUnmountNotification)] {
            _ = hub.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        refresh()
    }

    func refresh() {
        guard !checking else { again = true; return }
        checking = true
        let source = source, busy = busy, timeout = timeout
        let late: @Sendable () -> Void = { [weak self] in Task { @MainActor [weak self] in self?.publish() } }
        Task { [weak self] in
            _ = await Task.detached(priority: .utility) {
                source.checked(timeout: timeout, busy: busy, late: late)
            }.value
            guard let self else { return }
            self.checking = false
            self.publish()
            if self.again { self.again = false; self.refresh() }
        }
    }

    /// Read at the moment of showing, so a late answer and a newer look cannot overwrite each other with an older list.
    private func publish() {
        let list = source.known(busy)
        if list != entries { entries = list }
    }
}
