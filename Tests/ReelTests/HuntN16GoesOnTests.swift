import AVFoundation
import XCTest
@testable import Reel

/// Lane N16: a film from a server that is opened again after a drop is the same film. What the viewer made of it stays.
@MainActor
class HuntN16Case: HuntO6Case {
    typealias Server = HuntR1LostServerTests.Server
    private var servers: [Server] = [], webs: [P8Server] = []

    override func tearDown() async throws {
        servers.forEach { $0.stub.stop() }; servers = []
        webs.forEach { $0.goAway() }; webs = []
        try await super.tearDown()
    }

    /// Two sound tracks and two subtitle tracks, English and German.
    func film(_ name: String, seconds: Double = 40) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let words = try words("n16-inside.srt", "inside")
        return try Fixtures.make(name, ["-i", words.path, "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "800k", "-g", "30",
                                        "-c:a", "aac", "-c:s", name.hasSuffix("mp4") ? "mov_text" : "srt", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger",
                                        "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=ger"], seconds: seconds)
    }

    func words(_ name: String, _ text: String) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:39,000\n\(text)\n".write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func serve(_ film: URL) throws -> Server {
        let server = try Server(film)
        servers.append(server)
        return server
    }

    /// A server the system player takes a film from.
    func web(_ film: URL) throws -> P8Server {
        try reelSkipUnless(P8.webAllowed, "plain http cannot be allowed in this test program")
        let server = try P8Server(film, bytesPerSecond: 1_500_000)
        webs.append(server)
        return server
    }

    /// Without the memory for each video: nothing comes back by itself.
    func forgetful(_ change: (Preferences) -> Void = { _ in }) -> PlayerModel {
        model { $0.rememberTracks = false; $0.carrySeriesChoices = false; change($0) }
    }

    func opened(_ url: URL, in model: PlayerModel, playlist: Playlist? = nil, autoplay: Bool = true) async {
        model.open(url, playlist: playlist, autoplay: autoplay)
        await wait(20) { model.status == .ready && !model.audioTracks.isEmpty }
        XCTAssertEqual(model.status, .ready)
        await wait(0.3)
    }

    func drop(_ model: PlayerModel) {
        model.engine?.pause()   // the drop stops the engine
        XCTAssertTrue(model.networkPlaybackFailed(FFmpegError(-5, "read")), "a try is scheduled")
    }

    func reconnected(_ model: PlayerModel, line: UInt = #line) async {
        await wait(40) { !model.networkPlayback.isAwaitingRetry && model.status == .ready && model.engine != nil && !model.audioTracks.isEmpty }
        XCTAssertEqual(model.status, .ready, "reconnected", line: line)
        await wait(0.6)
    }

    func loseAndFind(_ model: PlayerModel, line: UInt = #line) async {
        drop(model)
        await reconnected(model, line: line)
    }
}

final class HuntN16ReconnectTests: HuntN16Case {
    // MARK: What the viewer made of the film (finding C)

    func testTheLoopStays() async throws {
        let model = model(); defer { model.shutdown() }
        await opened(try serve(film("n16-two.mkv")).url, in: model)
        model.seek(to: 5)
        model.setLoopStart()
        model.seek(to: 9)
        model.setLoopEnd()
        model.seek(to: 6)
        XCTAssertTrue(model.abLoop.isActive)
        await loseAndFind(model)
        XCTAssertEqual(model.abLoop.a, 5)
        XCTAssertEqual(model.abLoop.b, 9)
        await wait(12) { model.currentTime > 8 }
        XCTAssertGreaterThan(model.currentTime, 8)
        await wait(3) { model.currentTime < 7 }
        XCTAssertLessThan(model.currentTime, 7, "it goes back to A")
    }

    func testTheTracksPickedByHandStay() async throws {
        let model = forgetful(); defer { model.shutdown() }
        await opened(try serve(film("n16-two.mkv")).url, in: model)
        XCTAssertEqual(model.engineKind, .extended)
        let sound = try XCTUnwrap(model.audioTracks.last?.id), text = try XCTUnwrap(model.embeddedSubtitleTracks.last?.id)
        XCTAssertNotEqual(model.selectedAudioTrackID, sound)
        model.selectAudioTrack(sound)
        model.selectSubtitleTrack(text)
        await wait(0.5)
        await loseAndFind(model)
        XCTAssertEqual(model.selectedAudioTrackID, sound)
        XCTAssertEqual(model.engine?.selectedAudioTrackID, sound)
        XCTAssertEqual(model.selectedSubtitleTrackID, text)
        // And once more: the second time the picks come from the engine that was given them.
        await loseAndFind(model)
        XCTAssertEqual(model.selectedAudioTrackID, sound)
        XCTAssertEqual(model.selectedSubtitleTrackID, text)
    }

