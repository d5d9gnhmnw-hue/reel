import AppKit
import XCTest
@testable import Reel

/// What Continue Watching, Recent and the Library show of a drive that sleeps, goes and comes back.
@MainActor
final class Hunt8AShelfTests: Hunt8ACase {
    private var folders: [URL] = []
    private func folder(_ label: String) throws -> URL {
        let url = try X5.scratch("h8a-\(label)").resolvingSymlinksInPath()
        folders.append(url)
        return url
    }

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    /// A disk that answers its first question after `seconds` and is awake from then on.
    private final class Waking: @unchecked Sendable {
        private let lock = NSLock()
        private var start: Date?
        let seconds: Double
        private(set) var asked = 0
        init(_ seconds: Double) { self.seconds = seconds }
        func look() -> Bool {
            lock.lock()
            asked += 1
            if start == nil { start = Date() }
            let left = seconds - Date().timeIntervalSince(start!)
            lock.unlock()
            if left > 0 { Thread.sleep(forTimeInterval: left) }
            return true
        }
    }

    // MARK: Start screen

    func testContinueWatchingOnADiskThatNeedsThreeSeconds() async throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        for n in 0..<3 {
            let film = URL(fileURLWithPath: "/Volumes/H8 Not There/film\(n).mkv")
            preferences.savePosition(600, for: film, duration: 5400)
        }
        h8Note("H8A shelf: resume points \(preferences.resumePoints().count)")
        let drive = Waking(4)
        let store = ContinueWatchingStore(preferences: preferences, thumbnails: ContinueWatchingThumbnails(directory: try folder("thumbs")), fileExists: { _ in drive.look() })
        await store.refreshAndWait()
        h8Note("H8A Continue Watching right after the look: \(store.items.count) cards, asked \(drive.asked)")
        await wait(12) { !store.items.isEmpty }
        h8Note("H8A Continue Watching 12 s later, the disk awake for 10 s: \(store.items.count) cards")
        let later = store.items.count
        await store.refreshAndWait()
        h8Note("H8A Continue Watching when asked again: \(store.items.count) cards")
        XCTAssertEqual(later, 3, "the films of a disk that needs 4 s never appear")
        store.stop()
    }

    func testRecentOnADiskThatNeedsThreeSeconds() async throws {
        let films = (0..<3).map { URL(fileURLWithPath: "/Volumes/H8 Not There/film\($0).mkv") }
        let drive = Waking(4)
        let recents = RecentFiles(stored: films, exists: { _ in drive.look() })
        h8Note("H8A Recent before the look: \(recents.existingURLs.count)")
        recents.verifyRemote()
        await wait(3.5)
        h8Note("H8A Recent after 3.5 s: \(recents.existingURLs.count)")
        await wait(10) { recents.existingURLs.count == 3 }
        h8Note("H8A Recent after 13 s, the disk awake for 9 s: \(recents.existingURLs.count)")
        XCTAssertEqual(recents.existingURLs.count, 3, "films that are there are left out of Open Recent")
    }

    // MARK: Library

    private func library(_ support: URL) throws -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: support), history: LibraryHistory(directory: try folder("hist")), durations: LibraryDurations(directory: try folder("dur")),
                     posters: LibraryPosters(directory: try folder("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: try folder("facts")), smartFolders: SmartFolderStore(directory: try folder("smart")), exclusions: LibraryExclusions(directory: try folder("excl")))
    }

    private func settle(_ library: LibraryModel, seconds: Double, until done: @escaping () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { await library.deriveNow(); if done() { return }; try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func state(_ library: LibraryModel) -> String {
        let all = library.groups.flatMap(\.items)
        return "\(library.totalFiles) files, \(all.filter(\.isMissing).count) marked missing, folder not reachable \(!library.offlineFolderIDs.isEmpty), scanning \(library.isScanning), says \"\(library.statusMessage)\""
    }

    private func films(_ count: Int) throws -> URL {
        let films = disk.mount.appendingPathComponent("Films", isDirectory: true)
        for n in 0..<count {
            let sub = films.appendingPathComponent("Series \(n / 50)", isDirectory: true)
            if n % 50 == 0 { try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true) }
            FileManager.default.createFile(atPath: sub.appendingPathComponent(String(format: "film%04d.mkv", n)).path, contents: Data([1, 2, 3]))
        }
        return films.resolvingSymlinksInPath()
    }

    /// The Library is open, the drive is pulled and put back.
    func testLibraryOpenDrivePulledAndBack() async throws {
        disk = try H8Disk(label: "lib")
        let disk = disk!
        let root = try films(3), support = try folder("support")
        let library = try library(support)
        library.open()
        library.addFolder(root)
        await settle(library, seconds: 10) { library.totalFiles == 3 && !library.isScanning }
        await wait(2)
        let film = try XCTUnwrap(library.groups.first?.items.first?.id)
        h8Note("H8A library at first: \(state(library))")
        await off { disk.pull() }
        await settle(library, seconds: 6)
        h8Note("H8A library, pulled 6 s ago: \(state(library))")
        let while1 = await library.existing([film])
        await settle(library, seconds: 1)
        h8Note("H8A library, Play while pulled: opens \(while1.count); \(state(library))")
        await off { disk.plug() }
        await settle(library, seconds: 10)
        h8Note("H8A library, back for 10 s: \(state(library))")
        let again = await library.existing([film])
        await settle(library, seconds: 1)
        h8Note("H8A library, Play when back: opens \(again.count) (file there \(FileManager.default.fileExists(atPath: film))); \(state(library))")
        XCTAssertEqual(again.count, 1)
        library.close()
    }

    /// The Library is opened while the drive is not there; it is plugged in after that.
    func testLibraryOpenedWithoutTheDriveWhichThenComes() async throws {
        disk = try H8Disk(label: "lib2")
        let disk = disk!
        let root = try films(3), support = try folder("support")
        let store = LibraryStore(directory: support)
        store.save([store.makeFolder(for: root)])
        let first = try library(support)
        first.open()
        await settle(first, seconds: 10) { first.totalFiles == 3 && !first.isScanning }
        h8Note("H8A library with the drive: \(state(first))")
        let film = try XCTUnwrap(first.groups.first?.items.first?.id)
        await off { disk.pull() }
        first.rescan()
        await settle(first, seconds: 8) { !first.offlineFolderIDs.isEmpty && !first.isScanning }
        h8Note("H8A library, Scan Again without the drive: \(state(first))")
        await off { disk.plug() }
        await settle(first, seconds: 12) { first.offlineFolderIDs.isEmpty }
        h8Note("H8A library, drive back for 12 s: \(state(first))")
        let opened = await first.existing([film])
        await settle(first, seconds: 1)
        h8Note("H8A library, Play when back: opens \(opened.count) (file there \(FileManager.default.fileExists(atPath: film))); \(state(first))")
        XCTAssertEqual(opened.count, 1, "a film that is there is called missing")
        first.close()
        // The same from the start: the window is opened without the drive.
        await off { disk.pull() }
        let second = try library(support)
        second.open()
        await settle(second, seconds: 8) { !second.offlineFolderIDs.isEmpty && !second.isScanning }
        h8Note("H8A library opened without the drive: \(state(second))")
        await off { disk.plug() }
        await settle(second, seconds: 12) { second.totalFiles == 3 }
        h8Note("H8A library opened without the drive, back for 12 s: \(state(second)), watching \(second.isWatching)")
        XCTAssertEqual(second.totalFiles, 3, "the films do not appear when the drive is plugged in")
        second.close()
    }

    /// The drive is pulled in the middle of a scan.
    func testDrivePulledDuringAScan() async throws {
        disk = try H8Disk(label: "scan")
        let disk = disk!
        let root = try films(1500), support = try folder("support")
        let library = try library(support)
        library.open()
        library.addFolder(root)
        await settle(library, seconds: 20) { library.totalFiles == 1500 && !library.isScanning }
        h8Note("H8A scan: at first \(state(library))")
        library.rescan()
        library.pauseScan()
        await wait(1)
        h8Note("H8A scan: held at \(library.scanFound), paused \(library.isScanPaused)")
        await off { disk.pull() }
        library.resumeScan()
        await settle(library, seconds: 15) { !library.isScanning }
        await settle(library, seconds: 2)
        h8Note("H8A scan: pulled in the middle: \(state(library)), unreadable \(library.unreadableFolders)")
        let left = library.totalFiles
        await off { disk.plug() }
        await settle(library, seconds: 12) { library.totalFiles == 1500 }
        h8Note("H8A scan: drive back for 12 s: \(state(library))")
        XCTAssertEqual(left, 1500, "a drive pulled during a scan takes films off the list")
        library.close()
    }
}
