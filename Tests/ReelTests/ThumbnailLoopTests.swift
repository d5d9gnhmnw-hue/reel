import AppKit
import CoreVideo
import XCTest
@testable import Reel

/// Timeline hover thumbnails, Save/Copy Current Frame, and the A–B loop.
@MainActor
final class ThumbnailLoopTests: XCTestCase {
    private func repoFixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func prefs(_ mode: EngineSelector.Mode) -> Preferences {
        let name = "ReelThumbLoop-\(UUID().uuidString)"
        let defaults = MemoryDefaults()
        defaults.removePersistentDomain(forName: name)
        let p = Preferences(defaults: defaults)
        p.engineMode = mode
        p.resumePlayback = false
        return p
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// 12 s of 30 fps video with a keyframe every second and an AAC track, in a container both engines open.
    private func clip(_ name: String) throws -> URL {
        try Fixtures.make(name, ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-keyint_min", "30",
                                 "-sc_threshold", "0", "-c:a", "aac"], seconds: 12)
    }

    private func luminance(_ image: CGImage) -> Double {
        let w = 16, h = 16
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        for i in stride(from: 0, to: bytes.count, by: 4) { sum += 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2]) }
        return sum / Double(w * h)
    }

    // MARK: - ABLoop (value logic)

    func testSetStartThenEnd() {
        var loop = ABLoop()
        XCTAssertTrue(loop.isEmpty)
        XCTAssertEqual(loop.setStart(10, duration: 100), .startSet)
        XCTAssertFalse(loop.isActive)
        XCTAssertEqual(loop.setEnd(20, duration: 100), .endSet)
        XCTAssertTrue(loop.isActive)
        XCTAssertEqual(loop.a, 10)
        XCTAssertEqual(loop.b, 20)
    }

    func testEndBeforeStartSwapsThem() {
        var loop = ABLoop()
        _ = loop.setStart(30, duration: 100)
        XCTAssertEqual(loop.setEnd(12, duration: 100), .swapped)
        XCTAssertEqual(loop.a, 12)
        XCTAssertEqual(loop.b, 30)
    }

    func testEndWithoutStartLoopsFromTheBeginning() {
        var loop = ABLoop()
        XCTAssertEqual(loop.setEnd(8, duration: 100), .endSet)
        XCTAssertEqual(loop.a, 0)
        XCTAssertEqual(loop.b, 8)
    }

    func testTinyRangeIsRefusedAndChangesNothing() {
        var loop = ABLoop()
        _ = loop.setStart(10, duration: 100)
        XCTAssertEqual(loop.setEnd(10.2, duration: 100), .tooShort)
        XCTAssertNil(loop.b)
        XCTAssertEqual(loop.a, 10)
        var active = ABLoop(a: 10, b: 20)
        XCTAssertEqual(active.setEnd(10.1, duration: 100), .tooShort)
        XCTAssertEqual(active, ABLoop(a: 10, b: 20))
    }

    func testStartPastEndDropsTheEnd() {
        var loop = ABLoop(a: 10, b: 20)
        _ = loop.setStart(25, duration: 100)
        XCTAssertEqual(loop.a, 25)
        XCTAssertNil(loop.b)
        XCTAssertFalse(loop.isActive)
    }

    func testTimesAreClampedToTheFile() {
        var loop = ABLoop()
        _ = loop.setStart(-5, duration: 50)
        _ = loop.setEnd(500, duration: 50)
        XCTAssertEqual(loop.a, 0)
        XCTAssertEqual(loop.b, 50)
        var nan = ABLoop()
        _ = nan.setStart(.nan, duration: 50)
        XCTAssertEqual(nan.a, 0)
    }

    func testWrapTargetOnlyJustPastB() {
        let loop = ABLoop(a: 10, b: 20)
        XCTAssertNil(loop.wrapTarget(at: 19.9))
        XCTAssertEqual(loop.wrapTarget(at: 20.0), 10)
        XCTAssertEqual(loop.wrapTarget(at: 20.4), 10)
        XCTAssertNil(loop.wrapTarget(at: 25), "a deliberate seek past the loop is left alone")
        XCTAssertNil(ABLoop(a: 10, b: nil).wrapTarget(at: 30))
        var cleared = loop
        cleared.clear()
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertNil(cleared.wrapTarget(at: 20))
    }

    // MARK: - Names and geometry

    func testFrameFileNameAndTimecode() {
        XCTAssertEqual(FrameExporter.timecode(83.456), "01-23.456")
        XCTAssertEqual(FrameExporter.timecode(3723.5), "1-02-03.500")
        XCTAssertEqual(FrameExporter.timecode(.nan), "00-00.000")
        XCTAssertEqual(FrameExporter.fileName(title: "My: Movie/Cut", seconds: 5, ext: "png"), "My- Movie-Cut 00-05.000.png")
        XCTAssertEqual(FrameExporter.fileName(title: "  ", seconds: 5, ext: "png"), "Frame 00-05.000.png")
    }

    func testRotationOrientation() {
        XCTAssertEqual(FrameImaging.orientation(forRotation: 0), .up)
        XCTAssertEqual(FrameImaging.orientation(forRotation: 90), .left)
        XCTAssertEqual(FrameImaging.orientation(forRotation: -90), .right)
        XCTAssertEqual(FrameImaging.orientation(forRotation: 270), .right)
        XCTAssertEqual(FrameImaging.orientation(forRotation: 180), .down)
        XCTAssertEqual(FrameImaging.orientation(forRotation: -180), .down)
    }

    func testThumbnailEligibility() {
        let remote = URL(string: "https://example.com/movie.mp4")!
        XCTAssertFalse(ThumbnailProvider.isEligible(url: remote, info: nil), "no extra network connections for previews")
        let local = repoFixture("pattern-h264-aac.mp4")
        XCTAssertTrue(ThumbnailProvider.isEligible(url: local, info: nil))
        var audioOnly = MediaInfo(url: local, container: "flac", containerLongName: "", duration: 5, bitRate: 0,
                                  title: nil, streams: [StreamInfo(index: 0, kind: .audio, codecName: "flac")], chapters: [])
        XCTAssertFalse(ThumbnailProvider.isEligible(url: local, info: audioOnly))
        audioOnly.streams.append(StreamInfo(index: 1, kind: .video, codecName: "h264"))
        XCTAssertTrue(ThumbnailProvider.isEligible(url: local, info: audioOnly))
        XCTAssertNil(ThumbnailProvider(url: remote, info: nil, engine: .extended, duration: 60))
        XCTAssertNil(ThumbnailProvider(url: local, info: audioOnly, engine: .native, duration: 0))
    }

    func testFFmpegGeneratorRefusesRemoteURLs() {
        let generator = FFmpegFrameGenerator(url: URL(string: "http://127.0.0.1:9/never.mkv")!)
        XCTAssertThrowsError(try generator.frame(FrameRequest(seconds: 1, maxDimension: 160, exact: false)))
    }

    // MARK: - Frames

    func testExactFrameMatchesRequestedTimeOnBothBackends() async throws {
        let mkv = try clip("thumb-clip.mkv")
        let mp4 = try clip("thumb-clip.mp4")
        for (url, engine) in [(mkv, EngineKind.extended), (mp4, .native)] {
            let info = try MediaProbe.probe(url)
            for target in [0.5, 4.37, 9.9] {
                let frame = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: target)
                XCTAssertEqual(frame.image.width, 320)
                XCTAssertEqual(frame.image.height, 180)
                let decoded = try XCTUnwrap(frame.time)
                XCTAssertLessThanOrEqual(decoded, target + 0.001, "\(engine) frame must not be after \(target)")
                XCTAssertGreaterThan(decoded, target - 0.05, "\(engine) frame must be the one on screen at \(target)")
                XCTAssertGreaterThan(luminance(frame.image), 20)
            }
        }
    }

    func testPreviewIsScaledDownKeepingAspect() async throws {
        let url = repoFixture("pattern-h264-aac.mp4")
        for engine in [EngineKind.native, .extended] {
            let frame = try await FrameExporter.thumbnail(url: url, info: try MediaProbe.probe(url), engine: engine, seconds: 2)
            XCTAssertEqual(frame.image.width, 320, "\(engine)")
            XCTAssertEqual(frame.image.height, 180, "\(engine)")
        }
    }

    func testRotatedVideoComesOutUpright() async throws {
        let source = try clip("rot-source.mp4")
        let rotated = Fixtures.dir.appendingPathComponent("rot90.mp4")
        try? FileManager.default.removeItem(at: rotated)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        // -display_rotation is an input option.
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-display_rotation", "90", "-i", source.path, "-c", "copy", rotated.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let info = try MediaProbe.probe(rotated)
        let ffmpeg = try await FrameExporter.render(url: rotated, info: info, engine: .extended, seconds: 1)
        let native = try await FrameExporter.render(url: rotated, info: info, engine: .native, seconds: 1)
        XCTAssertEqual(ffmpeg.image.width, 180, "a 320×180 clip rotated 90° is 180 wide")
        XCTAssertEqual(ffmpeg.image.height, 320)
        XCTAssertEqual(native.image.width, ffmpeg.image.width, "both backends agree")
        XCTAssertEqual(native.image.height, ffmpeg.image.height)
        // Same picture, same way up: the top half of both is brighter or darker in the same direction.
        func halves(_ image: CGImage) -> Double {
            let top = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.height / 2))!
            let bottom = image.cropping(to: CGRect(x: 0, y: image.height / 2, width: image.width, height: image.height / 2))!
            return luminance(top) - luminance(bottom)
        }
        XCTAssertEqual(halves(ffmpeg.image).sign, halves(native.image).sign)
        XCTAssertEqual(halves(ffmpeg.image), halves(native.image), accuracy: 25)
    }

    func testHDRFrameIsToneMappedNotBlackOrBlownOut() async throws {
        for name in ["hdr10-pq.mp4", "hlg.mkv", "bands-hdr10.mkv", "bands-hlg.mp4"] {
            let url = repoFixture(name)
            let info = try MediaProbe.probe(url)
            let engine = EngineSelector.choose(for: info)
            let frame = try await FrameExporter.render(url: url, info: info, engine: engine, seconds: 1, maxDimension: 320, wantsHDRData: true)
            XCTAssertTrue(frame.isHDR, name)
            let mean = luminance(frame.image)
            XCTAssertGreaterThan(mean, 30, "\(name) must not be black")
            XCTAssertLessThan(mean, 250, "\(name) must not be washed out to white")
            let heic = try XCTUnwrap(frame.hdrHEIC, "\(name) HDR HEIC")
            XCTAssertGreaterThan(heic.count, 500)
        }
    }

    func testSDRFramesHaveNoHDRData() async throws {
        let url = repoFixture("pattern-hevc-aac.mp4")
        let frame = try await FrameExporter.render(url: url, info: try MediaProbe.probe(url), engine: .native, seconds: 1, wantsHDRData: true)
        XCTAssertFalse(frame.isHDR)
        XCTAssertNil(frame.hdrHEIC)
        let png = try XCTUnwrap(FrameExporter.pngData(frame.image))
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
    }

    func testRemoteURLsAreRefusedForFrames() async {
        let url = URL(string: "https://example.com/v.mp4")!
        do {
            _ = try await FrameExporter.render(url: url, info: nil, engine: .native, seconds: 1)
            XCTFail("should have refused a remote URL")
        } catch {}
    }

    // MARK: - Provider behavior

    func testProviderCachesAndCancelsStaleRequests() throws {
        let url = try clip("thumb-provider.mp4")
        let info = try MediaProbe.probe(url)
        for engine in [EngineKind.native, .extended] {
            let provider = try XCTUnwrap(ThumbnailProvider(url: url, info: info, engine: engine, duration: 12))
            var shown: [CGImage] = []
            // A sweep of the pointer: only the last stop should produce a picture.
            for t in stride(from: 1.0, through: 9.0, by: 0.5) { provider.request(at: t) { shown.append($0) } }
            spin(6) { !shown.isEmpty }
            spin(0.5)
            XCTAssertEqual(shown.count, 1, "\(engine): stale requests must not produce pictures")
            XCTAssertLessThanOrEqual(provider.generatedCount, 2, "\(engine): stale requests were not cancelled")
            let made = provider.generatedCount
            var again: [CGImage] = []
            provider.request(at: 3.0) { again.append($0) }
            spin(6) { again.count == 1 }
            XCTAssertEqual(provider.generatedCount, made + 1, "\(engine): a new position is generated")
            // Back to a position already seen: served from the cache at once, nothing is generated.
            provider.request(at: 9.0) { again.append($0) }
            XCTAssertEqual(again.count, 2, "\(engine): cache hits answer immediately")
            XCTAssertEqual(provider.generatedCount, made + 1, "\(engine): 9.0 comes from the cache")
            XCTAssertNotNil(provider.cached(at: 9.0))
            provider.shutdown()
        }
    }

    func testCacheStaysUnderItsLimit() {
        XCTAssertLessThanOrEqual(ThumbnailProvider.cacheLimitBytes, 16 * 1_048_576)
        let perImage = ThumbnailProvider.previewDimension * ThumbnailProvider.previewDimension * 9 / 16 * 4
        XCTAssertGreaterThan(ThumbnailProvider.cacheLimitBytes / perImage, 30, "room for a useful number of previews")
    }

    // MARK: - Loop on both engines

    private func loopPlays(engine mode: EngineSelector.Mode, name: String) throws {
        let url = try clip(name)
        let model = PlayerModel(preferences: prefs(mode))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        model.seek(to: 1.0)
        spin(1)
        model.setLoopStart()
        model.seek(to: 2.0)
        spin(1)
        model.setLoopEnd()
        XCTAssertTrue(model.abLoop.isActive)
        XCTAssertEqual(try XCTUnwrap(model.abLoop.a), 1.0, accuracy: 0.3)
        XCTAssertEqual(try XCTUnwrap(model.abLoop.b), 2.0, accuracy: 0.3)
        model.seek(to: model.abLoop.a! + 0.2)
        model.play()
        var previous = model.currentTime
        var wraps = 0
        var maxTime = 0.0
        let end = Date().addingTimeInterval(4.5)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            let now = model.currentTime
            if now < previous - 0.4 { wraps += 1 }
            previous = now
            maxTime = max(maxTime, now)
        }
        XCTAssertGreaterThanOrEqual(wraps, 2, "\(mode): playback must jump from B back to A (saw \(wraps))")
        XCTAssertLessThan(maxTime, model.abLoop.b! + 0.5, "\(mode): playback ran past B")
        model.clearLoop()
        XCTAssertTrue(model.abLoop.isEmpty)
        model.shutdown()
    }

    func testLoopJumpsBackOnTheNativeEngine() throws { try loopPlays(engine: .native, name: "loop-native.mp4") }
    func testLoopJumpsBackOnTheExtendedEngine() throws { try loopPlays(engine: .extended, name: "loop-extended.mkv") }

    func testLoopIsClearedWhenANewFileOpens() throws {
        let url = try clip("loop-clear.mp4")
        let model = PlayerModel(preferences: prefs(.native))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        model.setLoopStart()
        model.seek(to: 3)
        model.setLoopEnd()
        XCTAssertTrue(model.abLoop.isActive)
        model.open(repoFixture("pattern-h264-aac.mp4"), autoplay: false)
        XCTAssertTrue(model.abLoop.isEmpty)
        spin(10) { model.status == .ready }
        XCTAssertTrue(model.abLoop.isEmpty)
        model.shutdown()
    }

    func testPlayerHasPreviewsOnlyForLocalVideo() throws {
        let model = PlayerModel(preferences: prefs(.native))
        model.open(repoFixture("pattern-h264-aac.mp4"), autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertNotNil(model.thumbnailProvider)
        XCTAssertTrue(model.canExportFrame)
        model.hoverTimeline(at: 3)
        spin(6) { model.hoverThumbnail != nil }
        XCTAssertNotNil(model.hoverThumbnail)
        model.endHoverTimeline()
        XCTAssertNil(model.hoverThumbnail)
        model.open(repoFixture("tone.flac"), autoplay: false)
        spin(10) { model.status == .ready && model.url?.lastPathComponent == "tone.flac" }
        XCTAssertNil(model.thumbnailProvider, "audio-only files get no previews")
        XCTAssertFalse(model.canExportFrame)
        model.shutdown()
    }
}
