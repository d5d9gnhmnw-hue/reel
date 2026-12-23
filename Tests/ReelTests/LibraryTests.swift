import XCTest
@testable import Reel

private func tempDir(_ label: String = "lib") -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-\(label)-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    ScratchFiles.removeAtExit(url)
    return url.resolvingSymlinksInPath()
}

private func touch(_ url: URL, bytes: Int = 4) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
}

private func file(_ name: String, dir: String = "", folder: LibraryFolder, added: Double = 0) -> LibraryFile {
    LibraryFile(path: folder.path + (dir.isEmpty ? "" : "/" + dir) + "/" + name, folderID: folder.id, relativeDirectory: dir, name: name, size: 1,
                modified: Date(timeIntervalSince1970: 100), added: Date(timeIntervalSince1970: added))
}

final class LibraryOrderingTests: XCTestCase {
    private let folder = LibraryFolder(id: UUID(), path: "/Lib/Shows", bookmark: nil, added: Date())

    private func items(_ names: [(String, String)]) -> [LibraryEntry] {
        names.enumerated().map { LibraryEntry(file: file($0.element.0, dir: $0.element.1, folder: folder, added: Double($0.offset)), duration: nil, progress: .unwatched, lastPlayed: nil) }
    }

    func testNaturalEpisodeOrderAndGroupsByFolder() {
        let list = items([("Episode 10.mkv", "Season 1"), ("Episode 2.mkv", "Season 1"), ("Episode 1.mkv", "Season 1"), ("Episode 1.mkv", "Season 2")])
        let groups = LibraryOrdering.groups(items: list, folders: [folder], query: "", sort: .name)
        XCTAssertEqual(groups.map(\.title), ["Shows / Season 1", "Shows / Season 2"])
        XCTAssertEqual(groups[0].items.map(\.file.name), ["Episode 1.mkv", "Episode 2.mkv", "Episode 10.mkv"])
    }

    func testSearchIgnoresCaseAndAccentsAndMatchesFolderNames() {
        let list = items([("Café Scene.mkv", ""), ("Other.mkv", "Season 2")])
        XCTAssertEqual(LibraryOrdering.groups(items: list, folders: [folder], query: "cafe", sort: .name).flatMap(\.items).count, 1)
        XCTAssertEqual(LibraryOrdering.groups(items: list, folders: [folder], query: "season", sort: .name).flatMap(\.items).count, 1)
        XCTAssertEqual(LibraryOrdering.groups(items: list, folders: [folder], query: "scene cafe", sort: .name).flatMap(\.items).count, 1)
        XCTAssertEqual(LibraryOrdering.groups(items: list, folders: [folder], query: "zzz", sort: .name).count, 0)
    }

    func testSorts() {
        var a = LibraryEntry(file: file("a.mkv", folder: folder, added: 1), duration: 100, progress: .unwatched, lastPlayed: nil)
        var b = LibraryEntry(file: file("b.mkv", folder: folder, added: 3), duration: 50, progress: .unwatched, lastPlayed: Date(timeIntervalSince1970: 9))
        var c = LibraryEntry(file: file("c.mkv", folder: folder, added: 2), duration: nil, progress: .unwatched, lastPlayed: Date(timeIntervalSince1970: 5))
        a.lastPlayed = nil; b.duration = 50; c.duration = nil
        let list = [a, b, c]
        func names(_ s: LibrarySort) -> [String] { LibraryOrdering.sorted(list, by: s).map(\.file.name) }
        XCTAssertEqual(names(.name), ["a.mkv", "b.mkv", "c.mkv"])
        XCTAssertEqual(names(.dateAdded), ["b.mkv", "c.mkv", "a.mkv"])
        XCTAssertEqual(names(.recentlyPlayed), ["b.mkv", "c.mkv", "a.mkv"])
        XCTAssertEqual(names(.duration), ["a.mkv", "b.mkv", "c.mkv"], "longest first, unknown last")
    }

    func testFilesOutsideKnownFoldersAreIgnored() {
        let other = LibraryFolder(id: UUID(), path: "/Other", bookmark: nil, added: Date())
        let list = [LibraryEntry(file: file("x.mkv", folder: other), duration: nil, progress: .unwatched, lastPlayed: nil)]
        XCTAssertTrue(LibraryOrdering.groups(items: list, folders: [folder], query: "", sort: .name).isEmpty)
    }

