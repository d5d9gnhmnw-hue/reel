import AVFoundation
import SwiftUI
import Darwin
import XCTest
@testable import Reel

/// Hunt 32, part 1: the 16 "av:h264:dfN" threads the seed-2760 soak census showed. They are libavcodec's frame-decode workers
/// (FFmpeg names them "av:<codec>:df<n>"), created by OUR decoder context, so they must follow the file: present while it is
/// open, gone once it closes, and never more than one context's worth per open file.
@MainActor
final class BugHunt32DecoderThreadTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// While an H.264 MKV plays: which decoder, and which threads belong to it.
    func testWhoOwnsTheAvThreadsAndDoTheyGoAway() throws {
        let url = fixture("chapters-none.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path))
        let baseline = ThreadProbe.census()
        var held: HybridEngine? = try HybridEngine(url: url, options: EngineOptions())
        var during = ThreadProbe.Census()
        do {
            let engine = try XCTUnwrap(held)
            engine.load()
            engine.play()
            spin(2) { engine.currentTime > 1 }
            let stats = engine.statistics()
            during = ThreadProbe.census()
            let workers = during.byName.filter { $0.key.hasPrefix("av:") }
            print("BH32 decoder: \(stats.decoder ?? "-") · hardware=\(String(describing: stats.hardwareDecoding)) · av threads while open: \(workers.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", "))")
            engine.shutdown()
        }
        // A closed engine still owns its decoder until the window lets go of it: the workers live exactly as long as the engine object.
        let stillOpen = ThreadProbe.census().byName.keys.filter { $0.hasPrefix("av:") }.count
        XCTAssertEqual(stillOpen, 16, "the 16 workers belong to the engine object, not to the playing state")
        held = nil
        ThreadProbe.settle { ThreadProbe.census().byName.keys.filter { $0.hasPrefix("av:") }.isEmpty }
        let after = ThreadProbe.census()
        let left = after.byName.filter { $0.key.hasPrefix("av:") }
        print("BH32 baseline total \(baseline.total), during \(during.total), after close \(after.total); av threads left: \(left)")
        XCTAssertTrue(left.isEmpty, "decoder threads outlived the file: \(left)")
    }

    /// 300 opens of the H.264 MKV: the decoder's workers never accumulate.
    func testThreeHundredOpensLeaveNoDecoderWorkers() throws {
        let url = fixture("chapters-none.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path))
        func cycle(_ i: Int) throws -> Int {
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.load()
            if i % 2 == 0 { engine.play() }
            spin(0.04)
            let workers = ThreadProbe.census().byName.filter { $0.key.hasPrefix("av:") }.values.reduce(0, +)
            engine.shutdown()
            return workers
        }
        for i in 0..<10 { _ = try cycle(i) }
        var peak = 0
        for i in 0..<300 { peak = max(peak, try cycle(i)) }
        ThreadProbe.settle { ThreadProbe.census().byName.keys.filter { $0.hasPrefix("av:") }.isEmpty }
        let left = ThreadProbe.census().byName.filter { $0.key.hasPrefix("av:") }
        print("BH32 300 opens: most av workers seen during one open \(peak); left after the last close: \(left)")
        XCTAssertTrue(left.isEmpty, "decoder threads outlived 300 opens: \(left)")
        XCTAssertLessThanOrEqual(peak, 40, "more than one decoder context's worth of workers at once")
    }
}

/// The soak's thread rule: libavcodec workers belong to the open file; a decoder context that is never freed must still be caught.
@MainActor
final class BugHunt32ThreadRuleTests: XCTestCase {
    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    func testOwnersByThreadName() {
        XCTAssertEqual(ThreadOwners.owner(of: "av:h264:df3"), .decoder)
        XCTAssertEqual(ThreadOwners.owner(of: "av:hevc:sl1"), .decoder)
        XCTAssertEqual(ThreadOwners.owner(of: "reel.reader"), .reel)
        XCTAssertEqual(ThreadOwners.owner(of: "com.apple.coremedia.rootQueue.fP-48.mP-47"), .system)
        XCTAssertEqual(ThreadOwners.owner(of: "(unnamed)"), .system)
        XCTAssertEqual(ThreadOwners.decoderWorkers(in: ["av:h264:df0": 1, "av:h264:df1": 1, "reel.reader": 1, "(unnamed)": 4]), 2)
    }

    /// The seed-2760 shape: a file that decodes through libavcodec is open at the end, a native-engine file was open earlier.
    func testAnOpenFilesWorkersAreNotALeak() {
        let series: [(workers: Int, contexts: Int)] = [(0, 0), (0, 0), (0, 0), (0, 0), (16, 1), (0, 0), (0, 0), (0, 0),
                                                        (0, 0), (16, 1), (16, 1), (16, 1)]
        XCTAssertEqual(ThreadOwners.persistentExcess(series), 0)
        // Switching files: a second context overlaps for one sample.
        let overlap: [(workers: Int, contexts: Int)] = [(16, 1), (16, 1), (0, 0), (16, 1), (16, 1), (16, 1), (32, 1), (16, 1)]
        XCTAssertEqual(ThreadOwners.persistentExcess(overlap), 0)
        XCTAssertEqual(ThreadOwners.persistentExcess([(16, 1)]), 0, "too few samples to judge")
    }

    func testAContextThatNeverClosesShowsInEveryLateSample() {
        // One pool leaked early: every later sample carries 16 more than its file explains.
        let leaked: [(workers: Int, contexts: Int)] = [(16, 1), (16, 1), (0, 0), (32, 1), (16, 0), (32, 1), (16, 0), (32, 1),
                                                        (16, 0), (32, 1), (16, 0), (32, 1)]
        XCTAssertEqual(ThreadOwners.persistentExcess(leaked), 16)
        // It grows with every open.
        let growing = (0..<16).map { (workers: 16 * (1 + $0 / 4), contexts: 1) }
        XCTAssertGreaterThan(ThreadOwners.persistentExcess(growing), 0)
    }

    /// The real thing: decoder contexts that are deliberately never freed, counted by the same census the soak uses, fed to the rule.
    func testRealLeakedDecoderContextsAreCaught() throws {
        let url = fixture("chapters-none.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path))
        func workers() -> Int { ThreadOwners.decoderWorkers(in: StressRun.threadNames()) }
        func spin(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
        ThreadProbe.settle { workers() == 0 }
        var samples: [(workers: Int, contexts: Int)] = []
        // Honest opens and closes: the workers follow the file.
        for _ in 0..<6 {
            var engine: HybridEngine? = try HybridEngine(url: url, options: EngineOptions())
            engine?.load(); spin(0.05)
            samples.append((workers(), 1))
            engine?.shutdown(); engine = nil
            ThreadProbe.settle { workers() == 0 }
            samples.append((workers(), 0))
        }
        XCTAssertEqual(ThreadOwners.persistentExcess(samples), 0, "honest open/close cycles are not a leak: \(samples)")
        // Now the same cycles, but the engine is retained forever (a decoder context nobody frees).
        var leaked: [Unmanaged<HybridEngine>] = []
        defer { leaked.forEach { $0.release() } }
        for _ in 0..<6 {
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.load(); spin(0.05)
            leaked.append(Unmanaged.passRetained(engine))
            engine.shutdown()
            samples.append((workers(), 0))
            samples.append((workers(), 0))
        }
        XCTAssertGreaterThan(ThreadOwners.persistentExcess(samples), 0, "leaked contexts must trip the rule: \(samples)")
    }
}

// MARK: - Sync Subtitles to Sound: the window's side

private func writeSRT32(_ cues: [SyncCue], to name: String) throws -> URL {
    try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
    let url = Fixtures.dir.appendingPathComponent(name)
    let body = cues.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime($0.element.start)) --> \(SubtitleExport.srtTime($0.element.end))\n\($0.element.text)\n" }.joined(separator: "\n")
    try body.write(to: url, atomically: true, encoding: .utf8)
    return url
}

@MainActor
private func waitUntil32(_ timeout: Double = 30, _ condition: @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end, !condition() { try? await Task.sleep(for: .milliseconds(50)) }
}

@MainActor
class BugHunt32SyncBase: XCTestCase {
    static let film = MadeUpFilm(seconds: 400, seed: 21)
    let en = Locale(identifier: "en_US")

    func make(offset: Double, rate: Double = 1, defaults: MemoryDefaults = MemoryDefaults(), file: String = "bh32-sync-400.mkv", name: String? = nil,
              film filmOverride: MadeUpFilm? = nil, extra: [String] = []) async throws -> (PlayerModel, ScriptedListener, URL, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = filmOverride ?? Self.film
        let url = try Fixtures.make(file, extra + ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        let listener = ScriptedListener(film: film)
        m.speechTranscriber = listener
        m.generatedStore = GeneratedSubtitleStore()
        m.open(url, autoplay: false)
        await waitUntil32 { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let cues = film.cues.map { SyncCue(start: ($0.start - offset) / rate, end: ($0.end - offset) / rate, text: $0.text) }
        let sub = try writeSRT32(cues, to: name ?? "bh32-sub-\(Int(offset * 10))-\(Int(rate * 1000)).srt")
        m.loadSubtitleFile(sub)
        await waitUntil32 { m.activeExternalSubtitleID != nil }
        return (m, listener, url, sub)
    }

    func sync(_ m: PlayerModel) async {
        m.syncSubtitles(locale: en)
        await waitUntil32 { m.subtitleSync.phase == .finished }
    }
}

final class BugHunt32SyncTwiceTests: BugHunt32SyncBase {
    /// A second sync on timing that is already right finds nothing to fix: the correction is not applied again on top of itself.
    func testASecondSyncOnCorrectedTimingFindsNothingAndKeepsTheFirst() async throws {
        let (m, _, _, _) = try await make(offset: -2.4)
        defer { m.shutdown() }
        await sync(m)
        let first = m.subtitleShift
        XCTAssertEqual(first, -2.4, accuracy: 0.05)
        let applied = try XCTUnwrap(m.subtitleSync.applied)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .alreadyInSync, "\(String(describing: m.subtitleSync.result))")
        XCTAssertEqual(m.subtitleShift, first, accuracy: 1e-9, "the correction did not move")
        XCTAssertEqual(m.subtitleDelay, 0, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleSync.applied, applied, "the first correction is still the one in force, still undoable")
        m.undoSubtitleSync()
        XCTAssertEqual(m.subtitleShift, 0, accuracy: 1e-9)
    }

    /// The owner nudged the delay by hand after a sync: a new sync listens to what is on screen and sets it right again.
    func testASyncAfterAManualNudgeSetsItRightAgainAndUndoGoesBackToTheFirstSync() async throws {
        let (m, _, _, _) = try await make(offset: -2.4, rate: 25.0 / 23.976)
        defer { m.shutdown() }
        await sync(m)
        let first = m.subtitleShift
        m.nudgeSubtitleDelay(by: 10)    // +1 s
        XCTAssertEqual(m.subtitleDelay, 1, accuracy: 1e-9)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply)
        XCTAssertEqual(m.subtitleDelay, 1, accuracy: 1e-9, "the owner's own delay is left alone")
        XCTAssertEqual(m.subtitleShownDelay, first, accuracy: 0.05, "the correction and the delay together match the sound again")
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        m.undoSubtitleSync()
        XCTAssertEqual(m.subtitleShift, first, accuracy: 1e-9, "Undo goes back to how it was before this sync")
        XCTAssertEqual(m.subtitleDelay, 1, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        XCTAssertNotNil(m.subtitleSync.applied, "the first sync is still in force")
    }

    /// A delay the owner set by hand before any sync counts: subtitles that are right in the file but shown 0.8 s late are found late.
    func testAManualDelayBeforeTheFirstSyncIsPartOfWhatIsListenedTo() async throws {
        let (m, _, _, _) = try await make(offset: 0)
        defer { m.shutdown() }
        m.setSubtitleDelay(0.8)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply, "\(String(describing: m.subtitleSync.result))")
        XCTAssertEqual(m.subtitleShownDelay, 0, accuracy: 0.05, "the file is right as it is: the 0.8 s the owner added is taken out")
        XCTAssertEqual(m.subtitleDelay, 0.8, accuracy: 1e-9, "by a shift in the correction; the owner's delay stays as set")
        m.undoSubtitleSync()
        XCTAssertEqual(m.subtitleShift, 0, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleDelay, 0.8, accuracy: 1e-9)
    }
}

final class BugHunt32SyncMemoryTests: BugHunt32SyncBase {
    /// A subtitle file replaced under the same name is another subtitle: the correction found for the old one does not apply to it.
    func testAReplacedSubtitleFileDoesNotGetTheOldCorrection() async throws {
        let defaults = MemoryDefaults()
        let (m, _, url, sub) = try await make(offset: -2.4, rate: 25.0 / 23.976, defaults: defaults, name: "bh32-replaced.srt")
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply)
        m.shutdown()
        // Another subtitle takes the file's place (another release of the film).
        let other = MadeUpFilm(seconds: 400, seed: 77).cues
        _ = try writeSRT32(other, to: sub.lastPathComponent)
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let again = PlayerModel(preferences: prefs)
        again.speechTranscriber = ScriptedListener(film: Self.film)
        again.generatedStore = GeneratedSubtitleStore()
        again.open(url, autoplay: false)
        await waitUntil32 { again.status == .ready }
        defer { again.shutdown() }
        again.loadSubtitleFile(sub)
        await waitUntil32 { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(again.subtitleRate, 1, "the old factor does not stick to a different file")
        XCTAssertNil(again.subtitleSync.applied)
        XCTAssertEqual(again.subtitleDelay, 0, accuracy: 1e-9, "nor does the offset it left in this video's delay")
        XCTAssertNil(again.preferences.rememberedTracks(for: url)?.subtitleSync, "the memory of it is gone")
    }

    /// The same file, untouched, still brings its correction back after a relaunch (the check does not reject the real thing).
    func testTheSameFileStillGetsItsCorrectionBack() async throws {
        let defaults = MemoryDefaults()
        let (m, _, url, sub) = try await make(offset: -2.4, rate: 25.0 / 23.976, defaults: defaults, name: "bh32-same.srt")
        await sync(m)
        m.shutdown()
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let again = PlayerModel(preferences: prefs)
        again.speechTranscriber = ScriptedListener(film: Self.film)
        again.generatedStore = GeneratedSubtitleStore()
        again.open(url, autoplay: false)
        await waitUntil32 { again.status == .ready }
        defer { again.shutdown() }
        again.loadSubtitleFile(sub)
        await waitUntil32 { again.activeExternalSubtitleID != nil }
        XCTAssertEqual(again.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        XCTAssertEqual(again.subtitleSync.applied?.isRemembered, true)
    }

    /// A translation of a synced subtitle shows at the same corrected times, rate included.
    func testATranslationOfASyncedSubtitleKeepsTheCorrection() async throws {
        let (m, _, _, _) = try await make(offset: -2.4, rate: 25.0 / 23.976, name: "bh32-translate.en.srt")
        defer { m.shutdown() }
        m.subtitleTranslator = StubTranslator()
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply)
        let delay = m.subtitleDelay
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil32 { m.translated.tracks.first?.isComplete == true }
        let track = try XCTUnwrap(m.translated.tracks.first)
        m.selectSubtitleTrack(track.menuID)
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9, "the translation is shown at the corrected speed")
        XCTAssertEqual(m.subtitleDelay, delay, accuracy: 1e-9)
        // Another track that is not a translation of it goes back to no factor.
        m.selectSubtitleTrack(nil)
        XCTAssertEqual(m.subtitleRate, 1)
        m.selectSubtitleTrack(track.menuID)
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
    }
}

// MARK: - Sound tracks

final class BugHunt32AudioTrackTests: BugHunt32SyncBase {
    /// Which sound track was listened to is said in the sheet's words when the file has several.
    func testTheSheetNamesTheSoundTrackItHeardWhenThereAreSeveral() async throws {
        let (m, _, _, _) = try await make(offset: -2.4, file: "bh32-two-audio.mkv", extra: ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                                                                                              "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu"])
        defer { m.shutdown() }
        XCTAssertGreaterThan(m.info?.audioStreams.count ?? 0, 1)
        await sync(m)
        XCTAssertNotNil(m.subtitleSync.audioName)
        let stream = try XCTUnwrap(m.selectedAudioStream)
        XCTAssertEqual(m.subtitleSync.audioName, PlayerModel.shortSoundTrackName(stream.displayName))
    }

    /// A file with one sound track needs no naming.
    func testOneSoundTrackIsNotNamed() async throws {
        let (m, _, _, _) = try await make(offset: -2.4)
        defer { m.shutdown() }
        await sync(m)
        XCTAssertNil(m.subtitleSync.audioName)
    }

    /// The model check for the first track can still be running when the owner picks another track; its late answer (about the old language)
    /// must not overwrite the newer one. Found under load: the pick's answer was replaced by the open-time answer and the menu said "No Speech
    /// Model" for an English track.
    func testALateAnswerAboutTheOldSoundTrackDoesNotOverwriteTheNewOne() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("bh32-deu-first.mkv", ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                                                          "-metadata:s:a:0", "language=deu", "-metadata:s:a:1", "language=eng", "-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        defer { m.shutdown() }
        let gate = GatedFirstAnswer()
        m.speechTranscriber = gate
        m.open(url, autoplay: false)
        await waitUntil32 { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let second = try XCTUnwrap(m.audioTracks.last)
        await waitUntil32 { gate.calls >= 1 }
        XCTAssertEqual(gate.calls, 1, "the open-time check is waiting for its answer")
        m.selectAudioTrack(second.id)
        await waitUntil32 { m.syncLanguage == .ready }
        XCTAssertEqual(m.syncLanguage, .ready, "the English track has a model")
        gate.release()
        await waitUntil32 { gate.firstAnswered }
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(m.syncLanguage, .ready, "the old track's late answer did not replace it")
    }

    /// Choosing another sound track (another language) re-checks whether that language has a speech model, so the menu is right at once.
    func testChangingTheSoundTrackRechecksTheSpeechModel() async throws {
        let (m, listener, _, _) = try await make(offset: -2.4, file: "bh32-deu-first.mkv", extra: ["-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-map", "2:a",
                                                                                                    "-metadata:s:a:0", "language=deu", "-metadata:s:a:1", "language=eng"])
        defer { m.shutdown() }
        listener.installed = [Locale(identifier: "en_US")]
        m.refreshSyncLanguage()
        await waitUntil32 { m.syncLanguage != .unknown }
        let second = try XCTUnwrap(m.audioTracks.last)
        XCTAssertEqual(m.syncLanguage, .missing, "the first track is German and German is not installed")
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.noSpeechModel)
        m.selectAudioTrack(second.id)
        await waitUntil32 { m.syncLanguage == .ready }
        XCTAssertEqual(m.syncLanguage, .ready, "the English track has a model")
        XCTAssertNil(m.syncSubtitlesUnavailableReason)
    }
}

