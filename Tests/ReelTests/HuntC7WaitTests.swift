import XCTest
@testable import Reel

/// Lane C7: a film whose drive or server falls silent while it plays waits for it, and goes on where it stopped.
@MainActor
final class HuntC7WaitTests: XCTestCase {
    private var engines: [HybridEngine] = []
    private var servers: [C7.Server] = []
    private let drive = C7.Drive()
    private let events = K6.Events()

    override func setUp() async throws { drive.attach() }
    override func tearDown() async throws {
        drive.wake()
        engines.forEach { $0.shutdown() }
        engines = []
        servers.forEach { $0.stop() }
        servers = []
        Demuxer.beforeRead = nil
        HybridEngine.audioDecodeStall = nil
    }

    private func playing(_ url: URL, _ change: (HybridEngine) -> Void = { _ in }) throws -> HybridEngine {
        let e = try HybridEngine(url: url, options: EngineOptions())
        engines.append(e)
        e.volume = 0
        e.delegate = events
        change(e)
        e.load(); e.play()
        C7.spin(12) { e.isPlaying && e.currentTime > 0.5 }
        XCTAssertGreaterThan(e.currentTime, 0.5, url.lastPathComponent)
        return e
    }

    /// Plays until the film stands for its silent drive.
    private func standing(_ url: URL, _ change: (HybridEngine) -> Void = { _ in }) throws -> HybridEngine {
        let e = try playing(url, change)
        drive.fallSilent()
        C7.spin(8) { e.isWaitingForSource }
        XCTAssertTrue(e.isWaitingForSource, "the clock runs on without picture and sound")
        XCTAssertEqual(e.clockRate, 0)
        return e
    }

    /// The decoder holds several pictures of this one back until it has seen later ones.
    private func mixed() throws -> URL {
        try C7.make("c7-mixed.mkv", ["-c:v", "libx264", "-preset", "medium", "-bf", "4", "-pix_fmt", "yuv420p", "-g", "90", "-c:a", "aac"], seconds: 30)
    }

    private func look(_ m: C7.Meter, _ seconds: Double, _ each: () -> Void = {}, until: () -> Bool = { false }) {
        C7.spin(seconds) { each(); m.look(); return until() }
    }

    private func assertNothingLost(_ m: C7.Meter, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        C7.say("\(name): \(m.line)")
        XCTAssertLessThan(m.lostSound, 0.1, "\(name): the clock ran on without sound", file: file, line: line)
        XCTAssertLessThan(m.lostPicture, 0.1, "\(name): the clock ran on without a picture", file: file, line: line)
        XCTAssertLessThan(m.jumped, 0.15, "\(name): the film jumped", file: file, line: line)
    }

    // MARK: Nothing is lost

    /// Six seconds of silence: the film stands once, the time shown with it, and goes on from there.
    func testAFilmWaitsForItsDrive() throws {
        for (url, name) in [(try C7.film(), "film"), (try C7.film("ts"), "transport stream"), (try C7.soundOnly(), "sound only"), (try C7.pictureOnly(), "picture only"),
                            (try C7.broadcast(late: 2.5), "sound stored 2.5 s behind its picture"), (try mixed(), "pictures stored out of order")] {
            let e = try playing(url)
            C7.spin(1.5)
            let m = C7.Meter(e)
            m.look()
            drive.fallSilent()
            look(m, 6)
            let stood = e.currentTime
            XCTAssertTrue(e.isPlaying, "\(name): it waits, it is not paused")
            XCTAssertEqual(e.sourceWaits.count, 1, name)
            drive.wake()
            look(m, 6) { e.currentTime > stood + 1.5 }
            assertNothingLost(m, name)
            XCTAssertGreaterThan(e.currentTime, stood + 1.4, "\(name): it does not go on")
            XCTAssertEqual(e.sourceWaits.count, 1, "\(name): it stood more than once")
            XCTAssertEqual(e.audioUnderruns.readout.underruns, 0, name)
            e.shutdown()
        }
        XCTAssertEqual(events.failures, [])
        XCTAssertEqual(events.ends, 0)
        XCTAssertFalse(events.playing.contains(false), "the play button flickered")
    }