    func testThePicksHoldWhileTheServerStaysAway() async throws {
        let server = try serve(film("n16-two.mkv")), model = forgetful(); defer { model.shutdown() }
        await opened(server.url, in: model)
        let sound = try XCTUnwrap(model.audioTracks.last?.id), text = try XCTUnwrap(model.embeddedSubtitleTracks.last?.id)
        model.selectAudioTrack(sound)
        model.selectSubtitleTrack(text)
        await wait(0.5)
        server.way = .hangsUp
        drop(model)
        await wait(30) { model.networkPlayback.attempts >= 2 }
        XCTAssertGreaterThanOrEqual(model.networkPlayback.attempts, 2)
        server.way = nil
        await reconnected(model)
        XCTAssertEqual(model.selectedAudioTrackID, sound)
        XCTAssertEqual(model.selectedSubtitleTrackID, text)
    }

    func testSubtitlesSwitchedOffWhileReconnectingStayOff() async throws {
        let server = try serve(film("n16-two.mkv")), model = forgetful { $0.preferredSubtitleLanguage = "de" }; defer { model.shutdown() }
        await opened(server.url, in: model)
        model.selectSubtitleTrack(try XCTUnwrap(model.embeddedSubtitleTracks.last?.id))
        await wait(0.5)
        server.way = .hangsUp
        drop(model)
        await wait(30) { model.networkPlayback.attempts >= 2 }
        model.selectSubtitleTrack(nil)
        server.way = nil
        await reconnected(model)
        XCTAssertNil(model.selectedSubtitleTrackID)
    }