// MARK: - The pure side

final class BugHunt32SyncMathTests: XCTestCase {
    /// A cue that ends before the video begins is dropped, one that straddles zero starts at zero, order and overlaps stay.
    func testASavedCopyDropsCuesThatEndBeforeTheVideoBegins() {
        let cues = [GeneratedCue(start: 1, end: 3, text: "gone"), GeneratedCue(start: 4, end: 9, text: "straddles"), GeneratedCue(start: 5, end: 7, text: "overlaps"),
                    GeneratedCue(start: 20, end: 22, text: "stays")]
        let fixed = SubtitleSync.corrected(cues, offset: -6, rate: 1)
        XCTAssertEqual(fixed.map(\.text), ["straddles", "overlaps", "stays"], "the cue that ended before zero is gone, not parked at zero with no length")
        XCTAssertEqual(fixed[0].start, 0)
        XCTAssertEqual(fixed[0].end, 3, accuracy: 1e-9)
        XCTAssertEqual(fixed[1].start, 0)
        XCTAssertEqual(fixed[1].end, 1, accuracy: 1e-9)
        XCTAssertEqual(fixed[2].start, 14, accuracy: 1e-9)
        XCTAssertTrue(fixed.allSatisfy { $0.start >= 0 && $0.end > $0.start })
        let kept = SubtitleSync.corrected(cues, offset: -3.5, rate: 1)
        XCTAssertEqual(kept.map(\.text), ["straddles", "overlaps", "stays"])
        XCTAssertEqual(kept[1].start, 1.5, accuracy: 1e-9, "an overlap stays an overlap")
        XCTAssertEqual(kept[0].end, 5.5, accuracy: 1e-9)
    }

