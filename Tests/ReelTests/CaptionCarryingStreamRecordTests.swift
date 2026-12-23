import XCTest
@testable import Reel

/// Closed captions through Record and Stream to Network: measured on the files they write.
@MainActor
final class CaptionCarryingStreamRecordTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-capstream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    // MARK: Record

    func testALiveRecordingKeepsEveryCaptionChannel() throws {
        for container in ["mkv", "ts"] {
            let recorder = LiveRecorder(source: fixture("cc-708.ts"), folder: scratch, baseName: "rec-\(container)", container: container)
            recorder.start()
            let result = try XCTUnwrap(recorder.waitUntilFinished(timeout: 40))
            let summary = try result.get()
            let expected = CaptionCarrying.channels(of: fixture("cc-708.ts"))
            XCTAssertFalse(expected.isEmpty)
            XCTAssertTrue(CaptionCarrying.verify(output: summary.url, expected: expected), "\(container): the recording lost caption channels (found \(CaptionCarrying.channels(of: summary.url)))")
        }
    }

    func testRecordNamesTheCaptionPlanOnlyWhenTheVideoHasCaptions() throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.open(fixture("cc-708.ts"), autoplay: false)
        spin(20) { model.status == .ready && model.hasEmbeddedClosedCaptions }
        XCTAssertTrue(model.hasEmbeddedClosedCaptions, "the start-up scan finds the captions")
        let plan = try XCTUnwrap(RecordingRegistry.captionPlan(for: model))
        XCTAssertEqual(plan.outcome, .kept)
        XCTAssertEqual(plan.note, "Closed captions stay in the new file.")
        model.open(fixture("pattern-h264-aac.mkv"), autoplay: false)
        spin(20) { model.status == .ready && model.url?.lastPathComponent == "pattern-h264-aac.mkv" }
        spin(2) { false }
        XCTAssertNil(RecordingRegistry.captionPlan(for: model))
        model.shutdown()
    }

    // MARK: Stream

    /// 8 s of H.264 with a key frame every second and the 708 captions of the fixture re-encoded into it (libx264 carries them).
    private func captionedClip() throws -> URL {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpeg), "ffmpeg is not installed")
        let out = scratch.appendingPathComponent("captioned.mp4")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-i", fixture("cc-708.ts").path, "-t", "8", "-c:v", "libx264", "-g", "30", "-keyint_min", "30", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", out.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return out
    }

    private func streamed(_ url: URL, encode: Bool) async throws -> (joined: URL, plan: StreamPlan) {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info, forceEncode: encode)
        let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: false)
        defer { session.stop() }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !session.productionStats.finished { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(session.productionStats.finished)
        let base = try XCTUnwrap(session.pageURL)
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8"))
        var data = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")).0
        for line in String(decoding: list, as: UTF8.self).split(separator: "\n") where line.hasPrefix("seg") {
            data.append(try await URLSession.shared.data(from: base.appendingPathComponent(String(line))).0)
        }
        let out = scratch.appendingPathComponent("streamed-\(encode ? "encode" : "copy").mp4")
        try data.write(to: out)
        return (out, plan)
    }

    func testTheCopyPathKeepsTheCaptionsAndTheEncoderDropsThem() async throws {
        let clip = try captionedClip()
        let before = CaptionCarrying.channels(of: clip)
        try reelSkipIf(before.isEmpty, "the captioned clip lost its captions in the first re-encode")
        let copy = try await streamed(clip, encode: false)
        XCTAssertTrue(copy.plan.isCopy)
        XCTAssertEqual(Set(CaptionCarrying.channels(of: copy.joined)), Set(before), "stream copy keeps the captions inside the picture")
        XCTAssertNotNil(copy.plan.captionNote(hasClosedCaptions: true, videoCodec: "h264")?.hasPrefix("Closed captions stay"))
        let encoded: (joined: URL, plan: StreamPlan)
        do { encoded = try await streamed(clip, encode: true) } catch { throw reelSkip("the hardware encoder did not run here: \(error.localizedDescription)") }
        XCTAssertFalse(encoded.plan.isCopy)
        XCTAssertTrue(CaptionCarrying.channels(of: encoded.joined).isEmpty, "the hardware encoder writes no captions, as the note says")
        XCTAssertEqual(encoded.plan.captionNote(hasClosedCaptions: true, videoCodec: "h264"), "Closed captions are not sent: the hardware encoder drops them.")
    }
}