    func testASubtitleFileLoadedByHandStays() async throws {
        let server = try serve(film("n16-two.mkv")), model = forgetful(); defer { model.shutdown() }
        await opened(server.url, in: model)
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.last?.id)   // replaced by the file: it must not come back
        await loseAndFind(model)
        model.loadSubtitleFile(try words("n16-own.srt", "my own words"))
        await wait(5) { model.activeExternalSubtitleID != nil }
        let own = try XCTUnwrap(model.selectedSubtitleTrackID)
        await loseAndFind(model)
        XCTAssertEqual(model.selectedSubtitleTrackID, own)
        XCTAssertNil(model.engine?.selectedSubtitleTrackID, "one subtitle at a time")
        await wait(5) { !model.activeCues.isEmpty }
        XCTAssertEqual(model.activeCues.map(\.text), ["my own words"])
    }

    func testDelayPictureAndShapeStay() async throws {
        let model = forgetful(); defer { model.shutdown() }
        await opened(try serve(film("n16-two.mkv")).url, in: model)
        model.setSubtitleDelay(1.5)
        model.setAspectOverride(.r4x3)
        var geometry = model.look.geometry
        geometry.turns = 1
        model.setGeometry(geometry, announce: "", symbol: "rotate.right")
        await loseAndFind(model)
        XCTAssertEqual(model.subtitleDelay, 1.5)
        XCTAssertEqual(model.framing.aspect, .r4x3)
        XCTAssertEqual(model.look.geometry.turns, 1)
    }

    /// The picture quality chosen for a slow line: the best one would only stall again.
    func testTheChosenQualityStays() async throws {
        let folder = try HLSVariantTests.makeHLS(), stub = try StubServer(); defer { stub.stop() }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { stub.serve("/hls/\(name)", data: try Data(contentsOf: folder.appendingPathComponent(name))) }
        let model = forgetful(); defer { model.shutdown() }
        await opened(stub.base("/hls/master.m3u8"), in: model, autoplay: false)
        let low = try XCTUnwrap(model.videoVariants.first)
        model.selectVideoVariant(low.index)
        await wait(1)
        await loseAndFind(model)
        XCTAssertEqual(model.videoVariantChoice, low.index)
        XCTAssertEqual((model.engine as? HybridEngine)?.currentVideoStreamIndex, low.index, "what the menu says is what plays")
        await wait(8) { model.engine?.statistics().videoCodec?.contains("320×180") == true }
        XCTAssertEqual(model.engine?.statistics().videoCodec?.contains("320×180"), true, model.engine?.statistics().videoCodec ?? "nil")
    }

    // MARK: Closed captions

    /// A film with closed captions from a server, with Settings ▸ Subtitles ▸ Look for closed captions in streams on, and the captions chosen.
    private func captioned(_ body: (PlayerModel, String) async throws -> Void) async throws {
        let shared = Preferences.shared, before = shared.captionsInStreams; defer { shared.captionsInStreams = before }
        shared.captionsInStreams = true
        let model = forgetful(); defer { model.shutdown() }
        await opened(try serve(fixture("cc-708.ts")).url, in: model, autoplay: false)
        XCTAssertEqual(model.engineKind, .extended)
        await wait(20) { model.subtitleTracks.contains { $0.id.hasPrefix("cc:") } }
        let captions = try XCTUnwrap(model.subtitleTracks.first { $0.id.hasPrefix("cc:") }, "the captions are found").id
        model.selectSubtitleTrack(captions)
        await wait(0.5)
        XCTAssertEqual(model.selectedSubtitleTrackID, captions)
        try await body(model, captions)
    }

    /// They are found again a moment after the reconnect and come back; Off is Off all the same.
    func testCaptionsComeBackAndCanBeSwitchedOff() async throws {
        try await captioned { model, captions in
            await loseAndFind(model)
            await wait(20) { model.selectedSubtitleTrackID == captions }
            XCTAssertEqual(model.selectedSubtitleTrackID, captions, "they come back")
            model.selectSubtitleTrack(nil)
            await wait(1)
            XCTAssertNil(model.selectedSubtitleTrackID, "switched off by the viewer")
            XCTAssertNil(model.engine?.selectedSubtitleTrackID)
        }
    }

    /// The server goes once more before the captions were found: nothing shows then, and that is not a pick.
    func testCaptionsComeBackAfterTwoDropsInARow() async throws {
        try await captioned { model, captions in
            Preferences.shared.captionsInStreams = false   // stands for "not found yet"
            await loseAndFind(model)
            XCTAssertNil(model.selectedSubtitleTrackID)
            Preferences.shared.captionsInStreams = true
            await loseAndFind(model)
            await wait(20) { model.selectedSubtitleTrackID == captions }
            XCTAssertEqual(model.selectedSubtitleTrackID, captions)
        }
    }

    // MARK: Translated subtitles

    private func translating(_ translator: StubTranslator, lines: Int) async throws -> PlayerModel {
        let model = forgetful()
        model.subtitleTranslator = translator
        model.generatedStore = GeneratedSubtitleStore()
        await opened(try serve(film("n16-two.mkv")).url, in: model)
        let file = Fixtures.dir.appendingPathComponent("n16-lines-\(lines).srt")
        try (0..<lines).map { "\($0 + 1)\n\(SubtitleExport.srtTime(Double($0) * 0.4)) --> \(SubtitleExport.srtTime(Double($0) * 0.4 + 0.39))\nSentence number \($0) is here.\n" }
            .joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        model.loadSubtitleFile(file)
        await wait(5) { model.activeExternalSubtitleID != nil }
        model.translateSubtitles(from: "en", to: "de")
        return model
    }

    func testTranslatedSubtitlesStay() async throws {
        let model = try await translating(StubTranslator(), lines: 60); defer { model.shutdown() }
        await wait(10) { model.translated.tracks.first?.isComplete == true }
        let track = try XCTUnwrap(model.translated.tracks.first)
        XCTAssertEqual(model.selectedSubtitleTrackID, track.menuID)
        await loseAndFind(model)
        XCTAssertEqual(model.translated.tracks, [track])
        XCTAssertEqual(model.selectedSubtitleTrackID, track.menuID)
        await wait(5) { !model.activeCues.isEmpty }
        XCTAssertEqual(model.activeCues.first?.text?.hasPrefix("[de]"), true)
    }

    func testATranslationUnderWayGoesOn() async throws {
        let translator = StubTranslator()
        translator.delayNanoseconds = 500_000_000
        let model = try await translating(translator, lines: 90); defer { model.shutdown() }
        await wait(10) { model.translated.tracks.first?.cues.isEmpty == false }
        XCTAssertTrue(model.translated.isRunning)
        await loseAndFind(model)
        await wait(15) { model.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(model.translated.tracks.first?.isComplete, true)
        XCTAssertEqual(model.translated.tracks.first?.cues.count, 90)
        XCTAssertEqual(model.selectedSubtitleTrackID, model.translated.tracks.first?.menuID)
        XCTAssertEqual(translator.allTexts.count, 90, "nothing was translated twice")
    }

    // MARK: Another film

    func testAnotherFilmStartsClean() async throws {
        let server = try serve(film("n16-two.mkv")), other = try serve(film("n16-three.mkv", seconds: 41))
        for sameAddress in [false, true] {
            let model = forgetful(); defer { model.shutdown() }
            await opened(server.url, in: model)
            let first = model.selectedAudioTrackID
            model.selectAudioTrack(model.audioTracks.last?.id)
            model.selectSubtitleTrack(model.embeddedSubtitleTracks.last?.id)
            model.setSubtitleDelay(1.5)
            model.setAspectOverride(.r4x3)
            model.loadSubtitleFile(try words("n16-own.srt", "my own words"))
            await wait(5) { model.activeExternalSubtitleID != nil }
            model.seek(to: 5); model.setLoopStart(); model.seek(to: 9); model.setLoopEnd()
            await loseAndFind(model)
            XCTAssertTrue(model.abLoop.isActive)
            // Asked for by the viewer: also the same address is opened as a film of its own, as always.
            drop(model)
            await opened(sameAddress ? server.url : other.url, in: model)
            let what = sameAddress ? "the same address" : "another film"
            XCTAssertTrue(model.abLoop.isEmpty, what)
            XCTAssertTrue(model.externalSubtitles.isEmpty, what)
            XCTAssertNil(model.activeExternalSubtitleID, what)
            XCTAssertEqual(model.selectedAudioTrackID, first, what)
            XCTAssertFalse(model.userPickedAudio, what)
            XCTAssertFalse(model.userPickedSubtitle, what)
            XCTAssertNil(model.carriedAudioChoice, what)
            XCTAssertNil(model.carriedSubtitleChoice, what)
            XCTAssertEqual(model.subtitleDelay, 0, what)
            XCTAssertEqual(model.framing, Framing(), what)
        }
    }

    // MARK: A clock that starts anew

    func testTheLoopOfALiveStreamDoesNotStay() async throws {
        for rewinds in [false, true] {
            let model = model { $0.resumePlayback = false }; defer { model.shutdown() }
            model.open(try XCTUnwrap(URL(string: "http://127.0.0.1:9/n16.mp4")), autoplay: false)
            model.showSampleReadouts(statistics: nil, system: nil, time: 100, duration: 600)
            model.abLoop.a = 90
            model.abLoop.b = 110
            if rewinds { model.liveTimeline = LiveTimeline(kind: .timeShift, start: 0, end: 600) }
            XCTAssertTrue(model.networkPlaybackFailed(FFmpegError(-5, "read")))
            await wait(10) { model.fallbackSeek == 100 }
            XCTAssertEqual(model.fallbackSeek, 100)
            XCTAssertEqual(model.abLoop.isActive, !rewinds, "with a rewind buffer: \(rewinds)")
        }
    }
}