    /// A speed that is not a known frame-rate ratio is what one straight line makes of a step in the timestamps: never "high".
    func testAnUnfamiliarRateIsNotHighConfidence() {
        let film = MadeUpFilm(seconds: 900)
        // 0.6 % fast: not one of the ratios.
        let cues = film.cues.map { SyncCue(start: ($0.start - 3) / 1.006, end: ($0.end - 3) / 1.006, text: $0.text) }
        let windows = film.heard(in: SubtitleSync.plan(duration: 900, through: 0))
        let result = SubtitleSync.analyze(cues: cues, windows: windows)
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertNil(result.snappedRatio)
        XCTAssertNotEqual(result.confidence, .high, "\(result)")
        // A ratio that is known still gets "high".
        let known = film.cues.map { SyncCue(start: ($0.start - 3) / (25.0 / 23.976), end: ($0.end - 3) / (25.0 / 23.976), text: $0.text) }
        let again = SubtitleSync.analyze(cues: known, windows: windows)
        XCTAssertEqual(again.snappedRatio, "25/23.976")
        XCTAssertEqual(again.confidence, .high, "\(again)")
    }
}


// MARK: - The sheet

@MainActor
final class BugHunt32SheetTests: XCTestCase {
    private func result(_ verdict: SubtitleSyncResult.Verdict, offset: Double = -2.4, rate: Double = 1, inliers: Int = 120, anchors: Int = 130, method: SyncMethod = .words,
                        confidence: SubtitleSyncResult.Confidence = .high, piecewise: Bool = false) -> SubtitleSyncResult {
        SubtitleSyncResult(method: method, offset: offset, rate: rate, snappedRatio: nil, anchors: anchors, inliers: inliers, windowsHeard: 5, windowsAgreeing: 5,
                           medianResidual: 0.04, piecewise: piecewise, confidence: confidence, verdict: verdict, overlap: method == .speechActivity ? 0.62 : nil)
    }

