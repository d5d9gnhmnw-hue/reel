import XCTest
@testable import Reel

/// A bare H.264 stream has no index: a place far into it is reached by decoding from the top, which takes seconds.
@MainActor
final class HuntP7FarRawTests: HuntP7Base {
    private func longStream() throws -> URL {
        let minute = try sample("p7-minute.mp4", ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25"] + Self.h264 + ["-bf", "0"], seconds: 60)
        let raw = Fixtures.dir.appendingPathComponent("p7-far.h264")
        if FileManager.default.fileExists(atPath: raw.path) { return raw }
        try ffmpeg(["-stream_loop", "3", "-i", minute.path, "-c", "copy", "-bsf:v", "h264_mp4toannexb", "-f", "h264", raw.path])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: raw.path)
        return raw
    }

    /// The clock waits for the picture: nothing after the place is left out.
    func testAFarJumpGoesOnAtThePlaceItWasMadeTo() throws {
        let model = play(try longStream())
        spin(20) { model.duration > 0 }
        XCTAssertEqual(model.duration, 240, accuracy: 0.2)
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        model.seek(to: 230)
        spin(40) { engine.firstFrameSpan.map { abs($0.start - 230) < 0.2 } == true }
        XCTAssertEqual(try XCTUnwrap(engine.firstFrameSpan).start, 230, accuracy: 0.2)
        XCTAssertEqual(model.currentTime, 230, accuracy: 0.6)
        spin(5) { model.currentTime > 230.5 }
        XCTAssertGreaterThan(model.currentTime, 230.5)
        model.shutdown()
    }

    /// The clock and the picture stand still meanwhile: the window says why, and stops saying it when the film goes on.
    func testAFarJumpSaysThatItTakesTime() throws {
        let notice = HybridEngine.slowDriveNotice
        HybridEngine.slowDriveNotice = 0.2
        defer { HybridEngine.slowDriveNotice = notice }
        let model = play(try longStream())
        spin(20) { model.duration > 0 }
        XCTAssertNotEqual(model.hud?.text, "Finding the place…", "at the start nothing has to be found")
        model.seek(to: 230)
        spin(10) { model.hud?.text == "Finding the place…" }
        XCTAssertEqual(model.hud?.text, "Finding the place…")
        spin(40) { model.currentTime > 230.2 && model.hud?.text != "Finding the place…" }
        XCTAssertNotEqual(model.hud?.text, "Finding the place…")
        XCTAssertGreaterThan(model.currentTime, 230)
        model.shutdown()
    }

    /// Save Frame far into the stream saves the picture of that moment, not the last one it came to.
    func testAFrameFarIntoTheStreamIsTheRightOne() throws {
        let raw = try longStream()
        let info = try MediaProbe.probe(raw)
        let made = try result { try await FrameExporter.render(url: raw, info: info, engine: .extended, seconds: 230) }
        XCTAssertEqual(try XCTUnwrap(made.time), 230, accuracy: 0.1)
    }

    /// Looking for black bars asks for ten pictures and waits six seconds for each: one that is no longer waited for must not go on decoding to its place.
    func testAFrameNobodyWaitsForStopsBeingMade() throws {
        let raw = try longStream()
        let info = try MediaProbe.probe(raw)
        for measures in [true, false] {
            let made: Result<RenderedFrame, Error> = try result {
                let work = Task {
                    measures ? try await FrameExporter.measuringFrame(url: raw, info: info, engine: .extended, seconds: 230, maxDimension: 240)
                        : try await FrameExporter.render(url: raw, info: info, engine: .extended, seconds: 230)
                }
                try await Task.sleep(for: .milliseconds(50))
                work.cancel()
                return await work.result
            }
            guard case .failure(let error) = made else { XCTFail("made to the end, measuring: \(measures)"); continue }
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}

/// MP3 sound in an MP4 is silent in the system player and on Apple's devices: a copy made for them must not hold it.
@MainActor
final class HuntP7AppleCopyTests: HuntP7Base {
    func testACopyForAppleDevicesDoesNotKeepMP3Sound() throws {
        let film = try sample("p7-mp3.mkv", Self.picture + Self.tone + Self.h264 + ["-c:a", "libmp3lame"])
        let info = try MediaProbe.probe(film)
        for preset in [ConvertPreset.appleH264, .appleHEVC, .smaller1080, .smaller720] {
            let url = Fixtures.dir.appendingPathComponent("p7-apple-\(preset.cliName).mp4")
            let plan = ConvertPlanner.plan(info: info, request: ConvertRequest(source: film, destination: url, preset: preset), sourceBytes: nil)
            let sound = try XCTUnwrap(plan.keptTracks.first { $0.kind == .audio })
            guard case .encodeAudio(let encode) = sound.action else { XCTFail("\(preset.cliName): \(sound.action)"); continue }
            XCTAssertEqual(encode.encoder, "aac_at", preset.cliName)
        }
    }

    /// What Convert for AirPlay makes opens in the system player, the one that can send it, and has its sound there.
    func testTheCopyForAirPlayOpensInTheSystemPlayerWithItsSound() throws {
        let film = try sample("p7-mp3.mkv", Self.picture + Self.tone + Self.h264 + ["-c:a", "libmp3lame"])
        let info = try MediaProbe.probe(film)
        let url = Fixtures.dir.appendingPathComponent("p7-airplay-\(UUID().uuidString.prefix(6)).mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let request = ConvertRequest(source: film, destination: url, preset: .appleH264)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        let made = try MediaConverter(request: request, info: info, plan: plan).run()
        let checks = ConvertVerify.verify(plan: plan, source: info, request: request, output: url, measuredSeconds: made.mediaSeconds)
        XCTAssertEqual(checks.filter { !$0.passed }.map { "\($0.name): \($0.detail)" }, [])
        let model = play(url)
        XCTAssertEqual(model.engineKind, .native)
        XCTAssertEqual(model.audioTracks.count, 1)
        model.shutdown()
    }
}
