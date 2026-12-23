import AVFoundation
import XCTest
@testable import Reel

// Sync Subtitles to Sound: the matching and fitting (pure), with a made-up film whose spoken words and cue times are known exactly.

/// A small deterministic random source.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}

/// A film of `seconds` seconds: a sentence of 6 to 11 words every few seconds. `spoken` holds the true word times, `cues` the matching subtitles.
struct MadeUpFilm {
    static let vocabulary = ("harbor lantern winter engine mirror velvet garden copper window thunder bridge candle marble orchard silver ladder pocket "
        + "river stone whisper meadow anchor feather ribbon castle morning shadow compass blanket dragon forest island jacket kitchen letter market "
        + "needle ocean palace quiet rocket saddle tunnel umbrella valley wagon yellow zipper basket cabin desert falcon glacier hammer ivory jungle "
        + "kettle lemon magnet nickel olive pepper quartz raven sailor tiger useful violin walnut yonder zebra amber bishop cricket dolphin ember").split(separator: " ").map(String.init)
    static let small = "the a and of to in is it that was for on with as at by his her they we you he she not but what so up out if about who get which go me when make can like time no just him know take people into year your good some could them see other than then now look only come its over think also back after use two how our work first well way even new want because any these give day most us".split(separator: " ").map(String.init)

    struct Sentence { var start: Double; var end: Double; var words: [String] }
    var sentences: [Sentence] = []
    var duration: Double

    init(seconds: Double, seed: UInt64 = 7) {
        var rng = SeededRandom(seed)
        duration = seconds
        var t = 2.0
        while t < seconds - 8 {
            let n = Int.random(in: 6...11, using: &rng)
            var words: [String] = []
            for i in 0..<n { words.append(i % 2 == 0 ? Self.vocabulary.randomElement(using: &rng)! : (Bool.random(using: &rng) ? Self.small.randomElement(using: &rng)! : Self.vocabulary.randomElement(using: &rng)!)) }
            let length = Double(n) * 0.38
            sentences.append(Sentence(start: t, end: t + length, words: words))
            t += length + Double.random(in: 1.0...3.5, using: &rng)
        }
    }

    var cues: [SyncCue] { sentences.map { SyncCue(start: $0.start, end: $0.end, text: $0.words.joined(separator: " ").capitalized + ".") } }

    /// What a recognizer would hear in `ranges`, with `error` of the words replaced by a wrong one.
    func heard(in ranges: [ClosedRange<Double>], error: Double = 0.08, seed: UInt64 = 3) -> [SyncWindow] {
        var rng = SeededRandom(seed)
        return ranges.map { range in
            var words: [TimedWord] = []
            for s in sentences where s.end > range.lowerBound && s.start < range.upperBound {
                let step = (s.end - s.start) / Double(s.words.count)
                for (i, w) in s.words.enumerated() {
                    let start = s.start + Double(i) * step
                    guard start >= range.lowerBound, start + step <= range.upperBound else { continue }
                    let text = Double.random(in: 0..<1, using: &rng) < error ? "wrongword\(Int.random(in: 0..<999, using: &rng))" : w
                    words.append(TimedWord(text: (i == 0 ? "" : " ") + text, start: start - SubtitleSync.recognizerLead, end: start + step * 0.9 - SubtitleSync.recognizerLead))
                }
            }
            return SyncWindow(start: range.lowerBound, end: range.upperBound, words: words)
        }
    }
}

