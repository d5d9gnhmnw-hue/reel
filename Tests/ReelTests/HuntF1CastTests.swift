import Network
import XCTest
@testable import Reel

/// Casting: what the seek offers, when a finished stream closes, and what the window does when it gets to the end first.
@MainActor
final class HuntF1CastTests: XCTestCase {
    private static var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    }

    private func waitFor(_ timeout: Double = 10, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func model(_ files: [String]) async throws -> PlayerModel {
        let urls = files.map { Self.fixtures.appendingPathComponent($0) }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(urls[0], playlist: .explicit(urls))
        await waitFor { model.status == .ready }
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        return model
    }

    private func cast(_ model: PlayerModel, to fake: CastTests.FakeReceiver) async throws -> CastWindowState {
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        return cast
    }

    func testASeekIsOnlySentForSegmentsThePlaylistLists() async throws {
        // A live session with no source: nothing appends to its store but this test.
        let session = try await StreamSession.startLive(host: "127.0.0.1", hasAudio: false, hasVideo: true)
        defer { session.stop() }
        let store = session.store
        for _ in 0..<30 { store.append(segment: Data([1]), duration: 2) }
        store.setInitialization(Data([0]))
        XCTAssertTrue(store.playlist()?.contains("#EXT-X-MEDIA-SEQUENCE:20\n") == true, "the playlist begins at 40 s")
        XCTAssertFalse(session.canSeekInside(29), "29 s is held by the store but not listed")
        XCTAssertFalse(session.canSeekInside(40.5))
        XCTAssertTrue(session.canSeekInside(41.5))
        XCTAssertTrue(session.canSeekInside(57))
    }

    // MARK: A finished stream

    private func finishedCast() async throws -> (PlayerModel, CastWindowState, CastTests.FakeReceiver, StreamSession) {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        let model = try await model(["pattern-h264-aac.mp4"])
        model.streamState.graceSeconds = 1.5
        let cast = try await cast(model, to: fake)
        let session = try XCTUnwrap(model.streamState.session)
        await waitFor(30) { session.store.isFinished }
        XCTAssertTrue(session.store.isFinished)
        return (model, cast, fake, session)
    }

    func testAFinishedStreamStaysWhileTheChromecastIsPaused() async throws {
        let (model, cast, fake, session) = try await finishedCast()
        defer { fake.stop(); model.close() }
        cast.togglePause()
        await waitFor { cast.isPaused }
        try await Task.sleep(for: .seconds(3.5))
        XCTAssertEqual(cast.phase, .casting, "paused on the receiver: the cast goes on")
        XCTAssertTrue(session.isListening)
        cast.togglePause()
        await waitFor { !cast.isPaused }
        try await Task.sleep(for: .seconds(3))
        XCTAssertTrue(session.isListening, "playing on the receiver")
        fake.finishMedia()
        await waitFor { !session.isListening }
        XCTAssertFalse(session.isListening, "a receiver that finished no longer holds the stream")
        model.stopStreaming()
    }

    func testAFinishedStreamClosesWhenTheChromecastIsGone() async throws {
        let (model, cast, fake, session) = try await finishedCast()
        defer { model.close() }
        cast.togglePause()
        await waitFor { cast.isPaused }
        fake.stop()
        await waitFor { !session.isListening }
        XCTAssertFalse(session.isListening)
        XCTAssertNil(model.streamState.session, "no listener and no stream left behind")
        XCTAssertEqual(cast.phase, .idle)
    }

    func testAFinishedStreamStaysWhileTheTVIsPausedAndClosesWhenItIsGone() async throws {
        let renderer = try DLNATests.Renderer()
        let model = try await model(["pattern-h264-aac.mp4"])
        defer { model.close() }
        model.streamState.graceSeconds = 1.5
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([renderer.device])
        renderer.setState("PAUSED_PLAYBACK")
        await dlna.send(model: model)
        let session = try XCTUnwrap(model.streamState.session)
        await waitFor(30) { session.store.isFinished }
        renderer.setState("PAUSED_PLAYBACK")
        try await Task.sleep(for: .seconds(3.5))
        XCTAssertEqual(dlna.phase, .playing)
        XCTAssertTrue(session.isListening, "paused on the TV")
        renderer.stop()
        await waitFor(30) { !session.isListening }
        XCTAssertFalse(session.isListening, "a TV that stopped answering does not keep the stream")
        XCTAssertEqual(dlna.phase, .idle)
    }

    // MARK: The window gets to the end first

    func testTheWindowDoesNotOpenTheNextFileOverACast() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = try await model(["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"])
        defer { model.close() }
        let cast = try await cast(model, to: fake)
        let first = model.url
        let session = try XCTUnwrap(model.streamState.session)
        model.seek(to: model.duration - 0.6)
        model.play()
        await waitFor(20) { model.reachedEnd }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(model.url, first, "the window stays on the file that is cast")
        XCTAssertEqual(cast.phase, .casting, "and the cast goes on")
        XCTAssertTrue(session.isListening)
        model.stopStreaming()
    }

    func testTheWindowDoesNotOpenTheNextFileOverATV() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model(["pattern-h264-aac.mp4", "pattern-hevc-aac.mp4"])
        defer { model.close() }
        let dlna = model.streamState.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([renderer.device])
        await dlna.send(model: model)
        let first = model.url
        model.seek(to: model.duration - 0.6)
        model.play()
        await waitFor(20) { model.reachedEnd }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(model.url, first)
        XCTAssertEqual(dlna.phase, .playing)
        model.stopStreaming()
    }
}

