import XCTest
@testable import Reel

/// Lane R, the music leftovers: ReplayGain track and album mode, lyrics that follow the playing time (or stay still), crossfade between
/// songs of different sample rates and channel layouts, and a gapless soak that edits details while it plays.
@MainActor
final class MusicLeftoversTests: XCTestCase {
    // MARK: Helpers

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func poll(_ limit: Double, _ until: () -> Bool) async {
        let deadline = Date().addingTimeInterval(limit)
        while !until(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        return model
    }

    private func ffmpeg(_ args: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private func scratch(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        return Fixtures.dir.appendingPathComponent("r-" + name)
    }

    /// A tone of `seconds`, made once per process.
    private func tone(_ name: String, seconds: Int, rate: Int = 48000, channels: Int = 2, layout: String? = nil, tags: [String: String] = [:], codec: [String] = ["-c:a", "flac"]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let url = try scratch(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args = ["-f", "lavfi", "-i", "sine=frequency=\(300 + 37 * name.count):sample_rate=\(rate):duration=\(seconds)"]
        if let layout { args += ["-af", "aformat=channel_layouts=\(layout)"] } else { args += ["-ac", "\(channels)"] }
        args += codec
        for (key, value) in tags { args += ["-metadata", "\(key)=\(value)"] }
        try reelSkipUnless(try ffmpeg(args + [url.path]), "ffmpeg could not build \(name)")
        return url
    }

    private func withHandOver<T>(gapless: Bool = true, crossfade: Double = 0, _ body: () async throws -> T) async rethrows -> T {
        let music = MusicPreferences.shared
        let saved = (music.gapless, music.crossfade)
        music.gapless = gapless; music.crossfade = crossfade
        defer { music.gapless = saved.0; music.crossfade = saved.1 }
        return try await body()
    }

    // MARK: ReplayGain mode

    func testTheReplayGainModeIsRememberedAndPicksTheTag() {
        let defaults = MemoryDefaults()
        let prefs = MusicPreferences(defaults: defaults)
        XCTAssertEqual(prefs.replayGainMode, .track, "track gain by default")
        prefs.replayGainMode = .album
        XCTAssertEqual(MusicPreferences(defaults: defaults).replayGainMode, .album)
        defaults.set("nonsense", forKey: "music.replayGainMode")
        XCTAssertEqual(MusicPreferences(defaults: defaults).replayGainMode, .track, "an unknown value falls back")
        let gain = ReplayGainInfo(trackGain: -6, trackPeak: 0.5, albumGain: 3, albumPeak: 0.9)
        XCTAssertEqual(gain.gainDB(for: .track), -6)
        XCTAssertEqual(gain.gainDB(for: .album), 3)
        XCTAssertEqual(ReplayGainInfo(trackGain: -2).gainDB(for: .album), -2, "a missing album tag uses the track tag")
        XCTAssertEqual(ReplayGainInfo(albumGain: 4).gainDB(for: .track), 4, "a missing track tag uses the album tag")
        XCTAssertFalse(ReplayGainInfo.Mode.explanation.isEmpty)
        XCTAssertNotEqual(ReplayGainInfo.Mode.track.title, ReplayGainInfo.Mode.album.title)
    }

    func testTheStatisticsRowNamesTheModeAndWhichTagItTakes() async throws {
        let url = try tone("rg.flac", seconds: 3, tags: ["REPLAYGAIN_TRACK_GAIN": "-6.50 dB", "REPLAYGAIN_ALBUM_GAIN": "-3.25 dB", "REPLAYGAIN_TRACK_PEAK": "0.8", "REPLAYGAIN_ALBUM_PEAK": "0.9"])
        let model = makeModel(); defer { model.close() }
        let music = MusicPreferences.shared
        let saved = music.replayGainMode
        defer { music.replayGainMode = saved }
        model.open(url, autoplay: false)
        await poll(15) { model.status == .ready && !model.music.tags.replayGain.isEmpty }
        music.replayGainMode = .track
        var row = try XCTUnwrap(model.musicStatisticsRows.first { $0.0 == "ReplayGain" }?.1)
        XCTAssertTrue(row.contains("track mode takes its tag, -6.5 dB"), row)
        XCTAssertFalse(row.contains("not applied"), "Normalize Volume applies the gain, so the row no longer says nothing is applied: \(row)")
        XCTAssertTrue(row.contains("Normalize Volume"), "the row says where the tag is used: \(row)")
        music.replayGainMode = .album
        row = try XCTUnwrap(model.musicStatisticsRows.first { $0.0 == "ReplayGain" }?.1)
        XCTAssertTrue(row.contains("album mode takes its tag, -3.2"), row)
    }

    /// A tag of +99 dB (a damaged or hand-typed one) must never become a gain of 90,000: the factor is limited to a sane range, with or without a peak tag.
    func testAnAbsurdReplayGainTagCannotBlowUpTheVolume() {
        let loud = ReplayGainInfo(trackGain: 99)
        XCTAssertLessThanOrEqual(try XCTUnwrap(loud.linearGain(for: .track)), pow(10, ReplayGainInfo.maxGainDB / 20) + 1e-9, "a huge gain without a peak tag")
        XCTAssertLessThanOrEqual(try XCTUnwrap(loud.linearGain(for: .track, preventClipping: false)), pow(10, ReplayGainInfo.maxGainDB / 20) + 1e-9)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(ReplayGainInfo(albumGain: -120).linearGain(for: .album)), pow(10, ReplayGainInfo.minGainDB / 20) - 1e-12, "a huge cut")
        XCTAssertEqual(try XCTUnwrap(ReplayGainInfo(trackGain: -6).linearGain(for: .track)), pow(10, -6.0 / 20), accuracy: 1e-9, "an ordinary tag is untouched")
    }

    // MARK: Shuffle whole albums, every round

    func testShuffleWholeAlbumsGroupsEveryRoundNotOnlyTheFirst() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        var urls: [URL] = []
        for album in ["Alpha", "Beta", "Gamma"] {
            for track in 1...3 { urls.append(try tone("album-\(album)-\(track).flac", seconds: 2, tags: ["ALBUM": album, "TRACK": "\(track)", "TITLE": "\(album) \(track)"])) }
        }
        let model = makeModel(); defer { model.close() }
        let music = MusicPreferences.shared
        let saved = (music.shuffleByAlbum, music.gapless)
        music.shuffleByAlbum = true; music.gapless = false
        defer { music.shuffleByAlbum = saved.0; music.gapless = saved.1 }
        model.open(urls[0], playlist: Playlist.explicit(urls), autoplay: false)
        await poll(15) { model.status == .ready }
        model.playlist.repeatMode = .all
        model.playlist.setShuffle(true)
        model.applyAlbumShuffle()
        func albumsInOrder(_ queue: [URL]) -> [String] { queue.map { $0.lastPathComponent.components(separatedBy: "-")[1] } }
        func isGrouped(_ names: [String]) -> Bool {
            var seen = Set<String>(), previous = ""
            for n in names { if n != previous { if seen.contains(n) { return false }; seen.insert(n); previous = n } }
            return true
        }
        XCTAssertTrue(isGrouped(albumsInOrder(model.playlist.shuffleQueue)), "the first round: \(albumsInOrder(model.playlist.shuffleQueue))")
        // Play the first round to its end.
        while !model.playlist.shuffleQueue.isEmpty { model.playlist.advance() }
        XCTAssertTrue(model.playlist.shuffleQueue.isEmpty)
        for round in 2...4 {
            model.prepareNextShuffleRound()
            let queue = model.playlist.shuffleQueue
            XCTAssertEqual(queue.count, urls.count - 1, "round \(round) holds everything but the song playing")
            // The song that plays now belongs to the new round too, so the queue holds the rest of its album first, then whole albums.
            let current = model.playlist.current?.lastPathComponent.components(separatedBy: "-")[1] ?? ""
            let names = albumsInOrder(queue)
            XCTAssertTrue(isGrouped([current] + names), "round \(round): albums stay together: \([current] + names)")
            while !model.playlist.shuffleQueue.isEmpty { model.playlist.advance() }
        }
    }

    // MARK: Lyrics

    private static let synced = "[00:00.50]first line\\n[00:03.00]second line\\n[00:06.00]third line\\n"

    func testSyncedLyricsFollowThePlayingTimeAndAnAudioSeek() async throws {
        let url = try tone("lyr-synced.flac", seconds: 12, tags: ["LYRICS": "[00:00.50]first line\n[00:03.00]second line\n[00:06.00]third line\n"])
        let model = makeModel(); defer { model.close() }
        model.open(url, autoplay: true)
        await poll(15) { model.status == .ready && model.music.lyrics != nil }
        let lyrics = try XCTUnwrap(model.music.lyrics)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(model.music.lyricsSource, "embedded")
        XCTAssertEqual(lyrics.lines.map(\.text), ["first line", "second line", "third line"])
        var seen: [Int] = []
        await poll(10) {
            if let line = lyrics.currentLine(at: model.displayTime), seen.last != line { seen.append(line) }
            return seen.contains(1)
        }
        XCTAssertEqual(Array(seen.prefix(2)), [0, 1], "the highlighted line moves forward with the time (\(seen))")
        model.seek(to: 7)
        await poll(5) { model.currentTime > 6.8 }
        XCTAssertEqual(lyrics.currentLine(at: model.displayTime), 2, "after a seek the line is the one at the new time")
        model.seek(to: 0.2)
        await poll(5) { model.currentTime < 1 }
        XCTAssertNil(lyrics.currentLine(at: 0.2), "before the first line nothing is highlighted")
    }

    func testALyricsFileBesideTheSongIsUsedAndPlainLyricsStayStill() async throws {
        let song = try tone("lyr-side.flac", seconds: 6)
        let lrc = song.deletingPathExtension().appendingPathExtension("lrc")
        try Self.synced.replacingOccurrences(of: "\\n", with: "\n").write(to: lrc, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: lrc) }
        let model = makeModel(); defer { model.close() }
        model.open(song, autoplay: false)
        await poll(15) { model.music.lyrics != nil }
        XCTAssertEqual(model.music.lyricsSource, lrc.lastPathComponent)
        XCTAssertEqual(model.music.lyrics?.isSynced, true)
        let plain = try tone("lyr-plain.flac", seconds: 6, tags: ["LYRICS": "one line\nanother line\n\nlast verse"])
        model.open(plain, autoplay: false)
        await poll(15) { model.url == plain && model.music.lyrics?.isSynced == false }
        let lyrics = try XCTUnwrap(model.music.lyrics)
        XCTAssertFalse(lyrics.isSynced, "no stamps: plain lyrics")
        for t in [0.0, 1, 3, 5.5] { XCTAssertNil(lyrics.currentLine(at: t), "plain lyrics have no current line (\(t) s)") }
        XCTAssertTrue(lyrics.lines.isEmpty)
        XCTAssertEqual(lyrics.plain, "one line\nanother line\n\nlast verse")
        XCTAssertTrue(lyrics.cues().isEmpty, "plain lyrics make no timed subtitle track")
        XCTAssertTrue(model.musicStatisticsRows.contains { $0.0 == "Lyrics" && $0.1.hasSuffix("plain") })
    }

