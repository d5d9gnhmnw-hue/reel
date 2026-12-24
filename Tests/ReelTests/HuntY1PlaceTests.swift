import XCTest
@testable import Reel

/// Lane Y1: what is remembered.
final class HuntY1PlaceTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y1place")
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// Left in the middle, then another file is opened.
    @MainActor
    private func placeAfterLeaving(_ url: URL, at place: Double) throws -> Double? {
        let preferences = Y1.preferences()
        let model = Y1.model(preferences)
        defer { model.close() }
        let other = try Y1.sound("other-\(url.lastPathComponent).flac", seconds: 30, in: scratch)
        model.open(url)
        XCTAssertTrue(Y1.ready(model, url))
        model.pause()
        model.seek(to: place)
        Y1.spin(20) { abs(model.currentTime - place) < 1 }
        model.open(other)
        XCTAssertTrue(Y1.ready(model, other))
        return preferences.savedPosition(for: url)
    }

    @MainActor
    func testASongKeepsNoPlaceAndABookDoes() throws {
        XCTAssertNil(try placeAfterLeaving(try Y1.sound("song.mp3", seconds: 120, in: scratch), at: 50), "a song starts from the beginning")
        XCTAssertNil(try placeAfterLeaving(try Y1.sound("song.flac", seconds: 120, in: scratch), at: 50))
        XCTAssertNotNil(try placeAfterLeaving(try Y1.sound("book.m4b", seconds: 120, in: scratch), at: 50), "a book keeps its place")
        XCTAssertNotNil(try placeAfterLeaving(try Y1.sound("talk.mp3", seconds: 120, genre: "Podcast", in: scratch), at: 50), "a podcast keeps its place")
        XCTAssertNotNil(try placeAfterLeaving(try Y1.sound("mix.mp3", seconds: 1500, in: scratch), at: 50), "a long mix keeps its place")
    }

    /// A place an older version stored for a song is left where it is, and not applied.
    @MainActor
    func testAPlaceStoredForASongIsNotApplied() throws {
        let song = try Y1.sound("song.mp3", seconds: 120, in: scratch)
        let preferences = Y1.preferences()
        preferences.savePosition(60, for: song, duration: 120)
        let model = Y1.model(preferences)
        defer { model.close() }
        model.open(song)
        XCTAssertTrue(Y1.ready(model, song))
        Y1.spin(20) { model.currentTime > 0.3 }
        XCTAssertLessThan(model.currentTime, 30, "started in the middle")
        XCTAssertNil(model.gaplessResumePosition(for: song, info: try XCTUnwrap(model.info)), "nor at a join")
        model.pause()
        XCTAssertEqual(preferences.savedPosition(for: song), 60, "what was stored is not deleted")
    }

    func testSongsAreNoContinueWatchingCards() {
        func url(_ name: String) -> URL { URL(fileURLWithPath: "/media/\(name)") }
        let points = [url("song.mp3"), url("track.flac"), url("book.m4b"), url("mix.mp3"), url("film.mkv"), url("clip.mp4")].map { (url: $0, position: 100.0) }
        let items = ContinueWatching.items(points: points, duration: { $0.lastPathComponent == "mix.mp3" ? 3000 : 240 }, exists: { _ in true }, hidden: { _, _ in false })
        XCTAssertEqual(items.map(\.url.lastPathComponent), ["book.m4b", "mix.mp3", "film.mkv", "clip.mp4"])
    }

    // MARK: Sound that is longer than its file states


    @MainActor
    func testASoundFileThatGrowsPastTwentyMinutesKeepsItsPlace() throws {
        let whole = scratch.appendingPathComponent("whole.mp3")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=330:sample_rate=22050", "-t", "1700", "-c:a", "libmp3lame", "-b:a", "32k", "-write_xing", "0", "-id3v2_version", "0", "-y", whole.path])
        let data = try Data(contentsOf: whole)
        let growing = scratch.appendingPathComponent("show.mp3")
        let first = data.count * 300 / 1700, step = data.count * 14 / 1700
        try data.prefix(first).write(to: growing)
        let handle = try FileHandle(forWritingTo: growing)
        try handle.seekToEnd()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var at = first
            while at < data.count { Thread.sleep(forTimeInterval: 0.1); let end = min(data.count, at + step); try? handle.write(contentsOf: data.subdata(in: at..<end)); at = end }
            try? handle.close()
            done.signal()
        }
        let preferences = Y1.preferences()
        let model = Y1.model(preferences)
        defer { model.close() }
        model.open(growing)
        XCTAssertTrue(Y1.ready(model, growing))
        model.play()
        Y1.spin(60) { done.wait(timeout: .now()) == .success }
        Y1.spin(10) { model.duration > 1400 }
        model.seek(to: 1300)
        Y1.spin(20) { model.isPlaying && model.currentTime > 1301 }
        model.pause()
        Y1.spin(1)
        XCTAssertNotNil(preferences.savedPosition(for: growing), "a sound recording of \(model.duration) s keeps no place")
    }

    /// Two radio recordings of 12 minutes joined into one file, each with a clock of its own that begins at the same place: 24 minutes, 12 by its own words.
    @MainActor
    func testAJoinedSoundRecordingKeepsItsPlace() throws {
        let part = scratch.appendingPathComponent("part.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "720", "-c:a", "mp2", "-b:a", "32k", "-ac", "1", "-y", part.path])
        let joined = scratch.appendingPathComponent("radio.ts")
        try (try Data(contentsOf: part) + Data(contentsOf: part)).write(to: joined)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: joined.path)
        let preferences = Y1.preferences()
        let model = Y1.model(preferences)
        defer { model.close() }
        model.open(joined)
        XCTAssertTrue(Y1.ready(model, joined))
        Y1.spin(20) { model.duration > 1300 }
        model.play()
        model.seek(to: 1000)
        Y1.spin(20) { model.isPlaying && model.currentTime > 1000.5 }
        model.pause()
        Y1.spin(1)
        XCTAssertNotNil(preferences.savedPosition(for: joined), "a sound recording of \(model.duration) s keeps no place")
    }

    /// The same joined recording opened again with a stored place, once with its map read at once and once read behind the player.
    @MainActor
    func testAJoinedSoundRecordingOpensAtItsPlace() throws {
        let part = scratch.appendingPathComponent("part.ts"), joined = scratch.appendingPathComponent("radio2.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=sample_rate=48000", "-t", "720", "-c:a", "mp2", "-b:a", "32k", "-ac", "1", "-y", part.path])
        try (try Data(contentsOf: part) + Data(contentsOf: part)).write(to: joined)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: joined.path)
        for limit in [Int64(8 << 20), 0] {
            let usual = TimelineMap.synchronousLimit
            TimelineMap.synchronousLimit = limit
            defer { TimelineMap.synchronousLimit = usual }
            let preferences = Y1.preferences()
            preferences.savePosition(1000, for: joined, duration: 1439)
            let model = Y1.model(preferences)
            defer { model.close() }
            model.open(joined)
            XCTAssertTrue(Y1.ready(model, joined))
            Y1.spin(20) { model.currentTime > 1000 }
            XCTAssertGreaterThan(model.currentTime, 999)
        }
    }

    // MARK: A saved list with entries on a disk that is away

    @MainActor
    func testPlayingAnEntryKeepsTheEntriesOfAMissingDisk() throws {
        let there = try (1...2).map { try Y1.sound("t\($0).flac", seconds: 5, in: scratch) }
        let away = ["/Volumes/y1-not-connected/a.flac", "/Volumes/y1-not-connected/b.flac"]
        struct Saved: Codable { var paths: [String]; var index: Int }
        let full = try JSONEncoder().encode(Saved(paths: [there[0].path, away[0], there[1].path, away[1]], index: 0))
        let preferences = Y1.preferences()
        preferences.savedPlaylistData = full
        let model = Y1.model(preferences)
        defer { model.close() }
        model.applyRestored(PlaylistStore.decode(full))
        XCTAssertEqual(model.playlist.items.count, 2)
        func saved() throws -> Saved { try JSONDecoder().decode(Saved.self, from: try XCTUnwrap(preferences.savedPlaylistData)) }
        // An entry is played.
        var list = model.playlist
        list.jump(to: list.items[1])
        model.playlist = list
        XCTAssertEqual(try saved().paths, [there[0].path, away[0], there[1].path, away[1]])
        XCTAssertEqual(try saved().index, 2, "and the place in the list is the new one")
        // The person changes the list: it is saved as it is shown, from then on.
        list = model.playlist
        list.insert([try Y1.sound("t3.flac", seconds: 5, in: scratch)], at: 2)
        list.isExplicit = true
        model.playlist = list
        XCTAssertEqual(try saved().paths.count, 3)
        model.playlist = PlaylistStore.decode(full)!
        XCTAssertEqual(try saved().paths.count, 2)
    }

    // MARK: The clock set back

    /// The five places that space work apart must count on a clock that cannot be set back (a set-back cannot be made here, so the source is read).
    func testTheSpacingClocksCannotBeSetBack() throws {
        let sources = X5.root.appendingPathComponent("Sources/Reel")
        for (file, stamp) in [("Player/PlayerModel+Loop.swift", "lastJump"), ("Shift/PlayerModel+LiveTimeline.swift", "lastTimelineRefresh"), ("Player/PlayerModel.swift", "lastPlaceSave"),
                              ("Player/PlayerModel.swift", "lastScrubSeek"), ("Player/PlayerModel.swift", "lastNowPlayingUpdate")] {
            let lines = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "\n").filter { $0.contains(stamp) }
            XCTAssertFalse(lines.isEmpty, stamp)
            XCTAssertEqual(lines.filter { $0.contains("Date") }.map { $0.trimmingCharacters(in: .whitespaces) }, [], "\(stamp) is measured on the wall clock")
        }
    }
}