/// A film from a server in the system player (finding A).
final class HuntN16SystemPlayerTests: HuntN16Case {
    private let gaveUp = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)

    /// The second of three films, reached by Next, once it has played for so long. (A place is only kept after the first five seconds.)
    private func second(_ server: P8Server, in model: PlayerModel, past seconds: Double = 2.5) async throws -> URL {
        let films = ["one", "two", "three"].map { server.url.deletingLastPathComponent().appendingPathComponent("\($0).mp4") }
        await opened(films[0], in: model, playlist: .explicit(films))
        model.openNext()
        await wait(20) { model.url == films[1] && model.status == .ready && model.currentTime > seconds }
        XCTAssertEqual(model.url, films[1])
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertGreaterThan(model.currentTime, seconds)
        return films[1]
    }

    func testAFilmWhoseServerGivesUpIsReconnectedAndNotSkipped() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful { $0.resumePlayback = false }; defer { model.shutdown() }
        let url = try await second(server, in: model, past: 6)
        model.selectAudioTrack(model.audioTracks.last?.id)
        await wait(0.5)
        let engine = try XCTUnwrap(model.engine as? NativeEngine), place = engine.currentTime
        server.goAway()
        model.engine(engine, didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry || model.url != url || model.status != .ready }
        XCTAssertEqual(model.url, url, "the episode was skipped: \(model.hud?.text ?? "")")
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry)
        XCTAssertEqual(model.hud?.text, "Reconnecting… (try 1 of 5)")
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? -1, place, accuracy: 1)
        XCTAssertTrue(model.playIsWanted)
        await wait(20) { model.networkPlayback.attempts >= 2 }
        XCTAssertGreaterThanOrEqual(model.networkPlayback.attempts, 2)
        try server.comeBack()
        await wait(40) { model.status == .ready && model.isPlaying && model.currentTime > place + 1 }
        XCTAssertEqual(model.url, url)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.currentTime, place + 1, accuracy: 3)
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id)
        XCTAssertEqual(model.playlist.current, url)
        XCTAssertEqual(model.playlist.count, 3)
    }

    /// A jump that was on its way when the server went is where the film goes on.
    func testTheJumpThatWasOnItsWayCounts() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful { $0.resumePlayback = false }; defer { model.shutdown() }
        _ = try await second(server, in: model)
        let engine = try XCTUnwrap(model.engine as? NativeEngine)
        server.goAway()
        engine.seek(to: 30)
        model.engine(engine, didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry || model.status != .ready }
        XCTAssertEqual(model.networkPlayback.resumeAt ?? -1, 30, accuracy: 0.1)
    }

    /// Between two engines there is none to pause: the film comes back paused all the same.
    func testAPauseWhileReconnectingHolds() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful(); defer { model.shutdown() }
        let url = try await second(server, in: model)
        server.goAway()
        model.engine(try XCTUnwrap(model.engine), didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry)
        XCTAssertTrue(model.canPlayPause)
        model.togglePlayPause()
        XCTAssertFalse(model.playIsWanted)
        try server.comeBack()
        await reconnected(model)
        await wait(1)
        XCTAssertEqual(model.url, url)
        XCTAssertFalse(model.isPlaying)
        model.togglePlayPause()
        await wait(5) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }

    /// Next while it reconnects goes on to the next one.
    func testNextCallsTheReconnectOff() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful(); defer { model.shutdown() }
        let url = try await second(server, in: model)
        server.goAway()
        model.engine(try XCTUnwrap(model.engine), didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry }
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry)
        try server.comeBack()
        model.openNext()
        XCTAssertFalse(model.networkPlayback.isAwaitingRetry)
        await wait(20) { model.status == .ready && model.isPlaying }
        await wait(3)
        XCTAssertNotEqual(model.url, url)
        XCTAssertTrue(model.isPlaying)
    }

    /// The tries run out: the card, not the next film.
    func testAServerThatStaysAwayEndsOnTheCard() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful(); defer { model.shutdown() }
        let url = try await second(server, in: model)
        server.goAway()
        model.engine(try XCTUnwrap(model.engine), didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry }
        model.networkPlayback.attempts = 5
        await wait(30) { if case .failed = model.status { true } else { false } }
        guard case .failed(let text) = model.status else { return XCTFail("no card") }
        XCTAssertTrue(text.contains("tries to reconnect did not work"), text)
        XCTAssertEqual(model.url, url)
        XCTAssertTrue(model.controlsVisible)
    }

    /// A sound track chosen while the second engine is still opening the film counts, not the one from before.
    func testASoundTrackPickedBetweenTwoEnginesCounts() async throws {
        let model = forgetful(); defer { model.shutdown() }
        await opened(try film("n16-two.mp4"), in: model, autoplay: false)
        XCTAssertEqual(model.engineKind, .native)
        let first = try XCTUnwrap(model.audioTracks.first), last = try XCTUnwrap(model.audioTracks.last)
        XCTAssertEqual([first.language, last.language], ["en", "de"])
        model.selectAudioTrack(last.id)
        await wait(0.3)
        model.engine(try XCTUnwrap(model.engine), didFail: NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue))
        XCTAssertNil(model.engine, "the second engine is not there yet")
        model.selectAudioTrack(first.id)
        await wait(20) { model.engineKind == .extended && model.status == .ready }
        await wait(0.5)
        XCTAssertEqual(model.engineKind, .extended)
        // (Its tracks carry no language of their own: the file's order tells, English first.)
        XCTAssertEqual(model.audioTracks.count, 2)
        XCTAssertEqual(model.engine?.selectedAudioTrackID, model.audioTracks.first?.id)
    }

    /// The place that is kept is the one the film was on its way to, also when the second engine cannot read the file either.
    func testTheSavedPlaceIsWhereTheFilmWasGoing() async throws {
        let url = drive.folder.appendingPathComponent("n16-jump.mp4")
        drive.wake()
        try FileManager.default.copyItem(at: film("n16-two.mp4"), to: url)
        let model = forgetful(); defer { model.shutdown() }
        await opened(url, in: model)
        let engine = try XCTUnwrap(model.engine as? NativeEngine)
        try FileManager.default.removeItem(at: url)
        engine.seek(to: 20)
        model.engine(engine, didFail: NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue))
        await wait(20) { model.status != .ready }
        guard case .failed = model.status else { return XCTFail("no card") }
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? -1, 20, accuracy: 0.5)
    }

    /// A subtitle file is shown alone also when the system player draws the tracks of the film itself.
    func testASubtitleFileIsShownAloneAfterTheReconnect() async throws {
        let server = try web(film("n16-two.mp4")), model = forgetful(); defer { model.shutdown() }
        await opened(server.url, in: model)
        XCTAssertEqual(model.engineKind, .native)
        model.loadSubtitleFile(try words("n16-own.srt", "my own words"))
        await wait(5) { model.activeExternalSubtitleID != nil }
        server.goAway()
        model.engine(try XCTUnwrap(model.engine), didFail: gaveUp)
        await wait(20) { model.networkPlayback.isAwaitingRetry }
        try server.comeBack()
        await reconnected(model)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertNotNil(model.activeExternalSubtitleID)
        XCTAssertNil(model.engine?.selectedSubtitleTrackID)
    }

    /// A film on this Mac that breaks off and cannot be read again keeps its card and its place; it did open, so it is not one to skip.
    func testAFileThatBreaksOffKeepsItsCard() async throws {
        let local = try film("n16-two.mp4"), films = ["a", "b", "c"].map { drive.folder.appendingPathComponent("n16-\($0).mp4") }
        drive.wake()
        for url in films { try FileManager.default.copyItem(at: local, to: url) }
        let model = forgetful(); defer { model.shutdown() }
        await opened(films[0], in: model, playlist: .explicit(films))
        model.openNext()
        await wait(20) { model.url?.lastPathComponent == "n16-b.mp4" && model.status == .ready && model.currentTime > 6 }   // (a place is only kept after the first five seconds)
        XCTAssertEqual(model.engineKind, .native)
        let url = try XCTUnwrap(model.url), place = model.currentTime
        XCTAssertGreaterThan(place, 6)
        try FileManager.default.removeItem(at: films[1])
        model.controlsVisible = false
        model.engine(try XCTUnwrap(model.engine), didFail: NSError(domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue))
        await wait(20) { model.url != url || model.status != .ready }
        XCTAssertEqual(model.url, url, "skipped: \(model.hud?.text ?? "")")
        guard case .failed = model.status else { return XCTFail("no card") }
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.controlsVisible)
        XCTAssertEqual(model.preferences.savedPosition(for: url) ?? -1, place, accuracy: 1)
    }
}

