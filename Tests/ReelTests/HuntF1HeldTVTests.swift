import XCTest
@testable import Reel

/// A stream sent to a TV must not stay held while the TV is waiting for it.
@MainActor
final class HuntF1HeldTVTests: XCTestCase {
    private func waitFor(_ timeout: Double = 10, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func model() async throws -> PlayerModel {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("f1-long-stream.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac"], seconds: 120)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(url)
        await waitFor { model.status == .ready }
        model.pause()
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        return model
    }

    private func sending(_ model: PlayerModel, _ renderer: DLNATests.Renderer) async -> DLNAWindowState {
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        XCTAssertEqual(dlna.phase, .playing, dlna.failure ?? "")
        return dlna
    }

    /// The pause is taken on the TV, the place is moved far away, and the TV says "loading" until it has enough pieces.
    func testAPausedTVThatSaysTransitioningAfterAFarSeekGetsItsStream() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model()
        defer { model.close() }
        let dlna = await sending(model, renderer)
        renderer.setState("PAUSED_PLAYBACK")
        await waitFor { dlna.isPaused }
        renderer.playGives = "TRANSITIONING"
        renderer.addressDelay = 1
        await dlna.seek(to: 90, model: model)
        let session = try XCTUnwrap(model.streamState.session)
        // More than the stream's first lead, so only a stream that is not held can give it.
        await waitFor(20) { session.productionStats.producedSeconds >= 18 }
        XCTAssertGreaterThanOrEqual(session.productionStats.producedSeconds, 18, "the TV is loading: the stream must go on")
        renderer.setState("PLAYING")
        dlna.stop(streamState: model.streamState)
        model.stopStreaming()
    }

    /// The new stream is not held while the TV is still being given its address (it says "paused" about the old one).
    func testAStreamStartingForASeekIsNotHeld() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model()
        defer { model.close() }
        let dlna = await sending(model, renderer)
        renderer.setState("PAUSED_PLAYBACK")
        await waitFor { dlna.isPaused }
        let old = try XCTUnwrap(model.streamState.session)
        renderer.addressDelay = 2
        let seek = Task { await dlna.seek(to: 90, model: model) }
        await waitFor { model.streamState.session.map { $0 !== old } == true }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(model.streamState.session?.isHeld, false)
        await seek.value
        dlna.stop(streamState: model.streamState)
        model.stopStreaming()
    }

    /// Paused (the stream waits), then Play: a TV that says "loading" may need new pieces, so the hold goes before it says "playing".
    func testLoadingAfterAPauseLetsTheStreamGoOn() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model()
        defer { model.close() }
        let dlna = await sending(model, renderer)
        let session = try XCTUnwrap(model.streamState.session)
        renderer.setState("PAUSED_PLAYBACK")
        await waitFor { session.isHeld }
        XCTAssertTrue(session.isHeld, "paused on the TV: the stream waits")
        renderer.setState("TRANSITIONING")
        await waitFor(3) { !session.isHeld }
        XCTAssertFalse(session.isHeld, "the TV is loading: the stream goes on")
        dlna.stop(streamState: model.streamState)
        model.stopStreaming()
    }

    /// Paused before anything was made (the TV's remote, at once): the first pieces are made all the same, then nothing more.
    func testAHoldDoesNotStopTheFirstPieces() async throws {
        let model = try await model()
        defer { model.close() }
        let info = try XCTUnwrap(model.info)
        let store = StreamStore()
        let producer = FileStreamProducer(url: try XCTUnwrap(model.url), plan: StreamPlan.make(info: info), store: store)
        producer.setHeld(true)
        producer.start()
        defer { producer.stop() }
        await waitFor { producer.stats.producedSeconds >= 11 }
        XCTAssertGreaterThanOrEqual(producer.stats.producedSeconds, 11, "a TV needs pieces before it can be anything but loading")
        try await Task.sleep(for: .milliseconds(500))
        let before = producer.stats.producedSeconds
        try await Task.sleep(for: .seconds(3))
        XCTAssertLessThan(producer.stats.producedSeconds - before, 0.5, "and then it holds")
    }
}