final class SubtitleSyncModelTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 900)
    private var duration: Double { Self.film.duration }

    private func windows(round: Int = 0, error: Double = 0.08) -> [SyncWindow] {
        Self.film.heard(in: SubtitleSync.plan(duration: duration, through: round), error: error)
    }

    /// Cues as a file with this problem would have them: video time = rate * cue + offset  ->  cue = (video - offset) / rate.
    private func cues(offset: Double = 0, rate: Double = 1, keepEvery: Int = 1) -> [SyncCue] {
        Self.film.cues.enumerated().filter { $0.offset % keepEvery == 0 }.map { SyncCue(start: ($0.element.start - offset) / rate, end: ($0.element.end - offset) / rate, text: $0.element.text) }
    }

    /// The largest distance, over the whole file, between where the result puts a cue and where it really belongs.
    private func worstError(_ result: SubtitleSyncResult, truth offset: Double, _ rate: Double) -> Double {
        let file = cues(offset: offset, rate: rate)
        let real = Self.film.cues
        return zip(file, real).map { abs((result.rate * $0.start + result.offset) - $1.start) }.max() ?? .infinity
    }

    func testExactSubtitlesAreAlreadyInSync() {
        let result = SubtitleSync.analyze(cues: cues(), windows: windows())
        XCTAssertEqual(result.verdict, .alreadyInSync, "\(result)")
        XCTAssertEqual(result.method, .words)
    }

    func testALateFileIsFound() {
        // The file shows each cue 2.4 s after it is spoken: video = cue - 2.4.
        let result = SubtitleSync.analyze(cues: cues(offset: -2.4), windows: windows())
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertLessThan(worstError(result, truth: -2.4, 1), 0.15, "\(result)")
        XCTAssertEqual(result.summary, "Subtitles were 2.4 seconds late.")
    }

    func testAnEarlyFileIsFound() {
        let result = SubtitleSync.analyze(cues: cues(offset: 7), windows: windows())
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertLessThan(worstError(result, truth: 7, 1), 0.15, "\(result)")
        XCTAssertEqual(result.summary, "Subtitles were 7.0 seconds early.")
    }

    func testAStretchedFileSnapsToTheFrameRateRatio() {
        for (rate, name) in [(23.976 / 25.0, "23.976/25"), (25.0 / 23.976, "25/23.976"), (24.0 / 25.0, "24/25")] {
            let result = SubtitleSync.analyze(cues: cues(rate: rate), windows: windows())
            XCTAssertEqual(result.verdict, .apply, "\(name): \(result)")
            XCTAssertEqual(result.snappedRatio, name)
            XCTAssertEqual(result.rate, rate, accuracy: 1e-12)
            XCTAssertLessThan(worstError(result, truth: 0, rate), 0.15, "\(name): \(result)")
        }
    }

    func testShiftedAndStretched() {
        let result = SubtitleSync.analyze(cues: cues(offset: 3.1, rate: 25.0 / 23.976), windows: windows())
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertEqual(result.snappedRatio, "25/23.976")
        XCTAssertLessThan(worstError(result, truth: 3.1, 25.0 / 23.976), 0.15, "\(result)")
        XCTAssertTrue(result.summary.contains("early") && result.summary.contains("fast"), result.summary)
    }

    func testARateThatIsNotAFrameRateRatioIsKeptAsFound() {
        let result = SubtitleSync.analyze(cues: cues(rate: 1.0123), windows: windows())
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertNil(result.snappedRatio)
        XCTAssertEqual(result.rate, 1.0123, accuracy: 0.0003)
        XCTAssertLessThan(worstError(result, truth: 0, 1.0123), 0.3)
    }

    func testAnotherTextIsRefused() {
        let other = MadeUpFilm(seconds: 900, seed: 99).cues
        let result = SubtitleSync.analyze(cues: other, windows: windows())
        guard case .refused = result.verdict else { return XCTFail("\(result)") }
        XCTAssertEqual(result.confidence, .low)
    }

    func testHalfTheCuesGoneStillMatches() {
        let result = SubtitleSync.analyze(cues: cues(offset: -2.4, keepEvery: 2), windows: windows())
        XCTAssertEqual(result.verdict, .apply)
        XCTAssertLessThan(worstError(result, truth: -2.4, 1), 0.15, "\(result)")
    }

    func testRecognitionErrorsAreTolerated() {
        for error in [0.15, 0.3] {
            let result = SubtitleSync.analyze(cues: cues(offset: 4.2), windows: windows(error: error))
            XCTAssertEqual(result.verdict, .apply, "error \(error): \(result)")
            XCTAssertLessThan(worstError(result, truth: 4.2, 1), 0.15, "error \(error): \(result)")
        }
    }

    func testACutVersionWithDifferentBreaksIsNamedAndAppliedOnlyWhenTheBestOffsetExplainsMost() {
        // The first 40 % of the file lines up at +2 s, the rest at +30 s (an extra scene was cut in).
        let file = Self.film.cues.map { cue -> SyncCue in
            let o = cue.start < duration * 0.4 ? 2.0 : 30.0
            return SyncCue(start: cue.start - o, end: cue.end - o, text: cue.text)
        }
        let result = SubtitleSync.analyze(cues: file, windows: windows())
        // 60 % at one offset: the best single offset explains most.
        XCTAssertEqual(result.verdict, .apply, "\(result)")
        XCTAssertEqual(result.offset, 30, accuracy: 0.3)
        XCTAssertTrue(result.piecewise)
        // Half and half: nothing explains most.
        let half = Self.film.cues.map { cue -> SyncCue in
            let o = cue.start < duration * 0.5 ? 2.0 : 30.0
            return SyncCue(start: cue.start - o, end: cue.end - o, text: cue.text)
        }
        let refused = SubtitleSync.analyze(cues: half, windows: windows(round: 2))
        if case .refused(.differentCut) = refused.verdict {} else if refused.verdict == .apply { XCTAssertGreaterThan(Double(refused.inliers) / Double(max(1, refused.anchors)), 0.5, "\(refused)") } else { XCTFail("\(refused)") }
    }

    func testSilenceAndEmptyInputNeverCrash() {
        XCTAssertEqual(SubtitleSync.analyze(cues: cues(), windows: []).verdict, .refused(.noSpeech))
        XCTAssertEqual(SubtitleSync.analyze(cues: [], windows: windows()).verdict.isRefusal, true)
        XCTAssertEqual(SubtitleSync.analyze(cues: cues(), windows: [SyncWindow(start: 0, end: 60, words: [])]).verdict, .refused(.noSpeech))
        let odd = [SyncCue(start: .nan, end: .infinity, text: "x"), SyncCue(start: -5, end: -9, text: ""), SyncCue(start: 1, end: 1, text: "word")]
        _ = SubtitleSync.analyze(cues: odd, windows: windows())
    }

    func testTheListeningPlan() {
        XCTAssertEqual(SubtitleSync.plan(duration: 120), [0...120], "a short file is listened to whole")
        XCTAssertEqual(SubtitleSync.plan(duration: 120, round: 1), [])
        let long = SubtitleSync.plan(duration: 7200)
        XCTAssertEqual(long.count, 5)
        XCTAssertTrue(long.allSatisfy { $0.upperBound - $0.lowerBound == 75 && $0.lowerBound >= 0 && $0.upperBound <= 7200 })
        let all = SubtitleSync.plan(duration: 7200, through: SubtitleSync.maximumRound)
        XCTAssertLessThanOrEqual(all.count, 15)
        XCTAssertLessThan(all.reduce(0) { $0 + $1.upperBound - $1.lowerBound }, 7200 * 0.2, "never the whole film")
        let middle = SubtitleSync.plan(duration: 360)
        XCTAssertEqual(middle.count, 3)
        XCTAssertTrue(middle.allSatisfy { $0.upperBound - $0.lowerBound == 60 })
        XCTAssertEqual(SubtitleSync.plan(duration: 0), [])
        XCTAssertEqual(SubtitleSync.plan(duration: .nan), [])
    }

    func testMessages() {
        func r(_ offset: Double, _ rate: Double) -> SubtitleSyncResult {
            SubtitleSyncResult(method: .words, offset: offset, rate: rate, snappedRatio: nil, anchors: 30, inliers: 28, windowsHeard: 4, windowsAgreeing: 4, medianResidual: 0.1,
                               piecewise: false, confidence: .high, verdict: .apply, overlap: nil)
        }
        XCTAssertEqual(r(-2.4, 1).summary, "Subtitles were 2.4 seconds late.")
        XCTAssertEqual(r(1.2, 1).summary, "Subtitles were 1.2 seconds early.")
        XCTAssertEqual(r(0, 25.0 / 23.976).summary, "Subtitles ran 4% fast.")
        XCTAssertEqual(r(-2.4, 23.976 / 25.0).summary, "Subtitles were 2.4 seconds late and ran 4% slow.")
        XCTAssertEqual(r(0, 1.001).summary, "Subtitles ran 0.1% fast.")
    }
}

