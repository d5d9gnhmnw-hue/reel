import AppKit
import Foundation
import Observation

/// How the Library looks at folders and files on disk. A dead or slow share can keep each of these waiting for a long time, so none is
/// asked on the main thread; tests replace them with slow or silent stand-ins.
struct LibraryFolderProbe: Sendable {
    var access: @Sendable (LibraryStore, inout LibraryFolder) -> Bool = { $0.access(&$1) }
    var isOnline: @Sendable (LibraryFolder) -> Bool = { LibraryScanner.isOnline($0) }
    var fileExists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    var isLocal: @Sendable (URL) -> Bool = { PlaylistImport.isOnLocalVolume($0) }
    /// Seconds without an answer before a folder is shown as not reachable, or Show in Finder skips a file.
    var answerLimit = 3.0
    /// The longer wait of Play and Add to Playlist, and how soon the footer says that it is waiting.
    var fileLimit = 30.0
    var waitNotice = 1.0
    /// Looks again at what changed during a scan.
    var replayChanges: @Sendable ([String], LibraryFolder) -> LibraryScanner.Changes = { LibraryScanner.changes(for: $0, in: $1) }
}

extension Notification.Name {
    /// Files were marked as watched or unwatched by hand: the welcome window's Continue Watching cards follow.
    static let reelWatchMarksChanged = Notification.Name("ReelWatchMarksChanged")
}

/// The Library window's state: the folders, the files found in them, and what the window shows (search, sort, groups, rows).
///
/// Nothing is read before the owner adds a folder. While the window is open a file event stream reports changes, and only the paths that
/// changed are looked at again. Searching, sorting and grouping run off the main thread, so ten thousand files do not hold the window up.
@MainActor
@Observable
final class LibraryModel {
    private(set) var folders: [LibraryFolder] = []
    private(set) var groups: [LibraryGroup] = []
    private(set) var layout = LibraryLayout(groupSizes: [], columns: 4)
    private(set) var totalFiles = 0
    private(set) var shownFiles = 0
    private(set) var isScanning = false
    /// Files found so far by the scans in progress (counts up while looking).
    private(set) var scanFound = 0
    private(set) var isScanPaused = false
    /// Folders inside the library that the last scan could not open.
    private(set) var unreadableFolders = 0
    /// The last scan was stopped by the owner: the files found before that are listed.
    private(set) var scanWasStopped = false
    /// Folders that cannot be reached right now (an ejected disk): their files stay listed, marked missing.
    private(set) var offlineFolderIDs = Set<UUID>()
    /// Files found missing when they were played or looked for.
    private(set) var missingPaths = Set<String>()
    /// One line for the footer about what just happened ("2 files are missing and were skipped").
    private(set) var statusMessage = ""
    /// How many files have their header facts read, out of how many the current view needs them for (0 when it needs none).
    private(set) var factsKnown = 0
    private(set) var factsWanted = 0
    private(set) var smartFolders: [SmartFolder] = []
    private(set) var removedCount = 0
    /// Files chosen for a batch edit (the sheet opens when this is set); the view clears it.
    var batchRequest: [String]?
    /// Files in display order (for keyboard movement and shift-click ranges).
    private(set) var flatIDs: [String] = []
    private(set) var generation = 0

    var query = "" {
        didSet { if query != oldValue { scheduleDerive(after: .milliseconds(120)) } }
    }
    var sort: LibrarySort {
        didSet {
            guard sort != oldValue else { return }
            defaults.set(sort.rawValue, forKey: "librarySort")
            sortReversed = false
            scheduleDerive()
            if sort == .duration { fillDurations() }
            fillFactsIfNeeded()
        }
    }
    /// The second click on a column header: the sort's other direction.
    var sortReversed = false {
        didSet { if sortReversed != oldValue { defaults.set(sortReversed, forKey: "librarySortReversed"); scheduleDerive() } }
    }
    var viewMode: LibraryViewMode {
        didSet {
            guard viewMode != oldValue else { return }
            defaults.set(viewMode.rawValue, forKey: "libraryViewMode")
            relayout(columns: gridColumns)
            fillFactsIfNeeded()
        }
    }
    var grouping: LibraryGrouping {
        didSet {
            guard grouping != oldValue else { return }
            defaults.set(grouping.rawValue, forKey: "libraryGrouping")
            scheduleDerive()
            fillFactsIfNeeded()
        }
    }
    /// The columns of the list view, in order; the choice is remembered.
    var columns: [LibraryColumn] {
        didSet {
            defaults.set(LibraryColumnChoice.encode(columns), forKey: LibraryColumnChoice.key)
            fillFactsIfNeeded()
        }
    }
    /// The smart folder the window shows, or nil for every file.
    var activeSmartFolderID: UUID? {
        didSet {
            guard activeSmartFolderID != oldValue else { return }
            defaults.set(activeSmartFolderID?.uuidString ?? "", forKey: "librarySmartFolder")
            scheduleDerive()
            fillFactsIfNeeded()
        }
    }
    var selection = Set<String>()
    /// The file the keyboard is on.
    var cursor: String?
    var viewportWidth: CGFloat = 900 {
        didSet {
            let wanted = LibraryLayout.columns(forWidth: viewportWidth)
            if wanted != gridColumns { gridColumns = wanted; if viewMode == .grid { relayout(columns: wanted) } }
        }
    }
    /// How many posters fit across the grid (the list always has one column).
    private(set) var gridColumns = 4