    // MARK: Crossfade between different formats

    func testCrossfadeJoinsSongsOfDifferentRatesAndChannelLayouts() async throws {
        let urls = [
            try tone("xf-44-stereo.flac", seconds: 8, rate: 44100, channels: 2),
            try tone("xf-48-mono.flac", seconds: 8, rate: 48000, channels: 1),
            try tone("xf-96-51.flac", seconds: 8, rate: 96000, layout: "5.1"),
            try tone("xf-22-stereo.flac", seconds: 8, rate: 22050, channels: 2),
        ]
        try await withHandOver(gapless: true, crossfade: 2) {
            let model = makeModel(); defer { model.close() }
            model.open(urls[0], playlist: Playlist.explicit(urls))
            var stopped: [String] = []
            var started = false
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline, !(model.url == urls[3] && model.currentTime > 1.5) {
                try await Task.sleep(for: .milliseconds(25))
                if model.isPlaying { started = true }
                if started, model.status == .ready, !model.isPlaying { stopped.append("\(model.url?.lastPathComponent ?? "-") \(model.currentTime)") }
            }
            XCTAssertEqual(model.url, urls[3], "all three joins happened by themselves")
            XCTAssertEqual(model.music.gapless.joins, 3, "each join was a hand-over")
            XCTAssertEqual(model.music.gapless.lastJoin, "crossfade 2 s")
            XCTAssertEqual(stopped, [], "playback never stopped between songs of different formats")
            XCTAssertLessThan(model.currentTime, 6, "the last song is playing from its start")
        }
    }

