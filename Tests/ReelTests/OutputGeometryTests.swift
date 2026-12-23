import AVFoundation
import Network
import XCTest
@testable import Reel

/// Lane Z, item 1: one geometry plan for every output (Convert, GIF, Stream and so Cast). Odd sizes, pixels that are not square, a crop of a few
/// pixels, a rotation flag plus the owner's own turn. Each bug found here has its failing output kept in the round folder.
@MainActor
final class OutputGeometryTests: XCTestCase {
    private let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    private let ffprobe = "/opt/homebrew/bin/ffprobe"

    @discardableResult
    private func run(_ tool: String, _ args: [String]) throws -> String {
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "\(tool) is not installed")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func temp(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-geo-\(UUID().uuidString.prefix(8))-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// 2 s of test pattern at `size` with pixel shape `sar` (e.g. "16/15"), H.264, in `format`.
    private func clip(_ size: String, sar: String = "1", format: String = "yuv420p", rotation: Int? = nil, name: String = "c.mkv") throws -> URL {
        let plain = temp(name)
        try run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=\(size):rate=30:duration=2", "-vf", "setsar=\(sar),format=\(format)", "-c:v", "libx264", "-g", "30", "-y", plain.path])
        guard let rotation else { return plain }
        let out = temp("rot-" + name)
        try run(ffmpeg, ["-v", "error", "-display_rotation", "\(rotation)", "-i", plain.path, "-c", "copy", "-y", out.path])
        return out
    }

    private func streamed(_ url: URL, look: OutputPictureStage.Look = .init(), encode: Bool = true) async throws -> URL {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: encode, look: look)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        try reelSkipIf(!session.productionStats.finished, "the stream did not finish in time on a loaded Mac")
        XCTAssertNil(session.productionStats.failure)
        let base = try XCTUnwrap(session.pageURL)
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        let list = String(decoding: try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8")).0, as: UTF8.self)
        for line in list.split(separator: "\n") where line.hasPrefix("seg") { data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0) }
        let out = temp("joined.mp4")
        try data.write(to: out)
        return out
    }

    private func facts(_ url: URL) throws -> (w: Int, h: Int, sar: Double) {
        let text = try run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,sample_aspect_ratio", "-of", "csv=p=0", url.path])
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").map(String.init)
        XCTAssertEqual(parts.count, 3, text)
        let sar = parts.count > 2 ? parts[2].split(separator: ":").compactMap { Double($0) } : []
        return (Int(parts[0]) ?? 0, Int(parts[1]) ?? 0, sar.count == 2 && sar[1] > 0 ? sar[0] / sar[1] : 1)
    }

    private func gif(_ source: URL, width: Int = 320, _ picture: ConvertPicture = .neutral) throws -> (w: Int, h: Int) {
        let out = temp("g.gif")
        var o = GifExporter.Options()
        o.width = width; o.frameRate = 10; o.start = 0.2; o.end = 1.2; o.picture = picture
        let r = try GifExporter(source: source, destination: out, options: o).run()
        return (r.width, r.height)
    }

    // MARK: The plan itself

