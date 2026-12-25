import AppKit
import XCTest
@testable import Reel

/// A remembered subtitle file on a drive that sleeps does not hold the window.
@MainActor
final class HuntW14SubtitleDriveTests: HuntO6Case {
    private func remembered() throws -> (PlayerModel, URL, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("w14-remember.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let words = drive.folder.appendingPathComponent("words.srt")
        try "1\n00:00:00,000 --> 00:00:05,000\nwords\n".write(to: words, atomically: true, encoding: .utf8)
        let model = model { $0.rememberTracks = true; $0.resumePlayback = false }
        model.preferences.updateRememberedTracks(for: film) { $0.subtitle = TrackChoice(kind: .external, id: words.absoluteString, language: nil, title: nil) }
        return (model, film, words)
    }

    func testTheWindowDoesNotWaitAndTheSubtitleComesLater() async throws {
        let (model, film, words) = try remembered()
        defer { model.shutdown() }
        model.open(film, autoplay: false)
        let longest = await longestStop(for: 3)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(drive.askedOnMain, 0)
        XCTAssertLessThan(longest, quick)
        drive.wake()
        await wait(5) { model.activeExternalSubtitleID == words.absoluteString }
        XCTAssertEqual(model.activeExternalSubtitleID, words.absoluteString)
    }

    func testAnotherFilmDoesNotGetTheLateSubtitle() async throws {
        let (model, film, _) = try remembered()
        defer { model.shutdown() }
        let other = try Fixtures.make("w14-remember-other.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        model.open(film, autoplay: false)
        await wait(10) { model.status == .ready }
        model.open(other, autoplay: false)
        await wait(10) { model.url == other && model.status == .ready }
        drive.wake()
        await wait(1.5)
        XCTAssertNil(model.activeExternalSubtitleID)
        XCTAssertTrue(model.externalSubtitles.isEmpty)
    }

    func testOffPickedMeanwhileStays() async throws {
        let (model, film, _) = try remembered()
        defer { model.shutdown() }
        model.open(film, autoplay: false)
        await wait(10) { model.status == .ready }
        model.selectSubtitleTrack(nil)
        drive.wake()
        await wait(1.5)
        XCTAssertNil(model.activeExternalSubtitleID)
    }
}

/// Closing a film does not wait for a slow speaker.
@MainActor
final class HuntW14SlowSpeakerTests: XCTestCase {
    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testClosingDoesNotWaitForTheFlush() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("w14-slow.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac"], seconds: 20)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        defer { AudioPort.simulatedFlushSeconds = 0; engine.shutdown() }
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 0 }
        engine.play()
        spin(3) { engine.isPlaying && engine.diagnostics.audioBuffers > 0 }
        AudioPort.simulatedFlushSeconds = 2.2
        let began = Date()
        engine.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.2)
        var last = Date(), longest = 0.0
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            longest = max(longest, Date().timeIntervalSince(last))
            last = Date()
        }
        XCTAssertLessThan(longest, 0.5, "the main thread waited for the speaker a turn later")
    }
}