/// The options of a command line after a reconnect (finding B).
final class HuntN16LaunchTests: HuntN16Case {
    private func launch(_ url: URL, _ change: (inout LaunchOptions) -> Void) async -> (WindowManager, PlayerModel) {
        var options = LaunchOptions()
        change(&options)
        let manager = WindowManager(), model = forgetful()
        manager.performLaunch(LaunchPlan(options: options, expanded: [url]), into: model)
        await wait(20) { model.status == .ready && !model.audioTracks.isEmpty }
        XCTAssertEqual(model.status, .ready)
        await wait(0.3)
        return (manager, model)
    }

    func testPicksSinceTheLaunchStay() async throws {
        let (_, model) = await launch(try serve(film("n16-two.mkv")).url) { $0.audioTrack = .number(2); $0.subtitleTrack = .number(1); $0.subtitleDelay = 0.5; $0.aspect = "r4x3" }
        defer { model.shutdown() }
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id)
        XCTAssertEqual(model.framing.aspect, .r4x3)
        model.selectAudioTrack(model.audioTracks.first?.id)
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.last?.id)
        model.setSubtitleDelay(2)
        model.setAspectOverride(.original)
        await wait(0.5)
        await loseAndFind(model)
        XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.first?.id)
        XCTAssertEqual(model.selectedSubtitleTrackID, model.embeddedSubtitleTracks.last?.id)
        XCTAssertEqual(model.subtitleDelay, 2)
        XCTAssertEqual(model.framing.aspect, .original)
    }

    func testTheOptionsHoldWhereNothingWasPicked() async throws {
        let (_, model) = await launch(try serve(film("n16-two.mkv")).url) { $0.audioTrack = .number(2); $0.subtitleTrack = .number(2); $0.subtitleDelay = 0.5; $0.noVideo = true; $0.startTime = 3 }
        defer { model.shutdown() }
        model.seek(to: 12)
        await wait(0.5)
        for round in 1...2 {
            await loseAndFind(model)
            XCTAssertEqual(model.selectedAudioTrackID, model.audioTracks.last?.id, "round \(round)")
            XCTAssertEqual(model.selectedSubtitleTrackID, model.embeddedSubtitleTracks.last?.id, "round \(round)")
            XCTAssertEqual(model.subtitleDelay, 0.5)
            XCTAssertEqual((model.engine as? HybridEngine)?.videoOff, true)
            XCTAssertGreaterThan(model.currentTime, 11)
        }
    }

    func testTheSoundIsAsTheViewerLeftIt() async throws {
        let server = try serve(film("n16-two.mkv"))
        for turnedOn in [false, true] {
            let (_, model) = await launch(server.url) { $0.noAudio = true }
            defer { model.shutdown() }
            XCTAssertNil(model.selectedAudioTrackID)
            if turnedOn { model.selectAudioTrack(model.audioTracks.first?.id); await wait(0.5); XCTAssertNotNil(model.selectedAudioTrackID) }
            await loseAndFind(model)
            XCTAssertEqual(model.selectedAudioTrackID != nil, turnedOn, "turned on: \(turnedOn)")
        }
    }
}