    func testAFilmWaitsForItsServer() throws {
        for (url, name) in [(try C7.film(), "film"), (try C7.soundOnly(), "sound only"), (try C7.pictureOnly(), "picture only")] {
            let s = try C7.Server(url, seconds: 60, allowed: 3)
            servers.append(s)
            let e = try playing(s.url), m = C7.Meter(e)
            look(m, 8) { e.isWaitingForSource }
            look(m, 2)
            let stood = e.currentTime
            XCTAssertEqual(e.sourceWaits.count, 1, name)
            s.allowed = 60
            look(m, 6) { e.currentTime > stood + 2 }
            assertNothingLost(m, "\(name) from a server")
            XCTAssertGreaterThan(e.currentTime, stood + 1.9, name)
            XCTAssertEqual(e.sourceWaits.count, 1, name)
            e.shutdown()
        }
        XCTAssertEqual(events.failures, [])
    }

    /// A DVD's film waits like any other. Its menu does not: it waits for the viewer.
    func testADVDWaitsForItsDrive() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/disc/dvd-late-sub")
        try reelSkipUnless(FileManager.default.fileExists(atPath: folder.path), "the generated disc is not there")
        let e = try playing(DiscSelection.url(folder, choosing: 1)), m = C7.Meter(e)
        m.look()
        drive.fallSilent()
        look(m, 6)
        let stood = e.currentTime
        XCTAssertEqual(e.sourceWaits.count, 1)
        drive.wake()
        look(m, 6) { e.currentTime > stood + 1.5 }
        assertNothingLost(m, "DVD")
        XCTAssertGreaterThan(e.currentTime, stood + 1.4)
        XCTAssertEqual(e.sourceWaits.count, 1)
    }

    /// A server at half the film's speed: a few stops of seconds, and between them the film plays for more than a second.
    func testASlowServerMakesFewStops() throws { try slowServer(try C7.film(), "server at half the speed", atMost: 7, apart: 1) }

    /// Something is always on its way while the server trickles: TrueHD sound comes in packets of less than a millisecond (and little more than a second of it is
    /// read ahead at all, so it stands more often), large pictures take the decoder a while.
    func testATricklingServerLosesNothing() throws {
        let film = try C7.make("c7-truehd.mkv", C7.picture + ["-ac", "2", "-c:a", "truehd", "-strict", "-2"])
        try slowServer(film, "TrueHD, server at half the speed", atMost: 11, apart: 0.8)
        let heavy = try C7.make("c7-heavy.mkv", ["-vf", "scale=2560:1440,fps=60,noise=alls=12:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "60", "-crf", "30", "-c:a", "aac"], seconds: 24)
        try slowServer(heavy, seconds: 24, speed: 0.8, "large pictures, server at 0.8 of the speed", atMost: 11, apart: 0.5)
    }

    private func slowServer(_ film: URL, seconds: Double = 60, speed: Double = 0.5, _ name: String, atMost: Int, apart: Double) throws {
        let s = try C7.Server(film, seconds: seconds, allowed: 2)
        servers.append(s)
        let e = try playing(s.url), m = C7.Meter(e), began = Date()
        look(m, 20, { s.allowed = 2 + Date().timeIntervalSince(began) * speed })
        assertNothingLost(m, name)
        C7.say("stops at \(m.stoodAt)")
        XCTAssertGreaterThan(e.sourceWaits.count, 1)
        XCTAssertLessThanOrEqual(e.sourceWaits.count, atMost)
        for (a, b) in zip(m.stoodAt, m.stoodAt.dropFirst()) { XCTAssertGreaterThan(b - a, apart, "it went on for a moment only: \(m.stoodAt)") }
        XCTAssertEqual(e.statistics().sourceWaitText?.isEmpty, false)
        e.shutdown()
    }

    // MARK: What must never stop the clock

    /// Holes, tracks that end, slides, few pictures and damaged stretches, each with a drive that also pauses for a second again and again (what was read ahead covers it).
    func testTracksThatEndEarlyStopNothing() throws {
        try runsThrough([
            ("sound that ends at 4 s", try C7.make("c7-short-sound.mkv", C7.picture + ["-c:a", "aac", "-af", "atrim=end=4"], seconds: 20)),
            ("picture that ends at 4 s", try C7.make("c7-short-picture.mkv", ["-vf", "trim=end=4"] + C7.picture + ["-c:a", "aac"], seconds: 20)),
            ("damaged", try C7.damaged(try C7.film("ts"), from: 0.08, to: 0.16)),
            ("pictures stored out of order", try mixed()),
        ])
    }

    func testHolesInTheSoundStopNothing() throws {
        try runsThrough([
            ("hole in the sound", try C7.make("c7-hole.mkv", C7.picture + ["-c:a", "aac", "-af", "aselect='lt(t\\,3)+gt(t\\,12)'"], seconds: 20)),
            ("hole in the sound, mp4", try C7.make("c7-hole.mp4", C7.picture + ["-c:a", "aac", "-af", "aselect='lt(t\\,3)+gt(t\\,12)'"], seconds: 20)),
            ("late sound", try C7.make("c7-late.mkv", C7.picture + ["-c:a", "aac", "-af", "aselect='gt(t\\,9)'"], seconds: 20)),
            ("sound far behind its picture", try C7.broadcast(late: 2.5)),
        ])
    }

    func testSlidesAndCoversStopNothing() throws {
        let slides = ["-vf", "select='not(mod(n,150))'", "-fps_mode", "passthrough", "-g", "1"]
        try runsThrough([
            ("slides with sound", try C7.make("c7-slides.mkv", slides + C7.picture + ["-c:a", "aac"], seconds: 20)),
            ("slides alone", try C7.make("c7-slides-silent.mkv", slides + C7.picture + ["-an"], seconds: 30)),
            ("one picture and sound", try C7.make("c7-cover.mkv", ["-vf", "trim=end_frame=1"] + C7.picture + ["-c:a", "aac"], seconds: 20)),
            ("two pictures a second", try C7.make("c7-two.mkv", ["-map", "0:v", "-r", "2"] + C7.picture, seconds: 20)),
        ])
    }

    private func runsThrough(_ files: [(String, URL)]) throws {
        for (name, url) in files {
            let e = try playing(url)
            let began = Date(), from = e.currentTime
            var next = 0.0, ran = 0.0
            // The clock must never stand, for whatever reason.
            C7.spin(11) {
                let now = Date().timeIntervalSince(began)
                if now > next { drive.fallSilent(0.9); next += 2.5 }
                if e.clockRate == 0, e.isPlaying { ran += 0.005 }
                return !e.isPlaying
            }
            C7.say(String(format: "%@: %.2f s of film in %.2f s, %d waits", name, e.currentTime - from, Date().timeIntervalSince(began), e.sourceWaits.count))
            XCTAssertEqual(e.sourceWaits.count, 0, "\(name): the clock stopped")
            XCTAssertEqual(ran, 0, accuracy: 0.03, "\(name): the clock stood")
            XCTAssertEqual(e.currentTime - from, Date().timeIntervalSince(began), accuracy: 0.4, name)
            e.shutdown()
            drive.wake()
        }
        XCTAssertEqual(events.failures, [])
    }

    /// A decoder that is too slow: the sound runs dry as ever, and is counted.
    func testASlowDecoderStopsNothing() throws {
        HybridEngine.audioDecodeStall = (at: 3, seconds: 6)
        let e = try playing(try C7.film())
        C7.spin(12) { e.currentTime > 8 }
        XCTAssertGreaterThan(e.currentTime, 8)
        XCTAssertEqual(e.sourceWaits.count, 0)
        XCTAssertGreaterThanOrEqual(e.audioUnderruns.readout.underruns, 1)
    }

    /// Everything has been handed over and only the end of the file is still asked for: the film plays to its end.
    func testTheLastSecondsAreNotHeldBack() throws {
        let e = try playing(try C7.make("c7-short.mkv", C7.picture + ["-c:a", "aac"], seconds: 5))
        C7.spin(6) { C7.Meter.ends(e).sound > 4.9 && C7.Meter.ends(e).picture > 4.9 || drive.waiting == 0 && e.currentTime > 4.9 }
        drive.fallSilent(3)
        C7.spin(6) { events.ends > 0 }
        XCTAssertEqual(events.ends, 1)
        XCTAssertEqual(e.sourceWaits.count, 0)
    }

    /// A live stream with the rewind buffer is waited for like a film: what comes after a stop of its server would otherwise all be late. (Until 2.0.8 the clock
    /// ran on.) Without the buffer there is no way back to the edge, so there the clock keeps up with it.
    func testALiveStreamIsWaitedForOnlyWithTheRewindBuffer() throws {
        for policy in [ShiftPolicy.fromSettings(), nil] {
            let s = try C7.Server(try C7.film("ts"), seconds: 60, allowed: 6, contentType: "video/mp2t", knownLength: false)
            servers.append(s)
            let e = HybridEngine(demuxer: try Demuxer(url: s.url, shift: policy), options: EngineOptions())
            engines.append(e)
            XCTAssertEqual(e.demuxer.shift != nil, policy != nil)
            e.volume = 0
            e.load(); e.play()
            C7.spin(12) { e.currentTime > 0.5 }
            let from = e.currentTime, began = Date()
            C7.spin(8)
            if policy != nil {
                XCTAssertTrue(e.isWaitingForSource)
                XCTAssertLessThan(e.currentTime, 6.5, "the clock ran past what was sent")
            } else {
                XCTAssertEqual(e.sourceWaits.count, 0)
                XCTAssertEqual(e.currentTime - from, Date().timeIntervalSince(began), accuracy: 0.4, "the clock stood")
            }
            e.shutdown()
        }
    }

    // MARK: The controls while it waits

    func testPauseAndPlayWhileItWaits() throws {
        // Paused, and the drive answers: it stays paused. Paused and played again: it goes on.
        for playsAgain in [false, true] {
            let e = try standing(try C7.film())
            let place = e.currentTime
            e.pause()
            XCTAssertFalse(e.isPlaying)
            XCTAssertFalse(e.isAboutToPlay)
            C7.spin(0.3)
            if playsAgain { e.play(); XCTAssertTrue(e.isPlaying || e.isAboutToPlay) }
            C7.spin(0.5)
            XCTAssertEqual(e.currentTime, place, accuracy: 0.001, "the clock ran on")
            XCTAssertEqual(e.clockRate, 0)
            drive.wake()
            C7.spin(3) { e.currentTime > place + 0.5 }
            XCTAssertEqual(e.isPlaying, playsAgain)
            if playsAgain { XCTAssertGreaterThan(e.currentTime, place + 0.4) } else {
                XCTAssertEqual(e.currentTime, place, accuracy: 0.001)
                XCTAssertFalse(e.isWaitingForSource)
                e.play()
                C7.spin(3) { e.currentTime > place + 0.5 }
                XCTAssertGreaterThan(e.currentTime, place + 0.4)
            }
            e.shutdown()
        }
    }

    func testAJumpASpeedAndASoundTrackWhileItWaits() throws {
        var e = try standing(try K6.film())
        e.seek(to: 40)
        XCTAssertFalse(e.isWaitingForSource)
        C7.spin(0.7)
        XCTAssertEqual(e.currentTime, 40, accuracy: 0.001)
        drive.wake()
        C7.spin(5) { e.currentTime > 40.5 }
        XCTAssertEqual(e.currentTime, 40.6, accuracy: 0.4, "a jump")
        XCTAssertTrue(e.isPlaying)
        e.shutdown()

        e = try standing(try K6.film())
        var place = e.currentTime
        e.rate = 2
        C7.spin(0.4)
        XCTAssertEqual(e.currentTime, place, accuracy: 0.001, "another speed started the clock")
        drive.wake()
        C7.spin(4) { e.currentTime > place + 0.2 }
        XCTAssertEqual(e.clockRate, 2)
        XCTAssertEqual(e.currentTime, place + 0.2, accuracy: 0.2, "another speed")
        e.shutdown()

        e = try standing(try K6.film())
        place = e.currentTime
        e.selectAudioTrack(e.audioTracks[1].id)
        C7.spin(0.4)
        XCTAssertEqual(e.currentTime, place, accuracy: 0.05)
        drive.wake()
        C7.spin(5) { e.currentTime > place + 0.5 }
        XCTAssertEqual(e.selectedAudioTrackID, e.audioTracks[1].id)
        XCTAssertEqual(e.currentTime, place + 0.6, accuracy: 0.4, "another sound track")
        XCTAssertTrue(e.isPlaying)
        XCTAssertEqual(events.failures, [])
    }

    /// The Mac goes to sleep and wakes while the film waits; and a film that is closed then is closed at once.
    func testSleepAndCloseWhileItWaits() throws {
        let e = try standing(try C7.film())
        let place = e.currentTime
        e.handleSystemWillSleep()
        XCTAssertFalse(e.willPlayAfterWake, "a film stands after the wake")
        C7.spin(0.3)
        drive.wake()
        C7.spin(1)
        XCTAssertEqual(e.currentTime, place, accuracy: 0.001, "it played while the Mac slept")
        e.handleSystemDidWake()
        C7.spin(0.5)
        XCTAssertFalse(e.isPlaying)
        e.play()
        C7.spin(5) { e.currentTime > place + 0.5 }
        XCTAssertEqual(e.currentTime, place + 0.6, accuracy: 0.4)
        let other = try standing(try C7.film())
        let began = Date()
        other.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.9)
        XCTAssertFalse(other.isPlaying)
        XCTAssertEqual(other.lateStartAttempts, 0)
    }

    /// The drive does not come back, it is gone: the film shows what it still has and says so at the place where it stood.
    func testADriveThatIsPulledWhileItWaits() throws {
        let e = try standing(try C7.film())
        let place = e.currentTime
        drive.pull(e.demuxer)
        drive.wake()
        C7.spin(6) { !events.failures.isEmpty || events.ends > 0 }
        C7.say("drive pulled: \(events.failures), at \(e.currentTime), stood at \(place)")
        XCTAssertEqual(events.failures.count, 1)
        XCTAssertEqual(events.ends, 0)
        XCTAssertFalse(e.isWaitingForSource)
        XCTAssertEqual(e.currentTime, place + 0.5, accuracy: 0.6)
    }

    // MARK: How far the reader has come

    func testWhatTheReaderKnows() {
        let p = ReadProgress()
        XCTAssertFalse(p.isPast(0, for: .sound), "nothing was read")
        for i in 0..<100 { p.note(.picture, at: Double(i) / 25); p.note(.sound, at: Double(i) / 25) }
        XCTAssertTrue(p.isPast(3.7, for: .sound))
        XCTAssertFalse(p.isPast(3.8, for: .sound), "it may still come")
        // The sound stops: a hole, or its end. Nothing is expected of it any more, however far the pictures are read.
        for i in 100..<200 { p.note(.picture, at: Double(i) / 25) }
        XCTAssertTrue(p.isPast(7.7, for: .sound))
        XCTAssertTrue(p.isPast(8.5, for: .sound))
        XCTAssertFalse(p.isPast(8.5, for: .picture))
        // A broadcast: the sound of 6 s comes with the picture of 8 s.
        p.note(.sound, at: 5.96)
        XCTAssertFalse(p.isPast(6.1, for: .sound), "its sound comes two seconds later in the file")
        XCTAssertTrue(p.isPast(7.7, for: .picture))
        p.note(.sound, at: -4_000)
        XCTAssertTrue(p.isPast(5.9, for: .sound), "a broken clock says nothing about the file")
        XCTAssertTrue(p.decoderHolds(pictureFor: 7.9, after: 7.8))
        XCTAssertFalse(p.decoderHolds(pictureFor: 7.9, after: 8), "the last picture read is on screen")
        XCTAssertFalse(p.decoderHolds(pictureFor: 7.9, after: 3), "pictures that could not be decoded")
        XCTAssertFalse(p.decoderHolds(pictureFor: 12, after: 7.8))
        // Slides, and the last pictures of a track that ends early, stored six seconds behind the sound: that is no measure for the pictures.
        let slides = ReadProgress()
        slides.note(.picture, at: 0)
        for i in 0..<300 { slides.note(.sound, at: Double(i) / 50) }
        slides.note(.picture, at: 0.04)
        for i in 300..<320 { slides.note(.sound, at: Double(i) / 50) }
        XCTAssertTrue(slides.isPast(6.3, for: .picture), "the picture stopped, and nothing says that it goes on")
        XCTAssertFalse(slides.isPast(6.3, for: .sound))
        XCTAssertFalse(slides.decoderHolds(pictureFor: 0.05, after: 0.04))
        p.asks(); XCTAssertTrue(p.isWaiting)
        p.finished(); XCTAssertFalse(p.isWaiting)
        XCTAssertTrue(p.isPast(1_000, for: .picture))
    }
}