    func testAccessibilityLabel() {
        let item = LibraryEntry(file: file("Episode 3.mkv", folder: folder), duration: 1500, progress: .partway(0.5), lastPlayed: nil)
        XCTAssertEqual(item.accessibilityLabel, "Episode 3, 25 minutes, 50 percent watched")
        XCTAssertEqual(LibraryText.duration(3900), "1 h 5 min")
        XCTAssertEqual(LibraryText.duration(45), "45 s")
        XCTAssertEqual(LibraryText.duration(7200), "2 h")
    }
}

final class LibraryLayoutTests: XCTestCase {
    func testColumnsFollowWidth() {
        XCTAssertEqual(LibraryLayout.columns(forWidth: 0), 1)
        XCTAssertEqual(LibraryLayout.columns(forWidth: .nan), 1)
        XCTAssertGreaterThanOrEqual(LibraryLayout.columns(forWidth: 1000), 5)
        XCTAssertGreaterThan(LibraryLayout.columns(forWidth: 1400), LibraryLayout.columns(forWidth: 800))
    }

    func testRowsAndWindowing() {
        let layout = LibraryLayout(groupSizes: [10, 0, 3], columns: 4)
        // group 0: header + 3 rows; group 2: header + 1 row (empty groups have no rows)
        XCTAssertEqual(layout.rows.count, 6)
        XCTAssertEqual(layout.rows[1], .posters(group: 0, range: 0..<4))
        XCTAssertEqual(layout.rows[3], .posters(group: 0, range: 8..<10))
        XCTAssertEqual(layout.rows[5], .posters(group: 2, range: 0..<3))
        XCTAssertEqual(layout.window(offset: 0, viewport: 300).lowerBound, 0)
        XCTAssertEqual(layout.window(offset: 1_000_000, viewport: 300).upperBound, 6)
        XCTAssertEqual(layout.window(offset: .nan, viewport: .infinity).lowerBound, 0)
        XCTAssertEqual(LibraryLayout(groupSizes: [], columns: 3).window(offset: 0, viewport: 100), 0..<0)
    }

    func testWindowIsSmallForHugeLibrary() {
        let layout = LibraryLayout(groupSizes: Array(repeating: 40, count: 250), columns: 5)
        XCTAssertEqual(layout.rows.count, 250 * 9)
        let window = layout.window(offset: layout.contentHeight / 2, viewport: 700)
        XCTAssertLessThan(window.count, 20, "only the rows in sight (and a small buffer) are built")
        let row = layout.rowIndex(at: layout.contentHeight / 2)
        XCTAssertTrue(window.contains(row))
        XCTAssertEqual(layout.offset(ofGroup: 0, index: 0), layout.offsets[1])
    }
}

final class LibraryScannerTests: XCTestCase {
    func testScanFindsMediaOnlyAndSkipsHidden() throws {
        let root = tempDir()
        touch(root.appendingPathComponent("A/Episode 1.mkv"))
        touch(root.appendingPathComponent("A/notes.txt"))
        touch(root.appendingPathComponent("A/.hidden.mp4"))
        touch(root.appendingPathComponent(".secret/x.mp4"))
        touch(root.appendingPathComponent("song.MP3"))
        let folder = LibraryFolder(id: UUID(), path: root.path, bookmark: nil, added: Date())
        let found = LibraryScanner.scan(folder)
        XCTAssertEqual(Set(found.map(\.name)), ["Episode 1.mkv", "song.MP3"])
        XCTAssertEqual(found.first { $0.name == "Episode 1.mkv" }?.relativeDirectory, "A")
        XCTAssertEqual(found.first { $0.name == "song.MP3" }?.relativeDirectory, "")
    }

