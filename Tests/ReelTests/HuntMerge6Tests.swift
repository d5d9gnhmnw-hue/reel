import AppKit
import Network
import XCTest
@testable import Reel

/// The merge check of 1.0.6, opening files: what was asked for while a drive slept is what opens, once, in the right window.
@MainActor
final class HuntMerge6OpenTests: HuntO6Case {
    private let manager = WindowManager.shared

    private func words(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? drive.folder).appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:09,000\nhello\n".write(to: url, atomically: true, encoding: .utf8)
        return SystemAddress.of(url.path)
    }

    private func list(_ films: [URL]) throws -> URL {
        let url = drive.folder.appendingPathComponent("evening.m3u8")
        try ("#EXTM3U\n" + films.map(\.path).joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return SystemAddress.of(url.path)
    }

    private func isShown(_ film: URL) -> Bool { manager.controllers.contains { $0.model.url?.path == film.path && $0.model.status == .ready } }

    // MARK: A playlist file that waits, and something else is asked of its window

    private func listOpens(after second: (PlayerModel) throws -> Void = { _ in }) async throws {
        let song = fixture("tone.flac")
        let explain = manager.explainSubtitleNeedsVideo; defer { manager.explainSubtitleNeedsVideo = explain }
        manager.explainSubtitleNeedsVideo = { _, _ in }
        manager.open([try list([song, fixture("pattern-h264-aac.mp4")])])
        let model = try XCTUnwrap(manager.current)
        XCTAssertNotNil(model.driveWait)
        try second(model)
        await wait(0.3)
        drive.wake()
        await wait(8) { model.playlist.count == 2 && model.status == .ready }
        XCTAssertEqual(model.playlist.count, 2, "the list never opened")
        XCTAssertEqual(model.url, song)
        XCTAssertEqual(model.status, .ready)
    }

    func testAWaitingListOpensAlone() async throws { try await listOpens() }

    func testAWaitingListOpensAfterSubtitlesWereDropped() async throws {
        let other = try words("other.srt")
        try await listOpens { XCTAssertTrue(manager.drop([other], on: $0)) }
    }

    func testAWaitingListOpensAfterAPathFromTheClipboard() async throws {
        let text = try words("notes.txt")
        try await listOpens { _ in manager.openFromClipboard(text: text.path) }
    }

    func testAWaitingListAndASongFromTheClipboardBothOpen() async throws {
        let song = try drive.put("tone.flac", as: "song.flac")
        manager.open([try list([fixture("bands-sdr.mp4"), fixture("pattern-h264-aac.mp4")])])
        manager.openFromClipboard(text: song.path)
        await wait(0.3)
        drive.wake()
        let listIsThere = { self.manager.controllers.contains { $0.model.playlist.count == 2 && $0.model.status == .ready } }
        await wait(8) { listIsThere() && self.isShown(song) }
        XCTAssertTrue(listIsThere(), "the list")
        XCTAssertTrue(isShown(song), "the song")
    }

    /// The drive answers for the list first: the song must not count as called off by a list that Reel only now gets to open.
    func testASongFromTheClipboardOpensThoughTheListIsThereFirst() async throws {
        let song = try drive.put("tone.flac", as: "song.flac")
        let look = DriveQuestions.beforeLook
        DriveQuestions.beforeLook = { look?($0); if $0.lastPathComponent == "song.flac" { Thread.sleep(forTimeInterval: 1) } }
        manager.open([try list([fixture("bands-sdr.mp4"), fixture("pattern-h264-aac.mp4")])])
        manager.openFromClipboard(text: song.path)
        await wait(0.3)
        drive.wake()
        let listIsThere = { self.manager.controllers.contains { $0.model.playlist.count == 2 && $0.model.status == .ready } }
        await wait(12) { listIsThere() && self.isShown(song) }
        XCTAssertTrue(listIsThere(), "the list")
        XCTAssertTrue(isShown(song), "the song")
    }

    func testAnOpenInsideAnotherCountsOnce() {
        let model = model(); defer { model.shutdown() }
        let ticket = model.newOpenRequest()
        model.openingByItself { model.openingByItself { model.open(fixture("bands-sdr.mp4"), autoplay: false) } }
        XCTAssertTrue(model.claimOpenRequest(ticket), "what Reel opened by itself calls nothing off")
        let inside = model.openingByItself { model.open(fixture("bands-sdr.mp4"), autoplay: false); return model.newOpenRequest() }
        XCTAssertTrue(model.claimOpenRequest(inside))
        let older = model.newOpenRequest()
        model.open(fixture("bands-sdr.mp4"), autoplay: false)
        XCTAssertFalse(model.claimOpenRequest(older), "what the viewer opens does")
    }

    // MARK: A place chosen on a disc

    /// Where a title that was left at 0:15 at an earlier visit starts.
    private func start(of title: Int, from other: Int, on name: String, asleep: Bool, _ choose: (PlayerModel) -> Void) async throws -> Double {
        SleepingDrive.noMore()
        drive = try SleepingDrive(asleep: false)
        let disc = try drive.put("disc/" + name)
        let model = model { $0.resumePlayback = true }; defer { model.shutdown() }
        model.open(DiscSelection.url(disc, choosing: other))
        await wait(20) { model.status == .ready && model.isPlaying }
        XCTAssertEqual(model.status, .ready)
        model.preferences.savePosition(15, for: DiscSelection.url(disc, choosing: title), duration: 100)
        if asleep { drive.fallAsleep() }
        choose(model)
        XCTAssertEqual(model.driveWait != nil, asleep)
        await wait(0.3)
        drive.wake()
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.url.flatMap { DiscSelection.choice(from: $0) }?.title, title)
        return model.currentTime
    }

    func testATitleChosenInTheDiscsMenuStartsAtItsBeginning() async throws {
        for asleep in [false, true] {
            for (name, title, other) in [("bluray-basic", 3, 1), ("dvd-menu", 1, 2)] {
                let at = try await start(of: title, from: other, on: name, asleep: asleep) { $0.follow(.title(title, part: 1)) }
                XCTAssertLessThan(at, 3, "\(name), asleep \(asleep): goes on at the place of an earlier visit")
            }
        }
    }

    /// Disc ▸ Titles goes on where the title was left, and did so in 1.0.5: a drive that takes its time changes nothing.
    func testATitleFromTheTitlesMenuGoesOnWhereItWasLeft() async throws {
        for asleep in [false, true] {
            let at = try await start(of: 3, from: 1, on: "bluray-basic", asleep: asleep) { $0.playDiscTitle(3) }
            XCTAssertEqual(at, 15, accuracy: 2, "asleep \(asleep)")
        }
    }

    // MARK: Subtitles alone, and another film is opened before they answer

    private func emptyWindow() -> PlayerModel {
        let model = manager.newWindow().model
        model.isMuted = true
        return model
    }

    /// Film B plays from the Mac's own disk when the subtitles of film A answer.
    func testLateSubtitlesDoNotJoinAnotherFilm() async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film a.mp4"), other = fixture("bands-sdr.mp4"), window = emptyWindow()
        manager.open([try words("film a.srt")])
        await wait(0.3)
        manager.open([other])
        await wait(10) { window.status == .ready }
        window.pause()   // it must not end and go on to the next file meanwhile
        XCTAssertEqual(window.url, other)
        drive.wake()
        await wait(8) { self.isShown(film) }
        XCTAssertTrue(isShown(film), "film A never opens")
        XCTAssertEqual(window.url, other)
        XCTAssertTrue(window.externalSubtitles.isEmpty, "the subtitles of film A show on film B")
        let own = try XCTUnwrap(manager.controllers.first { $0.model.url?.path == film.path }).model
        await wait(3) { own.activeExternalSubtitleID != nil }
        XCTAssertNotNil(own.activeExternalSubtitleID)
        // By name: in the system's temporary folder (a link) the same file has two addresses. The exact list is checked in an ordinary folder below.
        XCTAssertEqual(Set(own.externalSubtitles.map(\.url.lastPathComponent)), ["film a.srt"])
    }

    /// Film B lies on the sleeping drive too: what was asked for last must play.
    func testLateSubtitlesDoNotReplaceAFilmThatWaitsToo() async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film a.mp4"), other = try drive.put("bands-sdr.mp4", as: "film b.mp4"), window = emptyWindow()
        manager.open([try words("film a.srt")])
        await wait(0.3)
        manager.open([other])
        XCTAssertEqual(window.url, other)
        await wait(0.2)
        drive.wake()
        await wait(8) { self.isShown(other) && self.isShown(film) }
        XCTAssertTrue(isShown(other), "the film that was asked for last never plays")
        XCTAssertTrue(isShown(film), "film A never opens")
        XCTAssertTrue(window.externalSubtitles.isEmpty)
    }

    /// The other way round: film B waits for its drive, and the subtitles of film A come from the Mac's own disk, which answers at once.
    func testSubtitlesFromAnAwakeDiskDoNotReplaceAFilmThatWaits() async throws {
        let folder = Self.root.appendingPathComponent(".build/reel-m6-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appendingPathComponent("film a.mp4"), other = try drive.put("bands-sdr.mp4", as: "film b.mp4"), window = emptyWindow()
        try FileManager.default.copyItem(at: fixture("pattern-h264-aac.mp4"), to: film)
        manager.open([other])
        XCTAssertNotNil(window.driveWait)
        manager.open([try words("film a.srt", in: folder)])
        await wait(8) { self.isShown(film) }
        let own = try XCTUnwrap(manager.controllers.first { $0.model.url?.path == film.path }).model
        await wait(3) { own.activeExternalSubtitleID != nil }
        XCTAssertEqual(own.externalSubtitles.map(\.url.lastPathComponent), ["film a.srt"], "once")
        XCTAssertNotNil(own.activeExternalSubtitleID)
        drive.wake()
        await wait(8) { self.isShown(other) }
        XCTAssertTrue(isShown(other), "the film that waited never plays")
        XCTAssertTrue(window.externalSubtitles.isEmpty)
    }

    /// Film A itself was opened by hand meanwhile: it takes its subtitles, in one window.
    func testLateSubtitlesJoinTheirOwnFilm() async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film a.mp4"), window = emptyWindow(), windows = manager.controllers.count
        manager.open([try words("film a.srt")])
        await wait(0.3)
        manager.open([film])
        drive.wake()
        await wait(8) { window.status == .ready && !window.externalSubtitles.isEmpty }
        XCTAssertEqual(window.url?.lastPathComponent, "film a.mp4")
        XCTAssertEqual(Set(window.externalSubtitles.map(\.url.lastPathComponent)), ["film a.srt"])
        XCTAssertEqual(manager.controllers.count, windows)
    }
}