    private func state(_ r: SubtitleSyncResult, audio: String? = nil, applied: Bool = true, undone: Bool = false) -> SubtitleSyncState {
        var s = SubtitleSyncState()
        s.phase = .finished
        s.result = r
        s.message = r.summary
        s.audioName = audio
        s.wasUndone = undone
        if applied { s.applied = AppliedSubtitleSync(key: "file:a.srt", offset: r.delay, rate: r.rate, method: r.method, snappedRatio: nil, previousShift: 0, previousRate: 1) }
        return s
    }

    /// The height a paragraph needs at the sheet's width.
    private func height(of text: String, width: CGFloat = 420, size: DynamicTypeSize = .large) -> CGFloat {
        let host = NSHostingView(rootView: Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).frame(width: width, alignment: .topLeading).dynamicTypeSize(size))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// Every message the sheet can show, with the longest numbers and the longest sound track name, fits the two fixed boxes (62 and 40 points)
    /// at the largest text size.
    func testTheLongestMessagesFitTheFixedBoxes() {
        let longName = PlayerModel.shortSoundTrackName("Director's commentary with the whole cast and crew (English, Dolby Digital Plus 7.1)")
        var states: [SubtitleSyncState] = []
        for audio in [nil, longName] as [String?] {
            states.append(state(result(.apply, offset: -59.9, rate: 1.1, piecewise: true), audio: audio))
            states.append(state(result(.apply, offset: 59.9, rate: 0.9, method: .speechActivity, confidence: .medium), audio: audio))
            states.append(state(result(.alreadyInSync), audio: audio, applied: false))
            for why: SubtitleSyncResult.Refusal in [.tooFewMatches, .differentText, .differentCut, .noSpeech, .noTimingMatch, .tooLarge] {
                states.append(state(result(.refused(why), inliers: 12345, anchors: 98765), audio: audio, applied: false))
                states.append(state(result(.refused(why), method: .speechActivity), audio: audio, applied: false))
            }
        }
        var worstLead: CGFloat = 0, worstDetail: CGFloat = 0
        for size in [DynamicTypeSize.large, .xxxLarge] {
            for s in states {
                let lead = SyncSubtitlesSheet.lead(for: s), detail = SyncSubtitlesSheet.detail(for: s, statusText: "")
                let l = height(of: lead, size: size), d = height(of: detail, size: size)
                worstLead = max(worstLead, l); worstDetail = max(worstDetail, d)
                XCTAssertLessThanOrEqual(l, 62.5, "the lead box overflows (\(size)): \(lead)")
                XCTAssertLessThanOrEqual(d, 40.5, "the detail box overflows (\(size)): \(detail)")
            }
        }
        var running = SubtitleSyncState(); running.phase = .listening; running.heard = 9; running.total = 15; running.audioName = longName
        XCTAssertLessThanOrEqual(height(of: SyncSubtitlesSheet.detail(for: running, statusText: "")), 40.5)
        XCTAssertLessThanOrEqual(height(of: SyncSubtitlesSheet.lead(for: running)), 62.5)
        print("BH32 sheet: tallest lead \(worstLead) of 62, tallest detail \(worstDetail) of 40")
    }

