import AVFoundation
import XCTest
@testable import Reel

/// Stream to Network meeting the other lanes: a disc title as the source, a conversion running at the same time, the audio stage and the subtitles.
@MainActor
final class StreamSeamsTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-stream-seams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        DiscGuard.helperExecutable = nil
    }
    override func tearDownWithError() throws {
        Preferences.shared.audio.reset()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func disc(_ name: String) throws -> URL {
        let url = root.appendingPathComponent("Fixtures/disc/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "disc fixture \(name) is missing")
        return url
    }

    private func clip(seconds: Int, size: String = "1920x1080") throws -> URL {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let out = scratch.appendingPathComponent("clip-\(UUID().uuidString.prefix(6)).mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "\(seconds)",
                       "-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", out.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return out
    }

    /// Starts a session, waits for the producer to finish and returns what a player ends up with.
    private func produce(_ url: URL, encode: Bool = false) async throws -> (stats: StreamProductionStats, plan: StreamPlan, tracks: (video: Int, audio: Int, seconds: Double), bytes: Data) {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: encode, fromDisc: DiscDetector.detect(url) != nil)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let end = Date().addingTimeInterval(90)
        while Date() < end, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        let stats = session.productionStats
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let file = scratch.appendingPathComponent("joined-\(UUID().uuidString.prefix(6)).mp4")
        try data.write(to: file)
        let asset = AVURLAsset(url: file)
        let video = try await asset.loadTracks(withMediaType: .video).count
        let audio = try await asset.loadTracks(withMediaType: .audio).count
        let seconds = try await asset.load(.duration).seconds
        return (stats, plan, (video, audio, seconds), data)
    }

    // MARK: A disc title as the source

    func testADiscTitleStreamsThroughTheDiscReaderAndTheHardwareEncoder() async throws {
        for name in ["dvd-basic", "dvd-basic.iso", "bluray-basic"] {
            let r = try await produce(try disc(name))
            XCTAssertNil(r.stats.failure, "\(name): \(r.stats.failure ?? "")")
            XCTAssertTrue(r.stats.finished, name)
            XCTAssertEqual(r.tracks.video, 1, name)
            XCTAssertEqual(r.tracks.audio, 1, name)
            XCTAssertEqual(r.tracks.seconds, 12, accuracy: 1.0, name)
            if name.hasPrefix("dvd") {
                XCTAssertFalse(r.plan.isCopy, "MPEG-2 cannot go out as it is")
                XCTAssertEqual(r.stats.encoderName, "h264_videotoolbox", "hardware encoder")
                XCTAssertTrue(r.plan.notes.contains("Subtitles are not sent."), "the disc's picture subtitles are not carried, and the sheet says so")
            }
        }
    }

    /// The window path: a disc open in a window starts and stops a stream on this Mac only. (A protected disc never opens, so it never gets here.)
    func testTheWindowStreamsAnOpenDiscAndRefusesAProtectedOne() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.close() }
        model.open(try disc("dvd-basic"), autoplay: false)
        for _ in 0..<300 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(model.status, .ready)
        let state = model.streamState
        state.choices = [NetworkChoice(interfaceName: "lo0", address: "127.0.0.1", isLoopback: true)]
        state.selectedAddress = "127.0.0.1"
        await state.start(model: model)
        XCTAssertEqual(state.phase, .active, state.failure ?? "")
        state.stopSession()
        XCTAssertEqual(state.phase, .off)

        let protected = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { protected.close() }
        protected.open(try disc("dvd-protected"), autoplay: false)
        for _ in 0..<100 where protected.status == .loading { try await Task.sleep(for: .milliseconds(50)) }
        if case .failed(let why) = protected.status { XCTAssertTrue(why.lowercased().contains("copy-protected"), why) } else { XCTFail("a protected disc must not open: \(protected.status)") }
        let other = protected.streamState
        other.choices = state.choices
        other.selectedAddress = "127.0.0.1"
        await other.start(model: protected)
        XCTAssertEqual(other.phase, .off, "nothing starts for a disc that is not playing")
        XCTAssertFalse(other.isActive)
    }

    // MARK: Subtitles and the audio stage

    func testTheSheetSaysSubtitlesAreNotSentForAnyTrackChosenInTheWindow() throws {
        let info = try Demuxer(url: root.appendingPathComponent("Fixtures/pattern-h264-aac.mp4")).info
        let plan = StreamPlan.make(info: info)
        XCTAssertFalse(plan.notes(windowHasSubtitles: false, audioStageActive: false).contains("Subtitles are not sent."))
        XCTAssertTrue(plan.notes(windowHasSubtitles: true, audioStageActive: false).contains("Subtitles are not sent."), "a loaded file or a second track is never burned in")
        XCTAssertEqual(plan.notes(windowHasSubtitles: true, audioStageActive: false).filter { $0 == "Subtitles are not sent." }.count, 1)
        XCTAssertTrue(plan.notes(windowHasSubtitles: false, audioStageActive: true).contains { $0.contains("without the equalizer") })
    }

    /// The stream carries the source: the equalizer, Stereo Mode and Normalize Volume change nothing in what goes out.
    func testTheStreamCarriesTheSourceNotTheEqualizedSound() async throws {
        let url = try clip(seconds: 6, size: "640x360")
        Preferences.shared.audio.reset()
        let plain = try await produce(url)
        Preferences.shared.audio.choose(.rock)
        Preferences.shared.audio.stereoMode = .mono
        Preferences.shared.audio.normalizeVolume = true
        let staged = try await produce(url)
        XCTAssertEqual(plain.stats.mode, "copy")
        XCTAssertEqual(plain.bytes.count, staged.bytes.count, accuracy: 64, "the stream is the same with the audio stage on")
        XCTAssertEqual(plain.tracks.audio, staged.tracks.audio)
    }

    // MARK: A conversion at the same time

    /// Playback of a 1080p file while a conversion and a stream re-encode (both on the hardware encoder) run: pictures dropped, with and without.
    func testPlaybackDropsNothingWhileAConversionAndAStreamUseTheHardwareEncoder() async throws {
        let playing = try clip(seconds: 24)
        let source = try clip(seconds: 40)
        func dropped(whileLoaded loaded: Bool) async throws -> (dropped: Int, seconds: Double) {
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            defer { model.close() }
            model.open(playing)
            for _ in 0..<200 where model.status != .ready { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(model.status, .ready)
            var session: StreamSession?
            var job: ConversionJob?
            if loaded {
                var request = ConvertRequest(source: source, destination: scratch.appendingPathComponent("load-\(UUID().uuidString.prefix(4)).mp4"), preset: .appleHEVC)
                request.title = "load"
                job = ConversionQueue.shared.enqueue(request, title: "load")
                let plan = StreamPlan.make(info: try Demuxer(url: source).info, forceEncode: true)
                session = try await StreamSession.startFile(url: source, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
                try await Task.sleep(for: .seconds(1.5))
            }
            model.play()
            let start = model.currentTime
            try await Task.sleep(for: .seconds(12))
            let advanced = model.currentTime - start
            let drops = model.engine?.statistics().droppedFrames ?? 0
            session?.stop()
            job.map { ConversionQueue.shared.cancel($0) }
            return (drops, advanced)
        }
        let quiet = try await dropped(whileLoaded: false)
        let busy = try await dropped(whileLoaded: true)
        print("STREAM+CONVERT playing 1080p30: alone dropped \(quiet.dropped) in \(String(format: "%.1f", quiet.seconds)) s; with a conversion and a stream re-encoding dropped \(busy.dropped) in \(String(format: "%.1f", busy.seconds)) s")
        XCTAssertEqual(busy.dropped, quiet.dropped, "the encoders at work must not make playback drop pictures")
        XCTAssertEqual(busy.seconds, 12, accuracy: 1.0, "the clock kept real time")
    }
}
