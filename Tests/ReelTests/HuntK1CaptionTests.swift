import CFFmpeg
import XCTest
@testable import Reel

/// Lane K1: captions that stay on screen. Fixtures/cc-teletext-long.ts (tools/make-teletext-fixture.py long) holds one Teletext page from 2 s to 40 s.
@MainActor
final class HuntK1CaptionTests: CaptionCase {
    private func engine(_ url: URL) throws -> HybridEngine {
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        return engine
    }

    /// The long page is in the store and still open: the player has read its start and not its end.
    private func openLongPage() throws -> (HybridEngine, SubtitleTrack) {
        let engine = try engine(fixture("cc-teletext-long.ts"))
        let track = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") })
        engine.selectSubtitleTrack(track.id)
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(10) { !store.cues(at: 3).isEmpty }
        XCTAssertEqual(store.cues(at: 3).compactMap(\.text), ["LONG FIRST PAGE"])
        XCTAssertEqual(store.cues(at: 3).first?.end, .infinity, "the run has not reached the page's end yet")
        return (engine, store)
    }

    func testSeekingPastAnOpenTeletextPageDoesNotLeaveItOnScreen() throws {
        let (engine, store) = try openLongPage()
        defer { engine.shutdown() }
        engine.seek(to: 50)
        spin(2)
        XCTAssertEqual(store.cues(at: 50).compactMap(\.text), [], "the page was erased at 40 s")
    }

    func testSeekingIntoATeletextPageStillLearnsWhereItEnds() throws {
        let (engine, store) = try openLongPage()
        defer { engine.shutdown() }
        engine.seek(to: 10)
        spin(10) { store.cues(at: 10).first.map { $0.end.isFinite } ?? false }
        XCTAssertEqual(store.cues(at: 10).compactMap(\.text), ["LONG FIRST PAGE"], "the page is on screen at 10 s")
        XCTAssertEqual(store.cues(at: 10).first?.end ?? 0, 40, accuracy: 0.5, "and it ends when the stream erases it")
        XCTAssertEqual(store.cues(at: 45).compactMap(\.text), [])
    }

    /// The reader thread stores a caption just as the viewer switches to a subtitle track: here it is held until the old run is told to stop.
    func testACaptionDecodedDuringTheSwitchToASubtitleTrackDoesNotStay() throws {
        let folder = try X5.scratch("k1switch")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("both.mkv")
        try X5.ffmpeg(["-i", fixture("cc-708.ts").path, "-i", fixture("pattern.srt").path, "-map", "0:v", "-map", "1", "-c:v", "copy", "-c:s", "srt", "-y", url.path])
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var armed = true, held = false
            func hold(_ isCancelled: () -> Bool) {
                lock.lock(); let first = armed; armed = false; if first { held = true }; lock.unlock()
                guard first else { return }
                let limit = Date().addingTimeInterval(8)
                while !isCancelled(), Date() < limit { usleep(1_000) }
            }
            var isHeld: Bool { lock.lock(); defer { lock.unlock() }; return held }
        }
        let gate = Gate()
        CaptionFeed.beforeStoring = { gate.hold($0) }
        defer { CaptionFeed.beforeStoring = nil }
        let engine = try engine(url)
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.contains { $0.id == "cc:s1" } }
        engine.selectSubtitleTrack("cc:s1")
        spin(8) { gate.isHeld }
        XCTAssertTrue(gate.isHeld, "no caption reached the store: the case proves nothing")
        let text = try XCTUnwrap(engine.subtitleTracks.first { $0.id.hasPrefix("s:") })
        engine.selectSubtitleTrack(text.id)
        spin(1)
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        XCTAssertEqual(store.all.filter { $0.end == .infinity }.compactMap(\.text), [], "a caption of the channel just left is in the new track, with no end")
        XCTAssertFalse(store.all.contains { $0.text?.contains("708") == true }, "\(store.all.compactMap(\.text))")
    }

    /// What the channel switch test of hunt X5 saw, made to happen every time. The French service (3) sends its second text and never erases it,
    /// so on screen it stays: the "end at 6.06 s" was the four seconds a whole-file read gives a caption nothing ends (for saved files).
    func testTheFrenchCaptionThatNothingErasesStaysOnScreen() throws {
        let open = try CaptionReader.read(url: fixture("cc-708.ts"), channel: .service(3), closeOpenCues: false).cues
        let last = try XCTUnwrap(open.last)
        XCTAssertEqual(last.text, "APRES LE DELAI")
        XCTAssertEqual(last.end, .infinity)
        let closed = try CaptionReader.read(url: fixture("cc-708.ts"), channel: .service(3)).cues
        XCTAssertEqual(closed.last?.end ?? 0, last.start + CaptionFile.finalCaptionDuration, accuracy: 0.001)

        let engine = try engine(fixture("cc-708.ts"))
        defer { engine.shutdown() }
        spin(5) { engine.subtitleTracks.count >= 4 }
        engine.selectSubtitleTrack("cc:s3")
        engine.seek(to: 6.79)
        let store = try XCTUnwrap(engine.embeddedSubtitles)
        spin(5) { store.cues(at: 9.37).first?.text == "APRES LE DELAI" }
        XCTAssertEqual(store.cues(at: 9.37).compactMap(\.text), ["APRES LE DELAI"])
    }
}