/// The merge check of 1.0.6, casting: what fits a Chromecast is still copied. One second of hardware encoding, in the last test.
final class HuntMerge6ReceiverTests: HuntV6Case {
    private let x264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"]

    private func plan(_ url: URL, _ model: String) throws -> (video: StreamPlan.Video, warning: String?) {
        let info = try MediaProbe.probe(url)
        let profile = try XCTUnwrap(CastReceiverProfile.profile(model: model))
        let verdict = profile.assess(info)
        return (StreamPlan.make(info: info, h264Only: verdict.convertToH264, receiver: profile).video, verdict.warning)
    }

    /// H.264 level 5.1 is 4K at 30 pictures a second, and 1080p at more than 60.
    func testAFilmOf60PicturesIsCopiedToAChromecastWithGoogleTV() throws {
        for size in ["1920x1080", "1280x720"] {
            let film = try make("\(size).mp4", source: "testsrc2=size=\(size):rate=60", x264, seconds: 1)
            let (video, warning) = try plan(film, "Chromecast with Google TV")
            XCTAssertEqual(video, .copy, size)
            XCTAssertNil(warning, size)
        }
    }

    /// 30 pictures a second whose times lie on a grid of 120: the finest step between two of them says 120.
    func testAnUnevenVideoIsStillCopied() throws {
        let film = try make("uneven.mp4", source: "testsrc2=size=1920x1080:rate=30",
                            ["-vf", "settb=1/90000,setpts='(4*N+floor(random(1)*2))*750'", "-fps_mode", "passthrough", "-enc_time_base", "1:90000"] + x264
                                + ["-bf", "0", "-video_track_timescale", "90000"], seconds: 6)
        let rate = try XCTUnwrap(MediaProbe.probe(film).primaryVideo).frameRate
        XCTAssertGreaterThan(rate, 100, "the fixture")
        for model in ["Chromecast", "Chromecast Ultra", "Chromecast with Google TV"] {
            let (video, warning) = try plan(film, model)
            XCTAssertEqual(video, .copy, model)
            XCTAssertNil(warning, model)
        }
    }