    /// Keep / Undo / Close in every state: Keep and Undo only when this run changed something.
    func testKeepUndoAndCloseInEveryState() {
        XCTAssertTrue(SyncSubtitlesSheet.appliedThisRun(state(result(.apply))))
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(state(result(.apply), undone: true)), "after Undo there is nothing more to undo: Close")
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(state(result(.alreadyInSync), applied: false)))
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(state(result(.refused(.differentText)), applied: false)))
        // A second sync that finds nothing leaves the first correction alone: the sheet offers Close, and Undo would not touch it.
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(state(result(.alreadyInSync), applied: true)))
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(state(result(.refused(.tooFewMatches)), applied: true)))
        var remembered = state(result(.apply))
        remembered.applied?.isRemembered = true
        XCTAssertFalse(SyncSubtitlesSheet.appliedThisRun(remembered))
    }

    /// The sheet keeps one size in every state.
    func testTheSheetKeepsOneSizeInEveryState() async throws {
        let stub = StubTranscriber()
        stub.installed = [Locale(identifier: "en_US")]
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.speechTranscriber = stub
        let view = NSHostingView(rootView: SyncSubtitlesSheet(model: model).environment(\.colorScheme, .dark).background(Color.black))
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 262)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        let longName = PlayerModel.shortSoundTrackName("Director's commentary with the whole cast and crew (English, Dolby Digital Plus 7.1)")
        var sizes: [CGSize] = []
        for step in 0..<5 {
            switch step {
            case 1: model.subtitleSync = { var s = SubtitleSyncState(); s.phase = .listening; s.heard = 3; s.total = 9; s.audioName = longName; return s }()
            case 2: model.subtitleSync = state(result(.apply, offset: -59.9, rate: 1.1, piecewise: true), audio: longName)
            case 3: model.subtitleSync = state(result(.refused(.tooFewMatches), inliers: 12345, anchors: 98765), audio: longName, applied: false)
            case 4: model.subtitleSync = state(result(.alreadyInSync), applied: false)
            default: break
            }
            for _ in 0..<12 { try await Task.sleep(for: .milliseconds(25)); view.layoutSubtreeIfNeeded() }
            sizes.append(view.fittingSize)
        }
        for size in sizes {
            XCTAssertEqual(size.width, 460, accuracy: 1)
            XCTAssertEqual(size.height, 262, accuracy: 1, "nothing resizes between states: \(sizes)")
        }
    }
}