/// The system player is ready before it has said which tracks the film has: a slow drive.
final class HuntN16LateTracksTests: HuntN16Case {
    override func tearDown() async throws {
        NativeEngine.assetHoldForTests = nil
        try await super.tearDown()
    }

    private func answers(after seconds: Double) { NativeEngine.assetHoldForTests = { try await Task.sleep(for: .seconds(seconds)) } }

    private func opened(after seconds: Double, _ model: PlayerModel) async throws -> URL {
        let film = try film("n16-two.mp4")
        answers(after: seconds)
        model.open(film, autoplay: false)
        await wait(10) { model.status == .ready }
        XCTAssertEqual(model.engineKind, .native)
        return film
    }

    func testThePreferredSubtitleLanguage() async throws {
        for seconds in [0, 0.3, NativeEngine.assetAnswerLimit + 0.7] {
            let model = forgetful { $0.preferredSubtitleLanguage = "de" }; defer { model.shutdown() }
            _ = try await opened(after: seconds, model)
            await wait(6) { !model.embeddedSubtitleTracks.isEmpty }
            await wait(1)
            let shown = model.embeddedSubtitleTracks.first { $0.id == model.engine?.selectedSubtitleTrackID }
            XCTAssertEqual(shown?.language, "de", "answer after \(seconds) s")
            XCTAssertEqual(model.selectedSubtitleTrackID, shown?.id)
        }
    }

