import AVFoundation
import XCTest
@testable import Reel

/// The native engine's dropped and late picture counts (NativeFrameMeter) and the extended engine's audio underrun count (AudioUnderrunCounter):
/// the counting rules with injected conditions, then each engine on a real file.
@MainActor
final class FrameAndUnderrunCounterTests: XCTestCase {
    private func feed(_ counter: FrameGapCounter, _ times: [Double], lag: Double = 0.002, rate: Float = 1) {
        for t in times { counter.note(display: t, clock: t + lag, rate: rate) }
    }
    private func frames(from: Int, to: Int, fps: Double = 24) -> [Double] { (from..<to).map { Double($0) / fps } }

    func testASteadyRunCountsNothingDroppedOrLate() {
        let counter = FrameGapCounter()
        counter.setFrameRate(24)
        counter.setPictureTimes(SteadyTimes(fps: 24))
        feed(counter, frames(from: 0, to: 240))
        XCTAssertEqual(counter.readout, FrameGapCounter.Readout(frames: 240, dropped: 0, late: 0))
    }

    func testPicturesTheMediaClockJumpedOverAreDropped() {
        let counter = FrameGapCounter()
        counter.setFrameRate(24)
        counter.setPictureTimes(SteadyTimes(fps: 24))
        feed(counter, frames(from: 0, to: 30) + frames(from: 33, to: 60) + frames(from: 61, to: 90))
        XCTAssertEqual(counter.readout.dropped, 4)
        XCTAssertEqual(counter.readout.frames, 30 + 27 + 29)
    }

    func testTheFileItsOwnTimesAreEnoughWhenItSaysNoFrameRate() {
        let counter = FrameGapCounter()
        counter.setPictureTimes(SteadyTimes(fps: 30))
        feed(counter, frames(from: 0, to: 20, fps: 30) + frames(from: 22, to: 40, fps: 30))
        XCTAssertEqual(counter.readout.dropped, 2)
    }

    func testASeekOrAPauseIsNotLostPictures() {
        let counter = FrameGapCounter()
        counter.setFrameRate(24)
        counter.setPictureTimes(SteadyTimes(fps: 24))
        feed(counter, frames(from: 0, to: 24))
        counter.reset()
        feed(counter, frames(from: 240, to: 264))
        counter.note(display: 11, clock: 11, rate: 0)
        feed(counter, frames(from: 264, to: 280))
        XCTAssertEqual(counter.readout.dropped, 0)
        feed(counter, frames(from: 400, to: 420))
        XCTAssertEqual(counter.readout.dropped, 0, "a jump of more than a second with no reset is a chapter change, not lost pictures")
    }

    func testFasterPlaybackSkipsPicturesOnPurpose() {
        let counter = FrameGapCounter()
        counter.setFrameRate(24)
        counter.setPictureTimes(SteadyTimes(fps: 24))
        feed(counter, stride(from: 0.0, to: 5, by: 2.0 / 24).map { $0 }, rate: 2)
        XCTAssertEqual(counter.readout.dropped, 0)
    }

    func testPicturesNoticedHalfAFrameLateAreLateOnceTheGraceIsOver() {
        let counter = FrameGapCounter()
        counter.setFrameRate(24)
        counter.setPictureTimes(SteadyTimes(fps: 24))
        feed(counter, frames(from: 0, to: 48), lag: 0.030)
        XCTAssertGreaterThan(counter.readout.late, 38)
        XCTAssertLessThanOrEqual(counter.readout.late, 42)
        let slack = FrameGapCounter()
        slack.setFrameRate(24)
        slack.setPictureTimes(SteadyTimes(fps: 24))
        feed(slack, frames(from: 0, to: 48), lag: 0.015)
        XCTAssertEqual(slack.readout.late, 0)
    }

    func testSoundThatKeepsUpIsNeverAnUnderrun() {
        let counter = AudioUnderrunCounter()
        for i in 0..<300 { counter.look(clock: Double(i) / 30, queuedEnd: Double(i) / 30 + 1.2, eligible: true) }
        XCTAssertEqual(counter.readout.underruns, 0)
        XCTAssertTrue(counter.readout.watched)
    }

    func testADrySpellCountsOnceAndMeasuresItsLength() {
        let counter = AudioUnderrunCounter()
        for i in 0..<30 { counter.look(clock: Double(i) / 30, queuedEnd: 5, eligible: true) }
        for i in 150..<180 { counter.look(clock: Double(i) / 30, queuedEnd: 5, eligible: true) }
        XCTAssertEqual(counter.readout.underruns, 1)
        XCTAssertEqual(counter.readout.seconds, 0.97, accuracy: 0.1)
        for i in 180..<200 { counter.look(clock: Double(i) / 30, queuedEnd: 9, eligible: true) }
        for i in 200..<230 { counter.look(clock: Double(i) / 30, queuedEnd: 6.6, eligible: true) }
        XCTAssertEqual(counter.readout.underruns, 2)
    }

