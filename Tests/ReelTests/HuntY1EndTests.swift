import XCTest
@testable import Reel

/// Lane Y1: how a film ends.
final class HuntY1EndTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("y1end")
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// The writer of a recording: adds a little every tenth of a second, and stands still while the Mac "sleeps".
    private final class Writer: @unchecked Sendable {
        private let lock = NSLock()
        private var paused = false, stopped = false, written: Int
        private let done = DispatchSemaphore(value: 0)
        init(_ data: Data, to url: URL, first: Int, step: Int) throws {
            try data.prefix(first).write(to: url)
            written = first
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            Thread.detachNewThread { [self] in
                defer { try? handle.close(); done.signal() }
                while true {
                    Thread.sleep(forTimeInterval: 0.1)
                    lock.lock(); let (p, s, at) = (paused, stopped, written); lock.unlock()
                    if s || at >= data.count { return }
                    if p { continue }
                    let end = min(data.count, at + step)
                    try? handle.write(contentsOf: data.subdata(in: at..<end))
                    lock.lock(); written = end; lock.unlock()
                }
            }
        }
        func pause(_ on: Bool) { lock.lock(); paused = on; lock.unlock() }
        func stop() { lock.lock(); stopped = true; lock.unlock(); _ = done.wait(timeout: .now() + 5) }
    }

    /// A recording watched at its newest part, and the Mac sleeps for longer than the writer may be quiet.
    @MainActor
    func testARecordingWatchedAtItsNewestPartIsNotFinishedByASleep() throws {
        let film = scratch.appendingPathComponent("whole.mkv"), recording = scratch.appendingPathComponent("recording.mkv")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-t", "40", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-b:v", "600k", "-minrate", "600k", "-maxrate", "600k",
                       "-bufsize", "300k", "-x264-params", "nal-hrd=cbr", "-pix_fmt", "yuv420p", "-cluster_time_limit", "200", "-y", film.path])
        let data = try Data(contentsOf: film)
        let quiet = GrowthFollower.quietSeconds
        GrowthFollower.quietSeconds = 3
        defer { GrowthFollower.quietSeconds = quiet }
        // Six seconds are there; half a second of film more comes each second.
        let writer = try Writer(data, to: recording, first: data.count * 6 / 40, step: data.count / 40 / 20)
        defer { writer.stop() }
        let model = Y1.model()
        defer { model.close() }
        model.open(recording)
        XCTAssertTrue(Y1.ready(model, recording))
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertTrue(engine.isStillGrowing, "followed as a file that is being written")
        // At the newest part: the picture waits for the writer.
        Y1.spin(60) { model.currentTime > 9 }
        XCTAssertGreaterThan(model.currentTime, 9)
        writer.pause(true)
        engine.handleSystemWillSleep()
        let slept = model.currentTime
        Y1.spin(4.5)
        engine.handleSystemDidWake()
        Y1.spin(0.6)
        writer.pause(false)
        // A film stands after the wake (the owner's wish, Dec 23 2026). It must stand as one that goes on, not as one that has ended.
        XCTAssertFalse(model.reachedEnd, "taken for finished by the wake itself, at \(model.currentTime)")
        XCTAssertFalse(model.isPlaying)
        model.togglePlayPause()
        Y1.spin(30) { model.reachedEnd || model.currentTime > slept + 3 }
        XCTAssertFalse(model.reachedEnd, "taken for finished after the sleep, at \(model.currentTime)")
        XCTAssertGreaterThan(model.currentTime, slept + 3)
    }

    @MainActor
    private func plays(_ url: URL, toTheEndWithin limit: Double, file: StaticString = #filePath, line: UInt = #line) {
        let model = Y1.model()
        defer { model.close() }
        model.open(url)
        Y1.spin(30) { model.url == url && model.status == .ready }
        Y1.spin(limit) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd, "never ended: at \(model.currentTime) of \(model.duration)", file: file, line: line)
    }

    /// One bad byte in a cluster time: hours ahead, but a time that can be.
    @MainActor
    func testAFilmWithOneTimeHoursAheadStillEnds() throws {
        let film = try P1.film(in: scratch)
        plays(try P1.damaged(film, cluster: 3, time: 7_200_000), toTheEndWithin: 25)
    }

    /// One picture far ahead that nothing can call wrong (the film says nothing of its length, so it is inside what is known of it): the pictures after it
    /// bring the end of what is queued back.
    @MainActor
    func testOnePictureFarAheadDoesNotMoveTheEnd() throws {
        let film = try P1.film(in: scratch)
        let url = try P1.damaged(film, cluster: 3, keepsLength: false)
        var bytes = [UInt8](try Data(contentsOf: url))
        let file = try AdvO1Case.MKV(url)
        let cluster = file.parts.filter { $0.id == 0x1F43_B675 }[2]
        // A picture (track 1) that is no key picture: thirty seconds after its cluster instead of a fraction of one.
        let block = try XCTUnwrap(file.kids(cluster).first { $0.id == 0xA3 && bytes[$0.body.lowerBound] == 0x81 && bytes[$0.body.lowerBound + 3] & 0x80 == 0 })
        bytes[block.body.lowerBound + 1] = 0x75
        bytes[block.body.lowerBound + 2] = 0x30
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        plays(url, toTheEndWithin: 22)
    }

    /// A film that says it is shorter than it is: its times go on past the length without a leap, and they are kept.
    @MainActor
    func testTimesPastTheStatedLengthWithoutALeapAreKept() throws {
        let film = try P1.film(in: scratch)
        var bytes = [UInt8](try Data(contentsOf: film))
        // Duration (0x4489, eight bytes of a double, in milliseconds).
        let at = try XCTUnwrap((0..<bytes.count - 11).first { bytes[$0] == 0x44 && bytes[$0 + 1] == 0x89 && bytes[$0 + 2] == 0x88 })
        for (i, byte) in withUnsafeBytes(of: Double(1500).bitPattern.bigEndian, Array.init).enumerated() { bytes[at + 3 + i] = byte }
        let short = scratch.appendingPathComponent("short.mkv")
        try Data(bytes).write(to: short)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: short.path)
        let engine = try HybridEngine(url: short, options: EngineOptions())
        defer { engine.shutdown() }
        XCTAssertEqual(engine.duration, 1.5, accuracy: 0.1)
        engine.volume = 0
        engine.load()
        engine.play()
        Y1.spin(30) { engine.currentTime > 3.6 }
        XCTAssertGreaterThan(engine.currentTime, 3.6, "pictures past the stated length still have their times")
    }

    /// Stepping forward at the end of a film.
    @MainActor
    func testSteppingAtTheEndStaysAtTheEnd() throws {
        let film = try P1.film(in: scratch)
        let model = Y1.model()
        defer { model.close() }
        model.open(film)
        XCTAssertTrue(Y1.ready(model, film))
        model.seek(to: model.duration - 1)
        model.play()
        Y1.spin(30) { model.reachedEnd }
        XCTAssertTrue(model.reachedEnd)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        for _ in 0..<12 { model.stepFrame(forward: true); Y1.spin(0.05) }
        XCTAssertLessThan(engine.currentTime, model.duration + 0.06)
        XCTAssertLessThan(model.currentTime, model.duration + 0.06)
    }
}
