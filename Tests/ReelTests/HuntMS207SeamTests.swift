import AVFoundation
import Observation
import XCTest
@testable import Reel

/// Lane MS207: what the cures could break at the seam between two songs, books, and stations that repeat themselves.
@MainActor
final class HuntMS207SeamTests: XCTestCase {
    private var kept = (gapless: true, crossfade: 0.0)
    override func setUp() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg makes the sounds")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        kept = (MusicPreferences.shared.gapless, MusicPreferences.shared.crossfade)
        MusicPreferences.shared.gapless = true; MusicPreferences.shared.crossfade = 0
    }
    override func tearDown() async throws {
        MusicPreferences.shared.gapless = kept.gapless; MusicPreferences.shared.crossfade = kept.crossfade
        SleepTimer.shared.cancel()
    }

    private static let firstLength = 352_811.0 / 44_100
    private func clock(_ room: MU206Room, _ url: URL) -> Double { room.engines.last { $0.url == url }?.engine.currentTime ?? 0 }

    /// Every way a pause comes, a moment before the end; and in the middle of a crossfade.
    func testEveryPauseKeepsTheNextSongStill() throws {
        let ways: [(String, @MainActor (PlayerModel) -> Void)] = [
            ("key", { $0.togglePlayPause() }),
            ("media key", { _ = NowPlayingController.shared.handle(.pause); $0.pause() }),
            ("headphones", { $0.headphonesLost() }),
            ("sleep timer", { $0.pauseForSleep() }),
        ]
        for folder in ["flac", "opus"] {
            for (name, way) in ways {
                for early in name == "key" ? [0.17, 0.05] : [0.12] {
                    // In the full run: the key with the system player, the headphones with Reel's own engine.
                    guard ms207All || (folder == "flac" && name == "key" && early == 0.17) || (folder == "opus" && name == "headphones") else { continue }
                    let songs = try MU206.songs(folder), room = MU206Room(.automatic, tapsSystemPlayer: false)
                    defer { room.end() }
                    room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
                    XCTAssertTrue(room.watch(15) { room.model.isPlaying && room.model.currentTime > 0.1 })
                    room.model.seek(to: 5)
                    room.watch(10) { clock(room, songs[0]) >= Self.firstLength - early }
                    way(room.model)
                    room.watch(1.5)
                    XCTAssertFalse(room.model.isPlaying, "\(folder) \(name) \(early)")
                    XCTAssertLessThan(clock(room, songs[1]), 0.05, "\(folder) \(name) \(early): the next song has begun")
                }
            }
        }
    }

    func testAPauseInTheMiddleOfACrossfade() throws {
        MusicPreferences.shared.crossfade = 3
        for folder in ms207All ? ["flac", "opus"] : ["flac"] {
            let songs = try MU206.songs(folder), room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(20) { room.model.url == songs[1] && room.model.currentTime > 1 })
            room.model.pause()
            room.watch(0.3)
            let at = clock(room, songs[1]), old = clock(room, songs[0])
            room.watch(1.5)
            XCTAssertEqual(clock(room, songs[1]), at, accuracy: 0.05, folder)
            XCTAssertEqual(clock(room, songs[0]), old, accuracy: 0.05, "\(folder): the outgoing song plays on")
            XCTAssertTrue(room.model.music.gapless.fades.isEmpty, folder)
        }
    }

    /// "Stop After This" chosen a moment before the end.
    func testStopAfterThisAMomentBeforeTheEnd() throws {
        for folder in ms207All ? ["flac", "opus"] : ["flac"] {
            let songs = try MU206.songs(folder), room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { room.model.isPlaying && room.model.currentTime > 0.1 })
            room.model.seek(to: 5)
            room.watch(10) { clock(room, songs[0]) >= Self.firstLength - 0.15 }
            room.model.toggleStopAfterCurrent()
            room.watch(1.5)
            XCTAssertFalse(room.model.isPlaying, folder)
            XCTAssertEqual(room.model.url, songs[0], folder)
            XCTAssertLessThan(clock(room, songs[1]), 0.25, "\(folder): the next song plays on")
        }
    }

    /// At another speed the system player is told to start only 0.05 s before. A main thread that is busy just then makes the next song
    /// late (a gap), and never cuts off its beginning.
    func testABusyMainThreadAtAnotherSpeedMakesAGapNotACut() throws {
        for busy in ms207All ? [0.12, 0.5] : [0.5] {
            let songs = try MU206.songs("m4aa"), room = MU206Room(.automatic, tapsSystemPlayer: false)
            defer { room.end() }
            room.model.rate = 1.5
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { room.model.music.gapless.scheduledHost != nil })
            let start = try XCTUnwrap(room.model.music.gapless.scheduledHost).seconds
            room.watch(3) { MU206.host >= start - 0.09 }
            Thread.sleep(forTimeInterval: busy)
            XCTAssertTrue(room.watch(10) { room.model.url == songs[1] && room.model.currentTime > 1.2 }, "\(busy): it does not go on")
            let b = try XCTUnwrap(room.track(of: songs[1])), zero = try XCTUnwrap(b.hostTime(of: 1)) - 1 / 1.5
            // Told a moment in the past the system player plays from where the song would be by now: what lies before is never heard.
            XCTAssertGreaterThan(zero, start + max(-0.02, busy - 0.25), "\(busy): the beginning is cut off")
            XCTAssertLessThan(zero, start + busy + 0.5, "\(busy)")
            print(String(format: "MS207 busy %.2f s: the next song starts %.0f ms late", busy, (zero - start) * 1000))
        }
    }

    /// Normalize Volume switched off, or on, while the next song is already open.
    func testNormalizeVolumeSwitchedWhileTheNextSongWaits() throws {
        for (on, mode) in [(false, EngineSelector.Mode.extended), (true, .extended), (false, .automatic), (true, .automatic)].prefix(ms207All ? 4 : 1) {
            let songs = try MU206.songs("loudtag"), room = MU206Room(mode, tapsSystemPlayer: false) { $0.audio.normalizeVolume = !on }
            defer { room.end() }
            room.model.open(songs[0], playlist: .explicit(songs), autoplay: true)
            XCTAssertTrue(room.watch(15) { room.model.music.gapless.prepared != nil }, "\(mode)")
            room.model.preferences.audio.normalizeVolume = on
            XCTAssertTrue(room.watch(15) { room.model.url == songs[1] && room.model.currentTime > 0.5 })
            let stage = try XCTUnwrap(room.model.engine as? any AudioStageEngine).enhancementBox.stage
            let gain = stage.reachedNormalization?.gainDB ?? 0
            if on { XCTAssertLessThan(gain, -5, "\(mode): no level") } else { XCTAssertEqual(gain, 0, accuracy: 0.01, "\(mode): the next song starts turned down with the switch off") }
        }
    }

    /// The level is never waited for longer than asked: a slow measurement, a file that cannot be read, a scan that is stopped.
    func testTheLevelIsNeverWaitedForLongerThanAsked() async throws {
        let good = Fixtures.dir.appendingPathComponent("ms207-tone.flac")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=8", "-c:a", "flac", "-y", good.path])
        let info = try MediaProbe.open(good).info
        func ask(_ url: URL, _ seconds: Double, cancelled: Bool = false) async -> (AudioStageCoordinator.Level?, Double) {
            let token = IOInterruptToken()
            if cancelled { token.cancel() }
            let start = Date()
            let level = await AudioStageCoordinator.LevelQuestion(url: url, mode: .track).answer(for: info, within: seconds, interrupt: token)
            return (level, Date().timeIntervalSince(start))
        }
        AudioStageCoordinator.LevelQuestion.slowScanForTests = 8
        let slow = await ask(good, 0.5)
        AudioStageCoordinator.LevelQuestion.slowScanForTests = 0
        XCTAssertNil(slow.0)
        XCTAssertLessThan(slow.1, 2)
        let missing = await ask(Fixtures.dir.appendingPathComponent("ms207-not-there.flac"), 5)
        XCTAssertNil(missing.0)
        XCTAssertLessThan(missing.1, 2)
        let none = await ask(good, 0)
        XCTAssertNil(none.0, "no time to spare: not measured")
        let stopped = await ask(good, 5, cancelled: true)
        XCTAssertNil(stopped.0)
        let fine = await ask(good, 5)
        XCTAssertNotNil(fine.0?.evidence.estimate)
    }

    /// A slow drive: opening the next song uses up the time that was to spare, so its level is not waited for on top.
    func testASlowDriveDoesNotMakeTheNextSongLateForItsLevel() throws {
        let songs = (0..<2).map { Fixtures.dir.appendingPathComponent("ms207-drive-\($0).flac") }
        for url in songs { try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=9", "-c:a", "flac", "-y", url.path]) }
        PlayerModel.slowOpenForTests = 6
        AudioStageCoordinator.LevelQuestion.slowScanForTests = 12
        defer { PlayerModel.slowOpenForTests = 0; AudioStageCoordinator.LevelQuestion.slowScanForTests = 0 }
        let room = MU206Room(.automatic, tapsSystemPlayer: false) { $0.audio.normalizeVolume = true; $0.rememberTracks = false }, m = room.model
        defer { room.end() }
        m.open(songs[0], playlist: .explicit(songs), autoplay: true)
        XCTAssertTrue(room.watch(15) { m.isPlaying && m.currentTime > 0.1 })
        room.watch(12) { m.music.gapless.prepared != nil || m.currentTime > 8.5 || m.url == songs[1] }
        XCTAssertNotNil(m.music.gapless.prepared, "the next song is not ready \(9 - m.currentTime) s before the end")
    }

    /// A quiet song with one loud click, turned up: nothing above full scale, from the first sound.
    func testAQuietSongTurnedUpStaysBelowFullScale() throws {
        let songs = (0..<2).map { Fixtures.dir.appendingPathComponent("ms207-quiet-\($0).flac") }
        for url in songs { try X5.ffmpeg(["-f", "lavfi", "-i", "aevalsrc='if(between(t,0.3,0.3003),0.9,0.02*sin(2*PI*330*t))':s=44100:d=6", "-ac", "2", "-c:a", "flac", "-y", url.path]) }
        let room = MU206Room(.extended, tapsSystemPlayer: false) { $0.audio.normalizeVolume = true }
        defer { room.end() }
        XCTAssertTrue(room.play(songs, through: 1))
        let track = try XCTUnwrap(room.track(of: songs[1]))
        let samples = track.samples(0, 1.5)
        let gain = (room.model.engine as? any AudioStageEngine)?.enhancementBox.stage.reachedNormalization?.gainDB ?? 0
        XCTAssertGreaterThan(gain, 3)
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 0, 1)
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.3)
    }

    /// The speed of a book is the book's: also when changed by hand, for a film, for the next book, and against a series' own speed.
    func testTheSpeedAfterABook() throws {
        let books = (0..<2).map { Fixtures.dir.appendingPathComponent("ms207-book\($0).m4b") }
        for u in books { try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=30:sample_rate=16000", "-c:a", "aac", "-b:a", "16k", "-f", "mp4", "-y", u.path]) }
        let song = Fixtures.dir.appendingPathComponent("ms207-song.flac")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=d=30", "-c:a", "flac", "-y", song.path])
        let film = Fixtures.dir.appendingPathComponent("ms207-film.mp4")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=30", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-y", film.path])
        let room = MU206Room(.automatic, tapsSystemPlayer: false)
        defer { room.end() }
        func play(_ url: URL) { room.model.open(url); XCTAssertTrue(room.watch(10) { room.model.url == url && room.model.status == .ready && room.model.isPlaying }); room.watch(0.2) }
        play(books[0])
        room.model.rate = 1.5
        play(song)
        XCTAssertEqual(room.model.rate, 1, "the song plays at the book's speed")
        play(books[0])
        XCTAssertEqual(room.model.rate, 1.5, "the book lost its speed")
        room.model.rate = 2   // changed by hand while the book plays: the book's own
        play(film)
        XCTAssertEqual(room.model.rate, 1, "the film plays at the book's speed")
        play(books[0])
        XCTAssertEqual(room.model.rate, 2)
        play(books[1])
        play(song)
        XCTAssertEqual(room.model.rate, 1, "after two books in a row")
        play(books[0])
        room.model.close()
        play(film)
        XCTAssertEqual(room.model.rate, 1, "a book closed, the window used for a film")
        room.model.rate = 1.25
        play(song)
        XCTAssertEqual(room.model.rate, 1.25, "a speed chosen for songs stays")
    }

    /// A station that sends the same title every second redraws nothing for it.
    func testTheSameTitleEverySecondRedrawsNothing() throws {
        let server = try StubServer()
        defer { server.stop() }
        let file = Fixtures.dir.appendingPathComponent("ms207-station.mp3")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=duration=30", "-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", "-id3v2_version", "0", "-y", file.path])
        let data = try Data(contentsOf: file)
        server.route("/same") { _, connection in
            defer { connection.close() }
            guard connection.send("ICY 200 OK\r\nContent-Type: audio/mpeg\r\nicy-name: Stand-in FM\r\nicy-metaint: 16000\r\n\r\n") else { return }
            var at = 0
            while at + 16_000 <= data.count {
                let text = Data("StreamTitle='Band A - Song A';".utf8), blocks = (text.count + 15) / 16
                var piece = Data(data[at..<(at + 16_000)])
                piece.append(UInt8(blocks)); piece.append(text); piece.append(Data(repeating: 0, count: blocks * 16 - text.count))
                guard connection.send(piece) else { return }
                at += 16_000
                if at > 64_000 { Thread.sleep(forTimeInterval: 1) }
            }
        }
        let room = MU206Room(.automatic, tapsSystemPlayer: false), m = room.model
        defer { room.end() }
        m.open(server.base("/same"))
        XCTAssertTrue(room.watch(10) { m.currentTime > 1 && m.musicTitle == "Band A - Song A" })
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag(), count = m.stationTitles
        withObservationTracking { _ = m.title; _ = m.stationTitles } onChange: { flag.fired = true }
        room.watch(4)
        XCTAssertEqual(m.stationTitles, count)
        XCTAssertFalse(flag.fired, "the title was told of again")
    }
}
