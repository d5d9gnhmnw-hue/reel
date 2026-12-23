import AVFoundation
import XCTest
@testable import Reel

// Round 33 (0.1.37 work): Sync Subtitles to Sound with offsets beyond a minute (the correction now carries a cue-time shift of its own, so the
// manual subtitle delay keeps its own range on top), the turn-taking edges of Sync/Generate/Translate, and composed sync state.

private func writeCues(_ cues: [SyncCue], to name: String) throws -> URL {
    try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
    let url = Fixtures.dir.appendingPathComponent(name)
    let body = cues.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime(max(0, $0.element.start))) --> \(SubtitleExport.srtTime(max(0, $0.element.end)))\n\($0.element.text)\n" }.joined(separator: "\n")
    try body.write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func waitFor(_ timeout: Double = 30, _ condition: @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end, !(await MainActor.run { condition() }) { try? await Task.sleep(for: .milliseconds(50)) }
}

// MARK: - Large offsets (pure)

final class LargeOffsetTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 900)

    private func cues(offset: Double, rate: Double = 1) -> [SyncCue] {
        Self.film.cues.map { SyncCue(start: ($0.start - offset) / rate, end: ($0.end - offset) / rate, text: $0.text) }
    }

    private func windows() -> [SyncWindow] { Self.film.heard(in: SubtitleSync.plan(duration: Self.film.duration, through: 0)) }

    private func worstError(_ r: SubtitleSyncResult, offset: Double, rate: Double = 1) -> Double {
        zip(cues(offset: offset, rate: rate), Self.film.cues).map { abs((r.rate * $0.start + r.offset) - $1.start) }.max() ?? .infinity
    }

    /// Subtitles from another release are often off by more than a minute (a studio logo, a recap).
    func testOffsetsBeyondAMinuteAreFoundAndApplied() {
        for offset in [61.0, -61, 75, -75, 200, -200, 599, -599, 600, -600] {
            let r = SubtitleSync.analyze(cues: cues(offset: offset), windows: windows())
            XCTAssertEqual(r.verdict, .apply, "offset \(offset): \(r)")
            XCTAssertLessThan(worstError(r, offset: offset), 0.15, "offset \(offset): \(r)")
        }
    }

    func testLargeOffsetWithARateIsFoundToo() {
        let ratio = 25.0 / 23.976
        for offset in [90.0, -240] {
            let r = SubtitleSync.analyze(cues: cues(offset: offset, rate: ratio), windows: windows())
            XCTAssertEqual(r.verdict, .apply, "offset \(offset): \(r)")
            XCTAssertEqual(r.snappedRatio, "25/23.976")
            XCTAssertLessThan(worstError(r, offset: offset, rate: ratio), 0.15, "offset \(offset): \(r)")
        }
    }

    func testBeyondTenMinutesIsStillRefusedAsTooLarge() {
        let r = SubtitleSync.analyze(cues: cues(offset: 700), windows: windows())
        XCTAssertEqual(r.verdict, .refused(.tooLarge), "\(r)")
        XCTAssertTrue(r.summary.contains("10 minutes"), r.summary)
    }

    func testDifferentTextAndOtherCutsStayRefusedAcrossTheWideRange() {
        let other = MadeUpFilm(seconds: 900, seed: 99).cues
        for offset in [0.0, 150, -400] {
            let shifted = other.map { SyncCue(start: $0.start - offset, end: $0.end - offset, text: $0.text) }
            XCTAssertTrue(SubtitleSync.analyze(cues: shifted, windows: windows()).verdict.isRefusal, "offset \(offset)")
        }
    }

    func testTheSpeechTimingPathReachesTenMinutes() {
        // Subtitles in another language: only when speech starts and stops can line them up. A shift of five minutes has to be reachable.
        let film = MadeUpFilm(seconds: 900)
        let windows = film.heard(in: SubtitleSync.plan(duration: 900, through: 2))
        let foreign = film.cues.enumerated().map { i, c in SyncCue(start: c.start - 300, end: c.end - 300, text: "Zeile \(i) mit anderen Worten") }
        let started = Date()
        let r = SubtitleSync.analyzeSpeechActivity(cues: foreign, windows: windows)
        XCTAssertEqual(r.verdict, .apply, "\(r)")
        XCTAssertEqual(r.offset, 300, accuracy: 0.5, "\(r)")
        XCTAssertLessThan(Date().timeIntervalSince(started), 30, "the wide search stays bounded")
    }
}