    let store: LibraryStore
    @ObservationIgnored var probe = LibraryFolderProbe()
    let history: LibraryHistory
    let durations: LibraryDurations
    let posters: LibraryPosters
    let factsStore: LibraryFactsStore
    let smartStore: SmartFolderStore
    let exclusions: LibraryExclusions
    /// The scan's pause, stop and count; shared by the scans of every folder. A new one takes over after a Stop.
    @ObservationIgnored private(set) var scanControl = LibraryScanControl()
    /// The reader of header facts: its counters are what the bench prints.
    @ObservationIgnored private(set) var factsReader = LibraryFactsReader()
    private let preferences: Preferences
    /// The player windows that may have a marked file open (tests hand in their own).
    @ObservationIgnored var openPlayers: @MainActor () -> [PlayerModel] = { WindowManager.shared.controllers.map(\.model) }
    private let defaults: UserDefaults
    @ObservationIgnored private var filesByFolder: [UUID: [LibraryFile]] = [:]
    /// One watcher per folder, so that starting one (a folder answered, or was added) never loses what another is still holding back.
    @ObservationIgnored private var watchers: [UUID: (path: String, watcher: LibraryWatcher)] = [:]
    @ObservationIgnored private var deriveTask: Task<Void, Never>?
    @ObservationIgnored private var scanTasks: [UUID: Task<Void, Never>] = [:]
    /// Which scan of a folder is the newest: only that one acts on an answer that comes after the limit.
    @ObservationIgnored private var scanNumbers: [UUID: Int] = [:]
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    @ObservationIgnored private var factsTask: Task<Void, Never>?
    @ObservationIgnored private var progressTask: Task<Void, Never>?
    @ObservationIgnored private var deriveToken = 0
    @ObservationIgnored private var isOpen = false
    /// Listening for disks that come and go, while the window is open.
    @ObservationIgnored private var diskObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var pendingChanges: [UUID: Set<String>] = [:]
    @ObservationIgnored private var lookingAt: Set<UUID> = []
    /// Paths that changed while their folder was being scanned: looked at again when the scan's list is in place.
    @ObservationIgnored private var changedWhileScanning: [UUID: Set<String>] = [:]
    /// Folders that have answered (only these are watched), and folders asked about that have not answered yet.
    @ObservationIgnored private var answered = Set<UUID>()
    @ObservationIgnored private var asking: [UUID: Task<Reached, Never>] = [:]
    /// The moving end of a selection made with Shift (the cursor is where it started).
    @ObservationIgnored private(set) var selectionEnd: String?
    /// Play was asked for again before the files of the last time had answered.
    @ObservationIgnored private var playRequest = 0
    /// Tests and the benchmark: the time the last derive took off the main thread, and every derive's result count.
    @ObservationIgnored private(set) var lastDeriveSeconds = 0.0

    init(store: LibraryStore = LibraryStore(), history: LibraryHistory = .shared, durations: LibraryDurations = LibraryDurations(),
         posters: LibraryPosters = LibraryPosters(), preferences: Preferences? = nil, defaults: UserDefaults = StateIsolation.defaults,
         facts: LibraryFactsStore = LibraryFactsStore(), smartFolders smartStore: SmartFolderStore = SmartFolderStore(), exclusions: LibraryExclusions = LibraryExclusions()) {
        self.store = store
        self.history = history
        self.durations = durations
        self.posters = posters
        self.factsStore = facts
        self.smartStore = smartStore
        self.exclusions = exclusions
        self.preferences = preferences ?? Preferences.shared
        self.defaults = defaults
        sort = LibrarySort(rawValue: defaults.string(forKey: "librarySort") ?? "") ?? .name
        sortReversed = defaults.bool(forKey: "librarySortReversed")
        viewMode = LibraryViewMode(rawValue: defaults.string(forKey: "libraryViewMode") ?? "") ?? .grid
        grouping = LibraryGrouping(rawValue: defaults.string(forKey: "libraryGrouping") ?? "") ?? .folder
        columns = LibraryColumnChoice.decode(defaults.string(forKey: LibraryColumnChoice.key))
        activeSmartFolderID = UUID(uuidString: defaults.string(forKey: "librarySmartFolder") ?? "")
        smartFolders = SmartFolder.builtIn + smartStore.load()
        removedCount = exclusions.count
        if let id = activeSmartFolderID, !smartFolders.contains(where: { $0.id == id }) { activeSmartFolderID = nil }
    }

    // MARK: Window life

    /// The window opened: read the folders the owner added, look at them, and listen for changes.
    func open() {
        guard !isOpen else { return }
        isOpen = true
        folders = store.load()
        answered = []
        scanControl.reset()
        for folder in folders { scan(folder) }
        startWatching()
        listenForDisks()
        scheduleDerive()
    }