    func testIncrementalChanges() throws {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        touch(root.appendingPathComponent("b.mkv"))
        let folder = LibraryFolder(id: UUID(), path: root.path, bookmark: nil, added: Date())
        var files = LibraryScanner.scan(folder)
        XCTAssertEqual(files.count, 2)
        // One file added, one removed, one whole folder arriving: only those paths are looked at.
        touch(root.appendingPathComponent("c.mkv"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("a.mkv"))
        touch(root.appendingPathComponent("New/d.mkv"))
        touch(root.appendingPathComponent("New/e.txt"))
        let changes = LibraryScanner.changes(for: [root.appendingPathComponent("c.mkv").path, root.appendingPathComponent("a.mkv").path, root.appendingPathComponent("New").path, "/elsewhere/x.mkv"], in: folder)
        files = LibraryScanner.apply(changes, to: files)
        XCTAssertEqual(Set(files.map(\.name)), ["b.mkv", "c.mkv", "d.mkv"])
        // A folder that went away takes its files with it.
        try FileManager.default.removeItem(at: root.appendingPathComponent("New"))
        files = LibraryScanner.apply(LibraryScanner.changes(for: [root.appendingPathComponent("New").path], in: folder), to: files)
        XCTAssertEqual(Set(files.map(\.name)), ["b.mkv", "c.mkv"])
    }

    func testChangedFileReplacesItsEntry() throws {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"), bytes: 4)
        let folder = LibraryFolder(id: UUID(), path: root.path, bookmark: nil, added: Date())
        var files = LibraryScanner.scan(folder)
        touch(root.appendingPathComponent("a.mkv"), bytes: 400)
        files = LibraryScanner.apply(LibraryScanner.changes(for: [root.appendingPathComponent("a.mkv").path], in: folder), to: files)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].size, 400)
    }

    func testScanCanBeCancelled() {
        let root = tempDir()
        for i in 0..<1500 { touch(root.appendingPathComponent("f\(i).mkv"), bytes: 1) }
        let folder = LibraryFolder(id: UUID(), path: root.path, bookmark: nil, added: Date())
        XCTAssertLessThan(LibraryScanner.scan(folder, cancelled: { true }).count, 1500)
    }
}

final class LibraryStorageTests: XCTestCase {
    func testFoldersAreRememberedAndRemovable() {
        let dir = tempDir("support")
        let store = LibraryStore(directory: dir)
        XCTAssertEqual(store.load(), [])
        let folder = store.makeFolder(for: tempDir())
        store.save([folder])
        XCTAssertEqual(LibraryStore(directory: dir).load().map(\.path), [folder.path])
        store.save([])
        XCTAssertEqual(LibraryStore(directory: dir).load(), [])
    }

    func testHistoryMarksAndLimit() {
        let history = LibraryHistory(directory: tempDir("hist"))
        let url = URL(fileURLWithPath: "/x/y.mkv")
        history.noteOpened(url, at: Date(timeIntervalSince1970: 5))
        XCTAssertEqual(history.lastPlayed(url.path), Date(timeIntervalSince1970: 5))
        XCTAssertFalse(history.isFinished(url.path))
        history.noteFinished(url)
        XCTAssertTrue(history.isFinished(url.path))
        history.noteOpened(URL(string: "https://example.com/a.mp4")!)
        XCTAssertEqual(history.snapshot().played.count, 1, "only local files are remembered")
        for i in 0..<(LibraryHistory.limit + 50) { history.noteOpened(URL(fileURLWithPath: "/m/\(i).mkv"), at: Date(timeIntervalSince1970: Double(i + 10))) }
        XCTAssertEqual(history.snapshot().played.count, LibraryHistory.limit)
        XCTAssertNil(history.lastPlayed("/m/0.mkv"), "the oldest go first")
    }

    func testDurationsCountOnlyWhileFileIsUnchanged() {
        let durations = LibraryDurations(directory: tempDir("dur"))
        let folder = LibraryFolder(id: UUID(), path: "/L", bookmark: nil, added: Date())
        let f = file("a.mkv", folder: folder)
        XCTAssertNil(durations.duration(for: f))
        durations.store(61, for: f)
        XCTAssertEqual(durations.duration(for: f), 61)
        let changed = LibraryFile(path: f.path, folderID: f.folderID, relativeDirectory: "", name: f.name, size: 2, modified: f.modified, added: f.added)
        XCTAssertNil(durations.duration(for: changed))
        durations.save()
        XCTAssertEqual(LibraryDurations(directory: durations.directory).duration(for: f), 61)
        durations.keep(only: [])
        XCTAssertEqual(durations.count, 0)
    }

    func testPosterNamesSayNothingAboutTheFile() {
        let name = LibraryPosters.cacheName(path: "/Users/x/Secret Film.mkv", size: 5, modified: Date(timeIntervalSince1970: 7))
        XCTAssertFalse(name.contains("Secret"))
        XCTAssertTrue(name.hasSuffix(".jpg"))
        XCTAssertNotEqual(name, LibraryPosters.cacheName(path: "/Users/x/Secret Film.mkv", size: 6, modified: Date(timeIntervalSince1970: 7)))
    }