/// The window while its film waits.
@MainActor
final class HuntC7WindowTests: HuntM1Case {
    private let drive = C7.Drive()
    private var server: C7.Server?

    override func setUp() async throws { try await super.setUp(); drive.attach() }
    override func tearDown() async throws {
        drive.wake()
        server?.stop(); server = nil
        Demuxer.beforeRead = nil
        HybridEngine.slowDriveNotice = 3
        try await super.tearDown()
    }

    private func film(_ url: URL, _ change: (PlayerModel) -> Void = { _ in }) async -> PlayerModel {
        let model = makeModel()
        model.preferences.engineMode = .extended
        model.preferences.autoLoadSubtitles = false
        change(model)
        model.open(url, playlist: .explicit([url]), autoplay: true)
        await spin(15) { model.isPlaying && model.currentTime > 0.5 }
        XCTAssertGreaterThan(model.currentTime, 0.5)
        return model
    }

    /// Told after a while, for as long as it waits, and not on the film that goes on. The place that is kept and the Now Playing card stand with it.
    func testTheWindowSaysWhatItWaitsFor() async throws {
        HybridEngine.slowDriveNotice = 1
        let model = await film(try C7.film()); defer { model.shutdown() }
        let e = try XCTUnwrap(model.engine as? HybridEngine)
        let rate = { NowPlayingController.info(for: model, artwork: nil)["MPNowPlayingInfoPropertyPlaybackRate"] as? NSNumber }
        XCTAssertEqual(rate(), 1)
        drive.fallSilent()
        await spin(8) { e.isWaitingForSource }
        let began = Date(), place = e.currentTime
        XCTAssertEqual(rate(), 0)
        XCTAssertNil(model.hud)
        await spin(4) { model.hud != nil }
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        XCTAssertEqual(Date().timeIntervalSince(began), 1, accuracy: 0.4)
        await spin(1.5)
        XCTAssertEqual(model.hud?.text, ResilienceWording.waitingForDrive)
        XCTAssertEqual(model.currentTime, place, accuracy: 0.05)
        XCTAssertTrue(model.isPlaying)
        drive.wake()
        await spin(3) { e.currentTime > place + 0.4 }
        XCTAssertNil(model.hud, "the message stayed on the film that goes on")
        XCTAssertEqual(rate(), 1)
    }

