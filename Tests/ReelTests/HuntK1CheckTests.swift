import CFFmpeg
import XCTest
@testable import Reel

/// From the check of lane K1: a Teletext page that is on screen must survive a restart of the run (an audio track change, a step back).
@MainActor
final class HuntK1CheckTests: CaptionCase {
    /// The page has been up for 33 s, longer than the pre-read's usual look back.
    func testAPageOlderThanThePrereadSpanSurvivesARestart() throws {
        let engine = try HybridEngine(url: fixture("cc-teletext-long.ts"), options: EngineOptions())
        defer { engine.shutdown() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.selectSubtitleTrack(try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") }).id)
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(10) { !store.cues(at: 3).isEmpty }
        engine.seek(to: 35)
        spin(5) { !store.cues(at: 35).isEmpty }
        XCTAssertEqual(store.cues(at: 35).compactMap(\.text), ["LONG FIRST PAGE"], "the stream erases it at 40 s")
        XCTAssertEqual(store.cues(at: 45).compactMap(\.text), [])
    }

    /// The first packet of the subtitle stream after the landing is the page itself: it must not be lost for want of a time.
    func testThePrereadKeepsTheFirstPageOfTheStream() throws {
        let url = fixture("cc-teletext-long.ts")
        let stream = try XCTUnwrap(Demuxer(url: url).info.subtitleStreams.first).index
        XCTAssertEqual(SubtitlePreread.cues(url: url, stream: stream, from: 1.5, to: 10).compactMap(\.text), ["LONG FIRST PAGE"])
    }
}
