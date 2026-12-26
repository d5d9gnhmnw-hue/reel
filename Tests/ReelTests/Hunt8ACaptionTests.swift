import AppKit
import XCTest
@testable import Reel

/// Work done on a film's words while its drive goes away and comes back.
@MainActor
final class Hunt8ACaptionTests: Hunt8ACase {
    /// A film of 90 s with a subtitle track of 45 lines.
    private func subtitled() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let srt = try X5.scratch("h8a-srt").appendingPathComponent("lines.srt")
        var text = ""
        for n in 0..<45 { text += "\(n + 1)\n00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),200 --> 00:\(String(format: "%02d:%02d", n * 2 / 60, n * 2 % 60)),900\nThis is line number \(n + 1).\n\n" }
        try text.write(to: srt, atomically: true, encoding: .utf8)
        return try Fixtures.make("h8a-sub.mkv", ["-i", srt.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:s", "srt", "-metadata:s:s:0", "language=eng"] + E1Containers.video, seconds: 90)
    }

    private func ready(_ film: URL, store: GeneratedSubtitleStore, translator: SubtitleTranslating? = nil, transcriber: SpeechTranscribing? = nil) async throws -> PlayerModel {
        let model = model()
        model.generatedStore = store
        if let translator { model.subtitleTranslator = translator }
        if let transcriber { model.speechTranscriber = transcriber }
        model.open(film, autoplay: false)
        await wait(15) { model.status == .ready }
        try reelSkipUnless(model.status == .ready, "the film did not load")
        await wait(2)   // the player has filled its queues and reads nothing more
        return model
    }

    /// Pulls the disk out and puts it back at the nth packet read from now on.
    private func hiccup(at n: Int, comesBack: Bool = true) {
        let disk = disk!
        disk.pull(atRead: n) { if comesBack { disk.plug() } }
    }

    // MARK: Generate

    func testGenerateWithAPassingFailureOverACompleteList() async throws {
        disk = try H8Disk(label: "gen")
        let film = try disk.put(try clip("mkv"), as: "film.mkv")
        let store = GeneratedSubtitleStore()
        let model = try await ready(film, store: store, transcriber: StubTranscriber())
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(30) { model.generated.isComplete }
        await wait(1)
        let key = try XCTUnwrap(GeneratedSubtitleStore.key(for: film))
        let whole = store.load(key: key)?.cues.count ?? -1
        h8Note("H8A generate: whole list \(whole) lines, last ends \(store.load(key: key)?.cues.last?.end ?? -1), hud \(model.hud?.text ?? "-")")
        hiccup(at: 1500)
        model.generateSubtitles(locale: Locale(identifier: "en_US"))
        await wait(1) { model.generated.isRunning }
        await wait(40) { !model.generated.isRunning }
        h8Note("H8A generate again, drive gone and back in the middle: hud \(model.hud?.text ?? "-")")
        await wait(1)
        let kept = store.load(key: key)
        h8Note("H8A generate: kept list \(kept?.cues.count ?? -1) lines, last ends \(kept?.cues.last?.end ?? -1), complete \(model.generated.isComplete), error \(model.generated.lastError ?? "-"), file there \(FileManager.default.fileExists(atPath: film.path))")
        Demuxer.beforeRead = nil
        let second = try await ready(film, store: store, transcriber: StubTranscriber())
        await wait(2)
        h8Note("H8A generate: opened again, \(second.generated.cues.count) lines, complete \(second.generated.isComplete)")
        XCTAssertEqual(kept?.cues.count, whole, "a run that was cut short replaced the whole list")
    }

    // MARK: Translate

    func testTranslateATrackOfTheFilmWithAPassingFailure() async throws {
        disk = try H8Disk(label: "tr")
        let film = try disk.put(try subtitled(), as: "film.mkv")
        let store = GeneratedSubtitleStore()
        let model = try await ready(film, store: store, translator: StubTranslator())
        await wait(3) { !model.embeddedSubtitleTracks.isEmpty }
        model.selectSubtitleTrack(model.embeddedSubtitleTracks.first?.id)
        await wait(1)
        hiccup(at: 10)
        model.translateSubtitles(from: "en", to: "de")
        await wait(2) { model.translated.isRunning }
        await wait(30) { !model.translated.isRunning }
        let track = model.translated.tracks.first
        h8Note("H8A translate, drive gone and back while the track is read: \(track?.cues.count ?? -1) of 45 lines, complete \(track?.isComplete ?? false), error \(model.translated.lastError ?? "-"), hud \(model.hud?.text ?? "-"), saved \(store.keys(withPrefix: "").count)")
        Demuxer.beforeRead = nil
        let second = try await ready(film, store: store, translator: StubTranslator())
        await wait(3)
        h8Note("H8A translate: opened again, tracks \(second.translated.tracks.map { "\($0.cues.count) lines complete \($0.isComplete)" })")
        if track != nil { XCTAssertEqual(track?.cues.count, 45, "a cut track was translated and kept as whole") }
    }

    func testATranslationThatEndsWhileTheDriveIsAway() async throws {
        disk = try H8Disk(label: "away")
        let disk = disk!
        let film = try disk.put(try clip("mkv"), as: "film.mkv")
        let srt = try X5.scratch("h8a-side").appendingPathComponent("lines.en.srt")
        try (0..<45).map { "\($0 + 1)\n00:00:\(String(format: "%02d", $0)),200 --> 00:00:\(String(format: "%02d", $0)),900\nThis is line number \($0 + 1).\n" }.joined(separator: "\n").write(to: srt, atomically: true, encoding: .utf8)
        let store = GeneratedSubtitleStore()
        let slow = StubTranslator()
        slow.delayNanoseconds = 3_000_000_000
        let model = try await ready(film, store: store, translator: slow)
        model.loadSubtitleFile(srt)
        await wait(5) { model.selectedSubtitleTrackID != nil }
        model.translateSubtitles(from: "en", to: "de")
        await wait(2) { model.translated.isRunning }
        await off { disk.pull() }
        await wait(60) { !model.translated.isRunning }
        let track = model.translated.tracks.first
        h8Note("H8A translation ended with the drive away: \(track?.cues.count ?? -1) lines, complete \(track?.isComplete ?? false), hud \(model.hud?.text ?? "-"), saved copies \(store.keys(withPrefix: "").count)")
        await off { disk.plug() }
        await wait(1)
        h8Note("H8A saved copies a second after the drive is back: \(store.keys(withPrefix: "").count)")
        let second = try await ready(film, store: store, translator: StubTranslator())
        second.loadSubtitleFile(srt)
        await wait(3)
        h8Note("H8A translation, film opened again: tracks \(second.translated.tracks.count)")
        XCTAssertEqual(second.translated.tracks.count, 1, "the finished translation is gone and nothing said so")
    }

    // MARK: Second subtitle

    func testSecondSubtitleWithAPassingFailure() async throws {
        disk = try H8Disk(label: "sec")
        let film = try disk.put(try subtitled(), as: "film.mkv")
        let model = try await ready(film, store: GeneratedSubtitleStore())
        await wait(3) { !model.embeddedSubtitleTracks.isEmpty }
        model.selectSubtitleTrack(nil)
        let id = try XCTUnwrap(model.embeddedSubtitleTracks.first?.id)
        hiccup(at: 10)
        model.applySecondSubtitle(id, announce: true)
        await wait(20) { !model.second.isLoading }
        h8Note("H8A second subtitle, drive gone and back while it is read: \(model.second.track?.all.count ?? -1) of 45 lines, hud \(model.hud?.text ?? "-")")
        if let track = model.second.track { XCTAssertEqual(track.all.count, 45, "a cut track is shown as the whole one") }
    }
}