    /// A server that is slow and not silent is named too.
    func testASlowServerIsNamed() async throws {
        let s = try C7.Server(try C7.film(), seconds: 60, allowed: 3)
        server = s
        let model = await film(s.url); defer { model.shutdown() }
        let e = try XCTUnwrap(model.engine as? HybridEngine)
        await spin(8) { e.isWaitingForSource }
        let began = Date()
        // The message comes three seconds into a stand, at the next look of a timer that runs once a second. On a busy Mac the server is late with what it may
        // send, so that the film goes on once and stands again, and the three seconds start over. So the eight seconds count from the stand in hand.
        var stand = began, stands = e.sourceWaits.count
        await spin(30) {
            s.allowed = 3 + Date().timeIntervalSince(began) * 0.05
            if e.sourceWaits.count != stands { stands = e.sourceWaits.count; stand = Date() }
            return model.hud?.text == "Waiting for the stream…" || Date().timeIntervalSince(stand) > 8
        }
        XCTAssertEqual(model.hud?.text, "Waiting for the stream…", "at \(model.currentTime), stood \(e.sourceWaits)")
        XCTAssertTrue(e.isWaitingForSource)
        s.allowed = 60
        await spin(6) { !e.isWaitingForSource && model.hud?.text != "Waiting for the stream…" }
        XCTAssertNotEqual(model.hud?.text, "Waiting for the stream…")
        XCTAssertEqual(model.status, .ready)
    }