/// A long pause on the receiver: the file must not be read on past the place it is paused at.
@MainActor
final class HuntF1PauseTests: XCTestCase {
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

    /// Seconds of the file the stream read while `seconds` passed.
    private func read(_ session: StreamSession, over seconds: Double) async throws -> Double {
        let before = session.productionStats.producedSeconds
        try await Task.sleep(for: .seconds(seconds))
        return session.productionStats.producedSeconds - before
    }

    func testAPausedChromecastKeepsItsPlaceAndGoesOnAfterwards() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = try await model()
        defer { model.close() }
        let cast = model.streamState.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast Ultra", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { CastClient(transport: NWCastTransport(endpoint: $0.endpoint, tls: false)) }
        await cast.cast(model: model)
        let session = try XCTUnwrap(model.streamState.session)
        await waitFor(20) { session.productionStats.producedSeconds >= 12 }
        cast.togglePause()
        await waitFor { cast.isPaused }
        try await Task.sleep(for: .milliseconds(300))
        let held = try await read(session, over: 4)
        XCTAssertLessThan(held, 0.5, "paused on the receiver: nothing more is read")
        cast.togglePause()
        await waitFor { !cast.isPaused }
        let resumed = try await read(session, over: 4)
        XCTAssertGreaterThan(resumed, 2, "playing again")
        XCTAssertLessThan(resumed, 7, "at playing speed, not making up for the pause")
        cast.togglePause()
        await waitFor { cast.isPaused }
        cast.stop()
        model.stopStreaming()
    }

    func testAPausedTVKeepsItsPlaceAndStoppingSendingLetsTheStreamGoOn() async throws {
        let renderer = try DLNATests.Renderer()
        defer { renderer.stop() }
        let model = try await model()
        defer { model.close() }
        let stream = model.streamState
        // The owner's own stream: sending to the TV joins it and leaving must not leave it held.
        await stream.start(model: model)
        let session = try XCTUnwrap(stream.session)
        let dlna = stream.dlna
        dlna.pollInterval = .milliseconds(100)
        dlna.apply([renderer.device])
        renderer.setState("PLAYING")
        await dlna.send(model: model)
        await waitFor(20) { session.productionStats.producedSeconds >= 12 }
        renderer.setState("PAUSED_PLAYBACK")
        await waitFor { dlna.isPaused }
        try await Task.sleep(for: .milliseconds(300))
        let held = try await read(session, over: 4)
        XCTAssertLessThan(held, 0.5, "paused on the TV: nothing more is read")
        dlna.stop(streamState: stream)
        let after = try await read(session, over: 4)
        XCTAssertGreaterThan(after, 2, "the web address goes on")
        model.stopStreaming()
    }
}