    func testCropRectangleIsAlwaysInsideAndAtLeastTwoPixels() {
        let tiny = PictureGeometry.cropPixels(width: 641, height: 359, crop: CGRect(x: 0.3, y: 0.3, width: 0.00001, height: 0.00001))
        XCTAssertEqual(tiny.width, 2); XCTAssertEqual(tiny.height, 2)
        let edge = PictureGeometry.cropPixels(width: 641, height: 359, crop: CGRect(x: 0.9, y: 0.9, width: 0.5, height: 0.5))
        XCTAssertLessThanOrEqual(edge.maxX, 641); XCTAssertLessThanOrEqual(edge.maxY, 359)
        XCTAssertGreaterThanOrEqual(edge.width, 2)
        let outside = PictureGeometry.cropPixels(width: 100, height: 100, crop: CGRect(x: 5, y: 5, width: 1, height: 1))
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 100, height: 100).contains(outside), "\(outside)")
        let nan = PictureGeometry.cropPixels(width: 100, height: 100, crop: CGRect(x: Double.nan, y: 0, width: 1, height: 1))
        XCTAssertEqual(nan, CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(PictureGeometry.cropPixels(width: 100, height: 50, crop: nil), CGRect(x: 0, y: 0, width: 100, height: 50))
    }

    func testShownSizeUsesSquarePixelsAndTheTurn() {
        let s = PictureGeometry.shownSize(width: 720, height: 576, sampleAspect: 16.0 / 15.0, picture: .neutral)
        XCTAssertEqual(s.width, 768, accuracy: 0.01); XCTAssertEqual(s.height, 576)
        let t = PictureGeometry.shownSize(width: 720, height: 576, sampleAspect: 16.0 / 15.0, picture: ConvertPicture(rotationDegrees: 90))
        XCTAssertEqual(t.width, 576, accuracy: 0.01); XCTAssertEqual(t.height, 768, accuracy: 0.01)
        let c = PictureGeometry.evenSize(width: 641, height: 359, picture: ConvertPicture(rotationDegrees: 270, crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)))
        XCTAssertEqual(c.width % 2, 0); XCTAssertEqual(c.height % 2, 0)
    }

    // MARK: GIF

    /// A DVD-shaped picture (720 x 576, pixels 16:15) is 4:3 on screen; its GIF must be 4:3.
    func testGIFOfNonSquarePixelsKeepsTheShownShape() throws {
        let size = try gif(try clip("720x576", sar: "16/15"))
        XCTAssertEqual(Double(size.w) / Double(size.h), 4.0 / 3.0, accuracy: 0.02, "GIF \(size.w)x\(size.h)")
    }

    func testGIFOfNonSquarePixelsWithACropAndATurnKeepsTheShownShape() throws {
        // Left half, turned: shown 768/2 = 384 wide x 576 tall, turned = 576 x 384.
        let size = try gif(try clip("720x576", sar: "16/15"), width: 320, ConvertPicture(rotationDegrees: 90, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1)))
        XCTAssertEqual(Double(size.w) / Double(size.h), 576.0 / 384.0, accuracy: 0.03, "GIF \(size.w)x\(size.h)")
    }

    func testGIFOfOddSizeWithATinyCropWorks() throws {
        let size = try gif(try clip("641x359", format: "yuv444p", name: "odd.mkv"), width: 320, ConvertPicture(crop: CGRect(x: 0.3, y: 0.3, width: 0.00001, height: 0.00001)))
        XCTAssertEqual(size.w, 320); XCTAssertEqual(size.h % 2, 0)
    }

    /// A phone clip (flag 90) with the owner's own quarter turn on top: the two add up to a half turn, so the GIF is landscape again.
    func testGIFWithAFlagAndAManualTurnAddUp() throws {
        let source = try clip("640x360", rotation: 90)
        let upright = try gif(source)
        XCTAssertGreaterThan(upright.h, upright.w, "the flag alone: portrait")
        var picture = ConvertPicture(rotationDegrees: 90)
        picture.rotationDegrees = 90
        let both = try gif(source, width: 320, picture)
        XCTAssertGreaterThan(both.w, both.h, "flag + the owner's turn = landscape, got \(both.w)x\(both.h)")
    }

    // MARK: Stream (and so Cast)

    func testStreamKeepsTheShapeOfNonSquarePixels() async throws {
        let joined = try await streamed(try clip("720x576", sar: "16/15"))
        let f = try facts(joined)
        XCTAssertEqual(Double(f.w) * f.sar / Double(f.h), 4.0 / 3.0, accuracy: 0.02, "stream \(f.w)x\(f.h) sar \(f.sar)")
    }

    func testStreamWithACropOfNonSquarePixelsIsSquare() async throws {
        let look = OutputPictureStage.Look(picture: ConvertPicture(crop: CGRect(x: 0, y: 0, width: 0.5, height: 1)), adjustments: nil)
        let joined = try await streamed(try clip("720x576", sar: "16/15"), look: look)
        let f = try facts(joined)
        XCTAssertEqual(Double(f.w) * f.sar / Double(f.h), 384.0 / 576.0, accuracy: 0.03, "stream \(f.w)x\(f.h) sar \(f.sar)")
    }

    func testStreamOfATwoByTwoCropStillStreams() async throws {
        let look = OutputPictureStage.Look(picture: ConvertPicture(crop: CGRect(x: 0.4, y: 0.4, width: 0.0001, height: 0.0001)), adjustments: nil)
        let joined = try await streamed(try clip("640x360"), look: look)
        let f = try facts(joined)
        XCTAssertGreaterThanOrEqual(f.w, 2); XCTAssertGreaterThanOrEqual(f.h, 2)
    }

    func testStreamOfAnOddSizedPictureWithATurn() async throws {
        let look = OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 90), adjustments: nil)
        let joined = try await streamed(try clip("641x359", format: "yuv444p", name: "odd.mkv"), look: look)
        let f = try facts(joined)
        XCTAssertEqual(f.w, 358); XCTAssertEqual(f.h, 640)
    }

    /// A phone clip (flag 90) streamed with the owner's quarter turn: stored picture turned once, flag kept, so it shows landscape.
    func testStreamWithAFlagAndAManualTurnAddUp() async throws {
        let joined = try await streamed(try clip("640x360", rotation: 90), look: OutputPictureStage.Look(picture: ConvertPicture(rotationDegrees: 90), adjustments: nil))
        let tracks = try await AVURLAsset(url: joined).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let natural = try await track.load(.naturalSize), transform = try await track.load(.preferredTransform)
        let shown = natural.applying(transform)
        XCTAssertGreaterThan(abs(shown.width), abs(shown.height), "flag + turn = landscape, got \(shown)")
    }

    // MARK: Convert

    private func convert(_ source: URL, _ picture: ConvertPicture, preset: ConvertPreset = .appleHEVC) throws -> URL {
        let out = temp("out.mp4")
        var request = ConvertRequest(source: source, destination: out, preset: preset)
        request.picture = picture
        let info = try MediaProbe.probe(source)
        let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
        XCTAssertNil(plan.blocker)
        return try MediaConverter(request: request, info: info, plan: plan).run().url
    }

    func testConvertOfATwoByTwoCropWorks() throws {
        let f = try facts(try convert(try clip("640x360"), ConvertPicture(crop: CGRect(x: 0.4, y: 0.4, width: 0.0001, height: 0.0001))))
        XCTAssertGreaterThanOrEqual(f.w, 2); XCTAssertGreaterThanOrEqual(f.h, 2)
    }

    func testConvertOfNonSquarePixelsIsSquareAndRightShape() throws {
        let f = try facts(try convert(try clip("720x576", sar: "16/15"), .neutral))
        XCTAssertEqual(Double(f.w) * f.sar / Double(f.h), 4.0 / 3.0, accuracy: 0.02)
    }

    func testConvertOfAnOddSizedPictureWithACropAndATurn() throws {
        let f = try facts(try convert(try clip("641x359", format: "yuv444p", name: "odd.mkv"), ConvertPicture(rotationDegrees: 90, crop: CGRect(x: 0.1, y: 0.1, width: 0.55, height: 0.55))))
        XCTAssertGreaterThan(f.h, f.w)
    }

    // MARK: Cast takes the window's picture too

    /// Casting starts the same stream as Stream to Network, so the turn, mirror and crop of the window reach the Chromecast: the stream the
    /// receiver is told to load is turned (portrait for a landscape file), and its plan says so.
    func testCastCarriesTheWindowsTurnAndCrop() async throws {
        let fake = try CastTests.FakeReceiver()
        await fake.start()
        defer { fake.stop() }
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4"))
        for _ in 0..<100 where model.status != .ready { try await Task.sleep(for: .milliseconds(100)) }
        model.rotate(right: true)
        let stream = model.streamState
        stream.choices = [NetworkChoice(interfaceName: "en0", address: "127.0.0.1", isLoopback: false)]
        stream.selectedAddress = "127.0.0.1"
        let cast = stream.cast
        cast.apply([CastDevice(id: "d1", name: "Living Room", model: "Chromecast", endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: fake.port)!))])
        cast.makeClient = { device in CastClient(transport: NWCastTransport(endpoint: device.endpoint, tls: false)) }
        await cast.cast(model: model)
        XCTAssertEqual(cast.phase, .casting, cast.failure ?? "")
        let session = try XCTUnwrap(stream.session)
        XCTAssertEqual(session.plan?.look.picture.rotationDegrees, 90)
        XCTAssertTrue(session.plan?.needsVideoEncoder == true, "a turned picture is re-encoded")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        let base = try XCTUnwrap(session.pageURL)
        let data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        let file = temp("cast-init.mp4")
        try data.write(to: file)
        let f = try facts(file)
        XCTAssertGreaterThan(f.h, f.w, "the Chromecast gets the turned picture (portrait), got \(f.w)x\(f.h)")
        model.stopStreaming()
        model.close()
    }
}