    /// An A–B loop around the place where the film stands: it plays to B and begins again at A.
    func testALoopGoesOn() async throws {
        let model = await film(try C7.film()); defer { model.shutdown() }
        let e = try XCTUnwrap(model.engine as? HybridEngine)
        model.setLoopStart()
        let a = model.currentTime
        drive.fallSilent()
        await spin(8) { e.isWaitingForSource }
        XCTAssertTrue(e.isWaitingForSource)
        let place = e.currentTime
        XCTAssertGreaterThan(place, a + 0.5)
        drive.wake()
        await spin(5) { e.currentTime > place + 0.5 }
        model.setLoopEnd()
        await spin(3) { model.currentTime < place }
        XCTAssertEqual(model.currentTime, a, accuracy: 0.6)
        XCTAssertTrue(model.isPlaying)
    }

    /// The end of a song, and the next one that is to follow without a gap or to fade in: it does not begin while this one waits.
    private func nextSong(crossfade: Double, silentAt left: Double, _ note: String) async throws {
        handOver(gapless: true, crossfade: crossfade)
        let songs = [try tone("c7-a.mka", seconds: 20, codec: ["-c:a", "aac"]), try tone("c7-bb.mka", seconds: 20, codec: ["-c:a", "aac"])]
        let model = makeModel(); defer { model.shutdown() }
        model.preferences.engineMode = .extended
        await play(songs, in: model)
        let e = try XCTUnwrap(model.engine as? HybridEngine)
        model.seek(to: 20 - left - 1.5)
        await spin(10) { model.music.gapless.prepared != nil && e.currentTime > 20 - left }
        let next = try XCTUnwrap(model.music.gapless.prepared?.engine)
        drive.fallSilent()
        await spin(8) { e.isWaitingForSource || model.url == songs[1] }
        let place = e.currentTime
        XCTAssertTrue(e.isWaitingForSource, note)
        XCTAssertLessThan(place, 19.5, note)
        await spin(4)
        XCTAssertLessThan(next.currentTime, 0.05, "\(note): the next song began while this one waits")
        XCTAssertEqual(model.url, songs[0], note)
        XCTAssertNil(model.music.gapless.scheduledHost, note)
        drive.wake()
        // How far this song had come when the next one took over.
        var heard = place
        await spin(20 - place + 10) {
            if model.engine === e { heard = max(heard, e.currentTime) }
            return model.engine === next
        }
        C7.say(String(format: "%@: stood at %.2f, played to %.2f before the next song, its clock %.2f", note, place, heard, next.currentTime))
        XCTAssertTrue(model.engine === next, note)
        XCTAssertEqual(model.url, songs[1], note)
        XCTAssertEqual(heard, 20 - crossfade, accuracy: 0.4, "\(note): the end of this song was lost")
    }
    func testTheNextSongWaitsToo() async throws { try await nextSong(crossfade: 0, silentAt: 6, "gapless") }
    func testAFadeWaitsToo() async throws { try await nextSong(crossfade: 3, silentAt: 7.5, "crossfade 3 s") }
}
