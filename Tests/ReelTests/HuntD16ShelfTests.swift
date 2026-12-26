import XCTest
@testable import Reel

/// Lane D16: the branches of the further looks and of Play on a folder that is not reachable.
@MainActor
final class HuntD16ShelfTests: Hunt8ACase {
    private var scratch: [URL] = []
    private func folder(_ label: String) throws -> URL {
        let url = try X5.scratch("d16-\(label)").resolvingSymlinksInPath()
        scratch.append(url)
        return url
    }

    override func tearDown() async throws {
        for folder in scratch { try? FileManager.default.removeItem(at: folder) }
        scratch = []
        try await super.tearDown()
    }

    private func shelf(_ drive: H8WakingDrive) throws -> (ContinueWatchingStore, URL) {
        let preferences = Preferences(defaults: MemoryDefaults())
        let fine = URL(fileURLWithPath: "/videos/D16 Fine.mkv"), slow = URL(fileURLWithPath: "/Volumes/D16 Slow/film.mkv")
        preferences.savePosition(600, for: fine, duration: 5400)
        preferences.savePosition(600, for: slow, duration: 5400)
        let store = ContinueWatchingStore(preferences: preferences, thumbnails: ContinueWatchingThumbnails(directory: try folder("thumbs")),
                                          fileExists: { $0.path == fine.path ? true : drive.look() })
        return (store, fine)
    }

    func testACardRemovedWhileADriveIsAwaitedStaysRemoved() async throws {
        let drive = H8WakingDrive(3, everyTime: true)
        let (store, fine) = try shelf(drive)
        await store.refreshAndWait()
        let card = try XCTUnwrap(store.items.first { $0.url == fine })
        store.remove(card)
        await wait(8) { drive.asked >= 2 }
        await wait(2.5)
        XCTAssertGreaterThanOrEqual(drive.asked, 2, "no further look was made")
        XCTAssertTrue(store.items.isEmpty)
        store.stop()
    }

    func testNoFurtherLookAfterStop() async throws {
        let drive = H8WakingDrive(3, everyTime: true)
        let (store, _) = try shelf(drive)
        await store.refreshAndWait()
        store.stop()
        await wait(6)
        XCTAssertEqual(drive.asked, 1)
    }

    func testAFileOfADeadFolderDoesNotCutOffTheOthersOfPlay() async throws {
        let good = try folder("good"), dead = try folder("dead")
        for root in [good, dead] { FileManager.default.createFile(atPath: root.appendingPathComponent("a.mkv").path, contents: Data([1])) }
        let support = try folder("support"), store = LibraryStore(directory: support)
        store.save([store.makeFolder(for: good), store.makeFolder(for: dead)])
        let library = LibraryModel(store: store, history: LibraryHistory(directory: try folder("hist")), durations: LibraryDurations(directory: try folder("dur")),
                                   posters: LibraryPosters(directory: try folder("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                                   facts: LibraryFactsStore(directory: try folder("facts")), smartFolders: SmartFolderStore(directory: try folder("smart")), exclusions: LibraryExclusions(directory: try folder("excl")))
        let deadPath = dead.path
        library.probe.isOnline = { $0.path != deadPath }
        library.probe.fileExists = { path in
            if path.hasPrefix(deadPath + "/") { Thread.sleep(forTimeInterval: 5) }
            return true
        }
        library.probe.fileLimit = 0.5
        library.open()
        await wait(5) { !library.offlineFolderIDs.isEmpty && !library.isScanning }
        XCTAssertEqual(library.offlineFolderIDs.count, 1)
        let first = dead.appendingPathComponent("a.mkv").path, second = good.appendingPathComponent("a.mkv").path
        let present = await library.existing([first, second])
        XCTAssertEqual(present, [second])
        library.close()
    }
}