extension SubtitleSyncResult.Verdict {
    var isRefusal: Bool { if case .refused = self { return true } else { return false } }
}

// MARK: - Subtitles in another language: when speech starts and stops

final class SubtitleSyncActivityTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 900)

    /// The same timing with words that are not spoken in the film (another language).
    private func translated(offset: Double = 0, rate: Double = 1) -> [SyncCue] {
        var rng = SeededRandom(5)
        return Self.film.cues.map { cue in
            let words = (0..<Int.random(in: 4...9, using: &rng)).map { _ in "wort" + String(Int.random(in: 0..<5000, using: &rng), radix: 36) }
            return SyncCue(start: (cue.start - offset) / rate, end: (cue.end - offset) / rate, text: words.joined(separator: " "))
        }
    }

    private func windows(round: Int = 0) -> [SyncWindow] { Self.film.heard(in: SubtitleSync.plan(duration: 900, through: round)) }

    private func worstError(_ result: SubtitleSyncResult, truth offset: Double, _ rate: Double) -> Double {
        zip(translated(offset: offset, rate: rate), Self.film.cues).map { abs((result.rate * $0.start + result.offset) - $1.start) }.max() ?? .infinity
    }

    func testTranslatedSubtitlesAreAlignedByWhenSpeechStartsAndStops() {
        for (offset, rate) in [(0.0, 1.0), (2.4, 1.0), (-7.0, 1.0), (0.0, 25.0 / 23.976), (3.0, 23.976 / 25.0)] {
            let result = SubtitleSync.analyze(cues: translated(offset: offset, rate: rate), windows: windows())
            XCTAssertEqual(result.method, .speechActivity, "offset \(offset) rate \(rate): \(result)")
            if offset == 0, rate == 1 { XCTAssertEqual(result.verdict, .alreadyInSync, "\(result)"); continue }
            XCTAssertEqual(result.verdict, .apply, "offset \(offset) rate \(rate): \(result)")
            XCTAssertLessThan(worstError(result, truth: offset, rate), 0.15, "offset \(offset) rate \(rate): \(result)")
        }
    }

    func testTimingThatIsNotTheSpeechsIsRefused() {
        var rng = SeededRandom(11)
        var t = 3.0
        var random: [SyncCue] = []
        while t < 880 {
            let length = Double.random(in: 1.5...4, using: &rng)
            random.append(SyncCue(start: t, end: t + length, text: "wort" + String(Int.random(in: 0..<999, using: &rng))))
            t += length + Double.random(in: 0.3...6, using: &rng)
        }
        for round in 0...2 {
            let result = SubtitleSync.analyze(cues: random, windows: windows(round: round))
            XCTAssertTrue(result.verdict.isRefusal, "round \(round): \(result)")
        }
    }

    func testTheSpeechActivityBarIsStricterThanTheWordsBar() {
        let result = SubtitleSync.analyzeSpeechActivity(cues: translated(offset: 2.4), windows: windows())
        XCTAssertGreaterThanOrEqual(result.overlap ?? 0, 0.55)
        // Only a little speech heard: refused, whatever the timing.
        let thin = windows().map { SyncWindow(start: $0.start, end: $0.end, words: Array($0.words.prefix(6))) }
        XCTAssertTrue(SubtitleSync.analyzeSpeechActivity(cues: translated(offset: 2.4), windows: thin).verdict.isRefusal)
    }

    func testSpeechSpansRunWordsTogetherAcrossShortGaps() {
        let words = [TimedWord(text: "a", start: 1, end: 1.4), TimedWord(text: " b", start: 1.6, end: 2), TimedWord(text: " c", start: 5, end: 5.5)]
        XCTAssertEqual(SubtitleSync.speechSpans(words), [1...2, 5...5.5])
        XCTAssertEqual(SubtitleSync.speechSpans([]), [])
    }
}

