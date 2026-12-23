import AVFoundation
import XCTest
@testable import Reel

/// The native engine's dropped and late figures on real files: variable frame rate, seeks, high speed, and who keeps the frame meter alive.
@MainActor
final class HuntF1NativeStatsTests: XCTestCase {
    private func fixture(_ name: String, _ filter: String?, seconds: Double, rate: [String] = []) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var args = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"]
        if let filter { args += ["-vf", filter, "-fps_mode", "passthrough"] }
        return try Fixtures.make(name, args + rate, seconds: seconds)
    }

    private func start(_ url: URL, rate: Float = 1) async throws -> NativeEngine {
        let engine = NativeEngine(url: url, info: try? MediaProbe.probe(url))
        engine.load()
        for _ in 0..<200 where engine.item?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(25)) }
        try reelSkipUnless(engine.item?.status == .readyToPlay, "the system player did not open the fixture")
        engine.rate = rate
        engine.play()
        return engine
    }

    /// Reads the statistics twice a second (as the panel does) for `seconds` and returns the last answer.
    private func watch(_ engine: NativeEngine, seconds: Double) async throws -> PlaybackStatistics {
        var stats = engine.statistics()
        for _ in 0..<max(1, Int(seconds * 2)) {
            try await Task.sleep(for: .milliseconds(500))
            stats = engine.statistics()
        }
        return stats
    }

    private func checkNothingFalselyDropped(_ url: URL, label: String) async throws {
        let engine = try await start(url)
        defer { engine.shutdown() }
        let stats = try await watch(engine, seconds: 6)
        print("HUNTF1 \(label): delivered=\(stats.framesDelivered ?? -1) dropped=\(stats.droppedFrames.map(String.init) ?? "-") late=\(stats.lateFrames.map(String.init) ?? "-")")
        XCTAssertGreaterThan(stats.framesDelivered ?? 0, 60, "the meter saw the file play")
        XCTAssertLessThanOrEqual(stats.droppedFrames ?? 0, 2, "\(label): a file that plays perfectly has nothing dropped")
    }

    func testAnExtraHalfStepPictureIsNotCountedAsManyDroppedOnes() async throws {
        let url = try fixture("f1-halfstep.mp4", "fps=60,select='not(mod(n\\,2))+eq(mod(n\\,160)\\,1)'", seconds: 8)
        try await checkNothingFalselyDropped(url, label: "half-step")
    }

    func testAScreenRecordingThatWritesNothingWhileNothingChangesDropsNothing() async throws {
        let url = try fixture("f1-screen.mp4", "select='lt(mod(t\\,2)\\,1)+not(mod(n\\,12))'", seconds: 8)
        try await checkNothingFalselyDropped(url, label: "screen")
    }

    func testAFileThatChangesFromTwentyFourToThirtyDropsNothing() async throws {
        let url = try fixture("f1-24to30.mp4", "fps=120,select='if(lt(t\\,3)\\,not(mod(n\\,5))\\,not(mod(n\\,4)))'", seconds: 8)
        try await checkNothingFalselyDropped(url, label: "24to30")
    }

    func testSeeksWhilePlayingAddNoDroppedPictures() async throws {
        let url = try fixture("f1-steady30.mp4", nil, seconds: 60)
        let engine = try await start(url)
        defer { engine.shutdown() }
        let before = try await watch(engine, seconds: 2).droppedFrames ?? 0
        for _ in 0..<20 {
            engine.seek(to: engine.currentTime + 0.4)
            try await Task.sleep(for: .milliseconds(250))
        }
        let small = try await watch(engine, seconds: 1).droppedFrames ?? 0
        for _ in 0..<5 {
            engine.seek(to: engine.currentTime + 5)
            try await Task.sleep(for: .milliseconds(400))
        }
        let after = try await watch(engine, seconds: 1).droppedFrames ?? 0
        print("HUNTF1 seeks: dropped before=\(before) after20small=\(small) after5big=\(after)")
        XCTAssertLessThanOrEqual(after - before, 3, "seeks are not lost pictures")
    }

    private func checkHighSpeed(_ url: URL, rate: Float, label: String) async throws {
        let engine = try await start(url, rate: rate)
        defer { engine.shutdown() }
        let stats = try await watch(engine, seconds: 4)
        let frames = stats.framesDelivered ?? 0, late = stats.lateFrames ?? 0
        print("HUNTF1 \(label): delivered=\(frames) late=\(late) dropped=\(stats.droppedFrames.map(String.init) ?? "-")")
        XCTAssertGreaterThan(frames, 100)
        XCTAssertLessThan(Double(late), Double(frames) * 0.05, "\(label): the polling delay is not the player being late")
        if rate > 1.05 { XCTAssertEqual(stats.droppedFrames ?? 0, 0, "skipping at speed is on purpose") }
    }

    func testThirtyAtEightTimesSpeedIsNotLate() async throws {
        try await checkHighSpeed(try fixture("f1-steady30.mp4", nil, seconds: 60), rate: 8, label: "30fps at 8x")
    }

    func testSixtyAtThreeTimesSpeedIsNotLate() async throws {
        let url = try fixture("f1-steady60.mp4", "fps=60", seconds: 30)
        try await checkHighSpeed(url, rate: 3, label: "60fps at 3x")
    }

    // MARK: Who keeps the meter alive

    private func model(_ url: URL) async throws -> (PlayerModel, NativeEngine) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(url)
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(for: .milliseconds(25)) }
        let engine = try XCTUnwrap(model.engine as? NativeEngine, "the native engine plays this")
        model.play()
        return (model, engine)
    }

    private func wait(_ seconds: Double = 0.4) async throws { try await Task.sleep(for: .seconds(seconds)) }

    func testClosingThePanelAndPausingStopTheMeterAndReopeningBringsItBack() async throws {
        let url = try fixture("f1-steady30.mp4", nil, seconds: 60)
        let (model, engine) = try await model(url)
        defer { model.close() }
        try await wait(1)
        XCTAssertFalse(engine.frameMeter.isPolling, "no panel yet")
        model.showsStatistics = true
        try await wait(1.5)
        XCTAssertTrue(engine.frameMeter.isPolling)
        XCTAssertTrue(engine.frameMeter.isAttached)
        model.showsStatistics = false
        try await wait()
        XCTAssertFalse(engine.frameMeter.isPolling, "closed panel: nothing polls")
        XCTAssertFalse(engine.frameMeter.isAttached, "closed panel: nothing attached")
        let seen = engine.frameMeter.counter.readout.frames
        try await wait(1)
        XCTAssertEqual(engine.frameMeter.counter.readout.frames, seen, "and nothing more is counted")
        model.showsStatistics = true
        try await wait(1.5)
        XCTAssertTrue(engine.frameMeter.isPolling, "reopened")
        XCTAssertGreaterThan(engine.frameMeter.counter.readout.frames, seen)
        model.pause()
        try await wait()
        XCTAssertFalse(engine.frameMeter.isPolling, "paused: nothing polls, although the panel keeps reading")
        XCTAssertFalse(engine.frameMeter.isAttached)
        try await wait(1)
        XCTAssertFalse(engine.frameMeter.isPolling)
        model.play()
        try await wait(1.5)
        XCTAssertTrue(engine.frameMeter.isPolling, "playing again")
        XCTAssertNotNil(model.statistics?.framesDelivered)
    }

    func testAHiddenWindowIsNotReadFor() async throws {
        let url = try fixture("f1-steady30.mp4", nil, seconds: 60)
        let (model, engine) = try await model(url)
        defer { model.close() }
        var visible = true
        model.windowCanBeSeen = { visible }
        model.showsStatistics = true
        try await wait(1.5)
        XCTAssertTrue(engine.frameMeter.isPolling)
        visible = false
        try await wait(1)
        XCTAssertFalse(engine.frameMeter.isPolling, "minimized or hidden: nothing polls")
        XCTAssertFalse(engine.frameMeter.isAttached)
        visible = true
        try await wait(1.5)
        XCTAssertTrue(engine.frameMeter.isPolling, "back again")
    }

    func testAHighFrameRateFileShowsNoDroppedFigure() async throws {
        let url = try fixture("f1-240.mp4", "fps=240", seconds: 6)
        let engine = try await start(url)
        defer { engine.shutdown() }
        let stats = try await watch(engine, seconds: 3)
        XCTAssertGreaterThan(stats.framesDelivered ?? 0, 200)
        XCTAssertNil(stats.droppedFrames, "a figure the polling could make false is left out")
    }

    func testAFileChangeMovesTheMeterToTheNewEngine() async throws {
        let first = try fixture("f1-steady30.mp4", nil, seconds: 60)
        let second = try fixture("f1-screen.mp4", "select='lt(mod(t\\,2)\\,1)+not(mod(n\\,12))'", seconds: 8)
        let (model, old) = try await model(first)
        defer { model.close() }
        model.showsStatistics = true
        try await wait(1.5)
        XCTAssertTrue(old.frameMeter.isPolling)
        model.open(second)
        for _ in 0..<200 where model.status != .ready || model.engine === old { try await wait(0.025) }
        let new = try XCTUnwrap(model.engine as? NativeEngine)
        model.play()
        try await wait(1.5)
        XCTAssertFalse(old.frameMeter.isPolling)
        XCTAssertFalse(old.frameMeter.isAttached)
        XCTAssertTrue(new.frameMeter.isPolling)
    }

    func testAMeterNobodyReadsStopsByItself() async throws {
        let url = try fixture("f1-steady30.mp4", nil, seconds: 60)
        let engine = try await start(url)
        defer { engine.shutdown() }
        _ = engine.statistics()
        try await wait(0.5)
        XCTAssertTrue(engine.frameMeter.isPolling)
        try await wait(4.5)
        XCTAssertFalse(engine.frameMeter.isPolling, "one read, then silence: the meter lets go")
        XCTAssertFalse(engine.frameMeter.isAttached)
    }
}