    /// The file events say nothing when a disk comes, and nothing about a folder below the top of a disk that goes.
    private func listenForDisks() {
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            diskObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let disk = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
                let mounted = name == NSWorkspace.didMountNotification
                MainActor.assumeIsolated { self?.diskChanged(disk, mounted: mounted) }
            })
        }
    }

    private func diskChanged(_ disk: String?, mounted: Bool) {
        // At a mount every folder that is not reachable is tried too: the disk may have another name than before.
        // (Its bookmark is not let go for this: following it anew could mount a share that was just ejected.)
        let chosen = folders.filter { folder in
            if let disk, folder.path == disk || folder.path.hasPrefix(disk + "/") { return true }
            return mounted && offlineFolderIDs.contains(folder.id)
        }
        scanAgain(chosen)
    }

    private func scanAgain(_ chosen: [LibraryFolder]) {
        guard isOpen, !chosen.isEmpty else { return }
        // Nothing is being read: the count of folders that could not be read starts over.
        if !isScanning { scanControl.reset() }
        for folder in chosen { scan(folder) }
    }

    /// The window closed: nothing keeps running (no listener, no scan, no picture work).
    func close() {
        guard isOpen else { return }
        isOpen = false
        diskObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        diskObservers = []
        watchers.values.forEach { $0.watcher.stop() }
        watchers = [:]
        deriveTask?.cancel()
        fillTask?.cancel()
        scanTasks.values.forEach { $0.cancel() }
        scanTasks = [:]
        changedWhileScanning = [:]
        factsTask?.cancel()
        progressTask?.cancel()
        scanControl.stop()
        durations.save()
        factsStore.save()
        store.releaseAll()
    }

    var isWatching: Bool { watchers.values.contains { $0.watcher.isRunning } }

    // MARK: Folders

    enum AddOutcome: Equatable {
        case added
        case alreadyThere
        case insideAnother(String)
        case notAFolder
    }

    @discardableResult
    func addFolder(_ url: URL) -> AddOutcome {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return .notAFolder }
        var folder = store.makeFolder(for: url)
        if folders.contains(where: { $0.path == folder.path }) { return .alreadyThere }
        if let parent = folders.first(where: { folder.path.hasPrefix($0.path + "/") }) { return .insideAnother(parent.name) }
        // A new folder that holds ones already listed takes their place (no file would be listed twice).
        for inner in folders where inner.path.hasPrefix(folder.path + "/") { remove(inner.id, save: false) }
        store.access(&folder)
        folders.append(folder)
        answered.insert(folder.id)
        store.save(folders)
        scan(folder)
        startWatching()
        scheduleDerive()
        return .added
    }

    func removeFolder(_ id: UUID) { remove(id, save: true) }

    private func remove(_ id: UUID, save: Bool) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        scanTasks[id]?.cancel()
        scanTasks.removeValue(forKey: id)
        folders.removeAll { $0.id == id }
        filesByFolder.removeValue(forKey: id)
        store.release(folder)
        changedWhileScanning.removeValue(forKey: id)
        answered.remove(id)
        offlineFolderIDs.remove(id)
        scanControl.finish(id)
        isScanning = !scanTasks.isEmpty
        if !isScanning { isScanPaused = false; scanFound = 0; scanControl.resume() }
        if save {
            store.save(folders)
            durations.forget(under: folder.path, keeping: [])
        }
        selection = []
        startWatching()
        scheduleDerive()
    }

    // MARK: Scanning

    /// Where a folder is and whether it can be reached.
    private struct Reached: Sendable {
        var folder: LibraryFolder
        var online: Bool
    }

    @MainActor private final class Waiting {
        private var continuation: CheckedContinuation<Reached?, Never>?
        init(_ continuation: CheckedContinuation<Reached?, Never>) { self.continuation = continuation }
        func take() -> CheckedContinuation<Reached?, Never>? { defer { continuation = nil }; return continuation }
    }

    /// The one question under way about a folder: a dead share would otherwise hold one more thread with every Scan Again.
    private func question(_ folder: LibraryFolder) -> Task<Reached, Never> {
        if let under = asking[folder.id] { return under }
        let store = store, probe = probe
        let task = Task { [weak self] () -> Reached in
            let reached = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var copy = folder
                    _ = probe.access(store, &copy)
                    continuation.resume(returning: Reached(folder: copy, online: probe.isOnline(copy)))
                }
            }
            self?.asking[folder.id] = nil
            return reached
        }
        asking[folder.id] = task
        return task
    }

    /// Asks about a folder off the main thread. nil when no answer came in time; `late` is then called if one comes after all.
    private func reach(_ folder: LibraryFolder, late: @escaping @MainActor @Sendable (Reached) -> Void) async -> Reached? {
        let question = question(folder), limit = probe.answerLimit
        return await withCheckedContinuation { continuation in
            let waiting = Waiting(continuation)
            Task { @MainActor in
                let reached = await question.value
                if let first = waiting.take() { first.resume(returning: reached) } else { late(reached) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(limit))
                waiting.take()?.resume(returning: nil)
            }
        }
    }

    /// Takes over what the question found: the folder may have moved, and it can be watched from now on.
    private func note(_ reached: Reached) {
        guard let index = folders.firstIndex(where: { $0.id == reached.folder.id }) else { return }
        let moved = folders[index].path != reached.folder.path
        folders[index] = reached.folder
        if answered.insert(reached.folder.id).inserted || moved { startWatching() }
        // It has answered: its files can be played while it is read, and a change in it is no reason to read every folder again.
        if reached.online, offlineFolderIDs.remove(reached.folder.id) != nil { scheduleDerive() }
    }

    private func scan(_ folder: LibraryFolder, reached known: Reached? = nil) {
        scanTasks[folder.id]?.cancel()
        // A Stop holds for the scans it stopped, not for the ones started after it.
        if scanControl.isStopped { scanControl = LibraryScanControl() }
        isScanning = true
        scanWasStopped = false
        let id = folder.id
        let control = scanControl
        let number = scanNumbers[id, default: 0] + 1
        scanNumbers[id] = number
        startProgressUpdates()
        scanTasks[id] = Task { [weak self] in
            // The scan stops when this task is cancelled (closing the window, removing the folder), and also on Stop through `control`.
            var reached = known
            if reached == nil {
                reached = await self?.reach(folder) { [weak self] answer in
                    // The folder answered after it had been shown as not reachable.
                    guard let self, self.isOpen, self.scanNumbers[id] == number, self.folders.contains(where: { $0.id == id }) else { return }
                    guard control.isStopped else { self.scan(answer.folder, reached: answer); return }
                    // Stopped while the folder was being asked: it can be reached, but is not read.
                    self.note(answer)
                    self.scanWasStopped = true
                    self.scheduleDerive()
                }
            }
            if Task.isCancelled {
                if let self, !self.isOpen || !self.folders.contains(where: { $0.id == id }) { self.store.release(folder) }
                return
            }
            if let reached { self?.note(reached) }
            let current = reached?.folder ?? folder
            var online = reached?.online ?? false
            var files = online ? await LibraryScanner.scanCancellable(current, control: control) : []
            control.finish(id)
            // What changed while the walk was under way may be missing from its list, or still be in it.
            var passes = 0
            while online, !Task.isCancelled, passes < 8, let changed = self?.changedWhileScanning.removeValue(forKey: id) {
                passes += 1
                guard let replay = self?.probe.replayChanges else { return }
                let changes = await Task.detached(priority: .utility) { replay(Array(changed), current) }.value
                if Task.isCancelled { return }
                files = LibraryScanner.apply(changes, to: files)
            }
            // A disk that went during the walk leaves a part of the list, or none, not always with an error: asked once more.
            if online, !Task.isCancelled, let after = await self?.reach(current, late: { _ in }), !after.online { online = false }
            guard let self, !Task.isCancelled, self.folders.contains(where: { $0.id == id }) else { return }
            if online {
                self.offlineFolderIDs.remove(id)
                self.filesByFolder[id] = files
                self.missingPaths.subtract(files.map(\.path))
                if control.isStopped { self.scanWasStopped = true }
                // Only a scan that saw everything says which saved lengths are of files that are gone.
                if !control.isStopped, control.unreadable == 0, files.count < LibraryScanner.maxFiles {
                    self.durations.forget(under: current.path, keeping: Set(files.map(\.path)))
                }
            } else {
                // An ejected disk or a folder that moved: what was listed stays, marked missing; nothing about it is forgotten.
                self.offlineFolderIDs.insert(id)
            }
            let waiting = self.changedWhileScanning.removeValue(forKey: id)
            self.scanTasks.removeValue(forKey: id)
            // Still arriving after the last round: looked at now that the list is in place.
            if online, let waiting { self.noteChanges(Array(waiting)) }
            self.isScanning = !self.scanTasks.isEmpty
            // A pause ends with the scans it held (a pulled disk ends them), or it would hold the next one without being shown.
            if !self.isScanning { self.isScanPaused = false; self.scanFound = 0; self.unreadableFolders = control.unreadable; self.scanControl.resume() }
            self.scheduleDerive()
            if self.sort == .duration { self.fillDurations() }
            self.fillFactsIfNeeded()
        }
    }

    /// The count under the scan, a few times a second while it runs (the scan itself never touches the main thread).
    private func startProgressUpdates() {
        guard progressTask == nil else { return }
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self else { return }
                if !self.isScanning { self.progressTask = nil; return }
                self.scanFound = self.scanControl.found
            }
        }
    }

    func pauseScan() { guard isScanning else { return }; scanControl.pause(); isScanPaused = true }
    func resumeScan() { scanControl.resume(); isScanPaused = false }
    /// Stops the scan; the files found so far are listed.
    func stopScan() { guard isScanning else { return }; scanControl.stop(); isScanPaused = false }
    /// Looks at every folder again (after a stop, or when something was missed).
    func rescan() {
        scanControl.reset()
        isScanPaused = false
        for folder in folders { scan(folder) }
    }

    private func startWatching() {
        let wanted = isOpen ? folders.filter { answered.contains($0.id) } : []
        for (id, running) in watchers where !wanted.contains(where: { $0.id == id && $0.path == running.path }) {
            running.watcher.stop()
            watchers[id] = nil
        }
        for folder in wanted where watchers[folder.id] == nil {
            let watcher = LibraryWatcher { [weak self] changed in
                Task { @MainActor in self?.noteChanges(changed) }
            }
            watcher.start(paths: [folder.path])
            watchers[folder.id] = (folder.path, watcher)
        }
    }

    /// A batch of changed paths: each goes to its folder and is looked at on its own; nothing else is read again.
    func noteChanges(_ paths: [String]) {
        guard isOpen else { return }
        var any = false
        for path in paths {
            guard let folder = folders.first(where: { path == $0.path || path.hasPrefix($0.path + "/") }) else { continue }
            pendingChanges[folder.id, default: []].insert(path)
            any = true
        }
        guard any else { return }
        lookAtChanges()
    }

    /// One look per folder at a time: what comes in meanwhile is looked at together afterward (a thousand moved files come in thirty batches).
    private func lookAtChanges() {
        for (id, changed) in pendingChanges where !lookingAt.contains(id) {
            pendingChanges[id] = nil
            guard let folder = folders.first(where: { $0.id == id }) else { continue }
            if scanTasks[id] != nil { changedWhileScanning[id, default: []].formUnion(changed) }
            lookingAt.insert(id)
            Task { [weak self] in
                defer { if let self { self.lookingAt.remove(id); if self.isOpen { self.lookAtChanges() } } }
                let changes = await Task.detached(priority: .utility) { LibraryScanner.changes(for: Array(changed), in: folder) }.value
                guard let self, !changes.isEmpty, self.folders.contains(where: { $0.id == id }) else { return }
                if changes.folderOffline {
                    self.offlineFolderIDs.insert(id)
                    self.scheduleDerive()
                    return
                }
                let wasOffline = self.offlineFolderIDs.remove(id) != nil
                self.filesByFolder[id] = LibraryScanner.apply(changes, to: self.filesByFolder[id] ?? [])
                self.missingPaths.subtract(changes.upserts.map(\.path))
                self.scheduleDerive()
                self.fillFactsIfNeeded()
                if wasOffline { self.rescan() }
            }
        }
    }

    // MARK: Deriving what is shown

    private func scheduleDerive(after delay: Duration = .milliseconds(0)) {
        deriveTask?.cancel()
        deriveToken += 1
        let token = deriveToken
        deriveTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            await self.derive(token: token)
        }
    }

    /// Runs the search, sort and grouping now (tests and the benchmark wait for it).
    func deriveNow() async {
        deriveTask?.cancel()
        deriveToken += 1
        await derive(token: deriveToken)
    }

    private func derive(token: Int) async {
        let snapshot = snapshotInputs()
        let query = query, sort = sort, folders = folders, columns = gridColumns, reversed = sortReversed, grouping = grouping, list = viewMode == .list
        let smart = smartFolders.first { $0.id == activeSmartFolderID }
        let started = DispatchTime.now().uptimeNanoseconds
        let result = await Task.detached(priority: .userInitiated) { () -> (groups: [LibraryGroup], flat: [String], total: Int) in
            let items = snapshot.files.map { file -> LibraryEntry in
                var progress = LibraryEntry.Progress.unwatched
                if let point = snapshot.positions[file.path], let length = point.duration, length > 0 {
                    let fraction = point.position / length
                    if fraction >= 0.02, fraction <= 0.95 { progress = .partway(fraction) } else if fraction > 0.95 { progress = .watched }
                } else if snapshot.finished.contains(file.path) {
                    progress = .watched
                }
                if case .unwatched = progress, snapshot.finished.contains(file.path), snapshot.positions[file.path] == nil { progress = .watched }
                var entry = LibraryEntry(file: file, duration: snapshot.durations[file.path], progress: progress, lastPlayed: snapshot.played[file.path])
                entry.facts = snapshot.facts[file.path]
                entry.isMissing = snapshot.offline.contains(file.folderID) || snapshot.missing.contains(file.path)
                return entry
            }
            let narrowed = smart.map { $0.filter(items) } ?? items
            let groups = LibraryOrdering.groups(items: narrowed, folders: folders, query: query, sort: sort, reversed: reversed, grouping: grouping)
            return (groups, groups.flatMap { $0.items.map(\.id) }, items.count)
        }.value
        guard token == deriveToken, !Task.isCancelled else { return }
        lastDeriveSeconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        groups = result.groups
        flatIDs = result.flat
        totalFiles = result.total
        shownFiles = result.flat.count
        layout = LibraryLayout(groupSizes: result.groups.map { $0.items.count }, columns: columns, list: list)
        let visible = Set(result.flat)
        selection.formIntersection(visible)
        if let cursor, !visible.contains(cursor) { self.cursor = nil }
        if let selectionEnd, !visible.contains(selectionEnd) { self.selectionEnd = nil }
        generation += 1
    }

    private struct Inputs: Sendable {
        var files: [LibraryFile]
        var durations: [String: Double]
        var positions: [String: (position: Double, duration: Double?)]
        var finished: Set<String>
        var played: [String: Date]
        var facts: [String: LibraryFacts]
        var offline: Set<UUID>
        var missing: Set<String>
    }

    private func snapshotInputs() -> Inputs {
        let removed = exclusions.snapshot
        let files = folders.flatMap { filesByFolder[$0.id] ?? [] }.filter { !removed.contains($0.path) }
        var known: [String: Double] = [:]
        for file in files { if let d = durations.duration(for: file) { known[file.path] = d } }
        let facts = factsStore.snapshot(for: files)
        var positions: [String: (Double, Double?)] = [:]
        for point in preferences.resumePoints() where point.url.isFileURL {
            let length = preferences.savedDuration(for: point.url)
            // (A place that an earlier version kept for a song is not used any more.)
            if let length, ContinueWatching.isSong(point.url, length: length), !BookSpeed.isBook(genre: facts[point.url.path]?.genre ?? "") { continue }
            positions[point.url.path] = (point.position, length)
        }
        let history = history.snapshot()
        var finished = history.finished, played = history.played
        // A file that was renamed, moved or copied has nothing under its path: it takes the marks of the one kept file that it is.
        var places: [String: FileIdentity] = [:]
        for (key, file) in preferences.fileFacts {
            if let url = URL(string: key), url.isFileURL, positions[url.path] != nil { places[url.path] = file }
        }
        let placeIndex = FileIdentity.Index(places), markIndex = FileIdentity.Index(history.facts)
        for file in files where file.size > 0 && !history.cleared.contains(file.path) {
            let path = file.path, identity = FileIdentity(name: file.name, size: file.size, disk: file.disk)
            if positions[path] == nil, played[path] == nil, !finished.contains(path), let found = placeIndex.match(identity, excluding: path) { positions[path] = positions[found.key] }
            if played[path] == nil, !finished.contains(path), let found = markIndex.match(identity, excluding: path) {
                played[path] = history.played[found.key]
                if history.finished.contains(found.key) { finished.insert(path) }
            }
        }
        return Inputs(files: files, durations: known, positions: positions.mapValues { ($0.0, $0.1) }, finished: finished, played: played,
                      facts: facts, offline: offlineFolderIDs, missing: missingPaths)
    }

    private func relayout(columns: Int) {
        layout = LibraryLayout(groupSizes: groups.map { $0.items.count }, columns: columns, list: viewMode == .list)
        // The rows differ between the two views, so the file the keyboard is on is looked up again.
        generation += 1
    }

    // MARK: Header facts

    /// Whether what the window shows needs facts from the files' headers: the list's columns, a sort by one, album grouping, or a smart folder rule.
    var needsFacts: Bool {
        (viewMode == .list && columns.contains(where: \.needsFacts)) || sort.needsFacts || grouping == .album
            || (smartFolders.first { $0.id == activeSmartFolderID }?.needsFacts ?? false)
    }

    /// Starts reading the facts of the files that have none, when something on screen needs them. Two files at a time, in the background,
    /// local files only; the results arrive in batches and the view is refreshed with each batch.
    func fillFactsIfNeeded() {
        guard isOpen, needsFacts else { factsTask?.cancel(); factsWanted = 0; return }
        let files = folders.flatMap { filesByFolder[$0.id] ?? [] }.filter { !offlineFolderIDs.contains($0.folderID) }
        let missingFacts = files.filter { factsStore.facts(for: $0) == nil }
        factsWanted = files.count
        factsKnown = files.count - missingFacts.count
        guard !missingFacts.isEmpty else { return }
        factsTask?.cancel()
        let store = factsStore
        let reader = LibraryFactsReader()
        factsReader = reader
        let isLocal = probe.isLocal
        factsTask = Task { [weak self] in
            // A disc folder is one item that is never opened by the Library: a second reader on a disc competes with the player for its state.
            // Asking the disk about each file is off the main thread: there can be thousands, and a share may not answer.
            let local = await Task.detached(priority: .utility) { missingFacts.filter { isLocal($0.url) && !CloudFile.isAway($0.path) && !$0.isDisc } }.value
            guard !Task.isCancelled else { return }
            // Files that are not going to be read are not waited for.
            self?.factsWanted -= missingFacts.count - local.count
            await reader.run(files: local, store: store, reachable: { FileManager.default.isReadableFile(atPath: $0.path) }) { count in
                Task { @MainActor in
                    guard let self else { return }
                    self.factsKnown = min(self.factsWanted, self.factsKnown + count)
                    self.scheduleDerive(after: .milliseconds(400))
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.factsKnown = self.factsWanted
            self.scheduleDerive()
        }
    }

    // MARK: Smart folders

    var activeSmartFolder: SmartFolder? { smartFolders.first { $0.id == activeSmartFolderID } }

    /// Saves a new or edited smart folder and shows it.
    func saveSmartFolder(_ folder: SmartFolder) {
        guard !folder.isBuiltIn, smartFolders.filter({ !$0.isBuiltIn }).count < SmartFolderStore.limit || smartFolders.contains(where: { $0.id == folder.id }) else { return }
        var cleaned = folder
        cleaned.name = String(folder.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        if cleaned.name.isEmpty { cleaned.name = "Smart Folder" }
        cleaned.rules = Array(folder.rules.prefix(SmartFolderStore.maximumRules))
        if let index = smartFolders.firstIndex(where: { $0.id == cleaned.id }) { smartFolders[index] = cleaned } else { smartFolders.append(cleaned) }
        smartStore.save(smartFolders)
        if activeSmartFolderID == cleaned.id { scheduleDerive(); fillFactsIfNeeded() } else { activeSmartFolderID = cleaned.id }
    }

    func deleteSmartFolder(_ id: UUID) {
        guard let folder = smartFolders.first(where: { $0.id == id }), !folder.isBuiltIn else { return }
        smartFolders.removeAll { $0.id == id }
        smartStore.save(smartFolders)
        if activeSmartFolderID == id { activeSmartFolderID = nil }
    }

    // MARK: Lengths

    /// Called by the posters as files are probed: the length is kept, and a sort by length takes it into account.
    func noteDuration(_ seconds: Double?, for file: LibraryFile) {
        guard let seconds, seconds > 0, durations.duration(for: file) == nil else { return }
        durations.store(seconds, for: file)
        scheduleDerive(after: .seconds(sort == .duration ? 2 : 1))
    }

    /// For the sort by length: files whose length is not known are probed in the background, one at a time.
    func fillDurations() {
        fillTask?.cancel()
        let isLocal = probe.isLocal
        let files = folders.flatMap { filesByFolder[$0.id] ?? [] }.filter { durations.duration(for: $0) == nil && !offlineFolderIDs.contains($0.folderID) }
        guard !files.isEmpty else { return }
        let durations = durations
        fillTask = Task { [weak self] in
            var sinceRefresh = 0
            let local = await Task.detached(priority: .utility) { files.filter { isLocal($0.url) && !CloudFile.isAway($0.path) } }.value
            for file in local {
                if Task.isCancelled { return }
                let seconds = await Task.detached(priority: .utility) { file.isDisc ? nil : (try? MediaProbe.probe(file.url))?.duration }.value
                if let seconds, seconds > 0 { durations.store(seconds, for: file); sinceRefresh += 1 }
                if sinceRefresh >= 200 { sinceRefresh = 0; self?.scheduleDerive() }
                await Task.yield()
            }
            self?.scheduleDerive()
        }
    }

    // MARK: Actions

    func item(withID id: String) -> LibraryEntry? {
        for group in groups { if let item = group.items.first(where: { $0.id == id }) { return item } }
        return nil
    }

    /// Splits files into the ones that can be opened and the ones that cannot (deleted, or on a disk that is gone). The missing ones are remembered
    /// and marked in the list; the rest go on. Returns the ones that exist. The disk is asked off the main thread, with a long limit (a sleeping
    /// disk takes a while to wake): a file that does not answer is skipped but not marked, since no answer is not the same as deleted.
    func existing(_ ids: [String]) async -> [String] {
        // A folder that was not reachable may be back: its files are asked too, after the others, so that a dead share cannot cut those off.
        let doubtful = Set(ids.filter { id in folders.first { id.hasPrefix($0.path + "/") }.map { offlineFolderIDs.contains($0.id) } ?? false })
        let order = ids.filter { !doubtful.contains($0) } + ids.filter { doubtful.contains($0) }
        let after = probe.waitNotice
        let notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(after))
            guard !Task.isCancelled else { return }
            self?.statusMessage = "Waiting for the disk…"
        }
        let answers = await LibraryFileQuestions.ask(order, limit: probe.fileLimit, exists: probe.fileExists)
        notice.cancel()
        let present = ids.filter { answers[$0] == true }
        let gone = ids.filter { answers[$0] == false }
        let silent = ids.count - present.count - gone.count
        let marked = missingPaths
        missingPaths.formUnion(ids.filter { answers[$0] == false })
        missingPaths.subtract(present)
        if silent > 0 {
            statusMessage = silent == 1 ? "1 file did not answer and was skipped." : "\(silent) files did not answer and were skipped."
        } else if !gone.isEmpty {
            statusMessage = gone.count == 1 ? "1 file is missing and was skipped." : "\(gone.count) files are missing and were skipped."
        } else if !statusMessage.isEmpty { statusMessage = "" }
        if missingPaths != marked { scheduleDerive() }
        // A file of a folder shown as not reachable is there: the folder is read again. (One still being asked comes back by itself.)
        scanAgain(folders.filter { folder in offlineFolderIDs.contains(folder.id) && asking[folder.id] == nil && present.contains { $0.hasPrefix(folder.path + "/") } })
        return present
    }

    /// Making an address from a path asks the drive whether it is a folder (a disc is one).
    private func fileURLs(_ paths: [String]) async -> [URL] {
        await Task.detached(priority: .userInitiated) { paths.map { URL(fileURLWithPath: $0) } }.value
    }

    func play(_ ids: [String]) {
        playRequest += 1
        let request = playRequest
        Task {
            let urls = await fileURLs(await existing(ids))
            // A later Play must not be replaced by an earlier one whose share was slow.
            guard request == playRequest, !urls.isEmpty else { return }
            WindowManager.shared.open(urls)
        }
    }

    func addToPlaylist(_ ids: [String]) {
        Task {
            let urls = await fileURLs(await existing(ids))
            guard !urls.isEmpty else { return }
            if let model = WindowManager.shared.current ?? WindowManager.shared.controllers.last?.model {
                model.addToPlaylist(urls)
            } else {
                WindowManager.shared.open(urls)
            }
        }
    }

    func showInFinder(_ ids: [String]) {
        Task {
            // A missing file cannot be selected in Finder: its folder is shown instead when that exists.
            let parents = ids.map { ($0 as NSString).deletingLastPathComponent }
            let answers = await LibraryFileQuestions.ask(ids + parents, limit: probe.answerLimit, exists: probe.fileExists)
            var urls: [URL] = []
            for (id, parent) in zip(ids, parents) {
                if answers[id] == true { urls.append(URL(fileURLWithPath: id)) }
                else if answers[parent] == true { urls.append(URL(fileURLWithPath: parent)) }
            }
            guard !urls.isEmpty else { statusMessage = "These files and their folders cannot be reached."; return }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    /// Watched by hand. The saved place goes too: it would win over the mark.
    func markWatched(_ ids: [String]) { mark(ids, watched: true) }

    /// As if never played: neither the mark nor a saved place stays.
    func markUnwatched(_ ids: [String]) { mark(ids, watched: false) }

    private func mark(_ ids: [String], watched: Bool) {
        guard !ids.isEmpty else { return }
        let chosen = Set(ids)
        var files: [String: FileIdentity] = [:]
        for file in folders.flatMap({ filesByFolder[$0.id] ?? [] }) where file.size > 0 && chosen.contains(file.path) {
            files[file.path] = FileIdentity(name: file.name, size: file.size, disk: file.disk)
        }
        history.setFinished(ids, watched, files: files)
        // A window that has one of them open would write its place back.
        for player in openPlayers() where player.url.map({ $0.isFileURL && chosen.contains($0.path) }) == true {
            player.noteMarkedByHand(watched: watched)
        }
        for point in preferences.resumePoints() where point.url.isFileURL && chosen.contains(point.url.path) {
            preferences.savePosition(nil, for: point.url)
        }
        preferences.dropPlacesTakenOver(by: files)
        NotificationCenter.default.post(name: .reelWatchMarksChanged, object: nil)
        scheduleDerive()
    }

    /// Takes files out of the Library without touching them; Folders ▸ Restore Removed Files puts them back.
    func removeFromLibrary(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        exclusions.add(ids)
        removedCount = exclusions.count
        selection.subtract(ids)
        statusMessage = ids.count == 1 ? "1 file was removed from the Library. The file itself was not touched." : "\(ids.count) files were removed from the Library. The files themselves were not touched."
        scheduleDerive()
    }

    func restoreRemovedFiles() {
        exclusions.removeAll()
        removedCount = 0
        statusMessage = "Removed files are back in the Library."
        scheduleDerive()
    }

    /// Edit Details for the selected files: one sheet for all of them.
    func batchEditModel(for ids: [String]) -> BatchEditModel {
        // Built and checked without a question to the drive, which may be asleep; whether one is a disc is asked when the batch runs.
        let model = BatchEditModel(urls: ids.map { URL(fileURLWithPath: $0, isDirectory: false) })
        model.held = { url in
            WindowManager.shared.controllers.contains { $0.model.url == url } ? "It is open in a player window. Close it or let it finish first." : nil
        }
        // The same refusals as File ▸ Edit Details… (a disc, a file being recorded or converted, a song queued in a window), asked when the batch starts.
        model.heldNow = { urls in
            var map: [URL: String] = [:]
            for url in urls.prefix(BatchEditing.maximumFiles) { if let why = DetailsEditRefusal.reasonIncludingWindows(for: url, isDisc: false) { map[url] = why } }
            return map
        }
        return model
    }

    // MARK: Selection

    func select(_ id: String, extend: Bool, toggle: Bool) {
        if extend, let anchor = cursor, let a = flatIDs.firstIndex(of: anchor), let b = flatIDs.firstIndex(of: id) {
            selection = Set(flatIDs[min(a, b)...max(a, b)])
            selectionEnd = id
            return
        }
        if toggle {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            selection = [id]
        }
        cursor = id
        selectionEnd = nil
    }

    /// The file one step from where the keyboard is: `delta` is a number of files (left, right) or of rows (up, down: the column count).
    /// With Shift the selection runs from where it started to the new place.
    func move(by delta: Int, extend: Bool) {
        guard !flatIDs.isEmpty else { return }
        let current = (selectionEnd ?? cursor).flatMap { flatIDs.firstIndex(of: $0) } ?? (delta > 0 ? -1 : flatIDs.count)
        var next = min(max(0, current + delta), flatIDs.count - 1)
        if layout.columns > 1, abs(delta) == layout.columns, flatIDs.indices.contains(current) { next = rowNeighbor(of: current, down: delta > 0) }
        select(flatIDs[next], extend: extend, toggle: false)
    }

    /// The file above or below in the grid. Every group starts a new row, so this is not simply the column count away.
    private func rowNeighbor(of index: Int, down: Bool) -> Int {
        let columns = layout.columns
        var start = 0
        for (g, group) in groups.enumerated() {
            let count = group.items.count
            guard index >= start + count else {
                let place = index - start, column = place % columns
                if down {
                    // The row below in this group (its last file when that row is short), else the first row of the next group.
                    if place / columns < (count - 1) / columns { return start + min(place + columns, count - 1) }
                    guard groups.indices.contains(g + 1) else { return index }
                    return start + count + min(column, groups[g + 1].items.count - 1)
                }
                if place >= columns { return index - columns }
                guard g > 0 else { return index }
                let above = groups[g - 1].items.count
                return start - above + min((above - 1) / columns * columns + column, above - 1)
            }
            start += count
        }
        return index
    }

    /// Where a file sits in the groups (for scrolling it into view).
    func position(of id: String) -> (group: Int, index: Int)? {
        for (g, group) in groups.enumerated() { if let i = group.items.firstIndex(where: { $0.id == id }) { return (g, i) } }
        return nil
    }
}

/// Whether files are there, asked one after another on a thread of its own so that a dead share cannot hold the caller: the answers so far are
/// given back as soon as one question stays unanswered for `limit` seconds.
private final class LibraryFileQuestions: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: Bool] = [:]
    private var lastAnswer = Date()
    private var done = false
    private var abandoned = false

    static func ask(_ paths: [String], limit: Double, exists: @escaping @Sendable (String) -> Bool) async -> [String: Bool] {
        let questions = LibraryFileQuestions()
        DispatchQueue.global(qos: .userInitiated).async {
            for path in paths {
                let there = exists(path)
                if !questions.note(path, there) { return }
            }
            questions.finish()
        }
        while !questions.isOver(limit) { try? await Task.sleep(for: .milliseconds(10)) }
        return questions.take()
    }

    private func note(_ path: String, _ there: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        answers[path] = there
        lastAnswer = Date()
        return !abandoned
    }

    private func finish() { lock.lock(); done = true; lock.unlock() }
    private func isOver(_ limit: Double) -> Bool { lock.lock(); defer { lock.unlock() }; return done || Date().timeIntervalSince(lastAnswer) > limit }
    private func take() -> [String: Bool] { lock.lock(); defer { lock.unlock() }; abandoned = true; return answers }
}