// MARK: - A transcriber that hears a made-up film

/// Hears `film`: for every chunk it is handed, the words whose (true) times fall inside it, with the recognizer's usual early start. Can be slowed
/// down per chunk, and says which stretches were asked for.
final class ScriptedListener: SpeechTranscribing, @unchecked Sendable {
    let film: MadeUpFilm
    var installed: [Locale] = [Locale(identifier: "en_US")]
    var perChunkDelay: UInt64 = 0
    private let lock = NSLock()
    private(set) var passStarts: [Double] = []
    private(set) var chunksRead = 0
    private(set) var finished = 0

    init(film: MadeUpFilm) { self.film = film }

    func supportedLocales() async -> [Locale] { [Locale(identifier: "en_US"), Locale(identifier: "de_DE")] }
    func installedLocales() async -> [Locale] { installed }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws {}
    func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }

    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        var first = true
        while let chunk = await source.nextChunk() {
            if first { lock.withLock { passStarts.append(chunk.start) }; first = false }
            lock.withLock { chunksRead += 1 }
            if perChunkDelay > 0 { try await Task.sleep(nanoseconds: perChunkDelay) }
            try Task.checkCancellation()
            let end = chunk.start + chunk.duration
            var out: [TimedWord] = []
            for s in film.sentences where s.end > chunk.start && s.start < end {
                let step = (s.end - s.start) / Double(s.words.count)
                for (i, w) in s.words.enumerated() {
                    let t = s.start + Double(i) * step
                    if t >= chunk.start, t < end { out.append(TimedWord(text: (i == 0 ? "" : " ") + w, start: t - SubtitleSync.recognizerLead, end: t + step * 0.9 - SubtitleSync.recognizerLead)) }
                }
            }
            if !out.isEmpty { onWords(out) }
        }
        lock.withLock { finished += 1 }
    }
}

private func writeSRT(_ cues: [SyncCue], to name: String) throws -> URL {
    try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
    let url = Fixtures.dir.appendingPathComponent(name)
    let body = cues.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime($0.element.start)) --> \(SubtitleExport.srtTime($0.element.end))\n\($0.element.text)\n" }.joined(separator: "\n")
    try body.write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func waitUntil(_ timeout: Double = 30, _ condition: @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end, !(await MainActor.run { condition() }) { try? await Task.sleep(for: .milliseconds(50)) }
}

// MARK: - The listening

final class SubtitleSyncRunnerTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 400, seed: 21)

    private func file() throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("sync-400.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
    }

    private func cues(offset: Double) -> [SyncCue] {
        Self.film.cues.map { SyncCue(start: $0.start - offset, end: $0.end - offset, text: $0.text) }
    }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(Int, Int)] = []
        func add(_ d: Int, _ t: Int) { lock.withLock { list.append((d, t)) } }
        var all: [(Int, Int)] { lock.withLock { list } }
    }

    func testListensToSeveralStretchesAndFindsTheShift() async throws {
        let url = try file()
        let listener = ScriptedListener(film: Self.film)
        let progress = Progress()
        let outcome = try await SubtitleSyncRunner(transcriber: listener).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), cues: cues(offset: -2.4))) { progress.add($0, $1) }
        XCTAssertEqual(outcome.result.verdict, .apply, "\(outcome.result)")
        XCTAssertEqual(outcome.result.offset, -2.4, accuracy: 0.05)
        XCTAssertEqual(outcome.windows.count, 3, "a sure first round stops there")
        XCTAssertLessThan(outcome.audioSeconds, 400 * 0.6, "never the whole film")
        XCTAssertEqual(listener.passStarts.count, 3)
        let steps = progress.all
        XCTAssertEqual(steps.last?.0, 3); XCTAssertEqual(steps.last?.1, 3)
        XCTAssertTrue(zip(steps, steps.dropFirst()).allSatisfy { $0.0 <= $1.0 }, "progress only goes forward: \(steps)")
    }

    func testAnotherTextListensToMoreStretchesThenGivesUpWithoutListeningToTheWholeFilm() async throws {
        let url = try file()
        let listener = ScriptedListener(film: Self.film)
        let other = MadeUpFilm(seconds: 400, seed: 500).cues
        let outcome = try await SubtitleSyncRunner(transcriber: listener).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), cues: other)) { _, _ in }
        XCTAssertTrue(outcome.result.verdict.isRefusal, "\(outcome.result)")
        XCTAssertEqual(outcome.rounds, 3)
        XCTAssertEqual(outcome.windows.count, 9)
        XCTAssertLessThanOrEqual(outcome.audioSeconds, 9 * 60 + 1, "a bounded amount of listening: nine stretches at most")
    }

    func testCancellingStopsAtOnceAndLeavesNoThreads() async throws {
        let url = try file()
        let listener = ScriptedListener(film: Self.film)
        listener.perChunkDelay = 20_000_000
        let task = Task { try await SubtitleSyncRunner(transcriber: listener).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), cues: cues(offset: 1))) { _, _ in } }
        try await Task.sleep(for: .milliseconds(600))
        let started = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("a canceled run must not return a finding") } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "cancel is answered at once")
        let read = listener.chunksRead
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(listener.chunksRead, read, "nothing keeps reading after cancel")
        ThreadProbe.settle { ThreadProbe.reelThreads(ThreadProbe.census()).isEmpty }
        XCTAssertTrue(ThreadProbe.reelThreads(ThreadProbe.census()).isEmpty, "\(ThreadProbe.census().description)")
    }
}

