import XCTest
@testable import Reel

/// Hunt X3, area 3: Library scan edge cases and state files that are damaged.
final class BugHuntX3LibraryTests: XCTestCase {
    private func tempDir() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-x3lib-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func touch(_ url: URL, bytes: Int = 4) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
    }

    private func folder(_ url: URL) -> LibraryFolder { LibraryFolder(id: UUID(), path: url.path, bookmark: nil, added: Date()) }

    private func makeDVD(at root: URL) {
        touch(root.appendingPathComponent("VIDEO_TS/VIDEO_TS.IFO"))
        touch(root.appendingPathComponent("VIDEO_TS/VTS_01_1.VOB"), bytes: 100)
        touch(root.appendingPathComponent("VIDEO_TS/VTS_01_2.VOB"), bytes: 100)
    }

    func testDamagedFolderListIsKeptAsABackupNotOverwritten() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("folders.json")
        try Data("{ this is not json".utf8).write(to: file)
        let store = LibraryStore(directory: dir)
        XCTAssertEqual(store.load(), [])
        let saved = [folder(tempDir())]
        store.save(saved)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backups = names.filter { $0.hasPrefix("folders.json.damaged") }
        XCTAssertEqual(backups.count, 1, "the unreadable list was overwritten without a copy: \(names)")
        if let backup = backups.first { XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(backup), encoding: .utf8), "{ this is not json") }
        XCTAssertEqual(LibraryStore(directory: dir).load().map(\.path), saved.map(\.path))
    }

    func testDamagedHistoryIsKeptAsABackup() throws {
        let dir = tempDir()
        try Data("\u{0}\u{0}garbage".utf8).write(to: dir.appendingPathComponent("history.json"))
        let history = LibraryHistory(directory: dir)
        XCTAssertNil(history.lastPlayed("/a.mp4"))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names.filter { $0.hasPrefix("history.json.damaged") }.count, 1, "\(names)")
    }

    func testAddedFolderThatIsItselfADiscShowsAsOneItem() {
        let root = tempDir().appendingPathComponent("My Disc", isDirectory: true)
        makeDVD(at: root)
        let found = LibraryScanner.scan(folder(root))
        XCTAssertEqual(found.map(\.name), ["My Disc"], "a folder that is itself a disc listed \(found.map(\.name))")
    }

    func testLooseDVDWithoutWrapperIsOneItem() {
        let library = tempDir()
        let disc = library.appendingPathComponent("Copied Disc", isDirectory: true)
        touch(disc.appendingPathComponent("VIDEO_TS.IFO"))
        touch(disc.appendingPathComponent("VTS_01_1.VOB"), bytes: 100)
        touch(disc.appendingPathComponent("VTS_01_2.VOB"), bytes: 100)
        touch(library.appendingPathComponent("Movie.mp4"), bytes: 100)
        let found = LibraryScanner.scan(folder(library)).map(\.name).sorted()
        XCTAssertEqual(found, ["Copied Disc", "Movie.mp4"], "\(found)")
    }

    func testSymlinkLoopAndUnreadableFolderAndHiddenAreHarmless() throws {
        let library = tempDir()
        touch(library.appendingPathComponent("a/one.mp4"))
        try FileManager.default.createSymbolicLink(at: library.appendingPathComponent("a/loop"), withDestinationURL: library)
        try FileManager.default.createSymbolicLink(at: library.appendingPathComponent("self"), withDestinationURL: library.appendingPathComponent("self"))
        touch(library.appendingPathComponent("locked/two.mp4"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: library.appendingPathComponent("locked").path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: library.appendingPathComponent("locked").path) }
        touch(library.appendingPathComponent(".hidden/three.mp4"))
        let started = Date()
        let found = LibraryScanner.scan(folder(library)).map(\.name)
        XCTAssertEqual(found, ["one.mp4"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    /// The scan the Library runs on a background task must stop when that task is cancelled (closing the window, removing the folder).
    func testScanStopsWhenItsTaskIsCancelled() async throws {
        let library = tempDir()
        let names = (0..<4000).map { "d\($0 % 40)/f\($0).mp4" }
        for name in names { touch(library.appendingPathComponent(name), bytes: 1) }
        let target = folder(library)
        let full = Date()
        let all = await LibraryScanner.scanCancellable(target)
        let fullTime = Date().timeIntervalSince(full)
        XCTAssertEqual(all.count, 4000)
        let task = Task { await LibraryScanner.scanCancellable(target) }
        task.cancel()
        let cut = Date()
        let partial = await task.value
        XCTAssertLessThan(partial.count, 4000, "a scan of a cancelled task ran to the end (full scan \(fullTime) s, cancelled one \(Date().timeIntervalSince(cut)) s)")
    }

    func testDetachedTaskDoesNotSeeItsParentsCancellation() async {
        // The shape the Library used: a detached task asks Task.isCancelled, which is its own flag, never the parent's.
        let parent = Task { () -> Bool in
            try? await Task.sleep(for: .milliseconds(50))
            return await Task.detached { Task.isCancelled }.value
        }
        parent.cancel()
        let seen = await parent.value
        XCTAssertFalse(seen, "proof: the detached task did not see the cancel")
    }
}
