import XCTest
@testable import Reel

/// Bug hunt T, attempts 9 and 10: the new audio choices against the engine that cannot use them, and against Dolby audio that goes to the system.
@MainActor
final class BugHuntT4Tests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func ac3Movie(_ name: String, container: String) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Fixtures.ffmpeg)
            p.arguments = ["-hide_banner", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                           "-af", "pan=5.1|FL=c0|FR=c0|FC=c0|LFE=c0|BL=c0|BR=c0", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "ac3", "-t", "3", url.path]
            p.standardError = Pipe(); p.standardOutput = Pipe()
            try p.run(); p.waitUntilExit()
        }
        return url
    }

    private func prefs(_ mode: EngineSelector.Mode) -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.engineMode = mode
        p.resumePlayback = false
        p.rememberTracks = true
        return p
    }

    /// Attempt 9: the system player cannot delay sound, so a delay kept for the output device must not be reported as applied there.
    func testTheNativeEngineDoesNotClaimADeviceDelay() throws {
        let url = try ac3Movie("t4-native.mp4", container: "mp4")
        let preferences = prefs(.native)
        let model = PlayerModel(preferences: preferences)
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready }
        XCTAssertTrue(model.engine is NativeEngine)
        var device = AudioOutputDevice(uid: "t4-device", name: "T4 Speaker")
        device.isDefault = true
        preferences.audio.setDeviceDelay(0.3, for: device.uid)
        model.adoptOutputDeviceDelay(for: device)
        XCTAssertNil(model.audioDelayStatistics, "AVPlayer plays this with no delay at all; the row must not say 0.30 s was applied")
        XCTAssertEqual(model.totalAudioDelay, 0, accuracy: 0.0001)
        model.shutdown()
    }

    /// Attempt 10: Dolby Digital that was going to the system as packets is folded to stereo PCM the moment a downmix is chosen.
    func testChoosingADownmixMovesDolbyAudioFromTheSystemToPCMStereo() throws {
        let url = try ac3Movie("t4-ac3.mkv", container: "mkv")
        let model = PlayerModel(preferences: prefs(.extended))
        model.open(url, autoplay: false)
        spin(20) { model.status == .ready && model.engine is HybridEngine }
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        let before = engine.statistics()
        XCTAssertTrue(before.audioPath?.contains("system decoder") == true, before.audioPath ?? "nil")
        model.setDownmixMode(.stereo)
        spin(5) { engine.statistics().audioPath?.contains("system decoder") == false }
        let after = engine.statistics()
        XCTAssertTrue(after.audioPath?.contains("decoded to PCM") == true, after.audioPath ?? "nil")
        XCTAssertTrue(after.audioPath?.contains("Stereo is on") == true, after.audioPath ?? "nil")
        model.shutdown()
    }
}