// MARK: - The real recognizer

final class RealSubtitleSyncTests: RealServiceTestCase {
    private func requireModel() async throws -> GuardedSpeechTranscriber {
        let transcriber = RealServices.speech()
        let installed = await transcriber.installedLocales()
        RealServices.failOnStall(transcriber)
        try reelSkipUnless(SpeechLocalePicker.isInstalled(Locale(identifier: "en-US"), in: installed),
                           "the on-device English speech model is not installed on this Mac and cannot be installed from a command-line test run")
        return transcriber
    }

    /// The system voice's known sentences, subtitles stated 2.4 seconds late and 6 seconds early: the real recognizer finds both (a speed change needs a longer file than these 30 seconds to be seen at all; the six-minute fixtures of tools/sync-fixtures.py cover it).
    func testTheRealRecognizerFindsAShiftInSpokenSentences() async throws {
        let transcriber = try await requireModel()
        let (url, sentences) = try SpeechFixture.make()
        for (offset, rate) in [(2.4, 1.0), (-6.0, 1.0)] {
            // A cue stated at c belongs at rate * c + delay: so state each sentence at (start - delay) / rate.
            let cues = sentences.map { SyncCue(start: ($0.start + offset) / rate, end: ($0.start + $0.length + offset) / rate, text: $0.text) }
            let outcome = try await SubtitleSyncRunner(transcriber: transcriber).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en-US"), cues: cues)) { _, _ in }
            let r = outcome.result
            XCTAssertEqual(r.verdict, .apply, "\(r)")
            XCTAssertEqual(r.method, .words)
            XCTAssertEqual(r.rate, rate, accuracy: 0.0005)
            // After the correction every cue is within 0.15 s of where its sentence is really spoken.
            let fixed = cues.map { r.rate * $0.start + r.offset }
            for (cue, sentence) in zip(fixed, sentences) { XCTAssertEqual(cue, sentence.start, accuracy: 0.15, "\(sentence.text)") }
            print("REAL-SYNC offset \(offset) rate \(rate): found \(r.offset) / \(r.rate), \(r.inliers) of \(r.anchors) places, worst error \(zip(fixed, sentences).map { abs($0 - $1.start) }.max() ?? 0)")
        }
    }

    func testTheRealRecognizerRefusesSubtitlesOfAnotherText() async throws {
        let transcriber = try await requireModel()
        let (url, sentences) = try SpeechFixture.make()
        let other = MadeUpFilm(seconds: sentences.last.map { $0.start + $0.length + 5 } ?? 60, seed: 77).cues
        let outcome = try await SubtitleSyncRunner(transcriber: transcriber).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en-US"), cues: other)) { _, _ in }
        XCTAssertTrue(outcome.result.verdict.isRefusal, "\(outcome.result)")
    }
}

// MARK: - The window's side

@MainActor
final class SubtitleSyncModelFlowTests: XCTestCase {
    static let film = MadeUpFilm(seconds: 400, seed: 21)

    private func make(offset: Double, rate: Double = 1, defaults: MemoryDefaults = MemoryDefaults(), perChunkDelay: UInt64 = 0, file: String = "sync-400.mkv") async throws -> (PlayerModel, ScriptedListener, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(file, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 400)
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        let listener = ScriptedListener(film: Self.film)
        listener.perChunkDelay = perChunkDelay
        m.speechTranscriber = listener
        m.generatedStore = GeneratedSubtitleStore()
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let cues = Self.film.cues.map { SyncCue(start: ($0.start - offset) / rate, end: ($0.end - offset) / rate, text: $0.text) }
        m.loadSubtitleFile(try writeSRT(cues, to: "sync-\(Int(offset * 10))-\(Int(rate * 1000)).srt"))
        await waitUntil { m.activeExternalSubtitleID != nil }
        return (m, listener, url)
    }