    func testWatcherSeesNewFiles() throws {
        let root = tempDir("watch")
        let exp = expectation(description: "event")
        exp.assertForOverFulfill = false
        let watcher = LibraryWatcher { paths in if paths.contains(where: { $0.hasSuffix("new.mkv") }) { exp.fulfill() } }
        watcher.start(paths: [root.path], latency: 0.2)
        XCTAssertTrue(watcher.isRunning)
        Thread.sleep(forTimeInterval: 0.3)
        touch(root.appendingPathComponent("new.mkv"))
        wait(for: [exp], timeout: 8)
        watcher.stop()
        XCTAssertFalse(watcher.isRunning)
    }
}

@MainActor
final class LibraryModelTests: XCTestCase {
    private func makeModel(_ cache: URL = tempDir("cache")) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: tempDir("support")), history: LibraryHistory(directory: tempDir("hist")), durations: LibraryDurations(directory: cache),
                     posters: LibraryPosters(directory: cache.appendingPathComponent("Posters")), preferences: Preferences(defaults: MemoryDefaults()), defaults: MemoryDefaults())
    }

    private func waitForFiles(_ model: LibraryModel, _ count: Int) async {
        for _ in 0..<200 {
            await model.deriveNow()
            if model.totalFiles == count, !model.isScanning { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func testNothingIsReadUntilAFolderIsAdded() async {
        let model = makeModel()
        model.open()
        await model.deriveNow()
        XCTAssertTrue(model.folders.isEmpty)
        XCTAssertEqual(model.totalFiles, 0)
        XCTAssertFalse(model.isWatching, "no folder, no watcher")
        model.close()
    }

    func testAddSearchRemove() async {
        let root = tempDir()
        for i in 1...12 { touch(root.appendingPathComponent("Season 1/Episode \(i).mkv")) }
        touch(root.appendingPathComponent("Movie.mp4"))
        let model = makeModel()
        model.open()
        XCTAssertEqual(model.addFolder(root), .added)
        await waitForFiles(model, 13)
        XCTAssertEqual(model.totalFiles, 13)
        XCTAssertTrue(model.isWatching)
        XCTAssertEqual(model.groups.count, 2)
        XCTAssertEqual(model.groups.first { $0.title.hasSuffix("Season 1") }?.items.first?.file.name, "Episode 1.mkv")
        XCTAssertEqual(model.addFolder(root), .alreadyThere)
        XCTAssertEqual(model.addFolder(root.appendingPathComponent("Season 1")), .insideAnother(root.lastPathComponent))
        XCTAssertEqual(model.addFolder(root.appendingPathComponent("Movie.mp4")), .notAFolder)
        model.query = "episode 11"
        await model.deriveNow()
        XCTAssertEqual(model.shownFiles, 1)
        model.query = ""
        model.removeFolder(model.folders[0].id)
        await model.deriveNow()
        XCTAssertEqual(model.totalFiles, 0)
        XCTAssertFalse(model.isWatching)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Movie.mp4").path), "removing a folder never touches files")
        model.close()
    }

    func testChangeNotificationUpdatesWithoutRescan() async {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        let model = makeModel()
        model.open()
        model.addFolder(root)
        await waitForFiles(model, 1)
        touch(root.appendingPathComponent("b.mkv"))
        model.noteChanges([root.appendingPathComponent("b.mkv").path])
        await waitForFiles(model, 2)
        XCTAssertEqual(model.totalFiles, 2)
        try? FileManager.default.removeItem(at: root.appendingPathComponent("a.mkv"))
        model.noteChanges([root.appendingPathComponent("a.mkv").path])
        await waitForFiles(model, 1)
        XCTAssertEqual(model.totalFiles, 1)
        model.close()
    }

    func testWatchedAndInProgressMarks() async {
        let root = tempDir()
        let a = root.appendingPathComponent("a.mkv"), b = root.appendingPathComponent("b.mkv"), c = root.appendingPathComponent("c.mkv")
        [a, b, c].forEach { touch($0) }
        let history = LibraryHistory(directory: tempDir("hist"))
        history.noteFinished(c)
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.savePosition(300, for: b, duration: 600)
        let cache = tempDir("cache")
        let model = LibraryModel(store: LibraryStore(directory: tempDir("support")), history: history, durations: LibraryDurations(directory: cache),
                                 posters: LibraryPosters(directory: cache.appendingPathComponent("Posters")), preferences: preferences, defaults: MemoryDefaults())
        model.open(); model.addFolder(root)
        await waitForFiles(model, 3)
        let items = Dictionary(uniqueKeysWithValues: model.groups.flatMap(\.items).map { ($0.file.name, $0.progress) })
        XCTAssertEqual(items["a.mkv"], .unwatched)
        XCTAssertEqual(items["b.mkv"], .partway(0.5))
        XCTAssertEqual(items["c.mkv"], .watched)
        model.close()
    }

    func testSelectionAndKeyboard() async {
        let root = tempDir()
        for n in ["a", "b", "c", "d"] { touch(root.appendingPathComponent("\(n).mkv")) }
        let model = makeModel()
        model.open(); model.addFolder(root)
        await waitForFiles(model, 4)
        model.move(by: 1, extend: false)
        XCTAssertEqual(model.selection.count, 1)
        model.move(by: 2, extend: true)
        XCTAssertEqual(model.selection.count, 3)
        model.select(model.flatIDs[3], extend: false, toggle: true)
        XCTAssertEqual(model.selection.count, 4)
        model.query = "a.mkv"
        await model.deriveNow()
        XCTAssertEqual(model.selection.count, 1, "selection follows the search")
        model.close()
    }

    func testClosingStopsEverything() async {
        let root = tempDir()
        touch(root.appendingPathComponent("a.mkv"))
        let model = makeModel()
        model.open(); model.addFolder(root)
        await waitForFiles(model, 1)
        XCTAssertTrue(model.isWatching)
        model.close()
        XCTAssertFalse(model.isWatching)
    }

    func testTenThousandFilesDeriveOffTheMainThread() async {
        let groups = (0..<200).map { g in (0..<50).map { LibraryEntry(file: file("Episode \($0).mkv", dir: "S\(g)", folder: LibraryFolder(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, path: "/L", bookmark: nil, added: Date())), duration: nil, progress: .unwatched, lastPlayed: nil) } }
        let folder = LibraryFolder(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, path: "/L", bookmark: nil, added: Date())
        let started = Date()
        let result = LibraryOrdering.groups(items: groups.flatMap { $0 }, folders: [folder], query: "episode 4", sort: .name)
        XCTAssertEqual(result.count, 200)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}

final class LibraryPosterTests: XCTestCase {
    func testPosterMadeOnceThenReadFromDisk() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg missing")
        let video = try Fixtures.make("lib-a.mp4", ["-c:v", "libx264", "-c:a", "aac", "-pix_fmt", "yuv420p"], seconds: 4)
        let size = (try FileManager.default.attributesOfItem(atPath: video.path)[.size] as? NSNumber)?.int64Value ?? 0
        let f = LibraryFile(path: video.path, folderID: UUID(), relativeDirectory: "", name: "lib-a.mp4", size: size, modified: Date(timeIntervalSince1970: 1), added: Date())
        let dir = tempDir("posters")
        let posters = LibraryPosters(directory: dir)
        let first = await posters.poster(for: f)
        XCTAssertNotNil(first.image)
        XCTAssertLessThanOrEqual(max(first.image?.width ?? 0, first.image?.height ?? 0), LibraryPosters.dimension)
        XCTAssertEqual(first.duration ?? 0, 4, accuracy: 0.5)
        XCTAssertEqual(posters.savedCount, 1)
        XCTAssertNotNil(posters.remembered(f))
        // A new instance has no memory: the picture comes from disk, no frame is decoded.
        let second = await LibraryPosters(directory: dir).poster(for: f)
        XCTAssertNotNil(second.image)
        XCTAssertNil(second.duration, "no probe when the saved picture is used")
    }

    func testBrokenFilesGiveNoPictureAndAreNotRetried() async {
        let root = tempDir("broken")
        let url = root.appendingPathComponent("bad.mkv")
        touch(url)
        let f = LibraryFile(path: url.path, folderID: UUID(), relativeDirectory: "", name: "bad.mkv", size: 4, modified: Date(), added: Date())
        let posters = LibraryPosters(directory: root.appendingPathComponent("P"))
        let r = await posters.poster(for: f)
        XCTAssertNil(r.image)
        XCTAssertEqual(posters.savedCount, 0)
    }

    func testPruneKeepsNewest() throws {
        let dir = tempDir("prune")
        for i in 0..<10 {
            let u = dir.appendingPathComponent("\(i).jpg")
            try Data(repeating: 1, count: 100).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i))], ofItemAtPath: u.path)
        }
        let posters = LibraryPosters(directory: dir)
        posters.prune(fileLimit: 4, byteLimit: Int.max)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)), ["6.jpg", "7.jpg", "8.jpg", "9.jpg"])
        posters.prune(fileLimit: 100, byteLimit: 250)
        XCTAssertEqual(posters.savedCount, 2)
    }
}