    /// Picked by hand at an earlier opening. (The system player lists every text track of an mp4 twice, the second time as Forced: a language alone names none.)
    func testTheRememberedTrack() async throws {
        for seconds in [0.3, NativeEngine.assetAnswerLimit + 0.7] {
            NativeEngine.assetHoldForTests = nil
            let first = model { $0.preferredSubtitleLanguage = "en" }, film = try film("n16-two.mp4")
            await opened(film, in: first, autoplay: false)
            await wait(6) { !first.embeddedSubtitleTracks.isEmpty }
            let german = try XCTUnwrap(first.embeddedSubtitleTracks.first { $0.language == "de" && !$0.isForced })
            first.selectSubtitleTrack(german.id)
            await wait(0.3)
            first.shutdown()
            XCTAssertEqual(first.preferences.rememberedTracks(for: film)?.subtitle?.id, german.id)
            let model = PlayerModel(preferences: first.preferences); defer { model.shutdown() }
            model.isMuted = true
            _ = try await opened(after: seconds, model)
            await wait(6) { !model.embeddedSubtitleTracks.isEmpty }
            await wait(1)
            XCTAssertEqual(model.engine?.selectedSubtitleTrackID, german.id, "answer after \(seconds) s")
            XCTAssertEqual(model.selectedSubtitleTrackID, german.id)
        }
    }

    /// Chosen while the tracks were not known yet.
    func testAPickInTheMeantimeStays() async throws {
        for file in [false, true] {
            let model = forgetful { $0.preferredSubtitleLanguage = "de" }; defer { model.shutdown() }
            _ = try await opened(after: NativeEngine.assetAnswerLimit + 1.5, model)
            XCTAssertTrue(model.embeddedSubtitleTracks.isEmpty)
            if file { model.loadSubtitleFile(try words("n16-own.srt", "my own words")) } else { model.selectSubtitleTrack(nil) }
            await wait(6) { !model.embeddedSubtitleTracks.isEmpty }
            await wait(1)
            XCTAssertNil(model.engine?.selectedSubtitleTrackID, "file \(file)")
            XCTAssertEqual(model.activeExternalSubtitleID != nil, file)
        }
    }