// MARK: - Sync, Generate and Translate in one window

final class BugHunt32OneAtATimeTests: BugHunt32SyncBase {
    /// While one of them runs, the others say so in the menu and do not start; each of them selects the subtitle in use as it goes, which would
    /// have stopped the other.
    func testSyncGenerateAndTranslateTakeTurns() async throws {
        let (m, listener, _, _) = try await make(offset: -2.4, name: "bh32-turns.en.srt")
        defer { m.shutdown() }
        listener.perChunkDelay = 20_000_000
        m.subtitleTranslator = StubTranslator()
        m.syncSubtitles(locale: en)
        XCTAssertTrue(m.subtitleSync.isRunning)
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, SubtitleMenuReason.waitForSync)
        XCTAssertEqual(m.translateSubtitlesUnavailableReason, SubtitleMenuReason.waitForSync)
        m.generateSubtitles(locale: en)
        m.translateSubtitles(from: "en", to: "de")
        XCTAssertFalse(m.generated.isRunning, "Generate did not start under the sync")
        XCTAssertFalse(m.translated.isRunning, "Translate did not start under the sync")
        await waitUntil32 { m.subtitleSync.phase == .finished }
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply, "the sync was not stopped by the others")
        XCTAssertNil(m.generateSubtitlesUnavailableReason)
        // And the other way round.
        listener.perChunkDelay = 30_000_000
        m.generateSubtitles(locale: en)
        XCTAssertTrue(m.generated.isRunning)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        let before = m.subtitleSync
        m.syncSubtitles(locale: en)
        XCTAssertFalse(m.subtitleSync.isRunning)
        XCTAssertEqual(m.subtitleSync, before, "a refused sync changes nothing")
        m.cancelGeneratingSubtitles()
        await waitUntil32 { !m.generated.isRunning }
    }

    func testTheNewMenuReasonsFitTheMenuWidthRule() {
        let longest = SubtitleMenuReason.all.map(\.count).max() ?? 0
        for reason in [SubtitleMenuReason.waitForSubtitles, SubtitleMenuReason.waitForSync] {
            XCTAssertTrue(SubtitleMenuReason.all.contains(reason))
            XCTAssertLessThanOrEqual(reason.count, 38, reason)
        }
        XCTAssertLessThanOrEqual(longest, 38)
    }
}

// MARK: - The transcript shows corrected times

final class BugHunt32TranscriptTimeTests: XCTestCase {
    /// The time on a row, in what VoiceOver reads and in a copied transcript is when the line is shown, as a click on it would jump there.
    func testTranscriptTimesAreTheCorrectedOnes() {
        let line = TranscriptLine(id: 3, start: 600, end: 603, text: "Hello there")
        XCTAssertEqual(TranscriptRow.shownTime(line, delay: -2.4, rate: 1.0427), 600 * 1.0427 - 2.4, accuracy: 1e-9)
        XCTAssertEqual(TranscriptRow.shownTime(line, delay: 0, rate: 1), 600)
        XCTAssertEqual(TranscriptRow.shownTime(TranscriptLine(id: 0, start: 1, end: 2, text: "x"), delay: -5, rate: 1), 0, "never before the start")
        let spoken = TranscriptRow.spoken(line: line, total: 10, isActive: false, delay: 30, rate: 1)
        XCTAssertEqual(spoken.label, "\(TimeFormatting.spoken(630)): Hello there")
        let t = Transcript(lines: [line, TranscriptLine(id: 4, start: 3700, end: 3703, text: "World")])
        XCTAssertEqual(t.plainText(withTimes: true, delay: 30, rate: 1), "0:10:30  Hello there\n1:02:10  World")
        XCTAssertEqual(t.plainText(withTimes: true), "0:10:00  Hello there\n1:01:40  World", "no correction: the times as in the file")
        XCTAssertEqual(t.seekTime(for: 0, delay: 30, rate: 1), 630, "the row's time is where its click lands")
    }
}