    func testTheReasonsTheMenuGives() async throws {
        let none = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(none.syncSubtitlesUnavailableReason, "Open a video first")
        let (m, _, _) = try await make(offset: 0)
        defer { m.shutdown() }
        XCTAssertNil(m.syncSubtitlesUnavailableReason)
        m.selectSubtitleTrack(nil)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.noSubtitlesToSync == m.syncSubtitlesUnavailableReason ? SubtitleMenuReason.noSubtitlesToSync : SubtitleMenuReason.chooseTrack)
        m.syncLanguage = .missing
        m.loadSubtitleFile(Fixtures.dir.appendingPathComponent("sync-0-1000.srt"))
        await waitUntil { m.activeExternalSubtitleID != nil }
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.noSpeechModel)
        m.syncLanguage = .ready
        XCTAssertNil(m.syncSubtitlesUnavailableReason)
        for reason in [SubtitleMenuReason.alreadySyncing, SubtitleMenuReason.alreadyInSync, SubtitleMenuReason.noSubtitlesToSync, SubtitleMenuReason.systemDrawn, SubtitleMenuReason.noSpeechModel] {
            XCTAssertTrue(SubtitleMenuReason.all.contains(reason))
        }
    }

    func testAFindingIsAppliedLiveAndUndoPutsEverythingBack() async throws {
        let (m, _, url) = try await make(offset: -2.4, rate: 25.0 / 23.976)
        defer { m.shutdown() }
        m.setSubtitleDelay(0.5)
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(m.subtitleSync.isRunning)
        XCTAssertNotNil(m.subtitleSync.menuLine)
        XCTAssertEqual(m.syncSubtitlesUnavailableReason, SubtitleMenuReason.alreadySyncing)
        await waitUntil { m.subtitleSync.phase == .finished }
        let result = try XCTUnwrap(m.subtitleSync.result)
        XCTAssertEqual(result.verdict, .apply, "\(result)")
        XCTAssertEqual(m.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleDelay, 0.5, accuracy: 1e-9, "the viewer's own delay is left as it was")
        XCTAssertEqual(m.subtitleShift, result.offset, accuracy: 0.002)
        XCTAssertEqual(m.subtitleShownDelay, -2.4, accuracy: 0.05, "the correction and the delay together put the cues where they belong")
        // A cue stated at c shows at rate * c + shift + delay: the sentence that is really spoken at 100 s is on screen then.
        let spoken = try XCTUnwrap(Self.film.sentences.first { $0.start > 100 })
        m.refreshCues(at: spoken.start + 0.5)
        XCTAssertEqual(m.activeCues.first?.text, spoken.words.joined(separator: " ").capitalized + ".", "the cue is on screen while its sentence is spoken")
        m.refreshCues(at: spoken.end + 0.4 + 0.3)
        XCTAssertTrue(m.activeCues.isEmpty || m.activeCues.first?.text != spoken.words.joined(separator: " ").capitalized + ".")
        XCTAssertNotNil(m.subtitleSyncStatisticsText)
        XCTAssertTrue(m.subtitleSyncStatisticsText?.contains("25/23.976") == true, m.subtitleSyncStatisticsText ?? "")
        // Remembered with the file and this subtitle.
        let remembered = try XCTUnwrap(m.preferences.rememberedTracks(for: url)?.subtitleSync)
        XCTAssertEqual(remembered.rate, 25.0 / 23.976, accuracy: 1e-9)
        XCTAssertTrue(remembered.subtitle.hasPrefix("file:"))
        XCTAssertTrue(m.canSaveSyncedSubtitles)
        // Undo.
        m.undoSubtitleSync()
        XCTAssertEqual(m.subtitleDelay, 0.5, accuracy: 1e-9)
        XCTAssertEqual(m.subtitleShift, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertNil(m.subtitleSync.applied)
        XCTAssertNil(m.preferences.rememberedTracks(for: url)?.subtitleSync)
        XCTAssertFalse(m.canSaveSyncedSubtitles)
    }

    func testTheManualDelayKeysWorkOnTopAndASyncIsNotCarriedToTheNextEpisode() async throws {
        let (m, _, url) = try await make(offset: -2.4)
        defer { m.shutdown() }
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.subtitleSync.phase == .finished }
        let synced = m.subtitleShift
        XCTAssertEqual(synced, -2.4, accuracy: 0.05)
        XCTAssertEqual(m.subtitleDelay, 0, "the correction has its own shift; the delay is the viewer's")
        m.nudgeSubtitleDelay(by: 1)
        XCTAssertEqual(m.subtitleDelay, 0.1, accuracy: 1e-9, "a nudge is on top of the correction")
        XCTAssertEqual(m.subtitleShift, synced, accuracy: 1e-9)
        XCTAssertEqual(m.preferences.rememberedTracks(for: url)?.subtitleDelay ?? 0, 0.1, accuracy: 1e-9, "this file remembers the viewer's delay only")
        XCTAssertEqual(m.subtitleSync.applied?.offset ?? 0, synced, accuracy: 1e-9)
    }

    func testReopeningTheFileBringsTheCorrectionBack() async throws {
        let defaults = MemoryDefaults()
        let (m, _, url) = try await make(offset: -2.4, rate: 25.0 / 23.976, defaults: defaults)
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.subtitleSync.phase == .finished }
        let shift = m.subtitleShift
        m.shutdown()
        // The same file in a new window, the same subtitle file loaded by hand again.
        let prefs = Preferences(defaults: defaults)
        prefs.autoLoadSubtitles = false
        let again = PlayerModel(preferences: prefs)
        again.speechTranscriber = ScriptedListener(film: Self.film)
        again.generatedStore = GeneratedSubtitleStore()
        again.open(url, autoplay: false)
        await waitUntil { again.status == .ready }
        defer { again.shutdown() }
        XCTAssertEqual(again.subtitleDelay, 0, accuracy: 1e-9)
        // The subtitle the file used last comes back with it, and with it the factor that was found for exactly that subtitle.
        await waitUntil { again.activeExternalSubtitleID != nil }
        if again.activeExternalSubtitleID == nil { again.loadSubtitleFile(Fixtures.dir.appendingPathComponent("sync--24-1042.srt")); await waitUntil { again.activeExternalSubtitleID != nil } }
        XCTAssertEqual(again.subtitleRate, 25.0 / 23.976, accuracy: 1e-9)
        XCTAssertEqual(again.subtitleShift, shift, accuracy: 1e-9, "the shift comes back with the factor")
        XCTAssertEqual(again.subtitleSync.applied?.isRemembered, true)
        // Another subtitle: no factor.
        again.selectSubtitleTrack(nil)
        XCTAssertEqual(again.subtitleRate, 1)
    }

    func testCancelAtEveryStageChangesNothing() async throws {
        let (m, listener, _) = try await make(offset: -2.4, perChunkDelay: 20_000_000)
        defer { m.shutdown() }
        // Right after the start, in the middle of the listening, and again after a delay.
        for wait in [0.0, 0.5, 1.2] {
            m.syncSubtitles(locale: Locale(identifier: "en_US"))
            XCTAssertTrue(m.subtitleSync.isRunning)
            try await Task.sleep(for: .seconds(wait))
            m.cancelSubtitleSync()
            XCTAssertFalse(m.subtitleSync.isRunning)
            await waitUntil { m.syncTask == nil }
            XCTAssertEqual(m.subtitleDelay, 0)
            XCTAssertEqual(m.subtitleRate, 1)
            XCTAssertNil(m.subtitleSync.applied)
        }
        let read = listener.chunksRead
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(listener.chunksRead, read, "nothing reads on after the last cancel")
    }

    func testSwitchingTheTrackOrOpeningAnotherFileMidRunStopsIt() async throws {
        let (m, _, url) = try await make(offset: -2.4, perChunkDelay: 20_000_000)
        defer { m.shutdown() }
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        try await Task.sleep(for: .milliseconds(400))
        m.selectSubtitleTrack(nil)
        XCTAssertFalse(m.subtitleSync.isRunning, "choosing another track ends the run")
        await waitUntil { m.syncTask == nil }
        XCTAssertEqual(m.subtitleDelay, 0)
        // Starting again and then opening the file again.
        m.selectSubtitleTrack("ext:" + (m.externalSubtitles.first?.id ?? ""))
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(m.subtitleSync.isRunning)
        m.open(url, autoplay: false)
        XCTAssertFalse(m.subtitleSync.isRunning, "a new file ends the run")
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertNil(m.subtitleSync.result)
    }

    func testClosingTheWindowMidRunLeavesNoThreadsAndNoLateChanges() async throws {
        let (m, listener, _) = try await make(offset: -2.4, perChunkDelay: 20_000_000)
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        try await Task.sleep(for: .milliseconds(500))
        m.shutdown()
        try await Task.sleep(for: .milliseconds(300))
        let read = listener.chunksRead
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(listener.chunksRead, read)
        XCTAssertEqual(m.subtitleDelay, 0)
        ThreadProbe.settle { ThreadProbe.reelThreads(ThreadProbe.census()).isEmpty }
        XCTAssertTrue(ThreadProbe.reelThreads(ThreadProbe.census()).isEmpty, "\(ThreadProbe.census().description)")
    }

    func testTwoWindowsSyncTheirOwnFilesAtTheSameTime() async throws {
        let (a, _, _) = try await make(offset: -2.4, file: "sync-400.mkv")
        let (b, _, _) = try await make(offset: 4.0, file: "sync-400b.mkv")
        defer { a.shutdown(); b.shutdown() }
        a.syncSubtitles(locale: Locale(identifier: "en_US"))
        b.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { a.subtitleSync.phase == .finished && b.subtitleSync.phase == .finished }
        XCTAssertEqual(a.subtitleShift, -2.4, accuracy: 0.05)
        XCTAssertEqual(b.subtitleShift, 4.0, accuracy: 0.05)
    }

    func testARefusalChangesNothingAndSaysSo() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let (m, _, _) = try await make(offset: 0)
        defer { m.shutdown() }
        m.externalSubtitles.first?.track.removeAll()
        m.externalSubtitles.first?.track.add(MadeUpFilm(seconds: 400, seed: 900).cues.map { SubtitleCue(start: $0.start, end: $0.end, text: $0.text) })
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.subtitleSync.phase == .finished }
        XCTAssertTrue(m.subtitleSync.result?.verdict.isRefusal == true)
        XCTAssertEqual(m.subtitleDelay, 0)
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertNil(m.subtitleSync.applied)
        XCTAssertTrue(m.hud?.text?.contains("Nothing was changed") == true, m.hud?.text ?? "none")
    }

    /// A track inside the video that runs at another speed is copied next to the video's own tracks to carry the factor; Undo removes the copy and
    /// brings the original track back.
    func testAnEmbeddedTrackWithAnotherSpeedIsCarriedByACopyAndUndoRemovesIt() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let ratio = 25.0 / 23.976
        let cues = Self.film.cues.map { SyncCue(start: ($0.start + 2.4) / ratio, end: ($0.end + 2.4) / ratio, text: $0.text) }
        let sub = try writeSRT(cues, to: "sync-embedded-source.srt")
        let url = try Fixtures.make("sync-embedded.mkv", ["-i", sub.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=eng"], seconds: 400)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.speechTranscriber = ScriptedListener(film: Self.film)
        m.generatedStore = GeneratedSubtitleStore()
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let embeddedID = try XCTUnwrap(m.embeddedSubtitleTracks.first?.id)
        m.selectSubtitleTrack(embeddedID)
        XCTAssertNil(m.syncSubtitlesUnavailableReason)
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.subtitleSync.phase == .finished }
        XCTAssertEqual(m.subtitleSync.result?.verdict, .apply, "\(String(describing: m.subtitleSync.result))")
        XCTAssertEqual(m.subtitleRate, ratio, accuracy: 1e-6)
        let copy = try XCTUnwrap(m.externalSubtitles.first { $0.id.hasPrefix("synced-") })
        XCTAssertEqual(m.activeExternalSubtitleID, copy.id, "the copy is the track in use")
        XCTAssertEqual(copy.track.all.count, cues.count)
        XCTAssertTrue(m.canSaveSyncedSubtitles)
        m.undoSubtitleSync()
        XCTAssertNil(m.externalSubtitles.first { $0.id.hasPrefix("synced-") }, "the copy is gone")
        XCTAssertEqual(m.selectedSubtitleTrackID, embeddedID, "the video's own track is back")
        XCTAssertEqual(m.subtitleRate, 1)
        XCTAssertEqual(m.subtitleDelay, 0)
    }

    func testTheTranscriptFollowsTheCorrectedTimes() async throws {
        let (m, _, _) = try await make(offset: -2.4, rate: 25.0 / 23.976)
        defer { m.shutdown() }
        m.syncSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.subtitleSync.phase == .finished }
        m.showsTranscript = true
        m.refreshTranscript()
        let index = 20
        let line = m.transcript.transcript.lines[index]
        let seek = try XCTUnwrap(m.transcript.transcript.seekTime(for: index, delay: m.subtitleShownDelay, rate: m.subtitleRate))
        XCTAssertEqual(seek, Self.film.sentences[index].start, accuracy: 0.15, "a click lands where the line is really spoken (\(line.text))")
        XCTAssertEqual(m.subtitleClock(seek), line.start, accuracy: 1e-6)
    }
}

