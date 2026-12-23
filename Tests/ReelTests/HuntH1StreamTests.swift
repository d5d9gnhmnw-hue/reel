import XCTest
@testable import Reel

/// Hunt H1: the wait between key pictures that decides copy-or-convert for Stream to Network was measured on the track FFmpeg calls best, while the
/// stream sends the player's own picture track (`primaryVideo`, which Video ▸ Video Track changes). The plan could copy a track that makes huge pieces.
@MainActor
final class HuntH1StreamTests: XCTestCase {
    func testTheKeyGapIsMeasuredOnTheTrackThatIsSent() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hunt-h1-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("two.mkv")
        try reelSkipUnless(Fixtures.available, "no ffmpeg")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
        // Track 0: a key picture every 2 s, the default. Track 1: a key picture every 20 s.
        process.arguments = ["-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=30", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30",
                             "-map", "0:v", "-map", "1:v", "-c:v", "libx264", "-g:v:0", "50", "-keyint_min:v:0", "50", "-g:v:1", "500", "-keyint_min:v:1", "500",
                             "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-disposition:v:0", "default", "-disposition:v:1", "0", "-y", url.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try reelSkipUnless(process.terminationStatus == 0, "ffmpeg could not build the fixture")
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        prefs.autoLoadSubtitles = false
        let model = PlayerModel(preferences: prefs)
        model.volume = 0
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        let end = Date().addingTimeInterval(30)
        while model.status != .ready, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        try reelSkipUnless(model.status == .ready, "the two-track fixture did not open")
        let info = try XCTUnwrap(model.info)
        try reelSkipUnless(info.videoStreams.count == 2, "the fixture has one picture track")
        // Video ▸ Video Track: the other picture, the one with a key picture every 20 s (FFmpeg still calls the default track best).
        let other = try XCTUnwrap((model.engine as? VideoTrackSelecting)?.videoTracks.last)
        model.selectVideoTrack(other.id)
        let chosen = try XCTUnwrap(model.info)
        XCTAssertEqual(chosen.primaryVideo?.index, 1)
        // What the Stream to Network sheet does: measure, then build the plan.
        await StreamWindowState().measureKeyGap(url: url, info: chosen)
        let plan = model.streamPlan(info: chosen, forceEncode: false, fromDisc: false)
        guard case .encode = plan.video else { return XCTFail("the sent track waits 20 s between key pictures, so it is converted: \(plan.summary)") }
    }

    func testATrackNumberTheFileNoLongerHasGivesNoMeasureInsteadOfStoppingTheApp() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        XCTAssertNil(KeyPictureGap.measure(url: url, videoIndex: 9))
    }
}
