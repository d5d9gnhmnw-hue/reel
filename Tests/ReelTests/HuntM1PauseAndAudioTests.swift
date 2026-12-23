import AVFoundation
import XCTest
@testable import Reel

/// Lane M1: a pause or the sleep timer in a waiting state (audit ENGINES 6), pass-through volume (10), the pitch algorithm (17).
@MainActor
final class HuntM1PauseAndAudioTests: HuntM1Case {
    // MARK: 6 — reconnecting

    /// A stream that dropped and is waiting for its next try.
    private func reconnecting(_ server: StubServer, _ model: PlayerModel) async throws {
        model.open(server.base("/song.mp3"), autoplay: true)
        await spin(20) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying)
        model.engine?.pause()   // the drop stops the engine
        XCTAssertTrue(model.networkPlaybackFailed(NSError(domain: "Reel", code: -5)), "a try is scheduled")
    }

    private func server() throws -> StubServer {
        let file = try tone("net.mp3", seconds: 20, codec: ["-c:a", "libmp3lame", "-b:a", "64k"])
        let server = try StubServer()
        server.serve("/song.mp3", data: try Data(contentsOf: file))
        return server
    }

    func testAPauseWhileReconnectingIsKept() async throws {
        let server = try server(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        try await reconnecting(server, model)
        model.pause()
        await spin(3)
        XCTAssertEqual(model.status, .ready, "it reconnected")
        XCTAssertFalse(model.isPlaying, "and stayed paused")
    }

    func testTheSleepTimerFiringWhileReconnectingIsKept() async throws {
        let server = try server(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        try await reconnecting(server, model)
        var now = Date()
        let timer = SleepTimer(now: { now }, targets: { [model] }, drivesItself: false)
        timer.start(.minutes(1))
        now = now.addingTimeInterval(61)
        timer.tick()
        XCTAssertEqual(timer.firedCount, 1)
        await spin(3)
        XCTAssertFalse(model.isPlaying)
    }

    func testTheSpaceBarWhileReconnectingStopsTheTryFromPlaying() async throws {
        let server = try server(); defer { server.stop() }
        let model = makeModel(); defer { model.shutdown() }
        try await reconnecting(server, model)
        model.togglePlayPause()
        await spin(3)
        XCTAssertFalse(model.isPlaying)
        model.togglePlayPause()
        await spin(3) { model.isPlaying }
        XCTAssertTrue(model.isPlaying, "Play still works afterwards")
    }

    // MARK: 6 — opening and buffering

    func testAPauseWhileAFileIsOpeningIsKept() async throws {
        let song = try tone("opening.flac", seconds: 5)
        let model = makeModel(); defer { model.shutdown() }
        model.openHoldForTests = { try? await Task.sleep(for: .milliseconds(200)) }
        model.open(song, autoplay: true)
        model.pause()
        await spin(8) { model.status == .ready }
        await spin(0.7)
        XCTAssertEqual(model.status, .ready)
        XCTAssertFalse(model.isPlaying)
    }

    func testTheSleepTimerSeesAPlayThatIsStillBuffering() async throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let video = try Fixtures.make("m1-buffering.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 4)
        let model = makeModel(); defer { model.shutdown() }
        model.open(video, autoplay: false)
        await spin(10) { model.status == .ready }
        model.seek(to: 1)
        model.play()
        XCTAssertFalse(model.isPlaying, "still filling its queues")
        XCTAssertTrue(model.sleepIsPlaying, "but it will play, so the timer has to stop it")
        model.pauseForSleep()
        await spin(1.5)
        XCTAssertFalse(model.isPlaying)
    }

    // MARK: 10 — pass-through and the volume

    func testTheSecondDolbyFileIsAlsoHeldAtFullVolume() async throws {
        let receiver = AudioOutputDevice(uid: "m1-receiver", name: "Receiver", transport: "HDMI", channels: 8, sampleRate: 48000, encodedFormats: [.ac3, .eac3], isDefault: true)
        let files = [try tone("dolby-a.mkv", seconds: 4, codec: ["-c:a", "ac3"]), try tone("dolby-b.mkv", seconds: 4, codec: ["-c:a", "ac3"])]
        let model = makeModel(); defer { model.shutdown() }
        model.preferences.audio.passThrough = true
        model.audioStage.deviceList = { [receiver] in [receiver] }
        for file in files {
            model.open(file, autoplay: false)
            await spin(10) { model.status == .ready && model.audioStage.passThroughEngaged }
            await spin(0.3)
            XCTAssertTrue(model.audioStage.passThroughEngaged, file.lastPathComponent)
            let engine = try XCTUnwrap(model.engine as? HybridEngine)
            XCTAssertEqual(engine.audioRenderer.volume, 1, "the receiver sets the volume: \(file.lastPathComponent)")
        }
    }

    // MARK: 17 — the pitch algorithm of a song opened at another speed

    func testASongLoadedAtAnotherSpeedUsesTheMusicAlgorithm() throws {
        let song = try tone("pitch.m4a", seconds: 2, codec: ["-c:a", "aac"])
        let info = try MediaProbe.open(song, interrupt: IOInterruptToken()).info
        let engine = NativeEngine(url: song, info: info)
        defer { engine.shutdown() }
        engine.rate = 1.25
        engine.load()
        XCTAssertEqual(engine.item?.audioTimePitchAlgorithm, .spectral)
    }
}
