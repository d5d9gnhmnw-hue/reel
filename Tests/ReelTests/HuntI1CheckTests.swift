import XCTest
@testable import Reel

/// The findings of the check of lane I1: slow disks, watching, the Missing mark, Stop, and many changes during a scan.
@MainActor
final class HuntI1CheckTests: XCTestCase {
    /// Under the build folder, not the temporary folder: the system reports events there as /private/var, which the Library does not match.
    private func tempDir(_ label: String) -> URL {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = project.appendingPathComponent(".build/i1-check/\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func touch(_ url: URL) { FileManager.default.createFile(atPath: url.path, contents: Data([1])) }

    private func makeModel(support: URL? = nil) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: support ?? tempDir("support")), history: LibraryHistory(directory: tempDir("hist")), durations: LibraryDurations(directory: tempDir("dur")),
                     posters: LibraryPosters(directory: tempDir("posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults(),
                     facts: LibraryFactsStore(directory: tempDir("facts")), smartFolders: SmartFolderStore(directory: tempDir("smart")), exclusions: LibraryExclusions(directory: tempDir("excl")))
    }

    private func settle(_ model: LibraryModel, seconds: Double = 15, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { await model.deriveNow(); if done() { await model.deriveNow(); return }; try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func saved(_ roots: [URL], in support: URL) {
        let store = LibraryStore(directory: support)
        store.save(roots.map { store.makeFolder(for: $0) })
    }

    // MARK: Play on a slow disk

    func testAFileOnADiskThatNeedsFourSecondsToWakeIsStillPlayed() async {
        let root = tempDir("wake"); let file = root.appendingPathComponent("a.mkv"); touch(file)
        let model = makeModel()
        model.probe.fileExists = { _ in Thread.sleep(forTimeInterval: 4); return true }
        model.open()
        let present = await model.existing([file.path])
        XCTAssertEqual(present, [file.path])
        XCTAssertEqual(model.statusMessage, "")
        model.close()
    }

    func testTheFooterSaysThatItIsWaitingForTheDisk() async {
        let model = makeModel()
        model.probe.waitNotice = 0.2
        model.probe.fileExists = { _ in Thread.sleep(forTimeInterval: 2); return true }
        model.open()
        let asking = Task { await model.existing(["/nonexistent/reel-i1/a.mkv"]) }
        await settle(model, seconds: 1.5) { !model.statusMessage.isEmpty }
        XCTAssertEqual(model.statusMessage, "Waiting for the disk…")
        _ = await asking.value
        XCTAssertEqual(model.statusMessage, "")
        model.close()
    }

    // MARK: Watching

    func testAChangeJustBeforeASlowFolderAnswersIsNotLost() async {
        let a = tempDir("a"), b = tempDir("b")
        touch(a.appendingPathComponent("a0.mkv")); touch(b.appendingPathComponent("b0.mkv"))
        let support = tempDir("support")
        saved([a, b], in: support)
        let slow = b.path
        for round in 0..<2 {
            let model = makeModel(support: support)
            model.probe.isOnline = { if $0.path == slow { Thread.sleep(forTimeInterval: 2.1) }; return true }
            let start = Date()
            model.open()
            try? await Task.sleep(for: .seconds(max(0, 1.6 - Date().timeIntervalSince(start))))
            let names = ["first", "second", "third"].map { "r\(round)-\($0).mkv" }
            for name in names {
                touch(a.appendingPathComponent(name))
                try? await Task.sleep(for: .milliseconds(150))
            }
            func listed() -> Int { model.flatIDs.filter { names.contains(($0 as NSString).lastPathComponent) }.count }
            await settle(model, seconds: 8) { listed() == 3 && !model.isScanning }
            XCTAssertEqual(listed(), 3, "round \(round)")
            model.close()
            XCTAssertFalse(model.isWatching)
        }
    }

    // MARK: The Missing mark

    func testPlayWhileAFolderIsSlowDoesNotMarkItsFilesMissing() async {
        final class Slow: @unchecked Sendable { var on = false }
        let root = tempDir("slow"); let file = root.appendingPathComponent("a.mkv"); touch(file)
        let slow = Slow()
        let model = makeModel()
        model.probe.answerLimit = 0.3
        model.probe.isOnline = { _ in if slow.on { Thread.sleep(forTimeInterval: 1.5) }; return true }
        model.open(); model.addFolder(root)
        await settle(model) { model.totalFiles == 1 && !model.isScanning }
        slow.on = true
        model.rescan()
        await settle(model, seconds: 1.2) { !model.offlineFolderIDs.isEmpty }
        let present = await model.existing([file.path])
        XCTAssertEqual(present, [file.path], "the folder is only slow: the file itself is asked")
        await settle(model, seconds: 8) { model.offlineFolderIDs.isEmpty && !model.isScanning }
        XCTAssertEqual(model.item(withID: file.path)?.isMissing, false)
        XCTAssertTrue(model.missingPaths.isEmpty)
        model.close()
    }

    func testAMissingFileThatIsFoundAgainLosesItsMark() async {
        let root = tempDir("back"); let file = root.appendingPathComponent("a.mkv"); touch(file)
        let model = makeModel()
        model.open(); model.addFolder(root)
        await settle(model) { model.totalFiles == 1 && !model.isScanning }
        // Found by a later check.
        model.probe.fileExists = { _ in false }
        _ = await model.existing([file.path])
        XCTAssertEqual(model.missingPaths, [file.path])
        model.probe.fileExists = { _ in true }
        _ = await model.existing([file.path])
        XCTAssertTrue(model.missingPaths.isEmpty)
        // Found by a scan.
        model.probe.fileExists = { _ in false }
        _ = await model.existing([file.path])
        model.rescan()
        await settle(model) { !model.isScanning && model.missingPaths.isEmpty }
        XCTAssertTrue(model.missingPaths.isEmpty)
        model.close()
    }

    // MARK: Stop

    func testStopHoldsForAFolderThatAnswersLate() async {
        let root = tempDir("stop"); for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }
        let support = tempDir("support")
        saved([root], in: support)
        let model = makeModel(support: support)
        model.probe.answerLimit = 0.5
        model.probe.isOnline = { _ in Thread.sleep(forTimeInterval: 1.5); return true }
        model.open()
        try? await Task.sleep(for: .milliseconds(100))
        model.stopScan()
        try? await Task.sleep(for: .seconds(3))
        await model.deriveNow()
        XCTAssertEqual(model.totalFiles, 0, "stopped before anything was read")
        XCTAssertTrue(model.scanWasStopped)
        XCTAssertTrue(model.offlineFolderIDs.isEmpty, "it did answer")
        model.rescan()
        await settle(model) { model.totalFiles == 200 && !model.isScanning }
        XCTAssertEqual(model.totalFiles, 200)
        model.close()
    }

    // MARK: Many changes during a scan

    func testChangesStillWaitingAfterTheLastRoundAreNotDropped() async {
        /// Each look at the changes brings one more, as a folder being filled during the scan does.
        final class Filling: @unchecked Sendable { var made = 0 }
        // In the temporary folder, where the system's own events do not match (it reports /private/var): only what is handed over here counts.
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i1-fill-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(root)
        for i in 0..<200 { touch(root.appendingPathComponent("f\(i).mkv")) }
        let filling = Filling()
        let model = makeModel()
        model.probe.replayChanges = { paths, folder in
            if filling.made < 10 {
                let added = URL(fileURLWithPath: folder.path).appendingPathComponent("late\(filling.made).mkv")
                filling.made += 1
                FileManager.default.createFile(atPath: added.path, contents: Data([1]))
                DispatchQueue.main.sync { MainActor.assumeIsolated { model.noteChanges([added.path]) } }
                // The live look at this change is over before the scan's list takes the old one's place.
                Thread.sleep(forTimeInterval: 0.2)
            }
            return LibraryScanner.changes(for: paths, in: folder)
        }
        model.open()
        model.addFolder(root)
        model.pauseScan()
        await settle(model) { model.scanControl.found >= 63 }
        model.noteChanges([root.appendingPathComponent("f0.mkv").path])
        model.resumeScan()
        await settle(model) { !model.isScanning }
        try? await Task.sleep(for: .seconds(1))
        await model.deriveNow()
        let late = model.flatIDs.filter { ($0 as NSString).lastPathComponent.hasPrefix("late") }.count
        XCTAssertGreaterThan(filling.made, 7)
        XCTAssertEqual(late, filling.made)
        model.close()
    }
}
