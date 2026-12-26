import AppKit
import XCTest
@testable import Reel

/// Lane D16, from the check: each part of the Library's cures by itself. No disk image, so no notice of the system can do the work of the part that is tested.
@MainActor
final class HuntD16CheckTests: XCTestCase {
    private final class Step: @unchecked Sendable {
        private let lock = NSLock()
        private var kept = 0
        var value: Int { get { lock.withLock { kept } } set { lock.withLock { kept = newValue } } }
    }

    private var scratch: [URL] = []
    private func folder(_ label: String, films: Int = 0) throws -> URL {
        let url = try X5.scratch("d16c-\(label)").resolvingSymlinksInPath()
        scratch.append(url)
        for n in 0..<films { FileManager.default.createFile(atPath: url.appendingPathComponent("f\(n).mkv").path, contents: Data([1])) }
        return url
    }

    override func tearDown() async throws {
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
    }

    private func library(_ roots: [URL], durations: LibraryDurations? = nil) throws -> LibraryModel {
        let store = LibraryStore(directory: try folder("support"))
        store.save(roots.map { store.makeFolder(for: $0) })
        return LibraryModel(store: store, history: LibraryHistory(directory: try folder("hist")), durations: try durations ?? LibraryDurations(directory: folder("dur")),
                            posters: LibraryPosters(directory: try folder("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                            facts: LibraryFactsStore(directory: try folder("facts")), smartFolders: SmartFolderStore(directory: try folder("smart")), exclusions: LibraryExclusions(directory: try folder("excl")))
    }

    private func settle(_ library: LibraryModel, seconds: Double = 10, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { await library.deriveNow(); if done() { await library.deriveNow(); return }; try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Play alone finds out that the disk is back, and has the folder read again.
    func testPlayAloneFindsTheFolderThatIsBack() async throws {
        let root = try folder("back", films: 3), library = try library([root]), there = Step()
        library.probe.isOnline = { there.value == 1 && LibraryScanner.isOnline($0) }
        library.open()
        await settle(library) { !library.offlineFolderIDs.isEmpty && !library.isScanning }
        there.value = 1
        let film = root.appendingPathComponent("f0.mkv").path
        let opened = await library.existing([film])
        XCTAssertEqual(opened, [film], "a film that is there is called missing")
        await settle(library) { library.totalFiles == 3 && !library.isScanning }
        XCTAssertEqual(library.totalFiles, 3, "the folder is not read again")
        XCTAssertTrue(library.offlineFolderIDs.isEmpty)
        library.close()
    }

    /// The folder is there when it is asked and gone when the walk is over: the walk finds nothing and meets no error.
    func testAFolderThatGoesDuringTheWalkKeepsItsFilmsAndTheirLengths() async throws {
        let root = try folder("walk", films: 3), durations = LibraryDurations(directory: try folder("dur")), library = try library([root], durations: durations), step = Step()
        let path = root.path, away = path + "-away"
        scratch.append(URL(fileURLWithPath: away))
        library.probe.isOnline = { folder in
            switch step.value {
            case 1: step.value = 2; rename(path, away); mkdir(path, 0o755); return true
            case 2: rmdir(path); return false
            default: return LibraryScanner.isOnline(folder)
            }
        }
        library.open()
        await settle(library) { library.totalFiles == 3 && !library.isScanning }
        for item in library.groups.flatMap(\.items) { durations.store(60, for: item.file) }
        step.value = 1
        library.rescan()
        await settle(library) { !library.isScanning }
        XCTAssertEqual(library.totalFiles, 3, "a disk that went during the scan takes films off the list")
        XCTAssertEqual(library.offlineFolderIDs.count, 1)
        XCTAssertEqual(durations.count, 3, "their lengths are forgotten")
        library.close()
    }

    /// Pause, then the disk of the only folder being read is pulled: the pause is over with that scan, and does not hold the next one.
    func testAPauseDoesNotOutliveTheScanItHeld() async throws {
        let root = try folder("held", films: 200), other = try folder("next", films: 200), library = try library([root]), gone = Step()
        library.probe.isOnline = { ($0.path != root.path || gone.value == 0) && LibraryScanner.isOnline($0) }
        library.open()
        library.pauseScan()
        await settle(library) { library.scanControl.found >= 63 }
        gone.value = 1
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: NSWorkspace.shared, userInfo: [NSWorkspace.volumeURLUserInfoKey: root])
        await settle(library) { !library.isScanning }
        XCTAssertFalse(library.isScanPaused)
        library.addFolder(other)
        await settle(library, seconds: 5) { !library.isScanning }
        XCTAssertFalse(library.isScanning, "it says Looking and is held by a pause that nothing shows")
        library.close()
    }
}