// MARK: - Taking turns (0.1.36): the edges

/// A transcriber that fails on its first chunk.
private final class FailingListener: SpeechTranscribing, @unchecked Sendable {
    func supportedLocales() async -> [Locale] { [Locale(identifier: "en_US")] }
    func installedLocales() async -> [Locale] { [Locale(identifier: "en_US")] }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {}
    func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }
    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        _ = await source.nextChunk()
        throw SpeechGenerationError(message: "stub failure")
    }
}

@MainActor
final class BugHunt33TurnTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 400, seed: 21)
    let en = Locale(identifier: "en_US")

    /// A window with a subtitle file loaded (a tenth of the film is enough: nothing here depends on its length).
    func make(file: String = "bh33-turn.mkv", transcriber: SpeechTranscribing? = nil, translator: SubtitleTranslating = StubTranslator(), withSubtitle: Bool = true,
              store: GeneratedSubtitleStore = GeneratedSubtitleStore()) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(file, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.speechTranscriber = transcriber ?? ScriptedListener(film: Self.film)
        m.subtitleTranslator = translator
        m.generatedStore = store
        m.open(url, autoplay: false)
        await waitFor { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        if withSubtitle {
            let cues = Self.film.cues.map { SyncCue(start: $0.start + 2.4, end: $0.end + 2.4, text: $0.text) }
            m.loadSubtitleFile(try writeCues(cues, to: "bh33-turn.srt"))
            await waitFor { m.activeExternalSubtitleID != nil }
        }
        return (m, url)
    }

    /// No reason that tells the viewer to wait.
    private func assertNoWaiting(_ m: PlayerModel, _ note: String, line: UInt = #line) {
        for reason in [m.syncSubtitlesUnavailableReason, m.generateSubtitlesUnavailableReason, m.translateSubtitlesUnavailableReason] {
            XCTAssertFalse(reason == SubtitleMenuReason.waitForSync || reason == SubtitleMenuReason.waitForSubtitles, "\(note): \(reason ?? "-")", line: line)
        }
        XCTAssertNil(m.translated.menuLine, note, line: line)
        XCTAssertNil(m.subtitleSync.menuLine, note, line: line)
        XCTAssertNil(m.generated.menuLine, note, line: line)
    }

    // The reasons are computed from state the menu observes; they must be clear in the same turn the run ends, whichever way it ends.

    func testTheSyncTurnEndsOnSuccessRefusalFailureAndCancel() async throws {
        let listener = ScriptedListener(film: Self.film)
        let (m, _) = try await make(transcriber: listener)
        defer { m.shutdown() }
        // Success.
        m.syncSubtitles(locale: en)
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, SubtitleMenuReason.waitForSync)
        await waitFor { m.subtitleSync.phase == .finished }
        assertNoWaiting(m, "after a finished sync")
        // Cancel.
        listener.perChunkDelay = 30_000_000
        m.syncSubtitles(locale: en)
        XCTAssertEqual(m.translateSubtitlesUnavailableReason, SubtitleMenuReason.waitForSync)
        m.cancelSubtitleSync()
        assertNoWaiting(m, "right after Cancel")
        await waitFor { m.syncTask == nil }
        assertNoWaiting(m, "after the cancelled run's task ended")
        // Failure.
        m.speechTranscriber = FailingListener()
        m.syncSubtitles(locale: en)
        XCTAssertTrue(m.subtitleSync.isRunning)
        await waitFor { !m.subtitleSync.isRunning }
        XCTAssertFalse(m.subtitleSync.isRunning)
        XCTAssertNotNil(m.subtitleSync.message)
        assertNoWaiting(m, "after a failed sync")
        // Refusal (another text).
        m.speechTranscriber = ScriptedListener(film: MadeUpFilm(seconds: 400, seed: 901))
        m.syncSubtitles(locale: en)
        await waitFor { m.subtitleSync.phase == .finished }
        XCTAssertTrue(m.subtitleSync.result?.verdict.isRefusal == true)
        assertNoWaiting(m, "after a refused sync")
    }

    func testTheGenerateAndTranslateTurnsEndOnSuccessFailureAndCancel() async throws {
        let transcriber = StubTranscriber()
        let translator = StubTranslator()
        let (m, _) = try await make(transcriber: transcriber, translator: translator)
        defer { m.shutdown() }
        // Generate: success, cancel, failure.
        m.generateSubtitles(locale: en)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        await waitFor { m.generated.isComplete }
        assertNoWaiting(m, "after Generate finished")
        transcriber.perChunkDelay = 30_000_000
        m.generateSubtitles(locale: en)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        m.cancelGeneratingSubtitles()
        assertNoWaiting(m, "right after Cancel Generating")
        await waitFor { m.generationTask == nil }
        transcriber.perChunkDelay = 0
        transcriber.failAfterChunks = 0
        m.generateSubtitles(locale: en)
        await waitFor { !m.generated.isRunning }
        assertNoWaiting(m, "after Generate failed")
        // Translate: success, cancel, failure.
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "de")
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        await waitFor { m.translated.tracks.first?.isComplete == true }
        assertNoWaiting(m, "after Translate finished")
        translator.delayNanoseconds = 50_000_000
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "ja")
        XCTAssertTrue(m.translated.isRunning)
        m.cancelTranslatingSubtitles()
        assertNoWaiting(m, "right after Cancel Translating")
        await waitFor { m.translationTask == nil }
        translator.delayNanoseconds = 0
        translator.failAfterBatches = 0
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "ja")
        await waitFor { !m.translated.isRunning }
        assertNoWaiting(m, "after Translate failed")
    }

    /// A run that ends because another file was opened in the same window gives the next file a clear turn, and the old run delivers nothing to it.
    private func openingAnotherFileEnds(_ start: String) async throws {
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 40_000_000
        let translator = StubTranslator()
        translator.delayNanoseconds = 60_000_000
        let listener = ScriptedListener(film: Self.film)
        listener.perChunkDelay = 30_000_000
        let (m, _) = try await make(file: "bh33-open-\(start).mkv", transcriber: start == "sync" ? listener : transcriber, translator: translator, withSubtitle: start != "chain")
        defer { m.shutdown() }
        switch start {
        case "generate": m.generateSubtitles(locale: en)
        case "chain": m.translateSubtitles(from: "en", to: "de")
        case "translate": m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id); m.translateSubtitles(from: "en", to: "de")
        default: m.syncSubtitles(locale: en)
        }
        await waitFor(10) { m.generated.isRunning || m.translated.isRunning || m.subtitleSync.isRunning }
        XCTAssertTrue(m.generated.isRunning || m.translated.isRunning || m.subtitleSync.isRunning, "\(start) really started")
        m.open(try Fixtures.make("bh33-open-next.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400), autoplay: false)
        await waitFor { m.status == .ready }
        assertNoWaiting(m, "the next file after \(start)")
        XCTAssertFalse(m.generated.isRunning || m.translated.isRunning || m.subtitleSync.isRunning, start)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(m.generated.hasTrack, "nothing of the old run arrives in the new file (\(start))")
        XCTAssertTrue(m.translated.tracks.isEmpty, start)
        XCTAssertNil(m.subtitleSync.applied, start)
    }

    func testOpeningAnotherFileEndsAGenerateRun() async throws { try await openingAnotherFileEnds("generate") }
    func testOpeningAnotherFileEndsAChain() async throws { try await openingAnotherFileEnds("chain") }
    func testOpeningAnotherFileEndsATranslateRun() async throws { try await openingAnotherFileEnds("translate") }
    func testOpeningAnotherFileEndsASyncRun() async throws { try await openingAnotherFileEnds("sync") }

    /// Generate then translate: the turn is held from the moment Translate is asked for, through the listening and through the translating.
    func testAChainHoldsTheTurnFromTheFirstMomentThroughBothHalves() async throws {
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 30_000_000
        let translator = StubTranslator()
        translator.delayNanoseconds = 80_000_000
        let (m, _) = try await make(transcriber: transcriber, translator: translator, withSubtitle: false)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        // Nothing has run yet (the speech languages are still being looked up), and the turn is already held.
        XCTAssertEqual(m.translated.menuLine, SubtitleMenuReason.waiting, "no gap before the listening starts")
        XCTAssertNotNil(m.translated.waiting)
        await waitFor { m.generated.isRunning }
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        await waitFor { m.translated.isRunning }
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles, "the translating half")
        XCTAssertFalse(m.generated.isRunning, "the listening half is over by then, and the turn did not open in between")
        await waitFor { m.translated.tracks.first?.isComplete == true }
        assertNoWaiting(m, "after both halves")
    }

    /// The chain's language lookup finishing after another file was opened must not start listening to the new file.
    func testAChainAskedForBeforeAnotherFileOpenedDoesNotStartOnTheNewOne() async throws {
        let (m, _) = try await make(transcriber: StubTranscriber(), withSubtitle: false)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        m.open(try Fixtures.make("bh33-turn-c.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400), autoplay: false)
        await waitFor { m.status == .ready }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(m.generated.isRunning, "the old request is dead")
        XCTAssertFalse(m.generated.hasTrack)
        XCTAssertTrue(m.translated.tracks.isEmpty)
        assertNoWaiting(m, "the new file")
    }

    /// A chain whose speech language is not on this Mac says so and leaves no turn held.
    func testAChainThatCannotStartLeavesNoTurnHeld() async throws {
        let transcriber = StubTranscriber()
        transcriber.installed = []
        let (m, _) = try await make(transcriber: transcriber, withSubtitle: false)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        try await Task.sleep(for: .milliseconds(300))
        assertNoWaiting(m, "after the chain could not start")
        XCTAssertNil(m.translated.waiting)
    }

    /// Two windows take turns on their own.
    func testTwoWindowsAreIndependent() async throws {
        let slow = ScriptedListener(film: Self.film)
        slow.perChunkDelay = 30_000_000
        let (a, _) = try await make(file: "bh33-turn-a.mkv", transcriber: slow)
        let (b, _) = try await make(file: "bh33-turn-b2.mkv", transcriber: StubTranscriber())
        defer { a.shutdown(); b.shutdown() }
        a.syncSubtitles(locale: en)
        XCTAssertTrue(a.subtitleSync.isRunning)
        XCTAssertNil(b.syncSubtitlesUnavailableReason, "the other window is free")
        XCTAssertNil(b.generateSubtitlesUnavailableReason)
        b.generateSubtitles(locale: en)
        XCTAssertTrue(b.generated.isRunning)
        XCTAssertEqual(a.subtitleSync.isRunning, true, "and starting there did not stop this one")
        a.cancelSubtitleSync()
        await waitFor { b.generated.isComplete }
        assertNoWaiting(a, "window a")
        assertNoWaiting(b, "window b")
    }

    /// "Do the same for the next episode" finds a sync running: it waits for the turn instead of being thrown away.
    func testACarriedTranslationAskedForDuringASyncStartsWhenTheSyncEnds() async throws {
        let listener = ScriptedListener(film: Self.film)
        listener.perChunkDelay = 20_000_000
        let (m, _) = try await make(transcriber: listener)
        defer { m.shutdown() }
        m.syncSubtitles(locale: en)
        XCTAssertTrue(m.subtitleSync.isRunning)
        m.startCarriedTranslation(source: "en", target: "de")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(m.subtitleSync.isRunning || m.subtitleSync.phase == .finished)
        XCTAssertFalse(m.translated.isRunning, "not while the sync runs")
        await waitFor { m.subtitleSync.phase == .finished }
        await waitFor(20) { m.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(m.translated.tracks.first?.isComplete, true, "the carried translation ran once the sync was done")
    }

    /// The command-line flags run the engines directly and know nothing of a window's turn.
    func testTheCommandLineReportsDoNotUseTheWindowTurn() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Debug")
        for name in ["SyncReport.swift", "TranscribeReport.swift", "TranslateReport.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains("UnavailableReason") || text.contains("waitForSync") || text.contains("waitForSubtitles"), name)
        }
    }
}

// MARK: - Composed sync state

@MainActor
final class BugHunt33ComposedSyncTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 400, seed: 21)
    let en = Locale(identifier: "en_US")

    /// A window on `file` with the subtitle `sub` (cues stated `offset` seconds off) loaded.
    func window(file: String, sub: String, offset: Double, rate: Double = 1, defaults: MemoryDefaults, film: MadeUpFilm? = nil) async throws -> (PlayerModel, URL, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(file, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let cues = Self.film.cues.map { SyncCue(start: ($0.start - offset) / rate, end: ($0.end - offset) / rate, text: $0.text) }
        let subURL = try writeCues(cues, to: sub)
        return (try await open(url, subURL, defaults: defaults), url, subURL)
    }

    func open(_ url: URL, _ sub: URL, defaults: MemoryDefaults) async throws -> PlayerModel {
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.speechTranscriber = ScriptedListener(film: Self.film)
        m.generatedStore = GeneratedSubtitleStore()
        m.open(url, autoplay: false)
        await waitFor { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        await waitFor(3) { m.activeExternalSubtitleID != nil }
        if m.activeExternalSubtitleID == nil { m.loadSubtitleFile(sub); await waitFor { m.activeExternalSubtitleID != nil } }
        return m
    }

    func sync(_ m: PlayerModel) async {
        m.syncSubtitles(locale: en)
        await waitFor { m.subtitleSync.phase == .finished }
    }

    /// The cue of the sentence spoken at `t` is on screen at `t`.
    private func assertShows(_ m: PlayerModel, line: UInt = #line) throws {
        let spoken = try XCTUnwrap(Self.film.sentences.first { $0.start > 100 }, line: line)
        m.refreshCues(at: spoken.start + 0.5)
        XCTAssertEqual(m.activeCues.first?.text, spoken.words.joined(separator: " ").capitalized + ".", "the cue is on screen while its sentence is spoken", line: line)
    }

    /// An offset of 200 seconds is carried by the correction; the viewer's delay keeps its own minute either way.
    func testALargeOffsetIsCarriedByTheCorrectionAndTheDelayStaysFree() async throws {
        let defaults = MemoryDefaults()
        let (m, url, sub) = try await window(file: "bh33-big.mkv", sub: "bh33-big.srt", offset: -200, defaults: defaults)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply, "\(String(describing: m.subtitleSync.result))")
        XCTAssertEqual(m.subtitleShift, -200, accuracy: 0.05)
        XCTAssertEqual(m.subtitleDelay, 0)
        try assertShows(m)
        XCTAssertEqual(m.subtitleSyncStatisticsText?.hasPrefix("-200.0 s"), true, m.subtitleSyncStatisticsText ?? "")
        // The delay still moves by itself, within its own range.
        m.setSubtitleDelay(75)
        XCTAssertEqual(m.subtitleDelay, 60, "the delay's own limit")
        XCTAssertEqual(m.subtitleShift, -200, accuracy: 0.05)
        m.setSubtitleDelay(0.3)
        // The memory keeps the two apart.
        let stored = try XCTUnwrap(m.preferences.rememberedTracks(for: url))
        XCTAssertEqual(stored.subtitleDelay ?? 0, 0.3, accuracy: 1e-9)
        XCTAssertEqual(stored.subtitleSync?.offset ?? 0, -200, accuracy: 0.05)
        XCTAssertEqual(stored.subtitleSync?.split, true)
        // The transcript's times follow both.
        m.showsTranscript = true
        m.refreshTranscript()
        let seek = try XCTUnwrap(m.transcript.transcript.seekTime(for: 20, delay: m.subtitleShownDelay, rate: m.subtitleRate))
        XCTAssertEqual(seek, Self.film.sentences[20].start + 0.3, accuracy: 0.1)
        m.shutdown()
        // Next launch.
        let again = try await open(url, sub, defaults: defaults)
        defer { again.shutdown() }
        XCTAssertEqual(again.subtitleShift, -200, accuracy: 0.05)
        XCTAssertEqual(again.subtitleDelay, 0.3, accuracy: 1e-9)
        XCTAssertEqual(again.subtitleSync.applied?.isRemembered, true)
        // A second sync sees the file as it is shown: in sync (within the 0.3 s of the delay).
        again.setSubtitleDelay(0)
        await sync(again)
        XCTAssertEqual(again.subtitleSync.result?.verdict, .alreadyInSync, "\(String(describing: again.subtitleSync.result))")
        XCTAssertEqual(again.subtitleShift, -200, accuracy: 0.05)
    }

    /// sync, nudge, sync, Undo, Undo, with a relaunch between every step.
    func testSyncNudgeSyncUndoUndoAcrossRelaunches() async throws {
        let defaults = MemoryDefaults()
        let (m0, url, sub) = try await window(file: "bh33-chain.mkv", sub: "bh33-chain.srt", offset: -2.4, defaults: defaults)
        await sync(m0)
        let first = m0.subtitleShift
        XCTAssertEqual(first, -2.4, accuracy: 0.05)
        m0.shutdown()
        // Relaunch 1: the remembered correction is back; nudge by hand, sync again.
        let m1 = try await open(url, sub, defaults: defaults)
        XCTAssertEqual(m1.subtitleShift, first, accuracy: 1e-9)
        m1.nudgeSubtitleDelay(by: 10)
        m1.shutdown()
        // Relaunch 2: the nudge and the correction are both there, apart.
        let m2 = try await open(url, sub, defaults: defaults)
        XCTAssertEqual(m2.subtitleDelay, 1, accuracy: 1e-9)
        XCTAssertEqual(m2.subtitleShift, first, accuracy: 1e-9)
        await sync(m2)
        XCTAssertEqual(m2.subtitleSync.result?.verdict, .apply)
        XCTAssertEqual(m2.subtitleShownDelay, first, accuracy: 0.05, "the nudge is listened to and put right again")
        XCTAssertEqual(m2.subtitleDelay, 1, accuracy: 1e-9)
        let second = m2.subtitleShift
        m2.shutdown()
        // Relaunch 3: the second correction is the one remembered.
        let m3 = try await open(url, sub, defaults: defaults)
        XCTAssertEqual(m3.subtitleShift, second, accuracy: 1e-9)
        XCTAssertEqual(m3.subtitleDelay, 1, accuracy: 1e-9)
        // Sync once more in this launch, then Undo twice.
        m3.nudgeSubtitleDelay(by: -5)
        await sync(m3)
        XCTAssertEqual(m3.subtitleSync.result?.verdict, .apply)
        m3.undoSubtitleSync()
        XCTAssertEqual(m3.subtitleShift, second, accuracy: 1e-9, "Undo goes back to the correction that was in force")
        XCTAssertEqual(m3.subtitleDelay, 0.5, accuracy: 1e-9, "and leaves the delay alone")
        let remembered = try XCTUnwrap(m3.preferences.rememberedTracks(for: url)?.subtitleSync)
        XCTAssertEqual(remembered.offset, second, accuracy: 1e-9, "the correction that is in force is the one the file remembers")
        m3.shutdown()
        let m4 = try await open(url, sub, defaults: defaults)
        defer { m4.shutdown() }
        XCTAssertEqual(m4.subtitleShift, second, accuracy: 1e-9, "and it is still there at the next launch")
        XCTAssertEqual(m4.subtitleDelay, 0.5, accuracy: 1e-9)
    }

    /// The correction is saved into a file; the saved file loaded on the same video is in sync and does not inherit the correction.
    func testASavedCopyIsInSyncAndInheritsNothing() async throws {
        let defaults = MemoryDefaults()
        let (m, url, sub) = try await window(file: "bh33-save.mkv", sub: "bh33-save.srt", offset: -2.4, rate: 25.0 / 23.976, defaults: defaults)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply)
        m.setSubtitleDelay(0)
        let source = try XCTUnwrap(m.externalSubtitles.first).track.all.compactMap { c in c.text.map { GeneratedCue(start: c.start, end: c.end, text: $0) } }
        let fixed = SubtitleSync.corrected(source, offset: m.subtitleShownDelay, rate: m.subtitleRate)
        let saved = Fixtures.dir.appendingPathComponent("bh33-save.synced.srt")
        try PlayerModel.write(fixed, language: nil, to: saved)
        m.loadSubtitleFile(saved)
        await waitFor { m.activeExternalSubtitleID?.contains("synced") == true || m.externalSubtitles.count == 2 }
        XCTAssertEqual(m.subtitleRate, 1, "the saved file has the correction in its times and gets none on top")
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertNil(m.subtitleSync.applied)
        await sync(m)
        XCTAssertEqual(m.subtitleSync.result?.verdict, .alreadyInSync, "\(String(describing: m.subtitleSync.result))")
        m.shutdown()
        // Saved over the original's own name, then relaunched: the old correction does not apply to the new lines.
        try PlayerModel.write(fixed, language: nil, to: sub)
        let again = try await open(url, sub, defaults: defaults)
        defer { again.shutdown() }
        XCTAssertEqual(again.subtitleRate, 1, "the fingerprint guard: these are not the lines the correction was found for")
        XCTAssertEqual(again.subtitleShift, 0)
        XCTAssertNil(again.subtitleSync.applied)
        await sync(again)
        XCTAssertEqual(again.subtitleSync.result?.verdict, .alreadyInSync, "\(String(describing: again.subtitleSync.result))")
    }

    /// A correction remembered by 0.1.35/0.1.36 has its offset inside the file's delay: it moves out of the delay into the correction, once.
    func testAnEntryFromTheOlderVersionIsSplitOnce() async throws {
        let defaults = MemoryDefaults()
        let (m0, url, sub) = try await window(file: "bh33-legacy.mkv", sub: "bh33-legacy.srt", offset: -2.4, defaults: defaults)
        await sync(m0)
        let fingerprint = try XCTUnwrap(m0.subtitleSync.applied?.fingerprint)
        m0.shutdown()
        // What the older version wrote: the offset in the delay AND in the entry, no split mark; plus a nudge of 0.3.
        let prefs = Preferences(defaults: defaults)
        prefs.updateRememberedTracks(for: url) { entry in
            entry.subtitleDelay = -2.4 + 0.3
            entry.subtitleSync = RememberedSync(subtitle: "file:" + sub.lastPathComponent, offset: -2.4, rate: 1, fingerprint: fingerprint)
        }
        let m = try await open(url, sub, defaults: defaults)
        XCTAssertEqual(m.subtitleDelay, 0.3, accuracy: 1e-9, "the nudge stays the viewer's")
        XCTAssertEqual(m.subtitleShift, -2.4, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleShownDelay, -2.1, accuracy: 1e-9, "what is on screen is what it was")
        XCTAssertEqual(m.preferences.rememberedTracks(for: url)?.subtitleSync?.split, true)
        XCTAssertEqual(m.preferences.rememberedTracks(for: url)?.subtitleDelay ?? 0, 0.3, accuracy: 1e-9)
        m.shutdown()
        let again = try await open(url, sub, defaults: defaults)
        defer { again.shutdown() }
        XCTAssertEqual(again.subtitleDelay, 0.3, accuracy: 1e-9, "not split a second time")
        XCTAssertEqual(again.subtitleShift, -2.4, accuracy: 1e-9)
    }

    /// The next episode gets the viewer's delay and none of the correction made for this episode's subtitles.
    func testTheNextEpisodeDoesNotCarryTheCorrection() async throws {
        let defaults = MemoryDefaults()
        let (m, url, _) = try await window(file: "Bh33 Show S01E01.mkv", sub: "Bh33 Show S01E01.srt", offset: -2.4, defaults: defaults)
        defer { m.shutdown() }
        await sync(m)
        m.nudgeSubtitleDelay(by: 3)
        let carried = m.preferences.seriesChoices(for: url)
        try reelSkipUnless(carried != nil, "this file name makes no series entry")
        XCTAssertEqual(carried?.subtitleDelay ?? 0, 0.3, accuracy: 1e-9, "only the viewer's delay is carried")
        let next = try Fixtures.make("Bh33 Show S01E02.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        m.open(next, autoplay: false)
        await waitFor { m.status == .ready }
        XCTAssertEqual(m.subtitleDelay, 0.3, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertNil(m.subtitleSync.applied)
    }
}