    // MARK: The gapless soak with live Edit Details attempts

    /// Plays a repeating playlist with gapless joins and, every few seconds, tries Edit Details on the queued song (refused) and on the playing
    /// song (the file is replaced atomically and playback goes on). `REEL_MUSIC_SOAK_SECONDS` sets how long (the suite runs it for a short while;
    /// the 20-minute run is started by hand), `REEL_MUSIC_SOAK_LOG` names a file that gets one line per event.
    func testGaplessSoakWithEditDetailsOnTheQueuedAndThePlayingSong() async throws {
        let env = ProcessInfo.processInfo.environment
        let seconds = Double(env["REEL_MUSIC_SOAK_SECONDS"] ?? "") ?? 40
        let logURL = env["REEL_MUSIC_SOAK_LOG"].map(URL.init(fileURLWithPath:))
        func log(_ text: String) {
            guard let logURL else { return }
            let line = String(format: "%7.1f ", Date().timeIntervalSince(started)) + text + "\n"
            if let handle = try? FileHandle(forWritingTo: logURL) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
            else { try? line.write(to: logURL, atomically: false, encoding: .utf8) }
        }
        let urls = try (0..<4).map { try tone("soak-\($0).flac", seconds: 6, tags: ["TITLE": "Soak \($0)"]) }
        try await withHandOver(gapless: true, crossfade: 0) {
            let model = makeModel(); defer { model.close() }
            model.playlist.repeatMode = .all
            model.open(urls[0], playlist: Playlist.explicit(urls))
            started = Date()
            log("start, \(Int(seconds)) s")
            var queuedRefused = 0, playingEdited = 0, edits = 0, failures: [String] = []
            var nextAttempt = 8.0
            var stoppedMoments: [String] = []
            var sawPlaying = false
            var lastEditEnd = Date.distantPast
            while Date().timeIntervalSince(started) < seconds {
                try await Task.sleep(for: .milliseconds(50))
                if model.isPlaying { sawPlaying = true }
                let now = Date().timeIntervalSince(started)
                if sawPlaying, model.status == .ready, !model.isPlaying, Date().timeIntervalSince(lastEditEnd) > 8 {
                    stoppedMoments.append(String(format: "%.1f %@ at %.2f", now, model.url?.lastPathComponent ?? "-", model.currentTime))
                    log("STOPPED \(stoppedMoments.last!)")
                    model.play()
                }
                guard now >= nextAttempt, let playing = model.url else { continue }
                nextAttempt = now + 7
                // (1) The queued song, once it is open ahead: refused.
                if let queued = model.music.gapless.prepared?.url {
                    if model.detailsEditHeldReason(for: queued) != nil { queuedRefused += 1; log("queued \(queued.lastPathComponent): refused") }
                    else { failures.append("queued \(queued.lastPathComponent) was not refused"); log("FAIL queued not refused") }
                }
                // (2) The playing song: prepared and committed like the sheet does, then reopened at the place it was.
                guard model.detailsEditHeldReason(for: playing) == nil, model.currentTime < 3.5 else { continue }
                model.detailsEditingURL = playing
                let title = "Edited \(edits)"
                do {
                    let before = model.currentTime
                    let prepared = try MetadataWriter.prepare(url: playing, changes: [("title", title)], cover: .keep)
                    try MetadataWriter.commit(prepared)
                    model.detailsEditingURL = nil
                    model.reopenAfterEditing(of: playing)
                    lastEditEnd = Date()
                    edits += 1
                    await poll(10) { model.status == .ready && model.isPlaying }
                    if model.isPlaying { playingEdited += 1 } else { failures.append("playback did not resume after editing \(playing.lastPathComponent)") }
                    let written = MediaDetails.load(playing)?.tag("title")
                    if written != title { failures.append("title on disk is \(written ?? "nil"), expected \(title)") }
                    log(String(format: "playing %@: edited at %.1f s, resumed %@, title on disk %@", playing.lastPathComponent, before, model.isPlaying ? "yes" : "NO", written ?? "nil"))
                } catch {
                    model.detailsEditingURL = nil
                    failures.append("edit failed: \(error)")
                    log("FAIL edit: \(error)")
                }
            }
            let joins = model.music.gapless.joins
            log("end: joins \(joins), queued refused \(queuedRefused), playing edited \(playingEdited), stopped moments \(stoppedMoments.count), failures \(failures.count)")
            XCTAssertEqual(failures, [])
            XCTAssertEqual(stoppedMoments, [], "playback only stopped where an edit reopened the file")
            // Every cycle (7 s) plays one song through to its end, and the join after it is a hand-over, whatever the edit did before.
            XCTAssertGreaterThan(joins, Int(seconds / 7) - 4, "the hand-overs kept coming")
            if seconds >= 30 {
                XCTAssertGreaterThan(queuedRefused, 0, "the queued song was refused at least once")
                XCTAssertGreaterThan(playingEdited, 0, "the playing song was edited at least once")
            }
            XCTAssertTrue(model.isPlaying, "still playing at the end")
        }
    }

    private var started = Date()
}
