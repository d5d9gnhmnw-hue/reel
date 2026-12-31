import AVFoundation
import XCTest
@testable import Reel

/// The check of lane MS207: what its cures could leave wrong.
@MainActor
final class HuntMS207CheckTests: XCTestCase {
    private var kept = (gapless: true, crossfade: 0.0, mode: ReplayGainInfo.Mode.track)
    override func setUp() async throws {
        kept = (MusicPreferences.shared.gapless, MusicPreferences.shared.crossfade, MusicPreferences.shared.replayGainMode)
        MusicPreferences.shared.gapless = true; MusicPreferences.shared.crossfade = 0
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        MusicPreferences.shared.gapless = kept.gapless; MusicPreferences.shared.crossfade = kept.crossfade; MusicPreferences.shared.replayGainMode = kept.mode
    }

    /// A station in Ogg as it is sent: one Ogg after the other, about as fast as it is heard.
    private func chain(_ server: StubServer, _ path: String, _ songs: [[String]]) throws {
        var data = Data()
        for (k, tags) in songs.enumerated() {
            let part = Fixtures.dir.appendingPathComponent("chk-ogg-\(k).opus")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=duration=3", "-ac", "2", "-c:a", "libopus", "-b:a", "96k"] + tags.flatMap { ["-metadata", $0] } + ["-serial_offset", "\(k * 7 + 1)", "-y", part.path])
            data += try Data(contentsOf: part)
        }
        let all = data, seconds = Double(songs.count) * 3
        server.route(path) { _, connection in
            defer { connection.close() }
            let began = Date()
            guard connection.send("HTTP/1.1 200 OK\r\nContent-Type: application/ogg\r\nicy-name: Stand-in Ogg\r\nConnection: close\r\n\r\n") else { return }
            var at = 0
            while at < all.count {
                let due = Double(at) / Double(all.count) * seconds - 1.5 - Date().timeIntervalSince(began)
                if due > 0 { Thread.sleep(forTimeInterval: due) }
                let end = min(all.count, at + 1500)
                guard connection.send(Data(all[at..<end])) else { return }
                at = end
            }
        }
    }

    /// The second song of a station in Ogg does not stand on the page with the album, the track number and the year of the first.
    func testTheAlbumOfTheFirstSongDoesNotStayUnderTheNextTitle() throws {
        let server = try StubServer()
        defer { server.stop() }
        try chain(server, "/album.opus", [["title=Song 0", "artist=Band 0", "album=First Album", "track=3", "date=1999"], ["title=Song 1", "artist=Band 1", "album=Second Album", "track=8", "date=2024"]])
        let room = MU206Room(.automatic, tapsSystemPlayer: false), m = room.model
        defer { room.end() }
        m.open(server.base("/album.opus"))
        XCTAssertTrue(room.watch(10) { m.musicTitle.contains("Song 1") && m.currentTime > 0.2 }, m.musicTitle)
        let card = NowPlayingController.info(for: m, artwork: nil)
        XCTAssertNil(card["albumTitle"])
        XCTAssertNotEqual(m.musicAlbum, "First Album", "the page says \(m.musicTitle) with the album of the song before")
        XCTAssertFalse((m.musicDetail ?? "").contains("1999"), m.musicDetail ?? "")
    }

    /// Titles as stations send them: odd characters, very long, none at all.
    func testOddTitles() throws {
        let server = try StubServer()
        defer { server.stop() }
        let long = String(repeating: "Långe Namen 長い名前 ", count: 60)
        try chain(server, "/odd.opus", [["title=It's \"odd\" <b>&amp; \u{202E}rtl\u{202C} 🎻 \u{7}%s %n\\", "artist=Band; A=B"], ["title=\(long)", "artist=X"], ["artist=Only a Band"], ["title=   "], ["title=Last"]])
        let room = MU206Room(.automatic, tapsSystemPlayer: false), m = room.model
        defer { room.end() }
        var seen: [String] = []
        room.onLook = { [unowned room] in let t = room.model.musicTitle; if seen.last != t { seen.append(t) } }
        m.open(server.base("/odd.opus"))
        // (Until the look itself has seen it: the title can change between a look and the question whether to stop.)
        room.watch(20) { seen.last?.contains("Last") == true }
        XCTAssertTrue(seen.contains { $0.contains("🎻") && !$0.contains("\u{7}") })
        XCTAssertTrue(seen.allSatisfy { $0.count <= 201 })
        XCTAssertEqual(seen.last?.contains("Last"), true)
    }

