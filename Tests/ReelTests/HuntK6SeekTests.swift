import XCTest
@testable import Reel

/// Pieces shared by the tests of lane K6: a jump, a track change and a close never hold the main thread, whatever the drive or the server does.
@MainActor
enum K6 {
    /// Holds the threads that come through until it is opened, `limit` seconds at most: a fault then fails its test and does not stop the run.
    final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private let limit: TimeInterval
        private var isOpen = false
        private var _held = 0
        private var _onMain = 0
        init(limit: TimeInterval = 3) { self.limit = limit }
        var held: Int { condition.withLock { _held } }
        /// How often the main thread itself came through: it must never touch the file.
        var onMain: Int { condition.withLock { _onMain } }
        func pass() {
            condition.lock(); defer { condition.unlock() }
            if Thread.isMainThread { _onMain += 1 }
            _held += 1
            let end = Date().addingTimeInterval(limit)
            while !isOpen, condition.wait(until: end) {}
            _held -= 1
        }
        func open() { condition.lock(); isOpen = true; condition.broadcast(); condition.unlock() }
    }

    /// The same throws every time.
    final class Dice: @unchecked Sendable {
        private let lock = NSLock()
        private var state: UInt64
        init(_ seed: UInt64) { state = seed }
        func next(_ limit: Int) -> Int {
            lock.withLock {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(limit))
            }
        }
    }

    /// The longest the main thread was away from its run loop, and what a look at every turn (each 5 ms) saw.
    final class Pulse {
        private let timer = DispatchSource.makeTimerSource(queue: .main)
        private var last = DispatchTime.now().uptimeNanoseconds
        private(set) var longest = 0.0
        init(_ look: @escaping @MainActor () -> Void = {}) {
            timer.schedule(deadline: .now(), repeating: 0.005, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.beat(); look() } }
            timer.resume()
        }
        private func beat() {
            let now = DispatchTime.now().uptimeNanoseconds
            longest = max(longest, Double(now - last) / 1e9)
            last = now
        }
        func reset() { last = DispatchTime.now().uptimeNanoseconds; longest = 0 }
        func stop() -> Double { beat(); timer.cancel(); return longest }
        deinit { timer.cancel() }
    }

    final class Events: PlaybackEngineDelegate {
        var ends = 0
        var failures: [String] = []
        var times: [Double] = []
        var playing: [Bool] = []
        var notices: [String] = []
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) { times.append(time) }
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) { playing.append(isPlaying) }
        func engineDidReachEnd(_ engine: PlaybackEngine) { ends += 1 }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failures.append(error.localizedDescription) }
        var sound: [String?] = []
        /// Asked at every change of the tracks: what the player then does with the engine.
        var onTracks: ((PlaybackEngine) -> Void)?
        func engineTracksDidChange(_ engine: PlaybackEngine) { sound.append(engine.selectedAudioTrackID); onTracks?(engine) }
        func engine(_ engine: PlaybackEngine, hdrNotice text: String) { notices.append(text) }
    }

    /// Who reads the file: one reading thread after the other, never two at a time (a thread that reads again after another one has read).
    final class Readers: @unchecked Sendable {
        private let lock = NSLock()
        private var seen = Set<UInt64>()
        private var last: UInt64 = 0
        private var _overlaps = 0
        var overlaps: Int { lock.withLock { _overlaps } }
        var count: Int { lock.withLock { seen.count } }
        func note() {
            guard Thread.current.name == "reel.reader" else { return }
            var id: UInt64 = 0
            pthread_threadid_np(nil, &id)
            lock.withLock {
                if id != last, !seen.insert(id).inserted { _overlaps += 1 }
                last = id
            }
        }
    }

    /// The main thread was away for longer than this: it waited for the file. (A busy Mac alone makes tens of milliseconds.)
    static let held = 0.3

    static func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A minute with a key picture every second and two sound tracks.
    static func film(_ ext: String = "mkv") throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("k6-minute.\(ext)", ["-map", "0:v", "-map", "1:a", "-map", "1:a"] + E1Joined.h264, seconds: 60)
    }

    static func preferences() -> Preferences {
        let preferences = Preferences(defaults: MemoryDefaults())
        preferences.autoLoadSubtitles = false
        preferences.engineMode = .extended
        return preferences
    }
}

/// Jumps in a file whose drive answers slowly, or not at all.
@MainActor
final class HuntK6SeekTests: XCTestCase {
    private var engine: HybridEngine?
    private var model: PlayerModel?
    private var events = K6.Events()
    private var gates: [K6.Gate] = []

    override func tearDown() {
        Demuxer.beforeSeek = nil
        Demuxer.beforeRead = nil
        gates.forEach { $0.open() }
        gates = []
        engine?.shutdown(); engine = nil
        model?.shutdown(); model = nil
        HybridEngine.endingLimit = 10
        HybridEngine.mainPatience = 0.025
        HybridEngine.jumpLimit = 10
        HybridEngine.slowDriveNotice = 3
        TimelineMap.beforeRead = nil
    }