    /// What really is too fast or too large is still converted.
    func testWhatIsTooFastIsStillConverted() throws {
        let fast = try make("fast.mp4", source: "testsrc2=size=1280x720:rate=120", x264, seconds: 1)
        for model in ["Chromecast", "Chromecast with Google TV"] { XCTAssertNotEqual(try plan(fast, model).video, .copy, model) }
        let large = try make("large.mp4", source: "testsrc2=size=3840x2160:rate=60", x264, seconds: 0.5)
        guard case .encode(.hevc, _) = try plan(large, "Chromecast with Google TV").video else { return XCTFail("4K at 60 in H.264 is beyond level 5.1") }
    }

    /// VP9 must be converted, and keeps all its pictures.
    func testAConvertedFilmOf60PicturesKeepsThemOnAChromecastWithGoogleTV() async throws {
        let film = try make("vp9.webm", source: "testsrc2=size=1920x1080:rate=60", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p"], seconds: 1)
        let (out, _) = try await stream(film, receiver: "Chromecast with Google TV")
        XCTAssertEqual(Double(try facts(out)["nb_read_frames"] ?? "") ?? 0, 60, accuracy: 1)
    }
}

/// The merge check of 1.0.6: a big recording made of several parts is sent before Reel has read it through. Its real length arrives while it plays there. The stream is a copy.
@MainActor
final class HuntMerge6LengthTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Opens a recording of three times 20 s with the read-through held back, sends it with `send`, and lets the read-through go on.
    private func check(_ name: String, shown: @escaping (PlayerModel) -> Double, send: (PlayerModel) async throws -> Void, then: (PlayerModel) async -> Void = { _ in }) async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed")
        let part = try E1Joined.part("m6-20.ts", E2.big, offset: 0, seconds: 20)
        let url = try E2.fresh(try E1Joined.join(name, [part, part, part]))
        let gate = DispatchSemaphore(value: 0)
        TimelineMap.beforeRead = { if gate.wait(timeout: .now() + 20) == .success { gate.signal() } }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        defer { gate.signal(); TimelineMap.beforeRead = nil; model.stopStreaming(); model.close(); try? FileManager.default.removeItem(at: url) }
        model.open(url, playlist: Playlist.explicit([url]), autoplay: false)
        await spin(20) { model.status == .ready }
        XCTAssertLessThan(model.duration, 30, "the length is not known yet")
        model.streamState.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        model.streamState.selectedAddress = "127.0.0.1"
        try await send(model)
        XCTAssertLessThan(shown(model), 30)
        gate.signal()
        await spin(20) { model.duration > 55 }
        XCTAssertGreaterThan(model.duration, 55)
        await spin(3) { shown(model) > 55 }
        XCTAssertGreaterThan(shown(model), 55, "the length of the first part stays for the whole film")
        XCTAssertTrue(model.streamState.isActive, "the stream goes on: \(model.streamState.failure ?? "-")")
        await then(model)
    }

    func testAChromecastGetsTheWholeLength() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start(); defer { fake.stop() }
        try await check("m6-cast.ts", shown: { $0.streamState.cast.duration }, send: { model in
            let cast = model.streamState.cast
            cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
            cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
            await cast.cast(model: model)
            XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        })
    }

    func testATVGetsTheWholeLengthAndReachesTheLastPart() async throws {
        let tv = try DLNATests.Renderer(); defer { tv.stop() }
        try await check("m6-tv.ts", shown: { $0.streamState.dlna.duration }, send: { model in
            let dlna = model.streamState.dlna
            dlna.pollInterval = .milliseconds(100)
            dlna.apply([tv.device])
            await dlna.send(model: model)
            XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        }, then: { model in
            let dlna = model.streamState.dlna
            await dlna.seek(to: 45, model: model)
            XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
            XCTAssertEqual(dlna.position, 45, accuracy: 3, "nothing after the first part can be reached")
        })
    }
}