    /// Someone goes back to 2.0.5, plays another list there (ten songs of an album that is in the long list too), and comes back: that list, not the long one.
    func testAnAlbumPlayedInAnOlderReelIsNotTakenForAPieceOfTheLongList() throws {
        let all = (0..<3000).map { URL(fileURLWithPath: "/Volumes/chk/Album \($0 / 10)/\($0).flac") }
        let prefs = Preferences(defaults: MemoryDefaults()), model = PlayerModel(preferences: prefs)
        model.playlist = .explicit(all)
        struct Saved: Codable { var paths: [String]; var index: Int }
        let older = try JSONEncoder().encode(Saved(paths: all[1200..<1210].map(\.path), index: 2))
        let back = try XCTUnwrap(PlaylistStore.decode(older, long: prefs.savedPlaylistLongData, exists: { _ in true }))
        XCTAssertEqual(back.count, 10, "the album of ten songs comes back as a list of \(back.count)")
        XCTAssertEqual(back.current, all[1202])
    }

    private func tone(_ name: String, _ args: [String], seconds: Double = 12) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=\(seconds)"] + args + ["-y", url.path])
        return url
    }

    /// "Carry the speed" on: a book in several files begins at the book's own speed before Reel knows it is one. What follows still gets the speed from before it.
    func testTheSpeedAfterABookWhenSeriesCarryTheirSpeed() throws {
        let books = try (1...2).map { try tone("chk-book/Part \($0).m4b", ["-ar", "16000", "-c:a", "aac", "-b:a", "16k", "-f", "mp4"], seconds: 30) }
        let song = try tone("chk-music/song.flac", ["-c:a", "flac"], seconds: 30)
        let r = MU206Room(.automatic, tapsSystemPlayer: false) { $0.carrySeriesSpeed = true; $0.carrySeriesChoices = true; $0.rememberTracks = true }, m = r.model
        defer { r.end() }
        func play(_ url: URL, list: [URL]? = nil) { m.open(url, playlist: list.map { .explicit($0) }); XCTAssertTrue(r.watch(10) { m.url == url && m.status == .ready && m.isPlaying }); r.watch(0.2) }
        play(books[0], list: books + [song])
        m.rate = 1.5
        play(song)
        XCTAssertEqual(m.rate, 1, "after a book in a list")
        m.openPrevious()   // the second part, as the next one of a list: the series' speed comes first
        XCTAssertTrue(r.watch(10) { m.url == books[1] && m.status == .ready && m.isPlaying }); r.watch(0.2)
        let book = m.rate
        m.openNext()
        XCTAssertTrue(r.watch(10) { m.url == song && m.status == .ready && m.isPlaying }); r.watch(0.2)
        XCTAssertEqual(book, 1.5)
        XCTAssertEqual(m.rate, 1, "the song after the second part plays at the book's speed")
    }

    /// A series has its own speed, another one than the window had before the book: the series' speed counts, and it is not written over.
    func testTheSpeedOfASeriesWinsOverTheOneFromBeforeABook() throws {
        let book = try tone("chk-book/Part 1.m4b", ["-ar", "16000", "-c:a", "aac", "-b:a", "16k", "-f", "mp4"], seconds: 30)
        let song = try tone("chk-music/song.flac", ["-c:a", "flac"], seconds: 30)
        let folder = Fixtures.dir.appendingPathComponent("chk-series")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let episodes = (1...2).map { folder.appendingPathComponent("Show S01E0\($0).mp4") }
        for u in episodes { try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=30", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", u.path]) }
        let r = MU206Room(.automatic, tapsSystemPlayer: false) { $0.carrySeriesSpeed = true; $0.carrySeriesChoices = true; $0.rememberTracks = true }, m = r.model
        defer { r.end() }
        func play(_ url: URL) { m.open(url); XCTAssertTrue(r.watch(10) { m.url == url && m.status == .ready && m.isPlaying }); r.watch(0.2) }
        play(episodes[0]); m.rate = 1.25
        play(song); m.rate = 1
        play(book); m.rate = 2
        play(episodes[1])
        XCTAssertEqual(m.rate, 1.25)
        XCTAssertEqual(m.preferences.seriesChoices(for: episodes[1])?.rate, 1.25)
    }

    /// A measurement that takes longer than there is time is not waited for (a long song, a hundredth of a second).
    func testALevelThatTakesTooLongIsNotWaitedFor() async throws {
        let long = try tone("chk-long.flac", ["-ar", "96000", "-ac", "2", "-c:a", "flac"], seconds: 900)
        defer { try? FileManager.default.removeItem(at: long) }
        let info = try MediaProbe.open(long).info
        let start = Date()
        let level = await AudioStageCoordinator.LevelQuestion(url: long, mode: .track).answer(for: info, within: 0.01, interrupt: IOInterruptToken())
        XCTAssertNil(level, "it was waited for \(Date().timeIntervalSince(start)) s")
    }

    /// "Volume leveling uses" changed from the song's tag to the album's while the next song waits: it begins with the level that is asked for now.
    func testTheKindOfReplayGainChangedWhileTheNextSongWaits() throws {
        let songs = try (0..<2).map { try tone("chk-gain/\($0).flac", ["-c:a", "flac", "-metadata", "REPLAYGAIN_TRACK_GAIN=-12 dB", "-metadata", "REPLAYGAIN_ALBUM_GAIN=-4 dB"], seconds: 7) }
        MusicPreferences.shared.replayGainMode = .track
        let r = MU206Room(.extended, tapsSystemPlayer: false) { $0.audio.normalizeVolume = true }, m = r.model
        defer { r.end() }
        m.open(songs[0], playlist: .explicit(songs), autoplay: true)
        XCTAssertTrue(r.watch(10) { m.music.gapless.prepared != nil })
        r.watch(1)
        MusicPreferences.shared.replayGainMode = .album
        XCTAssertTrue(r.watch(12) { m.url == songs[1] && m.currentTime > 1.5 })
        let stage = try XCTUnwrap(m.engine as? any AudioStageEngine).enhancementBox.stage
        let due = Loudness.gain(target: m.preferences.audio.normalizeTarget, measured: -14), now = stage.reachedNormalization?.gainDB ?? 0
        XCTAssertEqual(now, due, accuracy: 1)
    }

    /// The same with a speed of the song's own series: window and player agree.
    func testTheSongAfterABookWithASpeedOfItsOwn() throws {
        let book = try tone("chk-seam/a.m4b", ["-ar", "44100", "-c:a", "aac", "-b:a", "64k", "-f", "mp4"], seconds: 6), song = try tone("chk-own/b.flac", ["-c:a", "flac"], seconds: 6)
        let r = MU206Room(.automatic, tapsSystemPlayer: false) { $0.carrySeriesSpeed = true; $0.carrySeriesChoices = true; $0.rememberTracks = true }, m = r.model
        defer { r.end() }
        m.open(song)
        XCTAssertTrue(r.watch(10) { m.isPlaying && m.currentTime > 0.1 })
        m.rate = 1.25
        m.open(book, playlist: .explicit([book, song]), autoplay: true)
        XCTAssertTrue(r.watch(10) { m.url == book && m.isPlaying && m.currentTime > 0.1 })
        m.rate = 1.5
        m.music.speedBeforeBook = 1   // another one than the song's own
        XCTAssertTrue(r.watch(10) { m.url == song && m.currentTime > 1 }, "the song stands at \(m.currentTime)")
        XCTAssertEqual(m.rate, m.preferences.seriesChoices(for: song)?.rate.map { Float($0) } ?? 1)
        XCTAssertEqual(m.engine?.rate, m.rate, "the window says \(m.rate)")
    }

    /// A song after a book, from one to the other by itself: it runs at 1x from the start and is not told the book's speed in between. (As built
    /// it stood still for good in 11 of 15 tries at 0.75x, 1.25x and 1.5x: the system player takes two speeds right after a timed start badly.)
    func testTheSongAfterABookBeginsEvenly() throws {
        let book = try tone("chk-seam/a.m4b", ["-ar", "44100", "-c:a", "aac", "-b:a", "64k", "-f", "mp4"], seconds: 6), song = try tone("chk-seam/b.flac", ["-c:a", "flac"], seconds: 6)
        let r = MU206Room(.automatic, tapsSystemPlayer: false), m = r.model
        defer { r.end() }
        m.open(book, playlist: .explicit([book, song]), autoplay: true)
        XCTAssertTrue(r.watch(10) { m.isPlaying && m.currentTime > 0.1 })
        m.rate = 1.5
        XCTAssertTrue(r.watch(10) { m.url == song && m.currentTime > 1 }, "the song stands at \(m.currentTime), the window says it \(m.isPlaying ? "plays" : "is paused")")
        let t = try XCTUnwrap(r.track(of: song))
        XCTAssertEqual(m.rate, 1)
        XCTAssertEqual(t.jumps, "", "the clock of the song stumbles")
    }
}