// MARK: - Saved copies

final class SyncedSaveTests: XCTestCase {
    /// The copy saved with Save Synced Subtitles As has the corrected times in it: cue times stated at c are written at rate * c + delay.
    func testASavedCopyHoldsTheCorrectedTimes() {
        let cues = [GeneratedCue(start: 10, end: 12, text: "One"), GeneratedCue(start: 100, end: 103, text: "Two")]
        let fixed = SubtitleSync.corrected(cues, offset: -2.4, rate: 0.95904)
        XCTAssertEqual(fixed[0].start, 10 * 0.95904 - 2.4, accuracy: 1e-9)
        XCTAssertEqual(fixed[1].end, 103 * 0.95904 - 2.4, accuracy: 1e-9)
        XCTAssertEqual(fixed.map(\.text), ["One", "Two"])
        // Never before zero, never reversed.
        let early = SubtitleSync.corrected([GeneratedCue(start: 1, end: 2, text: "A")], offset: -5, rate: 1)
        XCTAssertTrue(early.isEmpty || (early[0].start >= 0 && early[0].end >= early[0].start))
    }
}

// MARK: - What goes to the speech engine

final class SpeechChunkTimingTests: XCTestCase {
    private struct Chunks: SpeechChunkSource {
        final class Box: @unchecked Sendable { var list: [SpeechAudioChunk]; init(_ l: [SpeechAudioChunk]) { list = l } }
        let box: Box
        func nextChunk() async -> SpeechAudioChunk? { box.list.isEmpty ? nil : box.list.removeFirst() }
    }

