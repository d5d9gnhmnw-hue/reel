import XCTest
@testable import Reel

/// Lane Z2: Mark as Watched and Mark as Unwatched in the Library.
@MainActor
final class HuntZ2MarkTests: XCTestCase {
    private var base = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HuntZ2M-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("films"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func waitUntil(_ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(60)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func library() async throws -> (LibraryModel, LibraryHistory, Preferences, [String]) {
        for name in ["one.mp4", "two.mp4", "three.mp4"] { try Data("x".utf8).write(to: base.appendingPathComponent("films/\(name)")) }
        let history = LibraryHistory(directory: base.appendingPathComponent("history"))
        let preferences = Preferences(defaults: MemoryDefaults())
        let model = LibraryModel(store: LibraryStore(directory: base.appendingPathComponent("support")), history: history,
                                 durations: LibraryDurations(directory: base.appendingPathComponent("cache")), posters: LibraryPosters(directory: base.appendingPathComponent("cache/Posters")),
                                 preferences: preferences, defaults: MemoryDefaults(), facts: LibraryFactsStore(directory: base.appendingPathComponent("cache")),
                                 smartFolders: SmartFolderStore(directory: base.appendingPathComponent("support")), exclusions: LibraryExclusions(directory: base.appendingPathComponent("support")))
        model.open()
        XCTAssertEqual(model.addFolder(base.appendingPathComponent("films")), .added)
        await waitUntil { model.flatIDs.count == 3 }
        XCTAssertEqual(model.flatIDs.count, 3)
        return (model, history, preferences, model.flatIDs.sorted())   // one, three, two
    }

    private func progress(_ model: LibraryModel, _ id: String) -> LibraryEntry.Progress? {
        model.groups.flatMap(\.items).first { $0.id == id }?.progress
    }

    func testMarkAsWatchedMarksSeveralFilesAndForgetsTheirPlaces() async throws {
        let (model, history, preferences, ids) = try await library()
        defer { model.close() }
        let part = URL(fileURLWithPath: ids[0])
        preferences.savePosition(300, for: part, duration: 1000)
        model.markWatched([ids[0], ids[1]])
        XCTAssertNil(preferences.savedPosition(for: part), "the saved place would win over the mark")
        XCTAssertTrue(history.isFinished(ids[0]) && history.isFinished(ids[1]))
        XCTAssertFalse(history.isFinished(ids[2]))
        await waitUntil { self.progress(model, ids[0]) == .watched && self.progress(model, ids[1]) == .watched }
        XCTAssertEqual(progress(model, ids[0]), .watched)
        XCTAssertEqual(progress(model, ids[1]), .watched)
        XCTAssertEqual(progress(model, ids[2]), .unwatched)
    }

    func testMarkAsUnwatchedTakesBackTheMarkAndThePlace() async throws {
        let (model, history, preferences, ids) = try await library()
        defer { model.close() }
        history.noteFinished(URL(fileURLWithPath: ids[0]))
        preferences.savePosition(300, for: URL(fileURLWithPath: ids[1]), duration: 1000)
        preferences.savePosition(400, for: URL(fileURLWithPath: ids[2]), duration: 1000)
        model.markUnwatched([ids[0], ids[1]])
        XCTAssertFalse(history.isFinished(ids[0]))
        XCTAssertNil(preferences.savedPosition(for: URL(fileURLWithPath: ids[1])))
        XCTAssertEqual(preferences.savedPosition(for: URL(fileURLWithPath: ids[2])), 400, "not chosen, not touched")
        await waitUntil { self.progress(model, ids[0]) == .unwatched && self.progress(model, ids[1]) == .unwatched }
        XCTAssertEqual(progress(model, ids[0]), .unwatched)
        XCTAssertEqual(progress(model, ids[1]), .unwatched)
    }

    func testTheMarksSurviveARestart() async throws {
        let (model, history, _, ids) = try await library()
        model.markWatched([ids[0], ids[1]])
        model.markUnwatched([ids[1]])
        history.saveNow()
        model.close()
        let again = LibraryHistory(directory: base.appendingPathComponent("history"))
        XCTAssertTrue(again.isFinished(ids[0]))
        XCTAssertFalse(again.isFinished(ids[1]))
    }
}
