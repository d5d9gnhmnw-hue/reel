import XCTest
@testable import Reel

// MARK: - Services that never answer

/// A translator that never answers a batch (the way the real framework did once). It honors cancellation, so a live-call counter can show that
/// nothing is left behind.
final class NeverTranslator: SubtitleTranslating, @unchecked Sendable {
    let runsOnDevice = true
    var neverLists = false
    private let lock = NSLock()
    private var live = 0
    private var resets = 0
    var liveCalls: Int { lock.withLock { live } }
    var resetCount: Int { lock.withLock { resets } }
    func supportedLanguages() async -> [String] {
        if neverLists { await forever() }
        return ["en", "de"]
    }
    func status(from source: String, to target: String) async -> TranslationPairStatus {
        if neverLists { await forever() }
        return .installed
    }
    func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String] {
        await forever()
        throw CancellationError()
    }
    func reset() { lock.withLock { resets += 1 } }
    private func forever() async {
        lock.withLock { live += 1 }
        defer { lock.withLock { live -= 1 } }
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
}

/// A speech engine that answers listings but never starts hearing anything (or never answers the format question).
final class NeverTranscriber: SpeechTranscribing, @unchecked Sendable {
    var neverLists = false
    var neverInstalls = false
    private let lock = NSLock()
    private var live = 0
    var liveCalls: Int { lock.withLock { live } }
    func supportedLocales() async -> [Locale] { if neverLists { await forever() }; return [Locale(identifier: "en_US")] }
    func installedLocales() async -> [Locale] { if neverLists { await forever() }; return [Locale(identifier: "en_US")] }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {
        progress(0.2)
        if neverInstalls { await forever() }
    }
    func preferredSampleRate(for locale: Locale) async -> Double { if neverLists { await forever() }; return 16_000 }
    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        await forever()
        throw CancellationError()
    }
    private func forever() async {
        lock.withLock { live += 1 }
        defer { lock.withLock { live -= 1 } }
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
}

private func gc(_ start: Double, _ end: Double, _ text: String) -> GeneratedCue { GeneratedCue(start: start, end: end, text: text) }

private func spin(_ seconds: Double = 5, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
}

// MARK: - The limit itself

