import XCTest
@testable import Reel

private func tempDir(_ label: String = "i1") -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-\(label)-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    ScratchFiles.removeAtExit(url)
    return url.resolvingSymlinksInPath()
}

private func touch(_ url: URL, bytes: Int = 4) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
}

/// Audit findings 1, 2, 3, 14, 15 and 22: the Library model with temporary stores; a dead share is played by a slow stand-in.
@MainActor
final class HuntI1LibraryTests: XCTestCase {
    private func makeModel(support: URL = tempDir("support"), durations: LibraryDurations = LibraryDurations(directory: tempDir("dur"))) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: support), history: LibraryHistory(directory: tempDir("hist")), durations: durations,
                     posters: LibraryPosters(directory: tempDir("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: tempDir("facts")), smartFolders: SmartFolderStore(directory: tempDir("smart")), exclusions: LibraryExclusions(directory: tempDir("excl")))
    }

    /// A paused scan says 63 files, not 64: it counts at every 64th entry, before it looks at that entry.
    private func settle(_ model: LibraryModel, seconds: Double = 15, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            await model.deriveNow()
            // The scan may have ended while the list was being made: once more, so that what the test reads next is the list after it.
            if done() { await model.deriveNow(); return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func savedFolders(_ roots: [URL], in support: URL) -> [LibraryFolder] {
        let store = LibraryStore(directory: support)
        let folders = roots.map { store.makeFolder(for: $0) }
        store.save(folders)
        return folders
    }

    // MARK: 1, the main thread

    func testOpeningDoesNotWaitForASlowFolder() async {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        let support = tempDir("support")
        _ = savedFolders([root], in: support)
        let model = makeModel(support: support)
        model.probe.access = { _, _ in Thread.sleep(forTimeInterval: 2); return true }
        model.probe.isOnline = { _ in Thread.sleep(forTimeInterval: 2); return true }
        let started = Date()
        model.open()
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "open() waited for the folder")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.8, "the main thread was held while the folder was asked")
        await settle(model) { model.totalFiles == 1 && !model.isScanning }
        XCTAssertEqual(model.totalFiles, 1, "the slow folder is still read once it answers")
        XCTAssertTrue(model.offlineFolderIDs.isEmpty)
        XCTAssertTrue(model.isWatching)
        model.close()
    }

    func testAFolderThatDoesNotAnswerIsShownAsNotReachableUntilItDoes() async {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        let support = tempDir("support")
        let folders = savedFolders([root], in: support)
        let model = makeModel(support: support)
        model.probe.answerLimit = 0.3
        model.probe.isOnline = { _ in Thread.sleep(forTimeInterval: 2); return true }
        model.open()
        await settle(model, seconds: 1.5) { !model.offlineFolderIDs.isEmpty }
        XCTAssertEqual(model.offlineFolderIDs, [folders[0].id])
        await settle(model) { model.totalFiles == 1 && !model.isScanning }
        XCTAssertTrue(model.offlineFolderIDs.isEmpty, "the answer came, so it is reachable")
        model.close()
    }

    func testPlayingAFileOnASlowShareDoesNotHoldTheMainThread() async {
        let model = makeModel()
        model.probe.fileExists = { _ in Thread.sleep(forTimeInterval: 2); return false }
        model.open()
        let started = Date()
        model.play(["/nonexistent/reel-i1/a.mkv"])
        model.addToPlaylist(["/nonexistent/reel-i1/b.mkv"])
        model.showInFinder(["/nonexistent/reel-i1/c.mkv"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        await settle(model) { !model.statusMessage.isEmpty }
        XCTAssertFalse(model.statusMessage.isEmpty, "the owner is told when the answer comes")
        model.close()
    }

    func testLookingAtASilentShareGivesUpAndDoesNotMarkTheFileMissingForGood() async {
        let model = makeModel()
        model.probe.answerLimit = 0.3
        model.probe.fileLimit = 0.3
        model.probe.fileExists = { _ in Thread.sleep(forTimeInterval: 5); return true }
        model.open()
        let started = Date()
        model.play(["/nonexistent/reel-i1/a.mkv"])
        await settle(model, seconds: 4) { !model.statusMessage.isEmpty }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(model.statusMessage.isEmpty)
        XCTAssertTrue(model.missingPaths.isEmpty, "no answer is not the same as deleted")
        model.close()
    }

    // MARK: 2, saved lengths

    func testOpeningKeepsTheSavedLengthsOfEveryFolder() async {
        let one = tempDir(), two = tempDir()
        touch(one.appendingPathComponent("a.mkv"))
        touch(two.appendingPathComponent("b.mkv"))
        let support = tempDir("support"), cache = tempDir("dur")
        let folders = savedFolders([one, two], in: support)
        let files = folders.flatMap { LibraryScanner.scan($0) }
        XCTAssertEqual(files.count, 2)
        let before = LibraryDurations(directory: cache)
        for f in files { before.store(60, for: f) }
        before.save()
        let durations = LibraryDurations(directory: cache)
        let model = makeModel(support: support, durations: durations)
        model.open()
        await settle(model) { model.totalFiles == 2 && !model.isScanning }
        for f in files { XCTAssertEqual(durations.duration(for: f), 60, f.name) }
        model.close()
        for f in files { XCTAssertEqual(LibraryDurations(directory: cache).duration(for: f), 60, "saved: \(f.name)") }
    }

    func testAStoppedScanKeepsTheLengthsItDidNotReach() async {
        let root = tempDir()
        for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }
        let support = tempDir("support"), durations = LibraryDurations(directory: tempDir("dur"))
        let folder = savedFolders([root], in: support)[0]
        for f in LibraryScanner.scan(folder) { durations.store(60, for: f) }
        XCTAssertEqual(durations.count, 200)
        let model = makeModel(support: support, durations: durations)
        model.open()
        model.pauseScan()
        await settle(model) { model.scanControl.found >= 63 }
        model.stopScan()
        await settle(model) { !model.isScanning }
        XCTAssertTrue(model.scanWasStopped)
        XCTAssertLessThan(model.totalFiles, 200)
        XCTAssertEqual(durations.count, 200)
        model.close()
    }

    func testACompleteScanStillForgetsDeletedFilesAndRemovedFolders() async {
        let root = tempDir(), other = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        touch(root.appendingPathComponent("gone.mkv"))
        touch(other.appendingPathComponent("c.mkv"))
        let support = tempDir("support"), durations = LibraryDurations(directory: tempDir("dur"))
        let folders = savedFolders([root, other], in: support)
        for f in folders.flatMap({ LibraryScanner.scan($0) }) { durations.store(60, for: f) }
        try? FileManager.default.removeItem(at: root.appendingPathComponent("gone.mkv"))
        let model = makeModel(support: support, durations: durations)
        model.open()
        await settle(model) { model.totalFiles == 2 && !model.isScanning }
        XCTAssertEqual(durations.count, 2, "the deleted file's length goes")
        model.removeFolder(folders[1].id)
        XCTAssertEqual(durations.count, 1, "a removed folder's lengths go")
        model.close()
    }

    // MARK: 3, changes during a scan

    func testAFileDeletedOrAddedWhileScanningIsShownAsItIs() async throws {
        let root = tempDir()
        for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let first = try XCTUnwrap(walker.nextObject() as? URL).resolvingSymlinksInPath()
        let model = makeModel()
        model.open()
        model.addFolder(root)
        model.pauseScan()
        await settle(model) { model.scanControl.found >= 63 }
        try FileManager.default.removeItem(at: first)
        model.noteChanges([first.path])
        let added = root.appendingPathComponent("zz-added.mkv")
        touch(added)
        // As a file that the scan has already passed: it is not found by the walk, only by the change.
        model.noteChanges([added.path])
        try? await Task.sleep(for: .milliseconds(300))
        model.resumeScan()
        await settle(model) { !model.isScanning }
        try? await Task.sleep(for: .milliseconds(300))
        await model.deriveNow()
        XCTAssertFalse(model.flatIDs.contains(first.path), "a deleted file came back")
        XCTAssertTrue(model.flatIDs.contains(added.path), "a copied file is missing")
        XCTAssertEqual(model.totalFiles, 200)
        model.close()
    }

    func testScanAgainWhileASlowFolderIsStillAnsweringEndsWithItsFiles() async {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        let support = tempDir("support")
        _ = savedFolders([root], in: support)
        let model = makeModel(support: support)
        model.probe.answerLimit = 0.4
        model.probe.isOnline = { _ in Thread.sleep(forTimeInterval: 1); return true }
        model.open()
        try? await Task.sleep(for: .milliseconds(100))
        model.rescan()
        await settle(model, seconds: 8) { model.totalFiles == 1 && !model.isScanning && model.offlineFolderIDs.isEmpty }
        XCTAssertEqual(model.totalFiles, 1)
        XCTAssertTrue(model.offlineFolderIDs.isEmpty)
        model.close()
    }

    // MARK: 14 and 15, stop and remove

    func testRemovingAFolderDuringItsScanEndsTheLooking() async {
        let root = tempDir()
        for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }
        let model = makeModel()
        model.open()
        model.addFolder(root)
        model.pauseScan()
        XCTAssertTrue(model.isScanning)
        model.removeFolder(model.folders[0].id)
        XCTAssertFalse(model.isScanning)
        XCTAssertFalse(model.isScanPaused)
        model.close()
    }

    func testAFolderAddedAfterStopIsReadWhole() async {
        let one = tempDir(), two = tempDir()
        for i in 0..<200 { touch(one.appendingPathComponent("a\(i).mkv")); touch(two.appendingPathComponent("b\(i).mkv")) }
        let model = makeModel()
        model.open()
        model.addFolder(one)
        model.pauseScan()
        await settle(model) { model.scanControl.found >= 63 }
        model.stopScan()
        await settle(model) { !model.isScanning }
        XCTAssertTrue(model.scanWasStopped)
        let stopped = model.totalFiles
        XCTAssertLessThan(stopped, 200)
        XCTAssertGreaterThan(stopped, 0, "what was found before Stop is listed")
        model.addFolder(two)
        await settle(model) { !model.isScanning }
        await model.deriveNow()
        XCTAssertEqual(model.totalFiles, stopped + 200)
        XCTAssertFalse(model.scanWasStopped, "nobody stopped this one")
        model.close()
    }

    func testAFolderAddedWhileAStoppedScanIsStillEndingIsReadWhole() async {
        let one = tempDir(), two = tempDir()
        for i in 0..<200 { touch(one.appendingPathComponent("a\(i).mkv")); touch(two.appendingPathComponent("b\(i).mkv")) }
        let model = makeModel()
        model.open()
        model.addFolder(one)
        model.pauseScan()
        model.stopScan()
        model.addFolder(two)
        await settle(model) { !model.isScanning }
        await model.deriveNow()
        XCTAssertEqual(model.groups.first { $0.path == two.path }?.items.count, 200)
        model.close()
    }

    // MARK: 22, a name that changed only in case

    private func ignoresCase(_ root: URL) -> Bool {
        touch(root.appendingPathComponent("probe-case"))
        defer { try? FileManager.default.removeItem(at: root.appendingPathComponent("probe-case")) }
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("PROBE-CASE").path)
    }

    func testAFileRenamedOnlyInCaseIsListedOnce() throws {
        let root = tempDir()
        try reelSkipUnless(ignoresCase(root), "this disk tells upper and lower case apart")
        let old = root.appendingPathComponent("movie.mp4"), new = root.appendingPathComponent("Movie.mp4")
        touch(old)
        let folder = LibraryStore(directory: tempDir()).makeFolder(for: root)
        let listed = LibraryScanner.scan(folder)
        XCTAssertEqual(listed.map(\.name), ["movie.mp4"])
        XCTAssertEqual(rename(old.path, new.path), 0)
        let after = LibraryScanner.apply(LibraryScanner.changes(for: [old.path, new.path], in: folder), to: listed)
        XCTAssertEqual(after.map(\.name), ["Movie.mp4"])
    }

    func testAFolderRenamedOnlyInCaseIsListedOnce() throws {
        let root = tempDir()
        try reelSkipUnless(ignoresCase(root), "this disk tells upper and lower case apart")
        let old = root.appendingPathComponent("season"), new = root.appendingPathComponent("Season")
        touch(old.appendingPathComponent("e1.mkv"))
        let folder = LibraryStore(directory: tempDir()).makeFolder(for: root)
        let listed = LibraryScanner.scan(folder)
        XCTAssertEqual(rename(old.path, new.path), 0)
        let after = LibraryScanner.apply(LibraryScanner.changes(for: [old.path, new.path], in: folder), to: listed)
        XCTAssertEqual(after.map(\.relativeDirectory), ["Season"])
        XCTAssertEqual(after.count, 1)
    }

    func testAccentsWrittenTwoWaysAreNotARename() throws {
        let root = tempDir()
        let composed = "Caf\u{E9}.mp4", decomposed = "Cafe\u{301}.mp4"
        touch(root.appendingPathComponent(composed))
        let folder = LibraryStore(directory: tempDir()).makeFolder(for: root)
        for name in [composed, decomposed] {
            let changes = LibraryScanner.changes(for: [folder.path + "/" + name], in: folder)
            XCTAssertEqual(changes.upserts.count, 1, name)
            XCTAssertTrue(changes.removedPrefixes.isEmpty, name)
        }
    }
}
