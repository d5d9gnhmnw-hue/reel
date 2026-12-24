import XCTest
@testable import Reel

/// Lane Z1, point 3: a film that was renamed or moved keeps its place, its track choices and its Library marks.
@MainActor
final class HuntZ1MovedTests: HuntZ1Case {
    private func folder() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-huntz1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(url)
        return url.resolvingSymlinksInPath()
    }

    private func file(_ url: URL, _ text: String = "placeholder film") throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func id(_ url: URL) throws -> FileIdentity { try XCTUnwrap(FileIdentity.of(url)) }

    /// A film opened, watched to 300 seconds with a chosen track.
    private func watched(_ url: URL, in preferences: Preferences) throws {
        preferences.noteFile(try id(url), for: url)
        preferences.savePosition(300, for: url, duration: 600)
        preferences.updateRememberedTracks(for: url) { $0.audioDelay = 0.25 }
    }

    func testARenamedFilmKeepsPlaceAndTracks() throws {
        let dir = folder(), old = try file(dir.appendingPathComponent("Film A.mkv"))
        let preferences = Preferences(defaults: MemoryDefaults())
        try watched(old, in: preferences)
        let new = dir.appendingPathComponent("Sorted/Film B.mkv")
        try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: old, to: new)
        preferences.noteFile(try id(new), for: new)
        XCTAssertEqual(preferences.savedPosition(for: new), 300)
        XCTAssertEqual(preferences.savedDuration(for: new), 600)
        XCTAssertEqual(preferences.rememberedTracks(for: new)?.audioDelay, 0.25)
        XCTAssertNil(preferences.savedPosition(for: old), "the old address still has a card")
        XCTAssertEqual(preferences.resumePoints().map(\.url.lastPathComponent), ["Film B.mkv"])
    }

    func testACopyWithTheSameNameAdoptsAndTheOriginalKeepsItsOwn() throws {
        let dir = folder(), old = try file(dir.appendingPathComponent("disk/Film.mkv"))
        let preferences = Preferences(defaults: MemoryDefaults())
        try watched(old, in: preferences)
        let copy = try file(dir.appendingPathComponent("laptop/Film.mkv"))
        var there = try id(copy)
        there.disk = "ANOTHER-VOLUME/1"   // a copy on another disk: on the same one it is a file of its own
        preferences.noteFile(there, for: copy)
        XCTAssertEqual(preferences.savedPosition(for: copy), 300)
        XCTAssertEqual(preferences.savedPosition(for: old), 300)
    }

    /// A share gives no volume number: name and size decide.
    func testWithoutAVolumeNumberNameAndSizeDecide() throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        let old = URL(fileURLWithPath: "/Volumes/Media/Film.mkv"), new = URL(fileURLWithPath: "/Volumes/Media 1/Film.mkv")
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: nil), for: old)
        preferences.savePosition(90, for: old)
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: nil), for: new)
        XCTAssertEqual(preferences.savedPosition(for: new), 90)
    }

    func testTwoMatchesAdoptNoneAndAnotherSizeIsAnotherFilm() {
        let preferences = Preferences(defaults: MemoryDefaults())
        let file = FileIdentity(name: "Film.mkv", size: 1000, disk: nil)
        for (path, place) in [("/a/Film.mkv", 10.0), ("/b/Film.mkv", 20.0)] {
            preferences.noteFile(FileIdentity(name: "x", size: 1, disk: nil), for: URL(fileURLWithPath: path))   // nothing to adopt yet
            preferences.noteFile(file, for: URL(fileURLWithPath: path))
            preferences.savePosition(place, for: URL(fileURLWithPath: path))
        }
        // The second adopted the first one's place when it was opened, then got its own.
        let third = URL(fileURLWithPath: "/c/Film.mkv")
        preferences.noteFile(file, for: third)
        XCTAssertNil(preferences.savedPosition(for: third))
        let bigger = URL(fileURLWithPath: "/d/Film.mkv")
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 2000, disk: nil), for: bigger)
        XCTAssertNil(preferences.savedPosition(for: bigger))
    }

    func testAPlaceSavedByAnEarlierVersionStillWorks() throws {
        let dir = folder(), url = try file(dir.appendingPathComponent("Film.mkv"))
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.savePosition(120, for: url)
        preferences.noteFile(try id(url), for: url)
        XCTAssertEqual(preferences.savedPosition(for: url), 120)
        XCTAssertNotNil(preferences.fileFacts[NetworkSource.storageKey(url)], "opening it keeps which file it is")
    }

    func testTheDrivesLookSaysWhichFileItIs() throws {
        let url = try file(folder().appendingPathComponent("Film.mkv"))
        XCTAssertEqual(FileLook.of(url).identity?.size, 16)
        XCTAssertNotNil(FileLook.of(url).identity?.disk)
        XCTAssertNil(FileLook.of(url.deletingLastPathComponent()).identity)
    }

    func testARenamedFilmOpensAtItsPlaceAtOnce() throws {
        let dir = folder()
        let url = dir.appendingPathComponent("Film.mkv")
        try FileManager.default.copyItem(at: try film("mkv", seconds: 30), to: url)
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = playing(url, preferences)
        model.seek(to: 12)
        spin { model.currentTime > 12.2 }
        model.shutdown()
        XCTAssertNotNil(preferences.savedPosition(for: url))
        let new = dir.appendingPathComponent("Renamed.mkv")
        try FileManager.default.moveItem(at: url, to: new)
        let again = PlayerModel(preferences: preferences)
        again.isMuted = true
        defer { again.shutdown() }
        again.open(new)
        XCTAssertNotNil(again.pendingSeek, "the place is not known when the film opens: it would jump later")
        spin { again.status == .ready && again.currentTime > 11 }
        XCTAssertEqual(again.currentTime, 12.3, accuracy: 2)
    }

    /// A drive that takes its time says which file it is only after the open has begun.
    func testALateAnswerStillBringsThePlaceBeforeTheEngineStarts() throws {
        let dir = folder()
        let url = dir.appendingPathComponent("Late.mkv")
        try FileManager.default.copyItem(at: try film("mkv", seconds: 30), to: url)
        let preferences = Preferences(defaults: MemoryDefaults())
        let old = URL(fileURLWithPath: "/Volumes/Gone/Film.mkv")
        let identity = try id(url)
        preferences.noteFile(identity, for: old)
        preferences.savePosition(12, for: old, duration: 30)
        let model = PlayerModel(preferences: preferences)
        model.isMuted = true
        defer { model.shutdown() }
        model.open(url, word: .known(FileLook(plain: url)))
        XCTAssertNil(model.pendingSeek)
        var late = FileLook(plain: url)
        late.identity = identity
        model.adoptLateIdentity(late, fromItsStart: false)
        XCTAssertEqual(model.pendingSeek, 12)
    }

    func testTheLibrarysHistoryFollows() throws {
        let dir = folder(), old = try file(dir.appendingPathComponent("Film A.mkv"))
        let history = LibraryHistory(directory: dir.appendingPathComponent("hist"))
        history.noteOpened(old, file: try id(old))
        history.noteFinished(old)
        let new = dir.appendingPathComponent("Film B.mkv")
        try FileManager.default.moveItem(at: old, to: new)
        history.noteOpened(new, file: try id(new))
        XCTAssertTrue(history.isFinished(new.path))
        XCTAssertFalse(history.isFinished(old.path))
        history.saveNow()
    }

    func testAHistoryWrittenByAnEarlierVersionIsRead() throws {
        let dir = folder()
        _ = try file(dir.appendingPathComponent("history.json"), #"{"played":{"/a.mkv":0},"finished":{"/a.mkv":0}}"#)
        XCTAssertTrue(LibraryHistory(directory: dir).isFinished("/a.mkv"))
    }

    func testTheLibraryShowsTheMarksOfARenamedFilmBeforeItIsOpened() async throws {
        let dir = folder(), root = dir.appendingPathComponent("films")
        let seen = try file(root.appendingPathComponent("Seen.mkv"), "one film that was watched")
        let half = try file(root.appendingPathComponent("Half.mkv"), "another film, stopped halfway")
        let history = LibraryHistory(directory: dir.appendingPathComponent("hist"))
        let preferences = Preferences(defaults: MemoryDefaults())
        history.noteOpened(seen, file: try id(seen))
        history.noteFinished(seen)
        preferences.noteFile(try id(half), for: half)
        preferences.savePosition(300, for: half, duration: 600)
        try FileManager.default.moveItem(at: seen, to: root.appendingPathComponent("Seen again.mkv"))
        try FileManager.default.moveItem(at: half, to: root.appendingPathComponent("Half again.mkv"))
        let model = LibraryModel(store: LibraryStore(directory: dir.appendingPathComponent("support")), history: history, durations: LibraryDurations(directory: dir.appendingPathComponent("dur")),
                                 posters: LibraryPosters(directory: dir.appendingPathComponent("posters")), preferences: preferences, defaults: MemoryDefaults())
        defer { model.close() }
        model.open()
        model.addFolder(root)
        for _ in 0..<1200 {
            await model.deriveNow()
            if model.totalFiles == 2, !model.isScanning { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let marks = Dictionary(uniqueKeysWithValues: model.groups.flatMap(\.items).map { ($0.file.name, $0.progress) })
        XCTAssertEqual(marks["Seen again.mkv"], .watched)
        XCTAssertEqual(marks["Half again.mkv"], .partway(0.5))
    }
}
