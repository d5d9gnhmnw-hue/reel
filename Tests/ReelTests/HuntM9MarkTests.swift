import XCTest
@testable import Reel

/// Marks made by hand in the Library, and marks and places that come along when a film was renamed, moved or copied.
@MainActor
final class HuntM9MarkTests: XCTestCase {
    private var base = URL(fileURLWithPath: NSTemporaryDirectory())
    private var films: URL { base.appendingPathComponent("films") }

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HuntM9-" + UUID().uuidString.prefix(8)).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: films, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func wait(_ limit: Double = 30, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(limit)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = films.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func id(_ url: URL) throws -> FileIdentity { try XCTUnwrap(FileIdentity.of(url)) }

    private func library(_ history: LibraryHistory, _ preferences: Preferences, facts: LibraryFactsStore? = nil) -> LibraryModel {
        LibraryModel(store: LibraryStore(directory: base.appendingPathComponent("support")), history: history,
                     durations: LibraryDurations(directory: base.appendingPathComponent("cache")), posters: LibraryPosters(directory: base.appendingPathComponent("cache/Posters")),
                     preferences: preferences, defaults: MemoryDefaults(), facts: facts ?? LibraryFactsStore(directory: base.appendingPathComponent("cache")),
                     smartFolders: SmartFolderStore(directory: base.appendingPathComponent("support")), exclusions: LibraryExclusions(directory: base.appendingPathComponent("support")))
    }

    private func progress(_ model: LibraryModel, _ name: String) -> LibraryEntry.Progress? {
        model.groups.flatMap(\.items).first { $0.file.name == name }?.progress
    }

    private func path(_ model: LibraryModel, _ name: String) throws -> String {
        try XCTUnwrap(model.groups.flatMap(\.items).first { $0.file.name == name }).id
    }

    private func settle(_ model: LibraryModel) async {
        await model.deriveNow()
        try? await Task.sleep(for: .milliseconds(300))
        await model.deriveNow()
    }

    /// What PlayerModel does when a film is opened.
    private func open(_ url: URL, _ history: LibraryHistory, _ preferences: Preferences) throws {
        preferences.noteFile(try id(url), for: url)
        history.noteOpened(url, file: try id(url))
    }