// MARK: - A track inside the video

final class BugHunt32EmbeddedTests: BugHunt32SyncBase {
    private func embeddedModel(rate: Double = 25.0 / 23.976) async throws -> (PlayerModel, String) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let cues = Self.film.cues.map { SyncCue(start: ($0.start + 2.4) / rate, end: ($0.end + 2.4) / rate, text: $0.text) }
        let sub = try writeSRT32(cues, to: "bh32-embedded-source.srt")
        let url = try Fixtures.make("bh32-embedded.mkv", ["-i", sub.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=eng"], seconds: 400)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.speechTranscriber = ScriptedListener(film: Self.film)
        m.generatedStore = GeneratedSubtitleStore()
        m.open(url, autoplay: false)
        await waitUntil32 { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let id = try XCTUnwrap(m.embeddedSubtitleTracks.first?.id)
        m.selectSubtitleTrack(id)
        return (m, id)
    }

    /// Syncing a track inside the video that runs at another speed makes a copy that carries the factor; choosing the video's own track again
    /// must not show its streamed cues at the factor, and a second sync of the copy must still be undoable.
    func testSwitchingBackToTheVideosOwnTrackAndASecondSync() async throws {
        let (m, embeddedID) = try await embeddedModel()
        defer { m.shutdown() }
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply)
        let copyID = try XCTUnwrap(m.externalSubtitles.first { $0.id.hasPrefix("synced-") }?.id)
        XCTAssertEqual(m.activeExternalSubtitleID, copyID)
        m.selectSubtitleTrack(embeddedID)
        print("BH32 embedded switch back: rate \(m.subtitleRate), active external \(String(describing: m.activeExternalSubtitleID)), applied \(String(describing: m.subtitleSync.applied?.key))")
        XCTAssertTrue(m.subtitleRate == 1 || m.activeExternalSubtitleID == copyID, "the streamed track is never shown at the factor (rate \(m.subtitleRate))")
        // Back to the copy: the factor returns.
        m.selectSubtitleTrack("ext:" + copyID)
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        // A second sync on the copy finds nothing and Undo still removes the copy.
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .alreadyInSync, "\(String(describing: m.subtitleSync.result))")
        m.undoSubtitleSync()
        XCTAssertNil(m.externalSubtitles.first { $0.id.hasPrefix("synced-") }, "the copy is gone after Undo")
        XCTAssertEqual(m.subtitleRate, 1)
    }
}

// MARK: - Saving a synced copy

final class BugHunt32SaveTests: XCTestCase {
    /// The saved copy, read back, keeps right-to-left and CJK text as it was, the order of the cues and their overlaps, with the corrected times.
    func testASavedCopyRoundTripsEveryScript() throws {
        let cues = [GeneratedCue(start: 10, end: 14, text: "مرحبا بك في المكتبة"), GeneratedCue(start: 12, end: 15, text: "שלום, מה שלומך?"),
                    GeneratedCue(start: 30, end: 33, text: "これは日本語の字幕です。\n二行目です。"), GeneratedCue(start: 40, end: 44, text: "你好，世界！ 😀"),
                    GeneratedCue(start: 50, end: 53, text: "Ünïcödé — “quotes” & <b>tags</b>")]
        let fixed = SubtitleSync.corrected(cues, offset: -2.5, rate: 1.0427)
        for ext in ["srt", "vtt"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("bh32-roundtrip-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: url) }
            try PlayerModel.write(fixed, language: nil, to: url)
            let back = try SubtitleFile.load(url)
            XCTAssertEqual(back.count, fixed.count, ext)
            for (a, b) in zip(fixed, back) {
                XCTAssertEqual(b.start, a.start, accuracy: 0.001, ext)
                XCTAssertEqual(b.end, a.end, accuracy: 0.001, ext)
            }
            XCTAssertEqual(back.compactMap(\.text).prefix(4).map { $0.replacingOccurrences(of: "\n", with: " ") }, fixed.prefix(4).map { $0.text.replacingOccurrences(of: "\n", with: " ") }, ext)
            XCTAssertLessThan(back[1].start, back[0].end, "the overlap stays (\(ext))")
        }
    }
}

// MARK: - A volume that goes away

final class BugHunt32VolumeTests: BugHunt32SyncBase {
    private func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// The disk with the film is pulled mid-run: the run ends (a message or a refusal), nothing is applied, nothing hangs, no thread is left.
    func testTheVolumeDisappearsMidRun() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("bh32-vol-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let image = work.appendingPathComponent("v.dmg"), mount = work.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try reelSkipUnless(run("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", "HFS+", "-volname", "BH32", "-ov", image.path]) == 0, "no disk image could be made")
        try reelSkipUnless(run("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-mountpoint", mount.path]) == 0, "the disk image did not mount")
        var detached = false
        func detach() { if !detached { detached = true; _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) } }
        defer { detach(); try? FileManager.default.removeItem(at: work) }
        let local = try Fixtures.make("bh32-vol-source.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let onVolume = mount.appendingPathComponent("film.mkv")
        try FileManager.default.copyItem(at: local, to: onVolume)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        let listener = ScriptedListener(film: Self.film)
        listener.perChunkDelay = 15_000_000
        m.speechTranscriber = listener
        m.generatedStore = GeneratedSubtitleStore()
        m.open(onVolume, autoplay: false)
        await waitUntil32 { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "the file on the image did not load")
        let cues = Self.film.cues.map { SyncCue(start: $0.start + 2.4, end: $0.end + 2.4, text: $0.text) }
        m.loadSubtitleFile(try writeSRT32(cues, to: "bh32-vol.srt"))
        await waitUntil32 { m.activeExternalSubtitleID != nil }
        m.syncSubtitles(locale: en)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(m.subtitleSync.isRunning)
        detach()
        await waitUntil32(40) { !m.subtitleSync.isRunning }
        XCTAssertFalse(m.subtitleSync.isRunning, "the run ended after the volume went away")
        print("BH32 volume gone: phase \(m.subtitleSync.phase) verdict \(String(describing: m.subtitleSync.result?.verdict)) message \(m.subtitleSync.message ?? "-") delay \(m.subtitleDelay)")
        if m.subtitleSync.applied != nil {
            // Whatever it heard before the disk went, an applied finding must still be the right one.
            XCTAssertEqual(m.subtitleShift, -2.4, accuracy: 0.05)
        }
    }
}

