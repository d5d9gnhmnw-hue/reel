import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane P8: what its cures must not take away.
@MainActor
final class HuntP8CheckTests: XCTestCase {
    private var writer: Process?
    private var folder: URL?

    override func tearDown() async throws {
        if let writer, writer.isRunning { writer.terminate() }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func ffmpeg(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        p.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        return p
    }

    /// For an English MP4 with English subtitles the system player turns its own "Forced" variant on by itself (nothing shows). That is no stream of the
    /// file: a stream to the TV and Convert must not draw the full subtitles into the picture for it. A track that was chosen is still the right one.
    func testTheForcedVariantTheSystemPlayerTurnsOnIsNotSent() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-forced")
        self.folder = folder
        for l in ["eng", "deu"] { try "1\n00:00:00,500 --> 00:00:11,000\nLine \(l)\n".write(to: folder.appendingPathComponent("\(l).srt"), atomically: true, encoding: .utf8) }
        for languages in [["eng"], ["eng", "deu"], ["deu"]] {
            let film = folder.appendingPathComponent("film-\(languages.joined()).mp4")
            let p = ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"] + languages.flatMap { ["-i", folder.appendingPathComponent("\($0).srt").path] }
                           + ["-map", "0:v", "-map", "1:a"] + languages.indices.flatMap { ["-map", "\($0 + 2):s"] } + P8.film + ["-c:s", "mov_text", "-metadata:s:a:0", "language=eng"]
                           + languages.enumerated().flatMap { ["-metadata:s:s:\($0.offset)", "language=\($0.element)"] } + ["-t", "12", film.path])
            try p.run(); p.waitUntilExit()
            let model = P8.model()
            defer { model.shutdown() }
            await P8.open(film, in: model)
            await P8.wait(6) { model.embeddedSubtitleTracks.filter { !$0.isMachineMade }.count == languages.count * 2 && (model.selectedEmbeddedSubtitleID != nil || languages == ["deu"]) }
            print("P8 tracks \(languages): \(model.embeddedSubtitleTracks.map(\.title)), selected \(model.selectedEmbeddedSubtitleID ?? "none")")
            let info = try XCTUnwrap(model.info)
            for track in model.embeddedSubtitleTracks where track.isForced || track.isMachineMade { XCTAssertNil(model.sourceStreamIndex(forTrackID: track.id, audio: false), track.title) }
            if model.embeddedSubtitleTracks.first(where: { $0.id == model.selectedEmbeddedSubtitleID })?.isForced == true {
                XCTAssertEqual(model.streamPlan(info: info, forceEncode: false, fromDisc: false).burnStreams, [], "nothing shows, so nothing is drawn in (and the picture is sent as it is)")
                XCTAssertNil(model.convertContext(mode: .convert).subtitleStreamIndex)
            }
            for (track, stream) in zip(model.embeddedSubtitleTracks.filter { !$0.isForced && !$0.isMachineMade }, info.subtitleStreams) {
                model.selectSubtitleTrack(track.id)
                await P8.wait(3) { model.selectedEmbeddedSubtitleID == track.id }
                XCTAssertEqual(model.convertContext(mode: .convert).subtitleStreamIndex, stream.index, track.title)
            }
        }
    }

    /// A recording that is still going on is opened again: it goes on at the saved place, and the place is not forgotten.
    func testASavedPlaceInARecordingIsKept() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-place")
        self.folder = folder
        let url = folder.appendingPathComponent("recording.mp4")
        // 40 s are there at once, then one second a second; the picture is busy at first and quiet later, so a guess by bytes is far off.
        let p = ffmpeg(["-readrate", "1", "-readrate_initial_burst", "40", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-readrate", "1", "-readrate_initial_burst", "40", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                        "-vf", "noise=alls=60:allf=t:enable='lt(t,5)'", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "75", "-flush_packets", "1",
                        "-f", "mp4", "-movflags", "frag_keyframe+empty_moov+default_base_moof", url.path])
        try p.run()
        writer = p
        await P8.wait(4) { false }
        XCTAssertTrue(p.isRunning)
        let model = P8.model()
        defer { model.shutdown() }
        model.preferences.savePosition(25, for: url, duration: 40)
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        XCTAssertEqual(model.preferences.savedPosition(for: url), 25)
        XCTAssertGreaterThan(model.duration, 35)
        await P8.wait(8) { model.currentTime > 26 }
        XCTAssertGreaterThan(model.currentTime, 26, "it goes on where it was left, \(model.currentTime) of \(model.duration)")
        XCTAssertLessThan(model.currentTime, 32)
        XCTAssertGreaterThan(model.duration, 38, "and the timeline reaches to what is written")
        XCTAssertTrue(p.isRunning)
    }

    /// A film watched while it is still being downloaded and closed a few seconds behind what is there: it is not finished, so its place is kept.
    func testThePlaceNearTheEndOfADownloadIsKept() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = try X5.scratch("p8-edge")
        self.folder = folder
        let whole = folder.appendingPathComponent(".whole.mp4"), url = folder.appendingPathComponent("download.mp4")
        let p = ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"] + P8.film + ["-t", "60", "-movflags", "+faststart", whole.path])
        try p.run(); p.waitUntilExit()
        let data = try Data(contentsOf: whole), half = data.count / 2, step = data.count / 480
        try data.prefix(half).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        let growing = Task.detached {
            for i in 0..<160 {
                if Task.isCancelled { break }
                try? file.write(contentsOf: data[(half + i * step)..<(half + (i + 1) * step)])
                try? await Task.sleep(for: .milliseconds(250))
            }
            try? file.close()
        }
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        model.seek(to: 24)
        await P8.wait(5) { model.currentTime > 25 }
        XCTAssertGreaterThan(model.currentTime, 25)
        model.saveResumePoint()
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? 0, model.currentTime, accuracy: 1, "at \(model.currentTime) of \(model.duration)")
    }

    /// Writes the rest of a finished film a little at a time, as a recorder or a download does.
    private func grow(_ url: URL, from data: Data, there: Int, perSecond: Int) throws -> Task<Void, Never> {
        try data.prefix(there).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        return Task.detached {
            var at = there
            while at < data.count, !Task.isCancelled {
                let next = min(data.count, at + max(1, perSecond / 5))
                try? file.write(contentsOf: data[at..<next])
                at = next
                try? await Task.sleep(for: .milliseconds(200))
            }
            try? file.close()
        }
    }

    /// A film whose first seconds are far larger than the rest, so nothing can be told of its length from their bytes.
    private func unevenFilm(_ name: String, seconds: Int, flags: String) throws -> Data {
        let folder = try X5.scratch(name)
        self.folder = folder
        let whole = folder.appendingPathComponent(".whole.mp4")
        let p = ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-vf", "noise=alls=60:allf=t:enable='lt(t,8)'", "-c:v", "libx264", "-preset", "ultrafast",
                        "-g", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-t", "\(seconds)", "-movflags", flags, whole.path])
        try p.run(); p.waitUntilExit()
        return try Data(contentsOf: whole)
    }

    /// A jump in a recording that got quieter after its first seconds: it goes to the place, and the timeline is as long as what is written.
    func testAJumpInARecordingGoesToItsPlace() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let data = try unevenFilm("p8-jump", seconds: 120, flags: "frag_keyframe+empty_moov+default_base_moof")
        let url = try XCTUnwrap(folder).appendingPathComponent("recording.mp4")
        let growing = try grow(url, from: data, there: data.count * 9 / 10, perSecond: data.count / 400)
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        await P8.wait(5) { model.currentTime > 2 }
        XCTAssertGreaterThan(model.duration, 80)
        XCTAssertLessThan(model.duration, 122)
        model.seek(to: 78)
        await P8.wait(10) { model.currentTime > 79 }
        XCTAssertGreaterThan(model.currentTime, 79, "of \(model.duration)")
        XCTAssertLessThan(model.currentTime, 84)
    }

    /// The same in a film that is being downloaded: its index says how far the part that is there reaches.
    func testAJumpInADownloadGoesToItsPlace() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let data = try unevenFilm("p8-download", seconds: 600, flags: "+faststart")
        let url = try XCTUnwrap(folder).appendingPathComponent("download.mp4")
        let growing = try grow(url, from: data, there: data.count * 7 / 10, perSecond: data.count / 600)
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        await P8.wait(5) { model.currentTime > 2 }
        let length = model.duration
        XCTAssertLessThan(length, 600, "only what is there can be played")
        XCTAssertGreaterThan(length, 300)
        model.seek(to: length - 20)
        await P8.wait(10) { model.currentTime > length - 19 }
        XCTAssertGreaterThan(model.currentTime, length - 19, "of \(model.duration)")
        XCTAssertLessThan(model.currentTime, length - 12)
        let pictures = model.engine?.statistics().framesDelivered ?? 0
        await P8.wait(5) { (model.engine?.statistics().framesDelivered ?? 0) > pictures + 10 }
        XCTAssertGreaterThan(model.engine?.statistics().framesDelivered ?? 0, pictures + 10, "with pictures")
    }

    /// A film that is still being recorded or downloaded is opened again: the place that was kept a few seconds behind what was there is found again.
    func testAPlaceNearTheEndOfWhatIsThereIsFoundAgain() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        for flags in ["frag_keyframe+empty_moov+default_base_moof", "+faststart"] {
            let data = try unevenFilm("p8-again", seconds: 60, flags: flags)
            let folder = try XCTUnwrap(self.folder), url = folder.appendingPathComponent("film.mp4")
            defer { try? FileManager.default.removeItem(at: folder) }
            let growing = try grow(url, from: data, there: data.count * 9 / 10, perSecond: data.count / 400)
            defer { growing.cancel() }
            let first = P8.model()
            await P8.open(url, in: first)
            await P8.wait(3) { first.currentTime > 1 }
            let place = first.duration - 6
            first.shutdown()
            XCTAssertGreaterThan(place, 20, flags)
            let model = P8.model()
            defer { model.shutdown() }
            model.preferences.savePosition(place, for: url, duration: place + 6)
            await P8.open(url, in: model)
            XCTAssertEqual(model.preferences.savedPosition(for: url), place, flags)
            await P8.wait(5) { model.currentTime > place + 1 }
            XCTAssertGreaterThan(model.currentTime, place, "\(flags): of \(model.duration)")
        }
    }

    /// A slow drive: the look through a long recording at the opening is given up, and the length is only guessed. A place past that guess is not forgotten.
    func testAPlaceIsKeptWhenTheLengthIsOnlyGuessed() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let before = Demuxer.fragmentLookSeconds
        Demuxer.fragmentLookSeconds = 0
        defer { Demuxer.fragmentLookSeconds = before }
        let data = try unevenFilm("p8-guess", seconds: 120, flags: "frag_keyframe+empty_moov+default_base_moof")
        let url = try XCTUnwrap(folder).appendingPathComponent("recording.mp4")
        let growing = try grow(url, from: data, there: data.count * 9 / 10, perSecond: data.count / 400)
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        model.preferences.savePosition(70, for: url, duration: 90)
        await P8.open(url, in: model)
        XCTAssertLessThan(model.duration, 60, "a guess, and a bad one")
        XCTAssertEqual(model.preferences.savedPosition(for: url), 70)
    }

    /// Half an hour of film that is still being recorded: a jump far into it shows its picture in a moment. (It was decoded from its beginning, for minutes.)
    /// The look at the opening is left out here, as if all this had been written since.
    func testAJumpFarIntoALongRecordingShowsItsPicture() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let before = Demuxer.fragmentLookSeconds
        Demuxer.fragmentLookSeconds = 0
        defer { Demuxer.fragmentLookSeconds = before }
        let folder = try X5.scratch("p8-long")
        self.folder = folder
        let ten = folder.appendingPathComponent("ten.mp4"), whole = folder.appendingPathComponent(".whole.mp4"), url = folder.appendingPathComponent("recording.mp4")
        for args in [["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "1M", "-g", "30", "-pix_fmt", "yuv420p",
                      "-c:a", "aac", "-t", "10", ten.path],
                     ["-stream_loop", "179", "-i", ten.path, "-c", "copy", "-movflags", "frag_keyframe+empty_moov+default_base_moof", whole.path]] {
            let p = ffmpeg(args)
            try p.run(); p.waitUntilExit()
        }
        let data = try Data(contentsOf: whole)
        let growing = try grow(url, from: data, there: data.count * 95 / 100, perSecond: data.count / 1800)
        defer { growing.cancel() }
        let model = P8.model()
        defer { model.shutdown() }
        await P8.open(url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        await P8.wait(5) { model.currentTime > 1 }
        let far = min(1500, model.duration - 100)   // (only a guess here, as the look was left out)
        XCTAssertGreaterThan(far, 1000)
        for place in [far, 100, far - 50] {
            model.seek(to: place)
            await P8.wait(1) { false }
            let pictures = model.engine?.statistics().framesDelivered ?? 0, asked = Date()
            await P8.wait(9) { (model.engine?.statistics().framesDelivered ?? 0) > pictures + 10 }
            XCTAssertLessThan(Date().timeIntervalSince(asked), 8, "no picture after the jump to \(place)")
            XCTAssertEqual(model.currentTime, place + 1 + Date().timeIntervalSince(asked), accuracy: 3)
        }
    }
}