    func testPausesSeeksAndTheEndOfTheSoundAreNotUnderruns() {
        let counter = AudioUnderrunCounter()
        for i in 0..<60 { counter.look(clock: 10 + Double(i) / 30, queuedEnd: 0, eligible: false) }
        XCTAssertEqual(counter.readout.underruns, 0)
        XCTAssertFalse(counter.readout.watched)
        counter.look(clock: 10, queuedEnd: 8, eligible: true)
        counter.interrupt()
        counter.look(clock: 10.5, queuedEnd: 8, eligible: false)
        counter.look(clock: 11, queuedEnd: 13, eligible: true)
        XCTAssertEqual(counter.readout.underruns, 1)
        XCTAssertEqual(counter.readout.seconds, 2, accuracy: 0.001)
    }

    func testTheStatisticsRowWordsTheCounts() {
        var stats = PlaybackStatistics(engine: .extended)
        XCTAssertNil(stats.audioUnderrunText)
        stats.audioUnderruns = 0
        XCTAssertEqual(stats.audioUnderrunText, "none")
        stats.audioUnderruns = 2; stats.audioUnderrunSeconds = 0.314
        XCTAssertEqual(stats.audioUnderrunText, "2 · 0.31 s of silence")
    }

    func testTheNativeEngineReportsFramesDroppedAndLateAndAttachesNothingBeforeTheFirstRead() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("frame-meter-native.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-r", "30", "-c:a", "aac"], seconds: 8)
        let engine = NativeEngine(url: url, info: try? MediaProbe.probe(url))
        defer { engine.shutdown() }
        engine.load()
        for _ in 0..<200 where engine.item?.status != .readyToPlay { try await Task.sleep(for: .milliseconds(25)) }
        try reelSkipUnless(engine.item?.status == .readyToPlay, "the system player did not open the fixture")
        engine.play()
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(engine.frameMeter.isAttached, "nothing is attached while statistics have never been read")
        XCTAssertFalse(engine.frameMeter.isPolling, "and nothing polls")
        XCTAssertEqual(engine.frameMeter.counter.readout.frames, 0)
        XCTAssertNil(engine.statistics().droppedFrames, "the first read only starts the meter")
        XCTAssertTrue(engine.frameMeter.isAttached)
        XCTAssertTrue(engine.frameMeter.isPolling)
        try await Task.sleep(for: .seconds(3))
        let stats = engine.statistics()
        let frames = try XCTUnwrap(stats.framesDelivered, "the native engine counts the pictures it plays")
        XCTAssertGreaterThan(frames, 45, "three seconds of 30 fps (a loaded machine may show fewer, but not under half)")
        XCTAssertNotNil(stats.droppedFrames)
        XCTAssertNotNil(stats.lateFrames)
        let droppedBefore = stats.droppedFrames ?? 0
        engine.seek(to: 1)
        try await Task.sleep(for: .seconds(1))
        XCTAssertLessThanOrEqual((engine.statistics().droppedFrames ?? 0) - droppedBefore, 3, "a seek back is not dozens of dropped pictures")
        engine.shutdown()
        XCTAssertFalse(engine.frameMeter.isAttached, "the output goes away with the engine")
        XCTAssertFalse(engine.frameMeter.isPolling)
    }

    func testTheExtendedEngineCountsAudioUnderrunsAndOnAFileKeepingUpFindsNone() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("underrun-steady.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 12)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        engine.play()
        let end = Date().addingTimeInterval(8)
        while Date() < end, !(engine.isPlaying && engine.currentTime > 4) { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        let stats = engine.statistics()
        XCTAssertEqual(stats.audioUnderruns, 0, "a file read from disk keeps the renderer fed")
        XCTAssertEqual(stats.audioUnderrunText, "none")
        engine.audioUnderruns.look(clock: 100, queuedEnd: 90, eligible: true)
        engine.audioUnderruns.look(clock: 100.5, queuedEnd: 90, eligible: true)
        let after = engine.statistics()
        XCTAssertGreaterThanOrEqual(after.audioUnderruns ?? 0, 1)
        XCTAssertGreaterThan(after.audioUnderrunSeconds ?? 0, 9)
    }
}

/// A file with a picture every 1/fps seconds, for the injected tests.
struct SteadyTimes: PictureTimes {
    var fps: Double
    func pictures(between first: Double, and second: Double) -> [Double]? {
        var found: [Double] = []
        var k = (first * fps).rounded(.down) + 1
        while k / fps < second - 0.0005 {
            if k / fps > first + 0.0005 { found.append(k / fps) }
            k += 1
        }
        return found
    }
}