// MARK: - A speech service that does not answer

/// A speech service whose language lists take as long as `delay` seconds, and then say `installed`.
final class SlowListingTranscriber: SpeechTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var _delay: Double
    var delay: Double { get { lock.lock(); defer { lock.unlock() }; return _delay } set { lock.lock(); _delay = newValue; lock.unlock() } }
    private var _asked = 0
    var asked: Int { lock.lock(); defer { lock.unlock() }; return _asked }
    private func noteAsked() { lock.lock(); _asked += 1; lock.unlock() }
    init(delay: Double) { _delay = delay }
    func supportedLocales() async -> [Locale] {
        noteAsked()
        try? await Task.sleep(for: .seconds(delay))
        return [Locale(identifier: "en_US")]
    }
    func installedLocales() async -> [Locale] { [Locale(identifier: "en_US")] }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {}
    func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }
    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {}
}

final class BugHunt32SlowServiceTests: BugHunt32SyncBase {
    /// A speech service that is slow to list its languages is not a missing model: the menu says the service is not answering, and asks again
    /// until it does (failing first: the limit's empty list read as "No speech model for this language").
    func testASlowSpeechServiceIsNotReportedAsAMissingModel() async throws {
        let (m, _, _, _) = try await make(offset: -2.4)
        defer { m.shutdown() }
        let slow = SlowListingTranscriber(delay: 5)
        m.speechTranscriber = GuardedSpeechTranscriber(slow, limits: .init(listing: 0.3, format: 1, downloadIdle: 1, transcribeIdle: 1))
        m.syncLanguageRetryDelay = 0.1
        m.syncLanguage = .unknown
        m.refreshSyncLanguage()
        await waitUntil32(10) { m.syncLanguage != .unknown && m.syncLanguage != .ready && m.syncLanguage != .missing }
        XCTAssertEqual(m.syncLanguage, .notAnswering, "silence is not 'no model'")
        XCTAssertNotEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.noSpeechModel)
        // The retry: once the service answers, the state corrects itself.
        slow.delay = 0
        await waitUntil32(10) { m.syncLanguage == .ready }
        XCTAssertEqual(m.syncLanguage, .ready, "asked again after \(slow.asked) tries")
        XCTAssertNotEqual(m.syncSubtitlesUnavailableReason, SpeechWording.notAnsweringShort)
        XCTAssertGreaterThan(slow.asked, 1)
    }

    /// A real, quick "no" is still a missing model.
    func testAnAnsweredEmptyListIsStillAMissingModel() async throws {
        let (m, listener, _, _) = try await make(offset: -2.4)
        defer { m.shutdown() }
        listener.installed = []
        m.speechTranscriber = GuardedSpeechTranscriber(listener, limits: .init(listing: 5, format: 1, downloadIdle: 1, transcribeIdle: 1))
        m.syncLanguage = .unknown
        m.refreshSyncLanguage()
        await waitUntil32 { m.syncLanguage != .unknown }
        XCTAssertEqual(m.syncLanguage, .missing)
    }
}


/// A speech engine whose first "which models are installed" answer is held back until `release()`; every later answer is immediate. English only.
final class GatedFirstAnswer: SpeechTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var count = 0
    private var answered = false
    var calls: Int { lock.withLock { count } }
    var firstAnswered: Bool { lock.withLock { answered } }
    func release() { lock.withLock { released = true } }

    func supportedLocales() async -> [Locale] { [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] }
    func installedLocales() async -> [Locale] {
        let mine = lock.withLock { () -> Int in count += 1; return count }
        if mine == 1 {
            let end = Date().addingTimeInterval(30)
            while Date() < end, !lock.withLock({ released }) { try? await Task.sleep(for: .milliseconds(10)) }
            lock.withLock { answered = true }
        }
        return [Locale(identifier: "en_US")]
    }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {}
    func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }
    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {}
}