    private func gate(limit: TimeInterval = 3) -> K6.Gate { let g = K6.Gate(limit: limit); gates.append(g); return g }

    /// An engine in the first seconds of the file, playing or not.
    private func loaded(_ url: URL, playing: Bool, at place: Double? = nil) throws -> HybridEngine {
        engine?.shutdown()
        events = K6.Events()
        let e = try HybridEngine(url: url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.delegate = events
        e.load()
        K6.spin(8) { e.diagnostics.videoFrames > 0 }
        if let place {
            e.seek(to: place)
            settle(e)
        }
        if playing {
            e.play()
            let from = e.currentTime
            K6.spin(8) { e.currentTime > from + 0.3 }
            XCTAssertTrue(e.isPlaying)
        }
        return e
    }

    private func settle(_ e: HybridEngine, _ seconds: Double = 8) { K6.spin(seconds) { e.firstFrameSpan != nil && e.lastSeekFirstFrameMs != nil } }

    /// The picture on screen is the one of the place asked for.
    private func assertPicture(_ e: HybridEngine, at target: Double, _ note: String = "", file: StaticString = #filePath, line: UInt = #line) {
        guard let span = e.firstFrameSpan else { return XCTFail("no picture \(note)", file: file, line: line) }
        XCTAssertLessThanOrEqual(span.start, target + 0.001, "a later picture \(note)", file: file, line: line)
        XCTAssertGreaterThan(span.end, target + 0.0005, "an earlier picture \(note)", file: file, line: line)
    }

    // MARK: Slow and dead drives

    /// Every jump of a slow drive: the window goes on, the time shown is the new place from the first moment, and the right picture comes.
    func testTheWindowGoesOnDuringASlowSeek() throws {
        for (ext, playing) in [("mkv", true), ("mkv", false), ("ts", true), ("ts", false)] {
            let e = try loaded(try K6.film(ext), playing: playing), name = "\(ext) \(playing ? "playing" : "paused")"
            let slow = gate(limit: 0.6)       // never opened: every jump takes this long
            Demuxer.beforeSeek = { slow.pass() }
            for target in [40.25, 7.5] {
                var shown: [Double] = []
                let began = Date()
                let pulse = K6.Pulse { shown.append(e.currentTime) }
                events.times = []
                e.seek(to: target)
                XCTAssertEqual(e.currentTime, target, accuracy: 0.001, name)
                settle(e)
                K6.spin(0.3)
                XCTAssertLessThan(pulse.stop(), K6.held, "\(name): the main thread waited for the drive")
                let passed = Date().timeIntervalSince(began)
                assertPicture(e, at: target, "\(name) \(target)")
                for t in shown + events.times {
                    XCTAssertGreaterThan(t, target - 0.06, "\(name): the time went back to the old place")
                    XCTAssertLessThan(t, target + passed + 0.3, "\(name): the time went back to the old place")
                }
                XCTAssertEqual(e.isPlaying, playing, name)
                if playing {
                    K6.spin(5) { e.currentTime > target + 0.3 }
                    XCTAssertGreaterThan(e.currentTime, target + 0.3, name)
                } else {
                    XCTAssertEqual(e.currentTime, target, accuracy: 0.05, name)
                }
            }
            XCTAssertEqual(slow.onMain, 0, "\(name): the main thread moved the file itself")
            XCTAssertEqual(events.playing, playing ? [true] : [], "\(name): the play button flickered")
            XCTAssertEqual(events.failures, [], name)
            XCTAssertEqual(events.ends, 0, name)
            Demuxer.beforeSeek = nil
        }
    }

    /// A drive that does not answer a jump: the window goes on for as long as it takes, still playing (not ended, not paused), and when the drive is back so is the film.
    func testTheWindowGoesOnDuringADeadSeek() throws {
        let e = try loaded(try K6.film(), playing: true)
        let dead = gate(limit: 6)
        Demuxer.beforeSeek = { dead.pass() }
        let pulse = K6.Pulse()
        e.seek(to: 40)
        K6.spin(2.5) { !e.isPlaying }
        XCTAssertLessThan(pulse.longest, K6.held, "the main thread waited for the drive")
        XCTAssertEqual(dead.held, 1)
        XCTAssertTrue(e.isPlaying, "it waits, it is not paused")
        XCTAssertEqual(e.currentTime, 40, accuracy: 0.001, "the clock ran on without a picture")
        XCTAssertEqual(e.clockRate, 0)
        XCTAssertTrue(e.isSeekWaitingForItsPicture)
        XCTAssertEqual(events.ends, 0)
        XCTAssertEqual(events.failures, [])
        dead.open()
        settle(e)
        assertPicture(e, at: 40)
        K6.spin(5) { e.currentTime > 40.5 }
        XCTAssertGreaterThan(e.currentTime, 40.4)
        XCTAssertLessThan(pulse.stop(), K6.held)
    }

    /// The reading thread sits in a read that nothing ends when the viewer jumps: the new run waits for it, the window does not, and only the last of several
    /// jumps is made.
    func testASeekWhileTheReaderIsStuckInARead() throws {
        let e = try loaded(try K6.film(), playing: true)
        let dead = gate(limit: 4)
        Demuxer.beforeRead = { dead.pass() }
        K6.spin(8) { dead.held > 0 }
        XCTAssertGreaterThan(dead.held, 0)
        let runs = e.runsStarted
        var shown: [Double] = []
        let pulse = K6.Pulse { shown.append(e.currentTime) }
        for target in [40.0, 20, 50, 30, 35] {
            e.seek(to: target)
            XCTAssertEqual(e.currentTime, target, accuracy: 0.001)
            K6.spin(0.1)
        }
        K6.spin(0.5)
        XCTAssertLessThan(pulse.longest, K6.held, "the main thread waited for the reading thread")
        XCTAssertEqual(e.runsStarted, runs, "a second run began while the first still reads the file")
        XCTAssertTrue(e.isPlaying)
        XCTAssertEqual(events.ends, 0)
        dead.open()
        settle(e)
        assertPicture(e, at: 35)
        K6.spin(5) { e.currentTime > 35.3 }
        XCTAssertEqual(e.runsStarted, runs + 1, "one new run, for the last jump")
        XCTAssertLessThan(pulse.stop(), K6.held)
        XCTAssertGreaterThan(shown.min() ?? 0, 19.9, "the time went back to the old place")
        XCTAssertEqual(events.failures, [])
    }

    /// It never comes back: after the limit the film stops with the same words as before, and nothing starts any more.
    func testAReaderThatNeverComesBackEndsTheFilmWithAMessage() throws {
        let e = try loaded(try K6.film(), playing: true)
        let dead = gate(limit: 8)
        Demuxer.beforeRead = { dead.pass() }
        K6.spin(8) { dead.held > 0 }
        HybridEngine.endingLimit = 1
        let runs = e.runsStarted
        let pulse = K6.Pulse()
        e.seek(to: 40)
        K6.spin(4) { !events.failures.isEmpty }
        XCTAssertLessThan(pulse.stop(), K6.held, "the main thread waited for the reading thread")
        XCTAssertEqual(events.failures, [FFmpegError(-1, "The stream stopped responding").localizedDescription])
        XCTAssertFalse(e.isPlaying)
        dead.open()
        K6.spin(0.5)
        e.seek(to: 20)
        e.play()
        K6.spin(0.3)
        XCTAssertEqual(e.runsStarted, runs, "a run began on a file that was given up")
        XCTAssertEqual(events.failures.count, 1)
    }

    /// The same when it is the jump that never comes back: a newer jump waits for it, then breaks it off, then gives the file up.
    func testAJumpThatNeverComesBackEndsTheFilmWithAMessage() throws {
        let e = try loaded(try K6.film(), playing: true)
        let dead = gate(limit: 8)
        Demuxer.beforeSeek = { dead.pass() }
        HybridEngine.endingLimit = 0.6
        HybridEngine.jumpLimit = 0.8
        HybridEngine.slowDriveNotice = 0.5
        let pulse = K6.Pulse()
        e.seek(to: 40)
        K6.spin(0.3)
        e.seek(to: 20)
        K6.spin(0.4)
        XCTAssertEqual(events.failures, [])
        XCTAssertEqual(events.notices, [ResilienceWording.waitingForDrive])
        XCTAssertEqual(e.currentTime, 20, accuracy: 0.001)
        K6.spin(4) { !events.failures.isEmpty }
        XCTAssertEqual(events.failures, [FFmpegError(-1, "The stream stopped responding").localizedDescription])
        XCTAssertFalse(e.isPlaying)
        XCTAssertEqual(events.notices.count, 1)
        XCTAssertLessThan(pulse.stop(), K6.held, "the main thread waited for the drive")
    }

    /// A drive that answers late, but in time: no message, and a wait that is over is not named.
    func testAnOrdinaryJumpSaysNothing() throws {
        let e = try loaded(try K6.film(), playing: true)
        HybridEngine.slowDriveNotice = 0.6
        let slow = gate(limit: 0.3)
        Demuxer.beforeSeek = { slow.pass() }
        e.seek(to: 40)
        K6.spin(1.5)
        XCTAssertEqual(events.notices, [])
        XCTAssertGreaterThan(e.currentTime, 40.2)
    }

    // MARK: Several requests

    /// Ten jumps at once: the first runs, the others give way to the last.
    func testTenSeeksInARowEndAtTheLast() throws {
        for slowness in [0, 0.25] {
            let e = try loaded(try K6.film(), playing: true)
            let slow = gate(limit: slowness)
            if slowness > 0 { Demuxer.beforeSeek = { slow.pass() } }
            let runs = e.runsStarted
            let pulse = K6.Pulse()
            for i in 1...10 { e.seek(to: Double(i) * 5) }
            K6.spin(8) { e.firstFrameSpan.map { $0.start <= 50.001 && $0.end > 50.0005 } ?? false }
            assertPicture(e, at: 50, "slowness \(slowness)")
            K6.spin(5) { e.currentTime > 50.3 }
            XCTAssertGreaterThan(e.currentTime, 50.2)
            XCTAssertLessThan(e.currentTime, 54)
            XCTAssertLessThanOrEqual(e.runsStarted, runs + 2, "one run for the first jump, one for the last")
            XCTAssertGreaterThan(e.runsStarted, runs)
            XCTAssertLessThan(pulse.stop(), slowness > 0 ? 0.2 : K6.held)
            XCTAssertEqual(events.failures, [])
            Demuxer.beforeSeek = nil
        }
    }

    /// A second jump while the first is still under way: it is made next, and the time never shows the first place again.
    func testASeekDuringASeek() throws {
        for playing in [true, false] {
            let e = try loaded(try K6.film(), playing: playing)
            let slow = gate()
            Demuxer.beforeSeek = { slow.pass() }
            let runs = e.runsStarted
            e.seek(to: 20)
            K6.spin(1.0)                      // longer than a jump may hold back a newer one once it is made
            XCTAssertEqual(slow.held, 1, "the first jump is still under way")
            var shown: [Double] = []
            let pulse = K6.Pulse { shown.append(e.currentTime) }
            e.seek(to: 45)
            K6.spin(0.8)
            XCTAssertEqual(e.runsStarted, runs + 1, "the file is not touched by two runs")
            slow.open()
            K6.spin(8) { e.firstFrameSpan.map { $0.start <= 45.001 && $0.end > 45.0005 } ?? false }
            K6.spin(0.3)
            assertPicture(e, at: 45)
            XCTAssertEqual(e.runsStarted, runs + 2)
            XCTAssertGreaterThan(shown.min() ?? 0, 44.9, "the time went back")
            XCTAssertLessThan(pulse.stop(), K6.held)
            XCTAssertEqual(e.isPlaying, playing)
            Demuxer.beforeSeek = nil
        }
    }

    /// Another sound track, then another speed of requests, all while a jump is under way: the film goes on at the place of the jump with the chosen track.
    func testATrackChangeDuringASeek() throws {
        for playing in [true, false] {
            let e = try loaded(try K6.film(), playing: playing)
            let tracks = e.audioTracks.map(\.id)
            XCTAssertEqual(tracks.count, 2)
            let slow = gate()
            Demuxer.beforeSeek = { slow.pass() }
            let pulse = K6.Pulse()
            var shown: [Double] = []
            e.seek(to: 30)
            K6.spin(0.2)
            let look = K6.Pulse { shown.append(e.currentTime) }
            e.selectAudioTrack(tracks[1])
            XCTAssertEqual(e.selectedAudioTrackID, tracks[1])
            XCTAssertEqual(events.sound.last, tracks[1], "the menu learns of it at once")
            K6.spin(0.3)
            e.audioDelay = 0.2                // one more change while the first waits
            K6.spin(0.2)
            XCTAssertEqual(e.runsStarted, 2, "a second run began beside the first")
            slow.open()
            settle(e)
            K6.spin(4) { e.audioPlacement?.first != nil }
            assertPicture(e, at: 30)
            XCTAssertEqual(e.runsStarted, 3, "both changes are made in one go")
            XCTAssertEqual(e.currentAudioStreamIndex.map { "s:\($0)" }, tracks[1])
            XCTAssertNotNil(e.audioDecoder)
            XCTAssertEqual(e.firstAudioTimestamp ?? 0, 30, accuracy: 0.3)
            XCTAssertLessThan(pulse.stop(), K6.held)
            _ = look.stop()
            XCTAssertGreaterThan(shown.min() ?? 0, 29.9)
            XCTAssertEqual(e.isPlaying, playing)
            if playing { K6.spin(5) { e.currentTime > 30.3 }; XCTAssertGreaterThan(e.currentTime, 30.2) }
            XCTAssertEqual(events.failures, [])
            Demuxer.beforeSeek = nil
        }
    }

    /// A track change while the reading thread is stuck, then a jump, then "no sound", then sound again: one new run with the last choice at the last place.
    func testChangesWhileTheReaderIsStuckAreMadeInOneGo() throws {
        let e = try loaded(try K6.film(), playing: true)
        let tracks = e.audioTracks.map(\.id)
        let dead = gate(limit: 4)
        Demuxer.beforeRead = { dead.pass() }
        K6.spin(8) { dead.held > 0 }
        let runs = e.runsStarted
        let pulse = K6.Pulse()
        e.selectAudioTrack(nil)
        K6.spin(0.1)
        e.seek(to: 25)
        K6.spin(0.1)
        e.setAudioEnhancement(night: true, dialogue: false)
        e.selectAudioTrack(tracks[1])
        K6.spin(0.3)
        XCTAssertEqual(e.runsStarted, runs)
        XCTAssertEqual(e.currentTime, 25, accuracy: 0.001)
        dead.open()
        settle(e)
        assertPicture(e, at: 25)
        K6.spin(5) { e.currentTime > 25.3 }
        XCTAssertEqual(e.runsStarted, runs + 1)
        XCTAssertEqual(e.selectedAudioTrackID, tracks[1])
        XCTAssertNotNil(e.audioDecoder)
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0, "the sound does not come back")
        XCTAssertTrue(e.isPlaying)
        XCTAssertLessThan(pulse.stop(), K6.held)
    }

