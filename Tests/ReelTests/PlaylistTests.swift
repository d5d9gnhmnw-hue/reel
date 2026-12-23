import XCTest
@testable import Reel

/// Playlist editing, shuffle and repeat, folder queueing and expansion, and keeping the list between launches.
@MainActor
final class PlaylistTests: XCTestCase {
    /// Repeatable randomness for shuffle tests.
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/media/\(name).mkv") }
    private func urls(_ count: Int) -> [URL] { (1...count).map { url("e\($0)") } }

    private func makePrefs() -> Preferences {
        let name = "reel.playlist.\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        return Preferences(defaults: defaults)
    }

    private func makeFolder(_ names: [String]) throws -> (folder: URL, files: [URL]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-playlist-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = []
        for name in names {
            let file = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            files.append(file)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return (folder, files)
    }

    // MARK: Reorder, insert, remove

    func testReorderKeepsThePlayingItem() {
        var list = Playlist.explicit(urls(5))
        list.jump(to: url("e2"))
        list.move(from: IndexSet(integer: 0), to: 5)          // first row to the end
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["e2.mkv", "e3.mkv", "e4.mkv", "e5.mkv", "e1.mkv"])
        XCTAssertEqual(list.current, url("e2"))
        list.move(from: IndexSet([3, 4]), to: 0)              // two rows to the front
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["e5.mkv", "e1.mkv", "e2.mkv", "e3.mkv", "e4.mkv"])
        XCTAssertEqual(list.current, url("e2"))
        list.move(from: IndexSet(integer: 4), to: 4)          // dropping a row where it is changes nothing
        XCTAssertEqual(list.items.last, url("e4"))
        list.move(from: IndexSet(integer: 99), to: 0)         // out of range is ignored
        XCTAssertEqual(list.count, 5)
    }

    func testInsertSkipsDuplicatesAndKeepsCurrent() {
        var list = Playlist.explicit(urls(3))
        list.jump(to: url("e2"))
        let added = list.insert([url("e1"), url("x"), url("x"), url("y")], at: 0)
        XCTAssertEqual(added, [url("x"), url("y")])
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["x.mkv", "y.mkv", "e1.mkv", "e2.mkv", "e3.mkv"])
        XCTAssertEqual(list.current, url("e2"))
        XCTAssertEqual(list.insert([url("z")], at: 99), [url("z")])
        XCTAssertEqual(list.items.last, url("z"))
        XCTAssertEqual(Playlist.explicit([url("a"), url("a"), url("b")]).count, 2)
    }

    func testRemovingTheCurrentItemHandsOverToTheNextOne() {
        var list = Playlist.explicit(urls(4))
        list.jump(to: url("e2"))
        let removal = list.remove([url("e2")])
        XCTAssertTrue(removal.removedCurrent)
        XCTAssertEqual(removal.replacement, url("e3"))
        XCTAssertEqual(list.current, url("e3"))
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["e1.mkv", "e3.mkv", "e4.mkv"])
    }

    func testRemovingBeforeAndAfterKeepsThePlayingItem() {
        var list = Playlist.explicit(urls(5))
        list.jump(to: url("e3"))
        let removal = list.remove([url("e1"), url("e5")])
        XCTAssertFalse(removal.removedCurrent)
        XCTAssertEqual(list.current, url("e3"))
        XCTAssertEqual(list.index, 1)
        XCTAssertEqual(list.remove([url("nope")]), Playlist.Removal())
    }

    func testRemovingTheLastItemWhilePlayingLeavesNoReplacement() {
        var list = Playlist.explicit(urls(3))
        list.jump(to: url("e3"))
        let removal = list.remove([url("e3")])
        XCTAssertTrue(removal.removedCurrent)
        XCTAssertNil(removal.replacement)
        XCTAssertEqual(list.count, 2)
        // With Repeat All the list wraps to its first item instead.
        var wrapping = Playlist.explicit(urls(3))
        wrapping.repeatMode = .all
        wrapping.jump(to: url("e3"))
        XCTAssertEqual(wrapping.remove([url("e3")]).replacement, url("e1"))
        var emptied = Playlist.explicit(urls(1))
        XCTAssertNil(emptied.remove([url("e1")]).replacement)
        XCTAssertTrue(emptied.items.isEmpty)
        XCTAssertNil(emptied.current)
    }

    func testPlayNextPutsFilesRightAfterTheCurrentOne() {
        var list = Playlist.explicit(urls(5))
        list.jump(to: url("e2"))
        list.playNext([url("e5"), url("e4")])
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["e1.mkv", "e2.mkv", "e5.mkv", "e4.mkv", "e3.mkv"])
        XCTAssertEqual(list.current, url("e2"))
        XCTAssertEqual(list.advance(), url("e5"))
        list.playNext([url("e5")])                           // the playing file itself is left alone
        XCTAssertEqual(list.items.map(\.lastPathComponent), ["e1.mkv", "e2.mkv", "e5.mkv", "e4.mkv", "e3.mkv"])
        list.playNext([url("new")])
        XCTAssertEqual(list.items[3], url("new"))
    }

    func testPlayNextInShuffleComesUpFirst() {
        var generator = SeededGenerator(state: 7)
        var list = Playlist.explicit(urls(8))
        list.setShuffle(true, using: &generator)
        list.playNext([url("e7"), url("e8")])
        XCTAssertEqual(list.advance(using: &generator), url("e7"))
        XCTAssertEqual(list.advance(using: &generator), url("e8"))
    }

    func testClearKeepsOnlyThePlayingFile() {
        var list = Playlist.explicit(urls(4))
        list.jump(to: url("e3"))
        list.clear(keepingCurrent: true)
        XCTAssertEqual(list.items, [url("e3")])
        XCTAssertEqual(list.index, 0)
        list.clear(keepingCurrent: false)
        XCTAssertTrue(list.items.isEmpty)
    }

    // MARK: Shuffle and repeat

    func testShuffleVisitsEveryItemOnceBeforeRepeating() {
        var generator = SeededGenerator(state: 42)
        var list = Playlist.explicit(urls(10))
        list.setShuffle(true, using: &generator)
        var seen = [list.current!]
        while let next = list.advance(using: &generator) { seen.append(next) }
        XCTAssertEqual(seen.count, 10)
        XCTAssertEqual(Set(seen).count, 10)
        XCTAssertFalse(list.hasNext)
    }

    func testShuffleOrderIsStableAcrossPreviousAndNext() {
        var generator = SeededGenerator(state: 3)
        var list = Playlist.explicit(urls(6))
        list.setShuffle(true, using: &generator)
        let first = list.advance(using: &generator)!
        let second = list.advance(using: &generator)!
        let third = list.advance(using: &generator)!
        XCTAssertEqual(list.retreat(), second)
        XCTAssertEqual(list.retreat(), first)
        XCTAssertEqual(list.advance(using: &generator), second)   // the same order forward again
        XCTAssertEqual(list.advance(using: &generator), third)
    }

    func testShuffleNeverRepeatsTheSameFileInARowAcrossRounds() {
        var generator = SeededGenerator(state: 99)
        var list = Playlist.explicit(urls(4))
        list.repeatMode = .all
        list.setShuffle(true, using: &generator)
        var previous = list.current!
        for _ in 0..<200 {
            let next = list.advance(using: &generator)!
            XCTAssertNotEqual(next, previous)
            previous = next
        }
    }

    func testShuffleToggleAndEditsKeepTheQueueConsistent() {
        var generator = SeededGenerator(state: 5)
        var list = Playlist.explicit(urls(5))
        list.setShuffle(true, using: &generator)
        XCTAssertEqual(list.shuffleQueue.count, 4)
        list.remove([list.shuffleQueue[0]], using: &generator)
        XCTAssertEqual(list.shuffleQueue.count, 3)
        list.insert([url("late")], at: 0, using: &generator)
        XCTAssertEqual(list.shuffleQueue.count, 4)
        XCTAssertTrue(list.shuffleQueue.contains(url("late")))
        list.setShuffle(false, using: &generator)
        XCTAssertTrue(list.shuffleQueue.isEmpty)
        XCTAssertFalse(list.isShuffled)
    }

    func testRepeatAllWrapsAndRepeatOffStops() {
        var list = Playlist.explicit(urls(3))
        XCTAssertFalse(list.hasPrevious)
        list.jump(to: url("e3"))
        XCTAssertFalse(list.hasNext)
        XCTAssertNil(list.advance())
        list.repeatMode = .all
        XCTAssertTrue(list.hasNext)
        XCTAssertEqual(list.advance(), url("e1"))
        XCTAssertEqual(list.retreat(), url("e3"))
        var single = Playlist.explicit(urls(1))
        single.repeatMode = .all
        XCTAssertFalse(single.hasNext)    // one file: the model replays it instead of "advancing"
    }

    func testRepeatModesCycleAndPlaybackContinuesAutomatically() {
        XCTAssertEqual(Playlist.RepeatMode.off.next, .all)
        XCTAssertEqual(Playlist.RepeatMode.all.next, .one)
        XCTAssertEqual(Playlist.RepeatMode.one.next, .off)
        var list = Playlist.single(url("a"), siblings: [url("a"), url("b")])
        XCTAssertFalse(list.continuesAutomatically)
        list.isAutoQueued = true
        XCTAssertTrue(list.continuesAutomatically)
        list.isAutoQueued = false
        list.repeatMode = .one
        XCTAssertTrue(list.continuesAutomatically)
    }

    func testModelTogglesShuffleAndCyclesRepeat() {
        let model = PlayerModel(preferences: makePrefs())
        model.playlist = .explicit(urls(1))
        model.toggleShuffle()
        XCTAssertTrue(model.playlist.isShuffled)
        model.cycleRepeat()
        XCTAssertEqual(model.playlist.repeatMode, .all)
        model.cycleRepeat()
        XCTAssertEqual(model.playlist.repeatMode, .one)
        model.cycleRepeat()
        XCTAssertEqual(model.playlist.repeatMode, .off)
    }

    // MARK: Folders and sibling episodes

    func testSiblingEpisodesAreQueuedInNaturalOrder() throws {
        let (_, files) = try makeFolder(["Show - Episode 1.mkv", "Show - Episode 10.mkv", "Show - Episode 2.mkv", "Show - Episode 3.mkv", "notes.txt", "cover.jpg"])
        let neighbors = PlaylistImport.neighbors(of: files[0])
        XCTAssertEqual(neighbors.map(\.lastPathComponent), ["Show - Episode 1.mkv", "Show - Episode 2.mkv", "Show - Episode 3.mkv", "Show - Episode 10.mkv"])
        XCTAssertEqual(neighbors.first, files[0])
        let limited = PlaylistImport.neighbors(of: files[0], before: 0, after: 1)
        XCTAssertEqual(limited.map(\.lastPathComponent), ["Show - Episode 1.mkv", "Show - Episode 2.mkv"])
        let middle = PlaylistImport.neighbors(of: files[2], before: 1, after: 1)
        XCTAssertEqual(middle.map(\.lastPathComponent), ["Show - Episode 1.mkv", "Show - Episode 2.mkv", "Show - Episode 3.mkv"])
    }

    func testNeverListsStreamsOrMissingFolders() {
        XCTAssertEqual(PlaylistImport.neighbors(of: URL(string: "https://example.com/a.mkv")!), [URL(string: "https://example.com/a.mkv")!])
        let ghost = URL(fileURLWithPath: "/Volumes/NotMounted-\(UUID().uuidString)/a.mkv")
        XCTAssertEqual(PlaylistImport.neighbors(of: ghost), [ghost])
    }

    func testAutoQueueFillsTheListAfterOpeningOneFile() async throws {
        let (_, files) = try makeFolder(["Episode 1.mkv", "Episode 2.mkv", "Episode 3.mkv"])
        let model = PlayerModel(preferences: makePrefs())
        model.open(files[0], autoplay: false)
        XCTAssertEqual(model.playlist.items, [files[0]])          // nothing is read on the calling thread
        for _ in 0..<100 where model.playlist.count < 3 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), ["Episode 1.mkv", "Episode 2.mkv", "Episode 3.mkv"])
        XCTAssertTrue(model.playlist.isAutoQueued)
        XCTAssertFalse(model.playlist.isExplicit)
        XCTAssertEqual(model.playlist.current, files[0])
        model.shutdown()
    }

    func testAutoQueueRespectsTheSetting() async throws {
        let (_, files) = try makeFolder(["Episode 1.mkv", "Episode 2.mkv"])
        let prefs = makePrefs()
        XCTAssertTrue(prefs.queueNextEpisodes)
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        model.open(files[0], autoplay: false)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.playlist.items, [files[0]])
        XCTAssertFalse(model.playlist.isAutoQueued)
        model.shutdown()
    }

    func testAutoQueueIgnoresAnAnswerForAFileThatIsNoLongerOpen() throws {
        let model = PlayerModel(preferences: makePrefs())
        model.open(url("a"), autoplay: false)
        let stale = model.loadGeneration - 1
        model.applyQueued([url("a"), url("b")], for: url("a"), generation: stale)
        XCTAssertEqual(model.playlist.items, [url("a")])
        model.applyQueued([url("a"), url("b")], for: url("a"), generation: model.loadGeneration)
        XCTAssertEqual(model.playlist.count, 2)
        model.shutdown()
    }

    func testFolderExpansionKeepsOnlyPlayableFilesInNaturalOrder() throws {
        let (folder, files) = try makeFolder(["B/Part 10.mp4", "B/Part 2.mp4", "A/readme.txt", "A/Intro.mkv", ".hidden.mp4", "song.mp3", "poster.png"])
        let expanded = PlaylistImport.expand([folder, files[5]])
        let names = expanded.map(\.lastPathComponent)
        XCTAssertEqual(names, ["Intro.mkv", "Part 2.mp4", "Part 10.mp4", "song.mp3"])
        XCTAssertEqual(PlaylistImport.expand([files[5], files[5]]).count, 1)
        XCTAssertEqual(PlaylistImport.expand([URL(string: "https://example.com/x.m3u8")!]).count, 1)
    }

    func testDroppingFilesAddsThemAtThePosition() {
        let model = PlayerModel(preferences: makePrefs())
        model.open(url("e1"), playlist: .explicit(urls(3)), autoplay: false)
        model.insertIntoPlaylist([url("n1"), url("n2")], at: 1)
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), ["e1.mkv", "n1.mkv", "n2.mkv", "e2.mkv", "e3.mkv"])
        XCTAssertEqual(model.listPanel.selection, [url("n1"), url("n2")])
        XCTAssertTrue(model.playlist.isExplicit)
        model.insertIntoPlaylist([url("n1")], at: nil)                    // already there
        XCTAssertEqual(model.playlist.count, 5)
        model.shutdown()
    }

    // MARK: Model actions

    func testRemovingThePlayingItemAdvancesTheModel() {
        let model = PlayerModel(preferences: makePrefs())
        model.open(url("e1"), playlist: .explicit(urls(3)), autoplay: false)
        model.removeFromPlaylist([url("e1")])
        XCTAssertEqual(model.url, url("e2"))
        XCTAssertEqual(model.playlist.items, [url("e2"), url("e3")])
        model.removeFromPlaylist([url("e3")])
        XCTAssertEqual(model.url, url("e2"))
        model.removeFromPlaylist([url("e2")])
        XCTAssertNil(model.url)
        XCTAssertEqual(model.status, .empty)
        XCTAssertTrue(model.playlist.items.isEmpty)
        model.shutdown()
    }

    func testRemovingOtherItemsLeavesPlaybackAlone() {
        let model = PlayerModel(preferences: makePrefs())
        model.open(url("e2"), playlist: .explicit(urls(4)), autoplay: false)
        let generation = model.loadGeneration
        model.listPanel.selection = [url("e1"), url("e3")]
        model.removeFromPlaylist(model.listPanel.selection)
        XCTAssertEqual(model.url, url("e2"))
        XCTAssertEqual(model.loadGeneration, generation)
        XCTAssertTrue(model.listPanel.selection.isEmpty)
        model.shutdown()
    }

    func testOpeningAnotherFileKeepsShuffleAndRepeat() {
        let model = PlayerModel(preferences: makePrefs())
        model.open(url("a"), playlist: .explicit([url("a"), url("b"), url("c")]), autoplay: false)
        model.toggleShuffle()
        model.cycleRepeat()
        model.open(url("z"), playlist: .explicit([url("z"), url("y")]), autoplay: false)
        XCTAssertTrue(model.playlist.isShuffled)
        XCTAssertEqual(model.playlist.repeatMode, .all)
        XCTAssertEqual(model.playlist.shuffleQueue, [url("y")])
        model.shutdown()
    }

    func testClearPlaylistKeepsTheOpenFile() {
        let model = PlayerModel(preferences: makePrefs())
        model.clearPlaylist()
        XCTAssertTrue(model.playlist.items.isEmpty)
        model.open(url("e1"), playlist: .explicit(urls(3)), autoplay: false)
        model.clearPlaylist()
        XCTAssertEqual(model.playlist.items, [url("e1")])
        model.shutdown()
    }

    // MARK: Persistence

    func testSavedPlaylistRoundTripsAsPlainPaths() throws {
        let (_, files) = try makeFolder(["a.mkv", "b.mkv", "c.mkv"])
        var list = Playlist.explicit(files)
        list.jump(to: files[1])
        let data = try XCTUnwrap(PlaylistStore.encode(list))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["paths"] as? [String], files.map(\.path))       // plain paths, not file:// URLs
        let restored = try XCTUnwrap(PlaylistStore.decode(data))
        XCTAssertEqual(restored.items.map(\.path), files.map(\.path))
        XCTAssertEqual(restored.current?.path, files[1].path)
        XCTAssertTrue(restored.isExplicit)
    }

    func testRestoreDropsMissingFilesAndRejectsGarbage() throws {
        let (_, files) = try makeFolder(["a.mkv", "b.mkv"])
        let ghost = URL(fileURLWithPath: "/Volumes/Gone/ghost.mkv")
        var list = Playlist.explicit([files[0], ghost, files[1]])
        list.jump(to: ghost)
        let restored = try XCTUnwrap(PlaylistStore.decode(try XCTUnwrap(PlaylistStore.encode(list))))
        XCTAssertEqual(restored.items.map(\.path), files.map(\.path))
        XCTAssertEqual(restored.index, 0)                                   // the missing current file falls back to the first
        XCTAssertNil(PlaylistStore.decode(Data("not json".utf8)))
        let relative = try JSONSerialization.data(withJSONObject: ["paths": ["../etc/passwd", "relative.mkv"], "index": 0])
        XCTAssertNil(PlaylistStore.decode(relative, exists: { _ in true }))
        let gone = try XCTUnwrap(PlaylistStore.encode(list))
        XCTAssertNil(PlaylistStore.decode(gone, exists: { _ in false }))
    }

    func testOnlyRealPlaylistsOfLocalFilesAreSaved() {
        XCTAssertNil(PlaylistStore.encode(Playlist.single(url("a"), siblings: [url("a"), url("b")])))
        XCTAssertNil(PlaylistStore.encode(Playlist.explicit([url("a")])))
        XCTAssertNil(PlaylistStore.encode(Playlist.explicit([url("a"), URL(string: "https://example.com/b.mkv")!])))
        XCTAssertNotNil(PlaylistStore.encode(Playlist.explicit([url("a"), url("b")])))
    }

    func testModelSavesAndRestoresThroughPreferences() async throws {
        let (_, files) = try makeFolder(["a.mkv", "b.mkv"])
        let prefs = makePrefs()
        let first = PlayerModel(preferences: prefs)
        first.open(files[0], playlist: .explicit(files), autoplay: false)
        first.shutdown()
        XCTAssertNotNil(prefs.savedPlaylistData)
        let second = PlayerModel(preferences: prefs)
        second.restoreSavedPlaylist()
        for _ in 0..<100 where second.playlist.items.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(second.playlist.items.map(\.path), files.map(\.path))
        XCTAssertNil(second.url)
        // A model that already opened something is not overwritten.
        let busy = PlayerModel(preferences: prefs)
        busy.open(files[1], autoplay: false)
        busy.restoreSavedPlaylist()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(busy.url, files[1])
        XCTAssertTrue(busy.playlist.items.contains(files[1]))
        busy.shutdown()
    }

    // MARK: Row text

    func testRowTitlesAndPlaces() {
        XCTAssertEqual(PlaylistRow.title(for: URL(fileURLWithPath: "/m/Show S01E02.final.mkv")), "Show S01E02.final")
        XCTAssertEqual(PlaylistRow.title(for: URL(string: "https://example.com/")!), "example.com")
        XCTAssertEqual(PlaylistRow.place(of: URL(fileURLWithPath: "/m/Season 1/a.mkv")), "Season 1")
        XCTAssertEqual(PlaylistRow.place(of: URL(string: "https://example.com/a.m3u8")!), "example.com")
    }
}