    /// The tracks cannot be read at all: a remembered subtitle file is shown all the same.
    func testWithoutAnAnswerTheRememberedFileIsShown() async throws {
        let model = model(); defer { model.shutdown() }
        let film = try film("n16-two.mp4"), own = try words("n16-own.srt", "my own words")
        model.preferences.updateRememberedTracks(for: film) { $0.subtitle = TrackChoice(kind: .external, id: own.absoluteString, language: nil, title: nil) }
        NativeEngine.assetHoldForTests = { try await Task.sleep(for: .seconds(1.5)); throw CancellationError() }
        model.open(film, autoplay: false)
        await wait(8) { model.activeExternalSubtitleID != nil }
        XCTAssertEqual(model.activeExternalSubtitleID, own.absoluteString)
    }
}

/// The subtitles inside a film are read on a connection of their own. A server that goes away in the middle has not sent all of them.
final class HuntN16CutTrackTests: HuntN16Case {
    override func tearDown() async throws {
        Demuxer.beforeRead = nil
        try await super.tearDown()
    }

    /// Two minutes with a line every two seconds: long enough that the server is still sending when the reading begins.
    private func spoken() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let words = Fixtures.dir.appendingPathComponent("n16-spoken.srt")
        try (0..<60).map { "\($0 + 1)\n\(SubtitleExport.srtTime(Double($0) * 2)) --> \(SubtitleExport.srtTime(Double($0) * 2 + 1.5))\nSentence number \($0) is here.\n" }
            .joined(separator: "\n").write(to: words, atomically: true, encoding: .utf8)
        return try Fixtures.make("n16-spoken.mkv", ["-i", words.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "800k", "-g", "30",
                                                    "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=eng"], seconds: 120)
    }

    /// The same film at /plain/, from a server that knows no byte ranges.
    private func servePlainly(_ film: URL, by server: Server) throws -> URL {
        let data = try Data(contentsOf: film)
        server.stub.route("/plain/") { [weak server] _, connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n")
            for at in stride(from: 0, to: data.count, by: 32 << 10) {
                guard server?.way == nil, connection.send(data[at..<min(data.count, at + 32 << 10)]) else { connection.drop(); return }
                usleep(4_000)
            }
            connection.close()
        }
        return server.stub.base("/plain/\(film.lastPathComponent)")
    }

    private func lines(of url: URL) async -> Result<Int, Error> {
        await Task.detached { Result { try SubtitleFile.loadEmbedded(of: url, streamIndex: 2).count } }.value
    }

    func testATrackThatTheServerCutsIsNotTakenForAllOfIt() async throws {
        let film = try spoken(), server = try serve(film)
        for url in [server.url, try servePlainly(film, by: server)] {
            server.way = nil
            Demuxer.beforeRead = nil
            let whole = try await lines(of: url).get()
            XCTAssertEqual(whole, 60, url.path)
            Demuxer.beforeRead = { [weak server] in server?.way = .busy }   // the film is open, its reading begins
            switch await lines(of: url) {
            case .success(let count): XCTFail("\(url.path): \(count) of 60 lines were taken for all of them")
            case .failure(let error): XCTAssertTrue(error is PlainFailure, "\(url.path): \(error)")
            }
        }
    }

    /// What the viewer sees of it: the translation says that it did not work, and works the next time.
    func testATranslationWhoseReadingIsCutIsNotFinished() async throws {
        let server = try serve(try spoken()), model = forgetful(); defer { model.shutdown() }
        model.subtitleTranslator = StubTranslator()
        model.generatedStore = GeneratedSubtitleStore()
        await opened(server.url, in: model, autoplay: false)
        model.selectSubtitleTrack(try XCTUnwrap(model.embeddedSubtitleTracks.first?.id))
        await wait(1.5)   // the player has read what it wants while it stands
        Demuxer.beforeRead = { [weak server] in server?.way = .busy }
        model.translateSubtitles(from: "en", to: "de")
        XCTAssertTrue(model.translated.isRunning)
        await wait(60) { !model.translated.isRunning }
        XCTAssertFalse(model.translated.isRunning)
        XCTAssertEqual(model.translated.tracks.map(\.cues.count), [], "a piece passes for the whole")
        XCTAssertEqual(model.translated.lastError?.contains("The connection was lost"), true, model.translated.lastError ?? "nil")
        Demuxer.beforeRead = nil
        server.way = nil
        await reconnected(model)
        model.translateSubtitles(from: "en", to: "de")
        await wait(30) { model.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(model.translated.tracks.first?.cues.count, 60)
    }
}
