import XCTest
@testable import Reel

/// Hunt X5, part 5: gapless and crossfade joins with sleep and wake posted through the real WorkspaceEventHub in the middle of the playlist.
@MainActor
final class BugHuntX5MusicSleepTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("musicsleep") }
    override func tearDownWithError() throws { WorkspaceEventHub.shared.postForTesting(sleep: false); try? FileManager.default.removeItem(at: scratch) }

    private func tracks(_ n: Int, seconds: Int) throws -> [URL] {
        try (0..<n).map { i in
            let url = scratch.appendingPathComponent("t\(i).flac")
            try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=\(300 + 100 * i):sample_rate=48000:duration=\(seconds)", "-c:a", "flac", "-y", url.path])
            return url
        }
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func run(crossfade: Double) throws {
        let urls = try tracks(3, seconds: 6)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        let prefs = MusicPreferences.shared
        let savedGapless = prefs.gapless, savedFade = prefs.crossfade
        prefs.gapless = true; prefs.crossfade = crossfade
        defer { prefs.gapless = savedGapless; prefs.crossfade = savedFade; model.close() }
        model.open(urls[0], playlist: Playlist.explicit(urls))
        spin(10) { model.isPlaying && model.currentTime > 0.5 }
        XCTAssertTrue(model.isPlaying)
        let hub = WorkspaceEventHub.shared
        var cycles = 0
        var stoppedAfterWake: [String] = []
        // A sleep and wake in the first track, near the join, and in the second track.
        let moments: [(URL, Double)] = [(urls[0], 1.5), (urls[0], 3.8), (urls[1], 1.0), (urls[1], 3.8)]
        for (url, at) in moments {
            spin(20) { model.url == url && model.currentTime >= at }
            hub.postForTesting(sleep: true)
            spin(0.3)
            hub.postForTesting(sleep: false)
            cycles += 1
            spin(1.5)
            if !model.isPlaying, model.url != urls[2] || model.currentTime < 5 { stoppedAfterWake.append("not playing after wake \(cycles) at \(model.url?.lastPathComponent ?? "-") \(model.currentTime)") }
        }
        spin(25) { model.url == urls[2] && model.currentTime > 1.0 }
        XCTAssertEqual(model.url, urls[2], "crossfade \(crossfade): reached the third track")
        XCTAssertEqual(stoppedAfterWake, [])
        XCTAssertEqual(model.status, .ready)
        let t = model.currentTime
        spin(1.0)
        print(String(format: "X5-MUSIC crossfade %.0f: %d sleep/wake cycles, joins %d, still playing at %.1f → %.1f s", crossfade, cycles, model.music.gapless.joins, t, model.currentTime))
        XCTAssertTrue(model.isPlaying || model.currentTime > 5.5, "playing or at the natural end")
    }

    func testGaplessJoinsSurviveSleepAndWake() throws { try run(crossfade: 0) }
    func testCrossfadedJoinsSurviveSleepAndWake() throws { try run(crossfade: 2) }
}
