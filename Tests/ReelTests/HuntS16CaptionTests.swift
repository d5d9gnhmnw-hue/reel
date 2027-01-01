import AppKit
import XCTest
@testable import Reel

/// The branches of the cure for cut subtitle lists that the hunt's own tests do not reach.
@MainActor
final class HuntS16CaptionTests: Hunt8ACase {
    /// A share that stays away: the listening of a sync ends in an error, not in a finding made from a piece.
    func testSyncThrowsWhenTheShareIsGone() async throws {
        let film = try clip("mkv")
        let share = H8LostShare(film, from: 200, calls: 1_000_000)
        defer { share.over() }
        do {
            _ = try await SubtitleSyncRunner(transcriber: StubTranscriber()).run(.init(url: film, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), cues: [])) { _, _ in }
            XCTFail("a sync that lost its file ended with a finding")
        } catch {
            XCTAssertTrue(ResilienceWording.isDriveGone(error), "\(error)")
        }
        XCTAssertTrue(share.wasLost, "the reads did not fail: the test proves nothing")
    }

    /// The same for a subtitle track inside the film.
    func testATrackThrowsWhenTheShareIsGone() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = try X5.scratch("s16-srt").appendingPathComponent("lines.srt")
        try (0..<45).map { "\($0 + 1)\n00:00:\(String(format: "%02d", $0)),200 --> 00:00:\(String(format: "%02d", $0)),900\nLine \($0 + 1).\n" }.joined(separator: "\n").write(to: srt, atomically: true, encoding: .utf8)
        let film = try Fixtures.make("s16-sub.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "srt"] + E1Containers.video, seconds: 90)
        let index = try XCTUnwrap(MediaProbe.probe(film).subtitleStreams.first?.index)
        // (It stays away for the second reader too.)
        var reads: [ObjectIdentifier: Int] = [:], lost = 0
        Demuxer.beforeReadOf = { demuxer in
            reads[ObjectIdentifier(demuxer), default: 0] += 1
            if reads[ObjectIdentifier(demuxer)] == 10 { H8BadRead.arm(demuxer, times: .max, code: -ENOTCONN); lost += 1 }
        }
        defer { Demuxer.beforeReadOf = nil; H8BadRead.left = 0 }
        XCTAssertThrowsError(try SubtitleFile.loadEmbedded(of: film, streamIndex: index)) { XCTAssertTrue(ResilienceWording.isDriveGone($0), "\($0)") }
        XCTAssertEqual(lost, 2, "the reads did not fail: the test proves nothing")
    }

    /// Removing the generated subtitles keeps the film's code; without any code the lost copy is said.
    func testATranslationThatCannotBeSavedSaysSo() async throws {
        disk = try H8Disk(label: "s16")
        let disk = disk!
        let film = try disk.put(try clip("mkv"), as: "film.mkv")
        let srt = try X5.scratch("s16-side").appendingPathComponent("lines.en.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nThis is a line.\n".write(to: srt, atomically: true, encoding: .utf8)
        let store = GeneratedSubtitleStore()
        let slow = StubTranslator()
        // (It answers once the drive is gone, not after some seconds: on a busy Mac taking it away takes longer than that.)
        let isGone = H16Flag()
        slow.holds = { !isGone.isSet }
        let model = model()
        model.generatedStore = store
        model.speechTranscriber = StubTranscriber()
        model.subtitleTranslator = slow
        model.open(film, autoplay: false)
        await wait(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the film did not load")
        await wait(5) { model.generated.savedListKey != nil }
        XCTAssertNotNil(model.generated.savedListKey)
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(30) { model.generated.isComplete }
        model.removeGeneratedSubtitles()
        XCTAssertNotNil(model.generated.savedListKey, "removing the list forgot the film's code")
        model.loadSubtitleFile(srt)
        await wait(5) { model.selectedSubtitleTrackID != nil }
        model.generated.savedListKey = nil
        model.translateSubtitles(from: "en", to: "de")
        await wait(2) { model.translated.isRunning }
        await off { disk.pull() }
        XCTAssertTrue(model.translated.isRunning, "the translation ended before the drive was gone: the test proves nothing")
        isGone.set()
        // (The message stays for a few seconds only: it is caught when it comes.)
        var said = false
        await wait(60) { said = said || model.hud?.text?.contains(PlayerModel.driveNotConnected) == true; return said }
        XCTAssertTrue(said, model.hud?.text ?? "-")
        await wait(5) { !model.translated.isRunning }
        XCTAssertFalse(model.translated.isRunning)
    }
}

/// Used by the hunt's caption tests; the same class as in Hunt8APullTests.swift, which is not in this lane (drop this one if that file comes in).
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    private var count = 0
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
    /// True at the nth call.
    func reached(_ n: Int) -> Bool { lock.lock(); defer { lock.unlock() }; count += 1; return count == n }
}

/// Set once, read from anywhere.
final class H16Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
