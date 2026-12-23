import XCTest
@testable import Reel

/// Bug hunt 49 (0.1.54 lane P, seeds 4900-4920): closed captions and broadcast subtitles.
@MainActor
final class BugHunt49Tests: CaptionCase {
    private func model(_ name: String) -> PlayerModel {
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.engineMode = .extended
        prefs.queueNextEpisodes = false
        prefs.autoAdvance = false
        prefs.resumePlayback = false
        prefs.autoLoadSubtitles = false
        let model = PlayerModel(preferences: prefs)
        model.isMuted = true
        model.open(fixture(name), autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    private func texts(_ model: PlayerModel) -> [String] { model.activeCues.compactMap(\.text) }

    /// Found by the captions capture: a seek while paused showed the caption of the PREVIOUS position, because the captions of the new one reach
    /// the store a moment after the seek and nothing asked the overlay to look again until the video played.
    func testPausedSeekShowsTheCaptionOfTheNewPosition() throws {
        let m = model("cc-h264.ts")
        defer { m.shutdown() }
        spin(5) { m.subtitleTracks.contains { $0.id == "cc:1" } }
        m.selectSubtitleTrack("cc:1")
        let script = try expectedCaptions()
        let offset = try firstPictureTime("cc-h264.ts")
        m.seek(to: script[0].start + 0.5 + offset)
        spin(4) { self.texts(m) == [script[0].text] }
        XCTAssertEqual(texts(m), [script[0].text], "first caption, paused")
        m.seek(to: script[0].end + 0.4 + offset)
        spin(4) { self.texts(m).isEmpty }
        XCTAssertEqual(texts(m), [], "between the captions the old one stayed on screen")
        m.seek(to: script[1].start + 0.5 + offset)
        spin(4) { self.texts(m) == [script[1].text] }
        XCTAssertEqual(texts(m), [script[1].text], "second caption, paused")
        XCTAssertFalse(m.isPlaying)
    }
}