    /// Songs keep no place since 1.0.9: one that 1.0.8 kept is not shown as "In progress" either. A film's place is.
    func testAnOldPlaceOfASongIsNotShownInTheLibrary() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        preferences.savePosition(100, for: try file("Song.mp3", "a song"), duration: 200)
        preferences.savePosition(100, for: try file("Film.mkv", "a film"), duration: 200)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "Film.mkv") != nil && self.progress(model, "Song.mp3") != nil }
        await settle(model)
        XCTAssertEqual(progress(model, "Song.mp3"), .unwatched)
        XCTAssertNotEqual(progress(model, "Film.mkv"), .unwatched)
    }

    /// A short podcast says in its genre that it is one: it keeps its place, and the Library shows it.
    func testAShortPodcastStillShowsItsPlaceInTheLibrary() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        preferences.savePosition(100, for: try file("Episode.mp3", "an episode"), duration: 200)
        preferences.savePosition(100, for: try file("Song.mp3", "a song"), duration: 200)
        let facts = LibraryFactsStore(directory: base.appendingPathComponent("cache"))
        let model = library(history, preferences, facts: facts)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "Episode.mp3") != nil && self.progress(model, "Song.mp3") != nil }
        await settle(model)
        for (name, genre) in [("Episode.mp3", "Podcast"), ("Song.mp3", "Rock")] {
            let entry = try XCTUnwrap(model.groups.flatMap(\.items).first { $0.file.name == name })
            var known = LibraryFacts()
            known.genre = genre
            facts.store(known, for: entry.file)
        }
        await settle(model)
        XCTAssertNotEqual(progress(model, "Episode.mp3"), .unwatched)
        XCTAssertEqual(progress(model, "Song.mp3"), .unwatched)
    }

    /// Watched, renamed in the Finder, then Mark as Unwatched in the Library.
    func testUnwatchedOnARenamedFilmThatWasWatched() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        let old = try file("Old.mkv", "a film that was watched")
        try open(old, history, preferences)
        history.noteFinished(old)
        let new = films.appendingPathComponent("New.mkv")
        try FileManager.default.moveItem(at: old, to: new)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "New.mkv") == .watched }
        XCTAssertEqual(progress(model, "New.mkv"), .watched, "the mark came along")
        model.markUnwatched([try path(model, "New.mkv")])
        await settle(model)
        XCTAssertEqual(progress(model, "New.mkv"), .unwatched, "the mark the person cleared came back")
        try open(new, history, preferences)
        XCTAssertFalse(history.isFinished(new.path), "opened, it is watched again")
    }

    /// Half watched, renamed, then Mark as Unwatched; opened after that.
    func testUnwatchedOnARenamedFilmWithAPlace() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        let old = try file("Old.mkv", "a film stopped halfway")
        try open(old, history, preferences)
        preferences.savePosition(300, for: old, duration: 600)
        let new = films.appendingPathComponent("New.mkv")
        try FileManager.default.moveItem(at: old, to: new)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "New.mkv") == .partway(0.5) }
        XCTAssertEqual(progress(model, "New.mkv"), .partway(0.5), "the place came along")
        model.markUnwatched([try path(model, "New.mkv")])
        await settle(model)
        XCTAssertEqual(progress(model, "New.mkv"), .unwatched, "still in progress")
        try open(new, history, preferences)
        XCTAssertNil(preferences.savedPosition(for: new), "opened, it starts in the middle")
    }

    /// Half watched, renamed, then Mark as Watched; opened after that.
    func testWatchedOnARenamedFilmWithAPlace() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        let old = try file("Old.mkv", "a film stopped halfway")
        try open(old, history, preferences)
        preferences.savePosition(300, for: old, duration: 600)
        let new = films.appendingPathComponent("New.mkv")
        try FileManager.default.moveItem(at: old, to: new)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "New.mkv") == .partway(0.5) }
        model.markWatched([try path(model, "New.mkv")])
        await settle(model)
        XCTAssertEqual(progress(model, "New.mkv"), .watched, "the mark shows")
        try open(new, history, preferences)
        await settle(model)
        XCTAssertNil(preferences.savedPosition(for: new), "opened, it starts in the middle")
        XCTAssertEqual(progress(model, "New.mkv"), .watched, "opened, it is in progress again")
    }

    /// Marked by hand, never opened, then renamed.
    func testAMarkByHandFollowsARename() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        _ = try file("Old.mkv", "seen on television")
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "Old.mkv") != nil }
        let old = try path(model, "Old.mkv")
        model.markWatched([old])
        await wait { self.progress(model, "Old.mkv") == .watched }
        XCTAssertEqual(progress(model, "Old.mkv"), .watched)
        model.close()
        let new = films.appendingPathComponent("New.mkv")
        try FileManager.default.moveItem(at: URL(fileURLWithPath: old), to: new)
        let again = library(history, preferences)
        defer { again.close() }
        again.open()
        if !again.folders.contains(where: { $0.path == films.path }) { _ = again.addFolder(films) }
        await wait { self.progress(again, "New.mkv") != nil }
        await settle(again)
        XCTAssertEqual(progress(again, "New.mkv"), .watched, "the mark did not come along")
        try open(new, history, preferences)
        XCTAssertTrue(history.isFinished(new.path), "nor when it is opened")
    }

    /// A film copied from another disk, watched there; Mark as Unwatched for the copy, then it is opened.
    func testUnwatchedOnACopyOfAWatchedFilm() async throws {
        let history = LibraryHistory(directory: base.appendingPathComponent("history")), preferences = Preferences(defaults: MemoryDefaults())
        let copy = try file("Film.mkv", "a film with a copy"), original = URL(fileURLWithPath: "/Volumes/Big/Film.mkv")
        let there = FileIdentity(name: "Film.mkv", size: try id(copy).size, disk: "OTHER/1")
        history.noteOpened(original, file: there)
        history.noteFinished(original)
        preferences.noteFile(there, for: original)
        preferences.savePosition(300, for: original, duration: 600)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "Film.mkv") == .partway(0.5) }
        XCTAssertEqual(progress(model, "Film.mkv"), .partway(0.5), "the place came along")
        model.markUnwatched([try path(model, "Film.mkv")])
        await settle(model)
        XCTAssertEqual(progress(model, "Film.mkv"), .unwatched, "the mark came back from the other disk")
        try open(copy, history, preferences)
        XCTAssertFalse(history.isFinished(copy.path), "opened, it is watched again")
        XCTAssertNil(preferences.savedPosition(for: copy), "opened, it starts in the middle")
        XCTAssertEqual(preferences.savedPosition(for: original), 300, "the original keeps its own")
        XCTAssertTrue(history.isFinished(original.path))
    }

    /// What was cleared by hand is still cleared after Reel was quit, and only until the film is opened: from then on it has marks of its own.
    func testAClearedCopyStaysClearedAfterARestart() async throws {
        let support = base.appendingPathComponent("history"), preferences = Preferences(defaults: MemoryDefaults())
        var history = LibraryHistory(directory: support)
        let copy = try file("Film.mkv", "a film with a copy"), original = URL(fileURLWithPath: "/Volumes/Big/Film.mkv")
        history.noteOpened(original, file: FileIdentity(name: "Film.mkv", size: try id(copy).size, disk: "OTHER/1"))
        history.noteFinished(original)
        history.setFinished([copy.path], false, files: [copy.path: try id(copy)])
        history.saveNow()
        history = LibraryHistory(directory: support)
        let model = library(history, preferences)
        defer { model.close() }
        model.open()
        XCTAssertEqual(model.addFolder(films), .added)
        await wait { self.progress(model, "Film.mkv") != nil }
        await settle(model)
        XCTAssertEqual(progress(model, "Film.mkv"), .unwatched)
        XCTAssertTrue(history.snapshot().cleared.contains(copy.path))
        try open(copy, history, preferences)
        XCTAssertFalse(history.isFinished(copy.path))
        XCTAssertFalse(history.snapshot().cleared.contains(copy.path))
        XCTAssertTrue(history.isFinished(original.path), "the original keeps its mark")
    }

    /// Marking happens on the main thread, and a drive that sleeps or is gone must not hold the window: the path is taken as it is. (A folder stands at this
    /// One. Asked, the drive would say so, and the address would get a slash at its end.)
    func testMarkingDoesNotAskTheDrive() throws {
        let preferences = Preferences(defaults: MemoryDefaults()), copy = films.path
        let original = URL(fileURLWithPath: "/Volumes/A/Film.mkv", isDirectory: false)
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: "A/1"), for: original)
        preferences.savePosition(300, for: original, duration: 600)
        let file = FileIdentity(name: "Film.mkv", size: 1000, disk: "B/1")
        preferences.dropPlacesTakenOver(by: [copy: file])
        let url = URL(fileURLWithPath: copy, isDirectory: false)
        preferences.noteFile(file, for: url)
        XCTAssertNil(preferences.savedPosition(for: url))
        XCTAssertEqual(preferences.savedPosition(for: original), 300)
    }

    /// A copy of a film on another disk was finished there; then 500 songs end.
    func testFiveHundredSongsAndACopyThatWasFinished() throws {
        let preferences = Preferences(defaults: MemoryDefaults())
        let original = URL(fileURLWithPath: "/Volumes/A/Film.mkv"), copy = URL(fileURLWithPath: "/Volumes/B/Film.mkv")
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: "A/1"), for: original)
        preferences.savePosition(300, for: original, duration: 600)
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: "B/1"), for: copy)
        XCTAssertEqual(preferences.savedPosition(for: copy), 300)
        preferences.savePosition(nil, for: copy)
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: "B/1"), for: copy)
        XCTAssertNil(preferences.savedPosition(for: copy))
        for n in 0..<500 { preferences.savePosition(nil, for: URL(fileURLWithPath: "/Music/\(n).mp3")) }
        preferences.noteFile(FileIdentity(name: "Film.mkv", size: 1000, disk: "B/1"), for: copy)
        XCTAssertNil(preferences.savedPosition(for: copy), "the copy takes the original's place again")
    }
}
