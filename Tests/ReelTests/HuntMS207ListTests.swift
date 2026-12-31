import AppKit
import MediaPlayer
import XCTest
@testable import Reel

/// Counts what is written for the saved playlist.
private final class CountingDefaults: UserDefaults {
    private let inner = MemoryDefaults()
    private(set) var writes: [(key: String, bytes: Int)] = []
    init() { super.init(suiteName: nil)! }
    override func object(forKey key: String) -> Any? { inner.object(forKey: key) }
    override func data(forKey key: String) -> Data? { inner.data(forKey: key) }
    override func set(_ value: Any?, forKey key: String) { if key.hasPrefix("savedPlaylist") { writes.append((key, (value as? Data)?.count ?? 0)) }; inner.set(value, forKey: key) }
    override func removeObject(forKey key: String) { inner.removeObject(forKey: key) }
    override func register(defaults registrationDictionary: [String: Any]) { inner.register(defaults: registrationDictionary) }
    func forgetWrites() { writes = [] }
}

/// Long lists keep their place; folders give all their songs.
@MainActor
final class HuntMS207ListTests: XCTestCase {
    private func songs(_ count: Int) -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/Volumes/ms207/Artist \($0 % 97)/Album \($0 % 613)/\(String(format: "%05d", $0)) Song \($0 &* 7919 % 10007).flac") }
    }

    /// The saved list comes back whole (up to 5,000) with the song that played.
    func testALongListComesBackWithItsPlace() throws {
        for (count, places) in [(499, [0, 498]), (501, [0, 250, 500]), (1500, [10, 700, 1499]), (5000, [0, 2500, 4999]), (12_000, [0, 6000, 11_999])] {
            let all = songs(count)
            for place in places {
                let prefs = Preferences(defaults: MemoryDefaults()), model = PlayerModel(preferences: prefs)
                var list = Playlist.explicit(all)
                list.index = place
                model.playlist = list
                let short = try XCTUnwrap(prefs.savedPlaylistData)
                let back = try XCTUnwrap(PlaylistStore.decode(short, long: prefs.savedPlaylistLongData, exists: { _ in true }))
                XCTAssertEqual(back.current, all[place], "\(count) at \(place): the place is lost")
                XCTAssertEqual(back.count, min(count, PlaylistImport.maxLongSavedItems), "\(count) at \(place): entries are lost")
            }
        }
    }

    /// Going on through a long list writes the short form only; an older Reel reads 500 entries with the playing one among them.
    func testAChangeOfSongDoesNotRewriteTheLongList() throws {
        let store = CountingDefaults(), prefs = Preferences(defaults: store), model = PlayerModel(preferences: prefs)
        let all = songs(5000)
        var list = Playlist.explicit(all)
        list.index = 2000
        model.playlist = list
        XCTAssertEqual(store.writes.filter { $0.key == "savedPlaylistLong" }.count, 1)
        let longBytes = prefs.savedPlaylistLongData?.count ?? 0
        store.forgetWrites()
        for i in 2001..<2600 { list.index = i; model.playlist = list }
        XCTAssertEqual(store.writes.filter { $0.key == "savedPlaylistLong" }.count, 0)
        let biggest = store.writes.map(\.bytes).max() ?? 0
        XCTAssertLessThan(biggest, 60_000)
        print("MS207 long list of 5000: compressed \(longBytes) bytes, written once; per song \(biggest) bytes")
        // As 2.0.5 reads it: the first 500 of the short form, the place by its index.
        struct Saved: Codable { var paths: [String]; var index: Int }
        let old = try JSONDecoder().decode(Saved.self, from: try XCTUnwrap(prefs.savedPlaylistData))
        XCTAssertEqual(old.paths.count, 500)
        XCTAssertEqual(old.paths[old.index], all[2599].path)
        // The list changes: the long form follows.
        list.remove([all[10]])
        model.playlist = list
        XCTAssertEqual(store.writes.filter { $0.key == "savedPlaylistLong" }.count, 1)
        XCTAssertEqual(PlaylistStore.whole(prefs.savedPlaylistData!, long: prefs.savedPlaylistLongData)?.paths.count, 4999)
    }

    /// An older Reel writes its own list: the long one, which is not of it, is left alone.
    func testAListWrittenByAnOlderReelWins() throws {
        let prefs = Preferences(defaults: MemoryDefaults()), model = PlayerModel(preferences: prefs)
        model.playlist = Playlist.explicit(songs(900))
        struct Saved: Codable { var paths: [String]; var index: Int }
        let older = try JSONEncoder().encode(Saved(paths: ["/a/one.flac", "/a/two.flac"], index: 1))
        let back = try XCTUnwrap(PlaylistStore.decode(older, long: prefs.savedPlaylistLongData, exists: { _ in true }))
        XCTAssertEqual(back.items.map(\.path), ["/a/one.flac", "/a/two.flac"])
        XCTAssertEqual(back.index, 1)
        XCTAssertNotNil(PlaylistStore.decode(prefs.savedPlaylistData!, long: Data("junk".utf8), exists: { _ in true }))
    }

    /// Clearing the list forgets both forms; a short list after a long one too.
    func testClearingForgetsBothForms() {
        let prefs = Preferences(defaults: MemoryDefaults()), model = PlayerModel(preferences: prefs)
        model.playlist = Playlist.explicit(songs(900))
        XCTAssertNotNil(prefs.savedPlaylistLongData)
        model.playlist = Playlist.explicit(songs(10))
        XCTAssertNil(prefs.savedPlaylistLongData)
        model.playlist = Playlist.explicit(songs(900))
        model.clearPlaylist()
        XCTAssertNil(prefs.savedPlaylistData)
        XCTAssertNil(prefs.savedPlaylistLongData)
    }

    /// A restored list with entries whose drive is away keeps them, far down too.
    func testARestoredLongListKeepsWhatIsAway() throws {
        let prefs = Preferences(defaults: MemoryDefaults()), model = PlayerModel(preferences: prefs)
        let all = songs(1800)
        var list = Playlist.explicit(all)
        list.index = 100
        model.playlist = list
        let restored = try XCTUnwrap(PlaylistStore.decode(prefs.savedPlaylistData!, long: prefs.savedPlaylistLongData, exists: { !$0.contains("/Artist 3/") }))
        let other = PlayerModel(preferences: prefs)
        other.applyRestored(restored)
        var next = other.playlist
        next.index = 1500
        other.playlist = next
        let back = try XCTUnwrap(PlaylistStore.decode(prefs.savedPlaylistData!, long: prefs.savedPlaylistLongData, exists: { _ in true }))
        XCTAssertEqual(back.count, 1800)
        XCTAssertEqual(back.current, next.current)
    }

    private func folder(_ count: Int) throws -> URL {
        let place = Fixtures.dir.appendingPathComponent("ms207-folder-\(count)")
        try? FileManager.default.removeItem(at: place)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        for i in 0..<count { FileManager.default.createFile(atPath: place.appendingPathComponent(String(format: "%05d song.wav", i)).path, contents: nil) }
        return place
    }

    func testALargeFolderGivesAllItsSongs() throws {
        let place = try folder(2500)
        defer { try? FileManager.default.removeItem(at: place) }
        XCTAssertEqual(PlaylistImport.expand([place]).count, 2500)
        XCTAssertNil(PlaylistImport.leftOutOfFolders.take(for: PlaylistImport.expand([place])))
    }

    func testTheSentenceForWhatWasLeftOut() {
        XCTAssertEqual(PlaylistImport.sentence(.init(count: 1234, atLeast: false)), "1,234 files were left out: a folder adds 30,000 at most")
        XCTAssertEqual(PlaylistImport.sentence(.init(count: 1, atLeast: false)), "1 file was left out: a folder adds 30,000 at most")
        XCTAssertEqual(PlaylistImport.sentence(.init(count: 20_000, atLeast: true)), "More than 20,000 files were left out: a folder adds 30,000 at most")
    }

    /// Over the limit (30,300 files, about half a minute, so not in the full run: MS207_BIG=1): said on screen, the window stays alive.
    func testAFolderOverTheLimitSaysSo() throws {
        guard ProcessInfo.processInfo.environment["MS207_BIG"] != nil else { return }
        let place = try folder(30_300)
        defer { try? FileManager.default.removeItem(at: place) }
        for drop in [2500, 30_000] {
            let use = drop == 30_000 ? place : try folder(drop)
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.isMuted = true
            defer { model.close(); model.shutdown() }
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertTrue(WindowManager.shared.drop([use], on: model))
            var stood = ProcessInfo.processInfo.systemUptime - start, last = ProcessInfo.processInfo.systemUptime, said: [String] = [], first = 0.0
            while ProcessInfo.processInfo.systemUptime - start < 60, !(model.playlist.count >= min(drop, 30_000) && said.count > 0 || drop < 30_000 && model.playlist.count == drop) {
                RunLoop.current.run(until: Date().addingTimeInterval(0.002))
                let now = ProcessInfo.processInfo.systemUptime
                stood = max(stood, now - last); last = now
                if first == 0, model.url != nil { first = now - start }
                if let text = model.hud?.text, said.last != text { said.append(text) }
            }
            print(String(format: "MS207 folder of %d: %d in the list, first song asked for after %.0f ms, window stood at most %.0f ms, said %@", drop == 30_000 ? 30_300 : drop, model.playlist.count, first * 1000, stood * 1000, "\(said)"))
            XCTAssertEqual(model.playlist.count, min(drop, 30_000))
            if drop == 30_000 { XCTAssertTrue(said.contains("300 files were left out: a folder adds 30,000 at most"), "\(said)") }
        }
    }
}