    /// The player answers "the tracks changed" by choosing another one, in the middle of the change: one reader at a time, the last choice, the right place.
    func testATrackChosenWhileTheTracksChange() throws {
        for playing in [true, false] {
            let e = try loaded(try K6.film(), playing: playing, at: 20)
            let tracks = e.audioTracks.map(\.id), readers = K6.Readers()
            Demuxer.beforeRead = { readers.note() }
            events.onTracks = { engine in if engine.selectedAudioTrackID != tracks[1] { engine.selectAudioTrack(tracks[1]) } }
            for i in 0..<6 {
                let target = Double(10 + i * 7)
                e.seek(to: target)
                e.selectAudioTrack(i % 2 == 0 ? tracks[0] : nil)
                if i % 3 == 0 { K6.spin(0.05) } else { K6.spin(4) { e.firstFrameSpan != nil } }
                XCTAssertEqual(e.selectedAudioTrackID, tracks[1])
            }
            K6.spin(4) { e.firstFrameSpan != nil && e.firstAudioTimestamp != nil }
            assertPicture(e, at: 45)
            XCTAssertEqual(e.currentAudioStreamIndex.map { "s:\($0)" }, tracks[1])
            XCTAssertEqual(readers.overlaps, 0, "two threads read one file")
            XCTAssertEqual(e.isPlaying, playing)
            XCTAssertEqual(events.failures, [])
            events.onTracks = nil
            Demuxer.beforeRead = nil
        }
        // The same while the file is being opened.
        let e = try HybridEngine(url: try K6.film(), options: EngineOptions())
        engine = e
        events = K6.Events()
        e.volume = 0
        e.delegate = events
        let tracks = e.audioTracks.map(\.id), readers = K6.Readers()
        Demuxer.beforeRead = { readers.note() }
        events.onTracks = { engine in if engine.selectedAudioTrackID != tracks[1] { engine.selectAudioTrack(tracks[1]) } }
        e.load()
        e.play()
        K6.spin(6) { e.currentTime > 0.5 }
        XCTAssertGreaterThan(e.currentTime, 0.4)
        XCTAssertEqual(e.selectedAudioTrackID, tracks[1])
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0)
        XCTAssertEqual(readers.overlaps, 0)
    }

    /// Twenty seconds of everything at once on a drive that is quick, slow or silent for a moment: one reader at a time, the window goes on, and afterward the film
    /// plays from the last place.
    func testManyActionsInAnyOrder() throws {
        let e = try loaded(try K6.film(), playing: true)
        let tracks = e.audioTracks.map(\.id), readers = K6.Readers()
        let seed = UInt64(20_261_223)
        let dice = K6.Dice(seed)
        Demuxer.beforeRead = { readers.note(); if dice.next(400) == 0 { Thread.sleep(forTimeInterval: 0.15) } }
        Demuxer.beforeSeek = { if dice.next(3) == 0 { Thread.sleep(forTimeInterval: Double(dice.next(250)) / 1000) } }
        let mine = K6.Dice(seed + 1)
        events.onTracks = { engine in if mine.next(12) == 0 { engine.selectAudioTrack(tracks[mine.next(2)]) } }
        let pulse = K6.Pulse()
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            switch mine.next(14) {
            case 0...4: e.seek(to: Double(mine.next(5800)) / 100)
            case 5: e.selectAudioTrack(tracks[mine.next(2)])
            case 6: e.selectAudioTrack(nil)
            case 7: e.audioDelay = Double(mine.next(8)) * 0.1 - 0.3
            case 8: e.pause()
            case 9: e.play()
            case 10: e.stepFrame(forward: mine.next(2) == 0)
            case 11: e.setAudioEnhancement(night: mine.next(2) == 0, dialogue: false)
            case 12: e.rate = [1, 1.5, 2][mine.next(3)]
            default: if mine.next(3) == 0 { e.handleSystemWillSleep(); K6.spin(0.05); e.handleSystemDidWake() } else { e.handleAudioRendererFlushed(at: nil) }
            }
            K6.spin(Double(mine.next(120)) / 1000)
        }
        XCTAssertEqual(readers.overlaps, 0, "two threads read one file")
        XCTAssertGreaterThan(readers.count, 40)
        XCTAssertEqual(events.failures, [])
        XCTAssertLessThan(pulse.stop(), K6.held)
        events.onTracks = nil
        Demuxer.beforeRead = nil
        Demuxer.beforeSeek = nil
        e.rate = 1
        e.audioDelay = 0
        e.selectAudioTrack(tracks[0])
        e.seek(to: 33)
        e.play()
        K6.spin(8) { e.firstFrameSpan.map { $0.start <= 33.001 && $0.end > 33.0005 } ?? false }
        assertPicture(e, at: 33)
        K6.spin(5) { e.currentTime > 33.5 }
        XCTAssertGreaterThan(e.currentTime, 33.4)
        XCTAssertGreaterThan(e.diagnostics.audioBuffers, 0)
        XCTAssertTrue(e.isPlaying)
    }

    /// Pause and Play while a jump is under way are kept, in either order, and in both waits: for the old run to end and for the jump itself.
    func testPauseAndPlayDuringASeek() throws {
        for stuckInRead in [false, true] {
            for playing in [true, false] {
                let name = "\(stuckInRead ? "reader stuck" : "slow jump"), \(playing ? "playing" : "paused")"
                let e = try loaded(try K6.film(), playing: playing)
                let hold = gate(limit: 4)
                if stuckInRead {
                    Demuxer.beforeRead = { hold.pass() }
                    if playing { K6.spin(8) { hold.held > 0 } } else { K6.spin(0.3) }
                } else {
                    Demuxer.beforeSeek = { hold.pass() }
                }
                let pulse = K6.Pulse()
                e.seek(to: 30)
                K6.spin(0.2)
                if playing { e.pause(); XCTAssertFalse(e.isPlaying, name) } else { e.play(); XCTAssertTrue(e.isPlaying || e.isAboutToPlay, name) }
                K6.spin(0.3)
                XCTAssertEqual(e.currentTime, 30, accuracy: 0.001, name)
                hold.open()
                settle(e)
                assertPicture(e, at: 30, name)
                K6.spin(1)
                XCTAssertEqual(e.isPlaying, !playing, name)
                if playing { XCTAssertEqual(e.currentTime, 30, accuracy: 0.05, "\(name): the clock ran on") } else { XCTAssertGreaterThan(e.currentTime, 30.2, name) }
                XCTAssertLessThan(pulse.stop(), K6.held, name)
                Demuxer.beforeSeek = nil
                Demuxer.beforeRead = nil
            }
        }
    }

    // MARK: The end, closing, opening

    /// The old run has nothing more to show while the jump waits: that is not the end of the film. A jump to the end ends it once.
    func testTheEndOfTheFileDuringASeek() throws {
        for ext in ["mkv", "ts"] {
            let e = try loaded(try K6.film(ext), playing: true, at: 58.6)
            K6.spin(3) { e.audioEndHostTime() != nil }       // read to its end, still playing
            let slow = gate()
            Demuxer.beforeSeek = { slow.pass() }
            let pulse = K6.Pulse()
            e.seek(to: 10)
            K6.spin(2)
            XCTAssertEqual(events.ends, 0, "\(ext): the film ended under the jump")
            XCTAssertTrue(e.isPlaying, ext)
            slow.open()
            settle(e)
            assertPicture(e, at: 10, ext)
            K6.spin(5) { e.currentTime > 10.4 }
            XCTAssertGreaterThan(e.currentTime, 10.3, ext)
            e.seek(to: 100)
            K6.spin(6) { events.ends > 0 }
            K6.spin(0.5)
            XCTAssertEqual(events.ends, 1, ext)
            XCTAssertFalse(e.isPlaying, ext)
            // From the end back to the start, as Loop and Play do it.
            e.seek(to: 0)
            e.play()
            K6.spin(6) { e.isPlaying && e.currentTime > 0.4 }
            XCTAssertTrue(e.isPlaying, ext)
            XCTAssertLessThan(e.currentTime, 4, ext)
            XCTAssertLessThan(pulse.stop(), K6.held, ext)
            Demuxer.beforeSeek = nil
        }
    }

    /// The window closes while a jump is stuck: at once, and what the stuck thread uses lives until it is back.
    func testClosingDuringASeek() throws {
        for stuckInRead in [false, true] {
            var e: HybridEngine? = try loaded(try K6.film(), playing: true)
            engine = nil
            let dead = gate(limit: 4)
            if stuckInRead {
                Demuxer.beforeRead = { dead.pass() }
                K6.spin(8) { dead.held > 0 }
            } else {
                Demuxer.beforeSeek = { dead.pass() }
            }
            weak let demuxer = e?.demuxer
            let began = Date()
            e?.seek(to: 40)
            K6.spin(0.3)
            XCTAssertGreaterThan(dead.held, 0)
            let closing = Date()
            e?.shutdown()
            XCTAssertLessThan(Date().timeIntervalSince(closing), 0.9, "the window waited")
            XCTAssertLessThan(Date().timeIntervalSince(began), 1.6, "the window waited")
            e = nil
            K6.spin(0.5)
            XCTAssertNotNil(demuxer, "the stuck thread still has its file")
            Demuxer.beforeRead = nil
            Demuxer.beforeSeek = nil
            dead.open()
            K6.spin(5) { demuxer == nil }
            XCTAssertNil(demuxer, "and lets it go when it is back")
            XCTAssertEqual(events.failures, [])
        }
    }

    /// Jumps right behind the opening (a saved place, a chapter from the command line): the last one holds.
    func testASeekAtOnceAfterOpen() throws {
        for slowness in [0, 0.4] {
            for playing in [true, false] {
                let slow = gate(limit: slowness)
                if slowness > 0 { Demuxer.beforeSeek = { slow.pass() } }
                let e = try HybridEngine(url: try K6.film(), options: EngineOptions())
                engine = e
                events = K6.Events()
                e.volume = 0
                e.delegate = events
                let pulse = K6.Pulse()
                e.load()
                e.seek(to: 12)
                e.seek(to: 33.4)
                if playing { e.play() }
                XCTAssertEqual(e.currentTime, 33.4, accuracy: 0.001)
                K6.spin(8) { e.firstFrameSpan.map { $0.start <= 33.401 && $0.end > 33.4005 } ?? false }
                assertPicture(e, at: 33.4)
                K6.spin(1)
                XCTAssertEqual(e.isPlaying, playing)
                if playing { XCTAssertGreaterThan(e.currentTime, 33.7) } else { XCTAssertEqual(e.currentTime, 33.4, accuracy: 0.05) }
                XCTAssertLessThan(pulse.stop(), K6.held)
                XCTAssertEqual(slow.onMain, 0)
                XCTAssertEqual(events.failures, [])
                e.shutdown()
                Demuxer.beforeSeek = nil
            }
        }
    }

    // MARK: Steps, loop, sleep, renderers

    /// Single pictures back and forward on a slow drive: every step counts.
    func testFrameStepsOnASlowDrive() throws {
        let e = try loaded(try K6.film(), playing: false, at: 20.5)
        let slow = gate(limit: 0.3)
        Demuxer.beforeSeek = { slow.pass() }
        let pulse = K6.Pulse()
        for _ in 0..<6 { e.stepFrame(forward: false); K6.spin(0.05) }
        let back = 20.5 - 6.0 / 30
        XCTAssertEqual(e.currentTime, back, accuracy: 0.002)
        K6.spin(8) { e.firstFrameSpan.map { $0.start <= back + 0.002 && $0.end > back - 0.002 } ?? false }
        K6.spin(0.4)
        XCTAssertEqual(e.currentTime, back, accuracy: 0.002)
        // The picture six pictures before the one at 20.5, the one the clock stands on (2.0.5: a step goes to a picture, not to a time).
        assertPicture(e, at: back)
        e.stepFrame(forward: true)
        XCTAssertEqual(e.currentTime, back + 1.0 / 30, accuracy: 0.002)
        K6.spin(0.3)
        XCTAssertEqual(e.currentTime, back + 1.0 / 30, accuracy: 0.002)
        XCTAssertLessThan(pulse.stop(), K6.held + 0.001)
        XCTAssertEqual(slow.onMain, 0)
    }

    /// A step forward while the old run is still ending moves the place the new one starts at.
    func testAStepForwardWhileTheReaderIsStuck() throws {
        let e = try loaded(try K6.film(), playing: true)
        let dead = gate(limit: 4)
        Demuxer.beforeRead = { dead.pass() }
        K6.spin(8) { dead.held > 0 }
        e.seek(to: 20)
        K6.spin(0.1)
        e.stepFrame(forward: true)
        XCTAssertEqual(e.currentTime, 20 + 1.0 / 30, accuracy: 0.002)
        dead.open()
        settle(e)
        K6.spin(0.4)
        XCTAssertEqual(e.currentTime, 20 + 1.0 / 30, accuracy: 0.002)
        assertPicture(e, at: 20 + 1.0 / 30 + 0.001)
        XCTAssertFalse(e.isPlaying)
    }

    /// The A–B loop, chapters of the timeline and a saved place, all through the player, on a slow drive.
    func testTheLoopAndTheSavedPlaceOnASlowDrive() throws {
        let url = try K6.film()
        let preferences = K6.preferences()
        preferences.resumePlayback = true
        preferences.savePosition(22, for: url, duration: 60)
        let slow = gate(limit: 0.3)
        Demuxer.beforeSeek = { slow.pass() }
        let model = PlayerModel(preferences: preferences)
        self.model = model
        model.volume = 0
        model.open(url, playlist: Playlist.explicit([url]), autoplay: true)
        K6.spin(20) { model.status == .ready }
        let pulse = K6.Pulse()
        K6.spin(8) { model.isPlaying && model.currentTime > 22.3 }
        XCTAssertGreaterThan(model.currentTime, 22.2)
        XCTAssertLessThan(model.currentTime, 26)
        model.pause()
        model.seek(to: 30); K6.spin(1); model.setLoopStart()
        model.seek(to: 31.5); K6.spin(1); model.setLoopEnd()
        XCTAssertTrue(model.abLoop.isActive)
        model.seek(to: 30.8)
        model.play()
        var passes = 0, last = 30.8, worst = 0.0
        K6.spin(12) {
            let now = model.currentTime
            if now < last - 0.5 { passes += 1 }
            last = now; worst = max(worst, now)
            return passes == 3
        }
        XCTAssertEqual(passes, 3, "the loop does not come round")
        XCTAssertLessThan(worst, 31.9, "it ran past its end")
        XCTAssertLessThan(pulse.stop(), K6.held)
        XCTAssertEqual(slow.onMain, 0)
        XCTAssertEqual(model.status, .ready)
    }

    /// The Mac sleeps and wakes, the renderers ask for a new start, the sound output changes, all while a jump is under way: the film goes on at the place of the jump.
    func testSleepAndNewStartsDuringASeek() throws {
        for stuckInRead in [false, true] {
            let e = try loaded(try K6.film(), playing: true)
            let hold = gate(limit: 5)
            if stuckInRead { Demuxer.beforeRead = { hold.pass() }; K6.spin(8) { hold.held > 0 } } else { Demuxer.beforeSeek = { hold.pass() } }
            let pulse = K6.Pulse()
            e.seek(to: 30)
            K6.spin(0.2)
            e.handleVideoRendererRequiresFlush()
            K6.spin(0.3)
            e.handleAudioOutputConfigurationChanged()
            XCTAssertEqual(e.currentTime, 30, accuracy: 0.001)
            e.handleSystemWillSleep()
            XCTAssertFalse(e.willPlayAfterWake, "a film stands after the wake")
            K6.spin(0.2)
            hold.open()
            K6.spin(0.6)
            XCTAssertFalse(e.isPlaying, "it plays while the Mac sleeps")
            XCTAssertEqual(e.clockRate, 0)
            e.handleSystemDidWake()
            K6.spin(0.5)
            XCTAssertFalse(e.isPlaying)
            e.play()
            K6.spin(6) { e.isPlaying && e.currentTime > 30.4 }
            XCTAssertTrue(e.isPlaying)
            XCTAssertGreaterThan(e.currentTime, 30.3)
            XCTAssertLessThan(e.currentTime, 36)
            XCTAssertLessThan(pulse.stop(), K6.held)
            XCTAssertEqual(events.failures, [])
            Demuxer.beforeRead = nil
            Demuxer.beforeSeek = nil
        }
    }

    /// A clock that jumps in a big recording becomes known while a jump by the file's own clock waits for the drive: the picture that was asked for is shown,
    /// at its place on the joined timeline.
    func testTheTrueLengthBecomesKnownDuringASeek() throws {
        let url = try E2.fresh(try E2.bigJoined())
        defer { try? FileManager.default.removeItem(at: url) }
        let pass = gate(limit: 10)
        TimelineMap.beforeRead = { pass.pass() }
        let opened = try MediaProbe.open(url)
        let e = HybridEngine(demuxer: opened.demuxer, options: EngineOptions(), info: opened.info)
        engine = e
        e.load()
        K6.spin(8) { e.diagnostics.videoFrames > 0 }
        XCTAssertTrue(e.awaitsTimeline)
        let slow = gate(limit: 6)
        Demuxer.beforeSeek = { slow.pass() }
        e.seek(to: 505)                       // 5 s into the second part, by the file's own clock
        K6.spin(0.2)
        pass.open()
        K6.spin(10) { e.hasJoinedTimeline }
        XCTAssertTrue(e.hasJoinedTimeline)
        K6.spin(0.3)
        slow.open()
        K6.spin(8) { e.currentTime < 100 }
        settle(e)
        XCTAssertEqual(e.currentTime, 15, accuracy: 1.5, "5 s into the second part")
        XCTAssertEqual(e.duration, 20, accuracy: 0.6)
    }

    /// A song collection in one Ogg file is opened again for every jump: what the window reads about the sound meanwhile must not come from the closed one.
    func testTheStatisticsOfAChainedSongDuringSeeks() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let part = try Fixtures.make("k6-link.ogg", ["-map", "1:a", "-c:a", "flac"], seconds: 6)
        let url = Fixtures.dir.appendingPathComponent("k6-chain.ogg")
        let bytes = try Data(contentsOf: part)
        try (bytes + bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        let e = try HybridEngine(url: url, options: EngineOptions())
        engine = e
        e.volume = 0
        e.delegate = events
        e.load()
        K6.spin(5) { e.diagnostics.audioBuffers > 0 }
        XCTAssertTrue(e.demuxer.isChainedAudioOgg)
        let expected = e.audioPathReport
        var differs: String?
        let pulse = K6.Pulse { let now = e.audioPathReport; if now != expected, !now.contains("0 ch") { differs = now } }
        for target in [8.0, 1, 4, 10, 2, 7] {
            e.seek(to: target)
            K6.spin(3) { e.firstAudioTimestamp.map { abs($0 - target) < 0.3 } ?? false }
            XCTAssertEqual(e.firstAudioTimestamp ?? -1, target, accuracy: 0.3)
        }
        _ = pulse.stop()
        XCTAssertNil(differs)
        XCTAssertEqual(events.failures, [])
    }
}