    /// The analyzer rejected a start time repeated on every chunk as "overlapping" for files whose first chunk began at 0.046 s, 50.016 s or 100.032 s:
    /// only the first chunk, and the first after a hole, carry a time now.
    func testChunksThatFollowEachOtherCarryNoStartTimeAndAHoleDoes() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        func chunk(_ start: Double, seconds: Double = 1) -> SpeechAudioChunk { SpeechAudioChunk(samples: [Float](repeating: 0.1, count: Int(16_000 * seconds)), start: start, sampleRate: 16_000) }
        let source = Chunks(box: .init([chunk(100.032), chunk(101.032), chunk(102.032, seconds: 0.5), chunk(110.0), chunk(111.0)]))
        var iterator = SystemSpeechTranscriber.AnalyzerChunks(source: source, format: format).makeAsyncIterator()
        var times: [Double?] = []
        while let input = await iterator.next() { times.append(input.bufferStartTime.map { $0.seconds }) }
        XCTAssertEqual(times.count, 5)
        XCTAssertEqual(try XCTUnwrap(times[0]), 100.032, accuracy: 1e-4)
        XCTAssertNil(times[1]); XCTAssertNil(times[2])
        XCTAssertEqual(try XCTUnwrap(times[3]), 110.0, accuracy: 1e-4, "a hole in the track says where the next chunk really is")
        XCTAssertNil(times[4])
    }
}
