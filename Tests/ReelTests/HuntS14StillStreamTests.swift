import AVFoundation
import XCTest
@testable import Reel

/// A stream of a screen or window that stands still.
final class HuntS14StillStreamTests: XCTestCase {
    private func picture(_ n: Int = 0, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) throws -> CMSampleBuffer {
        let pixels = try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 320, height: 180, index: n))
        return try XCTUnwrap(SyntheticMedia.videoSample(pixels, time: time))
    }

    private func end(_ producer: LiveStreamProducer) {
        producer.stop()
        _ = StreamTeardown.group.wait(timeout: .now() + 5)
    }

    func testOnePictureGivesPiecesForAsLongAsItStands() async throws {
        let store = StreamStore()
        let producer = LiveStreamProducer(store: store, expectsAudio: false)
        producer.sourceStandsStill = true
        defer { end(producer) }
        producer.liveSource(didOutputVideo: try picture())
        try await Task.sleep(for: .seconds(8))
        XCTAssertGreaterThanOrEqual(store.segmentCount, 2)
        XCTAssertNil(producer.stats.failure)
    }

    func testThePictureThatWaitedForSoundIsNotLost() async throws {
        let store = StreamStore()
        let producer = LiveStreamProducer(store: store, expectsAudio: true)
        producer.sourceStandsStill = true
        defer { end(producer) }
        producer.handOver(StillPicture(try picture()))
        try await Task.sleep(for: .seconds(7))
        XCTAssertGreaterThanOrEqual(store.segmentCount, 1)
        XCTAssertNil(producer.stats.failure)
    }

    /// "Stop Sharing" in the system's menu bar ends the capture: the stream of what is no longer shared ends with it.
    @MainActor
    func testAStreamEndsWhenTheSharingIsStopped() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: false, title: "Test Screen", kind: .screen), request: LiveRequest(kind: .screen, title: "Test Screen"))
        defer { model.close() }
        let ready = Date().addingTimeInterval(5)
        while !(model.status == .ready && model.isPlaying), Date() < ready { try await Task.sleep(for: .milliseconds(10)) }
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active)
        let engine = try XCTUnwrap(model.engine as? LiveEngine)
        engine.backend(didFail: LiveError.failed("The sharing was stopped."))
        let ended = Date().addingTimeInterval(5)
        while state.phase != .off, Date() < ended { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(state.phase, .off)
        XCTAssertNotNil(state.failure)
        XCTAssertNil(state.session)
    }

    /// A picture captured before the last repeat was made comes after it: the stream goes on, and the pieces tell the true length.
    func testARealPictureAfterARepeatKeepsTimesRising() async throws {
        let store = StreamStore()
        let producer = LiveStreamProducer(store: store, expectsAudio: false)
        producer.sourceStandsStill = true
        defer { end(producer) }
        let clock = CMClockGetHostTimeClock()
        producer.liveSource(didOutputVideo: try picture())
        try await Task.sleep(for: .seconds(3))
        for n in 1...10 {
            producer.liveSource(didOutputVideo: try picture(n, at: CMClockGetTime(clock) - CMTime(value: 4, timescale: 10)))
            try await Task.sleep(for: .milliseconds(33))
        }
        let before = store.segmentCount
        try await Task.sleep(for: .seconds(4))
        XCTAssertNil(producer.stats.failure)
        XCTAssertGreaterThan(store.segmentCount, before)
        let listed = try XCTUnwrap(store.playlist()).components(separatedBy: "\n").filter { $0.hasPrefix("#EXTINF:") }
            .compactMap { Double($0.dropFirst(8).dropLast()) }.reduce(0, +)
        var file = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { file.append(try XCTUnwrap(store.segment(i))) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("s14-still-\(UUID().uuidString).mp4")
        try file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let demuxer = try Demuxer(url: url)
        var times: [Double] = []
        while case .packet(let p) = demuxer.readPacket() { if let t = FFmpeg.seconds(p.pointer.pointee.pts, demuxer.timeBase(p.streamIndex)) { times.append(t) } }
        times.sort()
        XCTAssertGreaterThan(times.count, 10)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertLessThan(b - a, 0.4) }
        let span = (times.last ?? 0) - (times.first ?? 0)
        XCTAssertEqual(listed, span, accuracy: 0.45)
    }
}