final class TimeLimitTests: XCTestCase {
    func testAnswerBeforeTheLimitComesBack() async throws {
        let value = try await TimeLimit.run("quick", seconds: 2) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testAnErrorOfTheWorkIsPassedOnNotTurnedIntoATimeout() async {
        struct Boom: Error {}
        do { _ = try await TimeLimit.run("boom", seconds: 2) { () -> Int in throw Boom() }; XCTFail() } catch { XCTAssertTrue(error is Boom) }
    }

    func testAStalledCallFailsAtTheLimitAndItsTaskIsCancelled() async throws {
        let never = NeverTranscriber()
        let started = Date()
        do {
            _ = try await TimeLimit.run("never", seconds: 0.3) { await never.installedLocalesForever() }
            XCTFail("expected a timeout")
        } catch let expired as TimeLimitExpired {
            XCTAssertEqual(expired.what, "never")
        }
        let took = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(took, 0.25)
        XCTAssertLessThan(took, 1.5)
        await spin { never.liveCalls == 0 }
        XCTAssertEqual(never.liveCalls, 0, "the abandoned call was cancelled and ended")
    }

    func testAWorkThatIgnoresTheCancelDoesNotHoldTheCallerBack() async {
        let started = Date()
        do {
            _ = try await TimeLimit.run("deaf", seconds: 0.2) { () -> Int in
                // Does not look at cancellation at all.
                try await Task.sleep(nanoseconds: 3_000_000_000)
                return 1
            }
            XCTFail("expected a timeout")
        } catch { XCTAssertTrue(error is TimeLimitExpired || error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testCancellingTheCallerAnswersAtOnce() async {
        let task = Task { try await TimeLimit.run("long", seconds: 30) { () -> Int in try await Task.sleep(nanoseconds: 30_000_000_000); return 1 } }
        try? await Task.sleep(for: .milliseconds(100))
        let begun = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1)
    }

    func testAJobThatKeepsMovingMayRunLongerThanTheIdleLimit() async throws {
        let clock = ActivityClock()
        let value = try await TimeLimit.whileActive("moving", idle: 0.3, clock: clock) { () -> Int in
            for _ in 0..<12 { try await Task.sleep(nanoseconds: 80_000_000); clock.beat() }
            return 7
        }
        XCTAssertEqual(value, 7)
    }

    func testAJobThatStopsMovingEndsAtTheIdleLimit() async {
        let clock = ActivityClock()
        let started = Date()
        do {
            _ = try await TimeLimit.whileActive("silent", idle: 0.3, clock: clock) { () -> Int in
                clock.beat()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return 1
            }
            XCTFail()
        } catch { XCTAssertTrue(error is TimeLimitExpired, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}

private extension NeverTranscriber {
    func installedLocalesForever() async {
        neverLists = true
        _ = await installedLocales()
    }
}

// MARK: - The guarded translator and speech engine

final class GuardedServicesTests: XCTestCase {
    private let small = GuardedSubtitleTranslator.Limits(listing: 0.3, status: 0.3, batch: 0.4)

    func testARunOnATranslatorThatNeverAnswersFailsPlainlyInSecondsAndDropsTheSession() async throws {
        let never = NeverTranslator()
        let guarded = GuardedSubtitleTranslator(never, limits: small)
        let cues = (0..<20).map { gc(Double($0) * 3, Double($0) * 3 + 2, "Sentence number \($0).") }
        let started = Date()
        do {
            _ = try await SubtitleTranslationRunner(translator: guarded).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in }
            XCTFail("a translator that never answers cannot finish")
        } catch let error as SubtitleTranslationError {
            XCTAssertTrue(error.message.contains("did not answer"), error.message)
            XCTAssertFalse(error.message.contains("Time"), "plain words")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertGreaterThanOrEqual(never.resetCount, 1, "the session was dropped")
        await spin { never.liveCalls == 0 }
        XCTAssertEqual(never.liveCalls, 0, "no call is left running")
        XCTAssertEqual(guarded.stalls.all.count, 1)
    }

    func testListingAndStatusThatNeverAnswerGiveAnEmptyListAndNamedStalls() async {
        let never = NeverTranslator()
        never.neverLists = true
        let guarded = GuardedSubtitleTranslator(never, limits: small)
        let started = Date()
        let languages = await guarded.supportedLanguages()
        let status = await guarded.status(from: "en", to: "de")
        XCTAssertTrue(languages.isEmpty)
        XCTAssertEqual(status, .unsupported)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(guarded.stalls.all.count, 2)
        XCTAssertTrue(guarded.stalls.all[0].contains("listing"))
        await spin { never.liveCalls == 0 }
        XCTAssertEqual(never.liveCalls, 0)
    }

    func testAnAnsweringTranslatorIsLeftAlone() async throws {
        let stub = StubTranslator()
        let guarded = GuardedSubtitleTranslator(stub, limits: small)
        let out = try await guarded.translate([(id: "1", text: "Hello")], from: "en", to: "de")
        XCTAssertEqual(out["1"], "[de] Hello")
        XCTAssertTrue(guarded.stalls.all.isEmpty)
    }

    /// The real-service tests share the Mac's system service with other work, so a stall there skips them (with the reason) instead of failing:
    /// a stalled batch becomes a skip, an answering translator does not, and the wait never runs past its limit.
    func testAStalledSharedServiceSkipsARealServiceTestAndAnAnsweringOneDoesNot() async throws {
        SkipLogQuiet.on = true
        defer { SkipLogQuiet.on = false }
        let guarded = GuardedSubtitleTranslator(NeverTranslator(), limits: small)
        let cues = [gc(0, 1, "Hello there.")]
        let started = Date()
        do {
            _ = try await RealServices.skippingOnStall(guarded) {
                try await SubtitleTranslationRunner(translator: guarded).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in }
            }
            XCTFail("a translator that never answers cannot finish")
        } catch {
            let reason = try XCTUnwrap(reelSkipReason(error), "a skip, not \(error)")
            XCTAssertTrue(reason.contains("did not answer in time"), reason)
        }
        let slow = Task { try await SubtitleTranslationRunner(translator: GuardedSubtitleTranslator(NeverTranslator(), limits: .init(listing: 20, status: 20, batch: 60))).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in } }
        let other = GuardedSubtitleTranslator(NeverTranslator(), limits: small)
        do {
            _ = try await RealServices.valueOrSkip(of: slow, within: 0.5, "a batch that never answers", translator: other)
            XCTFail("the wait must run out")
        } catch {
            let reason = try XCTUnwrap(reelSkipReason(error), "a skip, not \(error)")
            XCTAssertTrue(reason.contains("did not answer in time"), reason)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "never a hang")
        let fine = GuardedSubtitleTranslator(StubTranslator(), limits: small)
        let outcome = try await RealServices.skippingOnStall(fine) {
            try await SubtitleTranslationRunner(translator: fine).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in }
        }
        XCTAssertEqual(outcome.cues.count, 1)
        try RealServices.skipIfStalled(fine)
    }

    func testCancellingARunOnAGuardedTranslatorStillAnswersAtOnce() async {
        let guarded = GuardedSubtitleTranslator(NeverTranslator(), limits: .init(listing: 20, status: 20, batch: 60))
        let cues = [gc(0, 1, "Hello there.")]
        let task = Task { try await SubtitleTranslationRunner(translator: guarded).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in } }
        try? await Task.sleep(for: .milliseconds(150))
        let begun = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1)
        XCTAssertTrue(guarded.stalls.all.isEmpty, "a cancel is not a stall")
    }

    func testSpeechThatNeverStartsHearingStopsWithAPlainMessage() async throws {
        let never = NeverTranscriber()
        let guarded = GuardedSpeechTranscriber(never, limits: .init(listing: 0.3, format: 0.3, downloadIdle: 0.3, transcribeIdle: 0.4))
        struct Silent: SpeechChunkSource { func nextChunk() async -> SpeechAudioChunk? { nil } }
        let started = Date()
        do {
            try await guarded.transcribe(locale: Locale(identifier: "en_US"), source: Silent()) { _ in }
            XCTFail()
        } catch let error as SpeechGenerationError {
            XCTAssertTrue(error.message.contains("did not answer"), error.message)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        await spin { never.liveCalls == 0 }
        XCTAssertEqual(never.liveCalls, 0)
        XCTAssertEqual(guarded.stalls.all.count, 1)
    }

    func testSpeechListingFormatAndDownloadStallsAreEachNamed() async {
        let never = NeverTranscriber()
        never.neverLists = true
        never.neverInstalls = true
        let guarded = GuardedSpeechTranscriber(never, limits: .init(listing: 0.3, format: 0.3, downloadIdle: 0.4, transcribeIdle: 0.4))
        let a = await guarded.supportedLocales(), b = await guarded.installedLocales(), rate = await guarded.preferredSampleRate(for: Locale(identifier: "en_US"))
        XCTAssertTrue(a.isEmpty && b.isEmpty)
        XCTAssertEqual(rate, 16_000)
        do { try await guarded.installModel(for: Locale(identifier: "en_US")) { _ in }; XCTFail() } catch let error as SpeechGenerationError { XCTAssertTrue(error.message.contains("download"), error.message) } catch { XCTFail("\(error)") }
        XCTAssertEqual(guarded.stalls.all.count, 4, "\(guarded.stalls.all)")
        await spin { never.liveCalls == 0 }
        XCTAssertEqual(never.liveCalls, 0)
    }

    func testASlowButMovingTranscriptionIsNotStopped() async throws {
        let stub = StubTranscriber()
        stub.perChunkDelay = 60_000_000
        let guarded = GuardedSpeechTranscriber(stub, limits: .init(listing: 1, format: 1, downloadIdle: 1, transcribeIdle: 0.3))
        final class Pump: SpeechChunkSource, @unchecked Sendable {
            private let lock = NSLock(); private var n = 0
            func nextChunk() async -> SpeechAudioChunk? {
                let i = lock.withLock { n += 1; return n }
                guard i <= 12 else { return nil }
                return SpeechAudioChunk(samples: [Float](repeating: 0, count: 16_000), start: Double(i - 1), sampleRate: 16_000)
            }
        }
        try await guarded.transcribe(locale: Locale(identifier: "en_US"), source: Pump()) { _ in }
        XCTAssertTrue(guarded.stalls.all.isEmpty)
    }
}

// MARK: - The window: a stalled service releases the turn

@MainActor
final class StallTurnTests: XCTestCase {
    private func model(transcriber: SpeechTranscribing, translator: SubtitleTranslating) async throws -> PlayerModel {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("stall-turn.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 12)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = GeneratedSubtitleStore()
        m.speechTranscriber = transcriber
        m.subtitleTranslator = translator
        m.open(url, autoplay: false)
        await spin(30) { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        return m
    }

    func testGenerateOnASpeechEngineThatNeverAnswersFailsPlainlyAndFreesTheTurn() async throws {
        let never = NeverTranscriber()
        let guarded = GuardedSpeechTranscriber(never, limits: .init(listing: 0.3, format: 0.3, downloadIdle: 0.3, transcribeIdle: 0.5))
        let m = try await model(transcriber: guarded, translator: StubTranslator())
        defer { m.shutdown() }
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(m.generated.isRunning)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        await spin(15) { !m.generated.isRunning }
        XCTAssertFalse(m.generated.isRunning, "the turn is released")
        XCTAssertTrue(m.generated.lastError?.contains("did not answer") == true, "\(m.generated.lastError ?? "nil")")
        XCTAssertNil(m.generateSubtitlesUnavailableReason, "Generate is offered again")
        XCTAssertNil(m.syncSubtitlesUnavailableReason == SubtitleMenuReason.waitForSubtitles ? "still waiting" : nil)
        await spin { m.generationTask == nil && never.liveCalls == 0 }
        XCTAssertNil(m.generationTask, "no task is left behind")
        XCTAssertEqual(never.liveCalls, 0)
    }

    func testSyncOnASpeechEngineThatNeverAnswersFailsPlainlyAndFreesTheTurn() async throws {
        let never = NeverTranscriber()
        let guarded = GuardedSpeechTranscriber(never, limits: .init(listing: 0.3, format: 0.3, downloadIdle: 0.3, transcribeIdle: 0.5))
        let m = try await model(transcriber: guarded, translator: StubTranslator())
        defer { m.shutdown() }
        let cues = MadeUpFilm(seconds: 12, seed: 5).cues.map { SyncCue(start: $0.start, end: $0.end, text: $0.text) }
        let srt = FileManager.default.temporaryDirectory.appendingPathComponent("stall-sync-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: srt) }
        try SubtitleExport.srt(cues.map { GeneratedCue(start: $0.start, end: $0.end, text: $0.text) }).write(to: srt, atomically: true, encoding: .utf8)
        m.loadSubtitleFile(srt)
        await spin(10) { m.activeExternalSubtitleID != nil }
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(m.subtitleSync.isRunning)
        await spin(15) { !m.subtitleSync.isRunning }
        XCTAssertFalse(m.subtitleSync.isRunning, "the turn is released")
        XCTAssertTrue(m.subtitleSync.message?.contains("did not answer") == true, "\(m.subtitleSync.message ?? "nil")")
        await spin { m.syncTask == nil && never.liveCalls == 0 }
        XCTAssertNil(m.syncTask)
        XCTAssertEqual(never.liveCalls, 0)
    }

    func testTranslateOnATranslatorThatNeverAnswersFailsPlainlyAndFreesTheTurn() async throws {
        let never = NeverTranslator()
        let guarded = GuardedSubtitleTranslator(never, limits: .init(listing: 0.3, status: 0.3, batch: 0.5))
        let m = try await model(transcriber: StubTranscriber(), translator: guarded)
        defer { m.shutdown() }
        let srt = FileManager.default.temporaryDirectory.appendingPathComponent("stall-translate-\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: srt) }
        try SubtitleExport.srt((0..<6).map { gc(Double($0) * 2, Double($0) * 2 + 1.5, "Line number \($0).") }).write(to: srt, atomically: true, encoding: .utf8)
        m.loadSubtitleFile(srt)
        await spin(10) { m.activeExternalSubtitleID != nil }
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "de")
        XCTAssertTrue(m.translated.isRunning)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.waitForSubtitles)
        await spin(15) { !m.translated.isRunning }
        XCTAssertFalse(m.translated.isRunning, "the turn is released")
        XCTAssertTrue(m.translated.lastError?.contains("did not answer") == true, "\(m.translated.lastError ?? "nil")")
        XCTAssertNil(m.translateSubtitlesUnavailableReason == SubtitleMenuReason.waitForSubtitles ? "still waiting" : nil)
        await spin { m.translationTask == nil && never.liveCalls == 0 }
        XCTAssertNil(m.translationTask)
        XCTAssertEqual(never.liveCalls, 0)
        XCTAssertGreaterThanOrEqual(never.resetCount, 1)
    }
}

// MARK: - The watchdog's trail

final class WatchdogTrailTests: XCTestCase {
    /// The app pays nothing for the breadcrumbs of the panel setters unless a watchdog is armed (only the debug commands arm one).
    func testBreadcrumbsAreKeptOnlyWhileAWatchdogIsArmed() {
        let before = DebugWatchdog.recentBreadcrumbs.count
        DebugWatchdog.breadcrumb("unarmed note")
        XCTAssertEqual(DebugWatchdog.recentBreadcrumbs.count, before)
    }
}
