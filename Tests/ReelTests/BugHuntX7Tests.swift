import AVFoundation
import AppKit
import XCTest
@testable import Reel

/// Hunt X7: display-dependent behavior and scale. Each test names the bug it proves.
@MainActor
final class BugHuntX7Tests: XCTestCase {
    private func makeModel() -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.resumePlayback = false
        prefs.queueNextEpisodes = false
        return PlayerModel(preferences: prefs)
    }

    private func seconds(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// X7-1: the playlist panel asks for its rows several times in one drawing (the empty check, the list, the footer count, the total time twice).
    /// With a search typed, each ask filtered every row again, so a 5,000-entry list stood still for over half a second per keystroke.
    /// The rows are now worked out once for the same list, text and titles.
    func testThePlaylistSearchIsNotRepeatedForTheSameListAndText() throws {
        let model = makeModel()
        var urls: [URL] = []
        for n in 0..<5000 { urls.append(URL(fileURLWithPath: "/private/tmp/reel-x7/Album \(n / 100)/Track \(String(format: "%05d", n)).mp4")) }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "track 0012"
        let first = seconds { _ = model.visiblePlaylistItems }
        let ten = seconds { for _ in 0..<10 { _ = model.visiblePlaylistItems } }
        XCTAssertEqual(model.visiblePlaylistItems.count, 11, "the search matches Track 00012 and Track 00120 to Track 00129 (each word anywhere in the title)")
        XCTAssertGreaterThan(first, 0.002, "the search did real work the first time (\(first) s), or this test proves nothing")
        XCTAssertLessThan(ten, first * 3, "ten more asks for the same rows took \(ten) s against \(first) s for the first")
    }

    func testTheCachedRowsFollowTheListTheTextAndTheTitles() throws {
        let model = makeModel()
        let urls = (0..<50).map { URL(fileURLWithPath: "/private/tmp/reel-x7/Track \($0).mp4") }
        model.playlist = Playlist.explicit(urls)
        model.listPanel.filter = "track 1"
        XCTAssertEqual(model.visiblePlaylistItems.count, 14, "1, 10 to 19, 21, 31, 41")
        model.listPanel.filter = "track 2"
        XCTAssertEqual(model.visiblePlaylistItems.count, 14, "2, 12, 20 to 29, 32, 42")
        model.playlist = Playlist.explicit(Array(urls.prefix(20)))
        XCTAssertEqual(model.visiblePlaylistItems.count, 2, "the list changed under the same text: only Track 2 and Track 12 are left")
    }

    /// X7-2: every playlist row asks for its resume point several times per drawing, and each ask turned the whole table of 200 saved positions
    /// into a new dictionary before looking one entry up. One entry is now looked up in place.
    func testReadingOneResumePointDoesNotCopyTheWholeTable() throws {
        let prefs = Preferences(defaults: MemoryDefaults())
        let urls = (0..<200).map { URL(fileURLWithPath: "/private/tmp/reel-x7/Episode \($0).mkv") }
        for (n, url) in urls.enumerated() { prefs.savePosition(Double(n + 10), for: url, duration: 3000) }
        XCTAssertEqual(prefs.savedPosition(for: urls[7]), 17)
        XCTAssertNil(prefs.savedPosition(for: URL(fileURLWithPath: "/private/tmp/reel-x7/Other.mkv")))
        let elapsed = seconds { for n in 0..<20_000 { _ = prefs.savedPosition(for: urls[n % 200]) } }
        // 20,000 asks (a 5,000-row list drawn four times over); a single lookup in place is a few hundred nanoseconds even in a debug build.
        XCTAssertLessThan(elapsed, 0.25, "20,000 resume lookups took \(elapsed) s")
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// X7-3 (the intermittent "a paused spatial picture is drawn 30 times a second" failure): the end of the file was already announced when the
    /// viewer paused, so the announcement, handled a moment later, took the pause back (a looping video seeks to the start and plays again).
    /// A pause given after the end was reached must stay a pause.
    func testAPauseGivenJustBeforeTheEndIsHandledStaysPaused() throws {
        let model = makeModel()
        model.volume = 0
        model.loopEnabled = true
        let url = try ProjectionDetectionTests.fixture("spatial-mvhevc.mov")
        model.open(url, autoplay: false)
        spin(12) { model.status == .ready }
        try reelSkipUnless(model.status == .ready && model.engineKind == .native, "the fixture did not open on the native engine")
        defer { model.shutdown() }
        model.play()
        spin(3) { model.currentTime > 0.3 }
        let native = try XCTUnwrap(model.engine as? NativeEngine)
        let item = try XCTUnwrap(native.item)
        // The end arrives (the notification is queued for the main queue) and the viewer's pause lands before it is handled.
        DispatchQueue.main.async { NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item) }
        model.pause()
        spin(1.0)
        XCTAssertFalse(native.isPlaying, "the pause was taken back by the end-of-file handling")
        XCTAssertEqual(native.player.rate, 0, "the player runs again after the pause")
    }
}
