import SwiftUI
import XCTest
@testable import Reel

// MARK: - A translator that needs no language model

/// Marks every text with the target language ("[de] Hello"), can shrink the answers to one word, answer nothing, be slow or fail.
final class StubTranslator: SubtitleTranslating, @unchecked Sendable {
    var languages = ["en", "de", "ja", "fr", "ar", "zh"]
    var installedPairs: Set<String> = ["en>de", "ja>en", "en>ja", "en>ar", "en>zh", "de>en"]
    var delayNanoseconds: UInt64 = 0
    /// No answer while this says true (for what must have happened first, however long it takes).
    var holds: (@Sendable () -> Bool)?
    var failAfterBatches: Int?
    /// Return this many words only (to make a merged sentence too short to share).
    var wordsPerAnswer: Int?
    var dropIDs: Set<String> = []
    private let lock = NSLock()
    private(set) var batches: [[(id: String, text: String)]] = []
    let runsOnDevice = true

    func supportedLanguages() async -> [String] { languages }
    func status(from source: String, to target: String) async -> TranslationPairStatus {
        installedPairs.contains(source + ">" + target) ? .installed : (languages.contains(source) && languages.contains(target) ? .needsDownload : .unsupported)
    }

    func translate(_ items: [(id: String, text: String)], from source: String, to target: String) async throws -> [String: String] {
        let n = lock.withLock { batches.append(items); return batches.count }
        if let failAfterBatches, n > failAfterBatches { throw SubtitleTranslationError(message: "stub translation failure") }
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        while holds?() == true { try await Task.sleep(nanoseconds: 20_000_000) }
        try Task.checkCancellation()
        var out: [String: String] = [:]
        for item in items where !dropIDs.contains(item.id) {
            var text = item.text
            if let wordsPerAnswer { text = text.split(separator: " ").prefix(wordsPerAnswer).joined(separator: " ") }
            out[item.id] = "[\(target)] " + text
        }
        return out
    }

    var allTexts: [String] { lock.lock(); defer { lock.unlock() }; return batches.flatMap { $0.map(\.text) } }
    var firstBatchTexts: [String] { lock.lock(); defer { lock.unlock() }; return batches.first?.map(\.text) ?? [] }
}

private func cue(_ start: Double, _ end: Double, _ text: String) -> TranslatableCue { TranslatableCue(start: start, end: end, text: text) }
private func gcue(_ start: Double, _ end: Double, _ text: String) -> GeneratedCue { GeneratedCue(start: start, end: end, text: text) }

// MARK: - Cutting cues into sentences

final class SubtitleTranslationPlanTests: XCTestCase {
    func testLinesAreSplitIntoDashWordsAndEnding() {
        let table: [(String, String, String, String)] = [
            ("Hello there.", "", "Hello there.", ""),
            ("- Hello there.", "- ", "Hello there.", ""),
            ("— Hello there.", "— ", "Hello there.", ""),
            ("♪ la la la ♪", "♪ ", "la la la", " ♪"),
            ("[door slams]", "[", "door slams", "]"),
            ("(sighs)", "(", "sighs", ")"),
            ("- [phone rings]", "- [", "phone rings", "]"),
            ("(sighs) I am tired.", "", "(sighs) I am tired.", ""),
            ("1984", "", "1984", ""),
            ("♪♪", "♪♪", "", ""),
            ("...", "", "...", ""),
            ("¿Dónde está?", "", "¿Dónde está?", ""),
        ]
        for (line, prefix, core, suffix) in table {
            let u = SubtitleTranslationPlan.splitLine(line)
            XCTAssertEqual(u.prefix, prefix, line)
            XCTAssertEqual(u.core, core, line)
            XCTAssertEqual(u.suffix, suffix, line)
        }
        XCTAssertFalse(SubtitleTranslationPlan.splitLine("♪♪").isTranslatable)
        XCTAssertFalse(SubtitleTranslationPlan.splitLine("1984").isTranslatable)
        XCTAssertFalse(SubtitleTranslationPlan.splitLine("...").isTranslatable)
        XCTAssertTrue(SubtitleTranslationPlan.splitLine("[door slams]").isTranslatable)
    }

    func testTagsAreTakenOffAndReapplied() {
        let p = SubtitleTranslationPlan.parse("{\\an8}<i>Hello there,\nfriend.</i>")
        XCTAssertEqual(p.leadingTags, "{\\an8}")
        XCTAssertTrue(p.italic)
        XCTAssertEqual(p.utterances.count, 1)
        XCTAssertEqual(p.utterances[0].core, "Hello there, friend.")
        let mixed = SubtitleTranslationPlan.parse("He said <b>no</b> and <font color=\"red\">left</font>. I <3 you")
        XCTAssertEqual(mixed.utterances[0].core, "He said no and left. I <3 you", "only real tags go; a less-than sign stays")
        // The finished cue has the tags back.
        let plan = SubtitleTranslationPlan(cues: [cue(1, 3, "{\\an8}<i>Hello there.</i>")])
        let out = plan.assemble(texts: [0: "Hallo."])
        XCTAssertEqual(out.cues[0]?.text, "{\\an8}<i>Hallo.</i>")
    }

    func testSpeakerLinesAreTranslatedOnTheirOwnAndKeepTheirDashes() {
        let plan = SubtitleTranslationPlan(cues: [cue(1, 4, "- Where are you going?\n- Out.")])
        XCTAssertEqual(plan.units.map(\.text), ["Where are you going?", "Out."])
        let out = plan.assemble(texts: [0: "Wohin gehst du?", 1: "Raus."])
        XCTAssertEqual(out.cues[0]?.text, "- Wohin gehst du?\n- Raus.")
        // Two lines with no dash are one sentence.
        let one = SubtitleTranslationPlan(cues: [cue(1, 4, "I have been waiting\nfor an hour.")])
        XCTAssertEqual(one.units.map(\.text), ["I have been waiting for an hour."])
    }

    func testMusicAndSoundNotesStayAndOnlyTheWordsAreTranslated() {
        let plan = SubtitleTranslationPlan(cues: [cue(1, 2, "♪♪"), cue(3, 4, "[door slams]"), cue(5, 6, "♪ Happy birthday to you ♪"), cue(7, 8, "1984")])
        XCTAssertEqual(plan.units.map(\.text), ["door slams", "Happy birthday to you"])
        let out = plan.assemble(texts: [0: "Tür knallt", 1: "Alles Gute zum Geburtstag"])
        XCTAssertEqual(out.cues.keys.sorted(), [0, 1, 2, 3], "the untranslatable cues are done from the start")
        XCTAssertEqual(out.cues[0]?.text, "♪♪")
        XCTAssertEqual(out.cues[1]?.text, "[Tür knallt]")
        XCTAssertEqual(out.cues[2]?.text, "♪ Alles Gute zum Geburtstag ♪")
        XCTAssertEqual(out.cues[3]?.text, "1984")
    }

    func testASentenceSplitOverCuesIsOneRequest() {
        let cues = [cue(1, 2.5, "I will meet you at the"), cue(2.6, 4, "train station tomorrow"), cue(4.1, 5, "morning at nine."), cue(6, 7, "Okay.")]
        let plan = SubtitleTranslationPlan(cues: cues)
        XCTAssertEqual(plan.units.count, 2)
        XCTAssertEqual(plan.units[0].text, "I will meet you at the train station tomorrow morning at nine.")
        XCTAssertEqual(plan.units[0].members.map(\.cue), [0, 1, 2])
        XCTAssertEqual(plan.units[1].text, "Okay.")
    }

    func testCuesThatEndASentenceOrAreFarApartAreNotJoined() {
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "It is over."), cue(2.1, 3, "We go home.")]).units.count, 2)
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "I was thinking"), cue(9, 10, "about it")]).units.count, 2, "eight seconds apart")
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "Well..."), cue(2.1, 3, "Fine.")]).units.count, 2, "a trailing off then a new sentence")
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "Well..."), cue(2.1, 3, "maybe so.")]).units.count, 1, "a trailing off then a lowercase word")
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "I was thinking"), cue(2.1, 3, "- no wait")]).units.count, 2, "a speaker dash starts a new sentence")
        XCTAssertEqual(SubtitleTranslationPlan(cues: [cue(1, 2, "He said \"stop.\""), cue(2.1, 3, "Then left.")]).units.count, 2, "a full stop inside closing quotes ends it")
        let many = (0..<10).map { cue(Double($0), Double($0) + 0.9, "word\($0)") }
        XCTAssertTrue(SubtitleTranslationPlan(cues: many).units.allSatisfy { $0.members.count <= 4 })
    }

    func testTheTranslationIsSharedBackInProportionAndNeverEmpty() throws {
        let weights = [20, 15, 18]
        let parts = try XCTUnwrap(SubtitleTranslationPlan.share("Ich werde dich morgen früh um neun am Bahnhof treffen und dann gehen wir.", weights: weights))
        XCTAssertEqual(parts.count, 3)
        XCTAssertTrue(parts.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(parts.joined(separator: " "), "Ich werde dich morgen früh um neun am Bahnhof treffen und dann gehen wir.", "nothing lost, nothing added")
        // A comma is a good place to cut.
        let comma = try XCTUnwrap(SubtitleTranslationPlan.share("Wenn du kommst, bringe ich Brot mit und Käse", weights: [3, 7]))
        XCTAssertEqual(comma[0], "Wenn du kommst,")
        // One word per part is the least that works; fewer words than parts cannot be shared.
        XCTAssertEqual(SubtitleTranslationPlan.share("eins zwei drei", weights: [5, 5, 5]), ["eins", "zwei", "drei"])
        XCTAssertNil(SubtitleTranslationPlan.share("Bahnhof", weights: [5, 5]))
        XCTAssertNil(SubtitleTranslationPlan.share("zwei Wörter", weights: [1, 1, 1]), "a short European text is never cut inside a word")
        for weights in [[1, 1], [1, 100], [100, 1], [3, 3, 3, 3], [1, 2, 3, 4]] {
            let text = "Das ist ein ziemlich langer Satz mit vielen kurzen und einigen sehr langen Wörtern darin"
            let shared = try XCTUnwrap(SubtitleTranslationPlan.share(text, weights: weights), "\(weights)")
            XCTAssertEqual(shared.count, weights.count)
            XCTAssertTrue(shared.allSatisfy { !$0.isEmpty }, "\(weights): \(shared)")
            XCTAssertEqual(shared.joined(separator: " "), text)
        }
    }

    func testTextWithoutSpacesIsCutBetweenCharactersAndRightToLeftIsCutByWords() throws {
        let text = "明日の朝九時に駅であなたに会います。それからみんなで行きましょう。"
        let three = try XCTUnwrap(SubtitleTranslationPlan.share(text, weights: [10, 10, 10]))
        XCTAssertEqual(three.count, 3)
        XCTAssertTrue(three.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(three.joined(), text)
        let japanese = try XCTUnwrap(SubtitleTranslationPlan.share(text, weights: [1, 1]))
        XCTAssertEqual(japanese[0], "明日の朝九時に駅であなたに会います。", "a full stop is a preferred place to cut: \(japanese)")
        let arabic = try XCTUnwrap(SubtitleTranslationPlan.share("سوف أقابلك غدا في الصباح عند محطة القطار في التاسعة", weights: [10, 12]))
        XCTAssertEqual(arabic.joined(separator: " "), "سوف أقابلك غدا في الصباح عند محطة القطار في التاسعة")
        XCTAssertTrue(arabic.allSatisfy { !$0.isEmpty })
        XCTAssertTrue(SubtitleTranslationPlan.isMostlyUnspacedScript("明日の朝"))
        XCTAssertFalse(SubtitleTranslationPlan.isMostlyUnspacedScript("Tomorrow morning"))
    }

    func testTheAssembledCuesKeepCountTimesAndOrder() {
        let cues = [cue(1, 2.5, "I will meet you at the"), cue(2.6, 4, "train station."), cue(5, 6, "- Fine."), cue(7, 8, "♪♪")]
        let plan = SubtitleTranslationPlan(cues: cues)
        var texts: [Int: String] = [:]
        for unit in plan.units { texts[unit.id] = "[de] " + unit.text }
        let out = plan.assemble(texts: texts)
        XCTAssertEqual(out.cues.keys.sorted(), [0, 1, 2, 3])
        for (i, source) in cues.enumerated() {
            XCTAssertEqual(out.cues[i]?.start, source.start)
            XCTAssertEqual(out.cues[i]?.end, source.end)
            XCTAssertFalse(out.cues[i]?.text.isEmpty ?? true)
        }
        XCTAssertTrue(out.needsPieces.isEmpty)
    }

    func testPartialResultsOnlyHoldFinishedCues() {
        let plan = SubtitleTranslationPlan(cues: [cue(1, 2, "One."), cue(3, 4, "Two."), cue(5, 6, "Three.")])
        let out = plan.assemble(texts: [1: "Zwei."])
        XCTAssertEqual(out.cues.keys.sorted(), [1])
    }

    func testAnAnswerTooShortToShareAsksForTheCuesOneByOne() {
        let cues = [cue(1, 2.5, "I will meet you at the"), cue(2.6, 4, "train station tomorrow"), cue(4.1, 5, "morning at nine.")]
        let plan = SubtitleTranslationPlan(cues: cues)
        let first = plan.assemble(texts: [0: "Bahnhof"])
        XCTAssertEqual(first.needsPieces, [0])
        XCTAssertTrue(first.cues.isEmpty)
        let requests = plan.pieceRequests(for: first.needsPieces)
        XCTAssertEqual(requests.map(\.text), ["I will meet you at the", "train station tomorrow", "morning at nine."])
        var pieces: [String: String] = [:]
        for r in requests { pieces["\(r.unit).\(r.member)"] = "[de] " + r.text }
        let second = plan.assemble(texts: [0: "Bahnhof"], pieces: pieces)
        XCTAssertEqual(second.cues.keys.sorted(), [0, 1, 2])
    }

    func testPlayheadFirstOrder() {
        let plan = SubtitleTranslationPlan(cues: (0..<10).map { cue(Double($0) * 10, Double($0) * 10 + 5, "Line \($0).") })
        XCTAssertEqual(plan.order(from: 0), Array(0..<10))
        XCTAssertEqual(plan.order(from: 46), [5, 6, 7, 8, 9, 0, 1, 2, 3, 4])
        XCTAssertEqual(plan.order(from: 42), [4, 5, 6, 7, 8, 9, 0, 1, 2, 3], "the cue still on screen is first")
        XCTAssertEqual(plan.order(from: 500), Array(0..<10))
    }

    func testTheFingerprintFollowsTheLines() {
        let a = [cue(1, 2, "Hello.")]
        XCTAssertEqual(SubtitleTranslationPlan.fingerprint(of: a), SubtitleTranslationPlan.fingerprint(of: a))
        XCTAssertNotEqual(SubtitleTranslationPlan.fingerprint(of: a), SubtitleTranslationPlan.fingerprint(of: [cue(1, 2, "Hello!")]))
        XCTAssertNotEqual(SubtitleTranslationPlan.fingerprint(of: a), SubtitleTranslationPlan.fingerprint(of: [cue(1.5, 2, "Hello.")]))
        XCTAssertEqual(SubtitleTranslationPlan.fingerprint(of: a).count, 16)
    }

    func testAMixedBagOfRealisticCuesNeverLosesACue() {
        var cues: [TranslatableCue] = []
        let lines = ["- Hi.\n- Hello!", "<i>I said</i>", "that we should go.", "♪", "[music playing]", "It costs $4.50,", "which is a lot...", "but fine.", "", "   ", "12:30", "- Yes?"]
        for (i, text) in lines.enumerated() { cues.append(cue(Double(i) * 2, Double(i) * 2 + 1.5, text)) }
        let plan = SubtitleTranslationPlan(cues: cues)
        var texts: [Int: String] = [:]
        for unit in plan.units { texts[unit.id] = "T(" + unit.text + ")" }
        let out = plan.assemble(texts: texts)
        XCTAssertEqual(out.cues.keys.sorted(), Array(0..<cues.count))
        XCTAssertTrue(out.needsPieces.isEmpty)
    }
}

// MARK: - The run

final class SubtitleTranslationRunnerTests: XCTestCase {
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var lists: [[GeneratedCue]] = []
        private(set) var versions: [Int] = []
        private(set) var fractions: [Double] = []
        func add(_ event: SubtitleTranslationRunner.Event) {
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .cues(let list, let version): lists.append(list); versions.append(version)
            case .progress(let p): fractions.append(p.fraction)
            }
        }
    }

    private var source: [GeneratedCue] { (0..<40).map { gcue(Double($0) * 3, Double($0) * 3 + 2, "Sentence number \($0) is here.") } }

    func testEveryCueIsTranslatedWithSameTimesAndOrder() async throws {
        let stub = StubTranslator()
        let collector = Collector()
        let runner = SubtitleTranslationRunner(translator: stub)
        runner.minimumEventInterval = 0
        let outcome = try await runner.run(cues: source, from: "en", to: "de", playhead: 0, onEvent: { collector.add($0) })
        XCTAssertEqual(outcome.cues.count, 40)
        XCTAssertEqual(outcome.untranslated, 0)
        for (a, b) in zip(source, outcome.cues) {
            XCTAssertEqual(a.start, b.start); XCTAssertEqual(a.end, b.end)
            XCTAssertEqual(b.text, "[de] " + a.text)
        }
        XCTAssertEqual(collector.versions, collector.versions.sorted())
        XCTAssertEqual(collector.fractions, collector.fractions.sorted(), "progress only goes up")
        XCTAssertEqual(collector.fractions.last, 1)
        XCTAssertTrue(outcome.onDevice)
        XCTAssertGreaterThan(outcome.progress.speed, 0)
    }

    func testTheSentencesFromThePlayheadComeFirstInASmallBatch() async throws {
        let stub = StubTranslator()
        let runner = SubtitleTranslationRunner(translator: stub)
        runner.minimumEventInterval = 0
        let collector = Collector()
        _ = try await runner.run(cues: source, from: "en", to: "de", playhead: 90, onEvent: { collector.add($0) })
        XCTAssertEqual(stub.firstBatchTexts.count, 6)
        XCTAssertEqual(stub.firstBatchTexts.first, "Sentence number 30 is here.")
        // What the viewer could see after the first report is from the playhead on, never from the start.
        let firstList = try XCTUnwrap(collector.lists.first)
        XCTAssertTrue(firstList.allSatisfy { $0.start >= 90 - 0.001 }, "\(firstList.map(\.start))")
        XCTAssertEqual(stub.allTexts.count, 40)
    }

    func testCancelStopsBetweenBatches() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 80_000_000
        let runner = SubtitleTranslationRunner(translator: stub)
        runner.batchSize = 4
        let task = Task { try await runner.run(cues: source, from: "en", to: "de", playhead: 0) { _ in } }
        try await Task.sleep(for: .milliseconds(250))
        let started = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("a cancelled run does not succeed") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertLessThan(stub.allTexts.count, 30)
    }

    func testAFailureIsReported() async throws {
        let stub = StubTranslator()
        stub.failAfterBatches = 1
        do {
            _ = try await SubtitleTranslationRunner(translator: stub).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(PlayerModel.translationWords(for: error), "stub translation failure")
        }
    }

    func testLinesTheTranslatorSkippedKeepTheirSourceTextAndAreCounted() async throws {
        let stub = StubTranslator()
        stub.dropIDs = ["3", "4"]
        let outcome = try await SubtitleTranslationRunner(translator: stub).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
        XCTAssertEqual(outcome.cues.count, 40)
        XCTAssertEqual(outcome.untranslated, 2)
        XCTAssertEqual(outcome.cues[3].text, source[3].text)
    }

    func testASplitSentenceWithATooShortAnswerIsTranslatedPartByPart() async throws {
        let stub = StubTranslator()
        let cues = [gcue(1, 2.5, "I will meet you at the"), gcue(2.6, 4, "train station tomorrow"), gcue(4.1, 5, "morning at nine."), gcue(8, 9, "Okay.")]
        stub.wordsPerAnswer = 1
        let outcome = try await SubtitleTranslationRunner(translator: stub).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in }
        XCTAssertEqual(outcome.cues.count, 4)
        XCTAssertEqual(outcome.untranslated, 0)
        XCTAssertTrue(outcome.cues.allSatisfy { !$0.text.isEmpty })
        XCTAssertEqual(outcome.cues.map(\.start), cues.map(\.start))
        XCTAssertTrue(stub.allTexts.contains("train station tomorrow"), "each part was asked for on its own")
    }

    func testMergedSentencesAreSharedBackAcrossTheirCues() async throws {
        let stub = StubTranslator()
        let cues = [gcue(1, 2.5, "I will meet you at the"), gcue(2.6, 4, "train station tomorrow"), gcue(4.1, 5, "morning at nine.")]
        let outcome = try await SubtitleTranslationRunner(translator: stub).run(cues: cues, from: "en", to: "de", playhead: 0) { _ in }
        XCTAssertEqual(stub.allTexts, ["I will meet you at the train station tomorrow morning at nine."], "one request for the one sentence")
        XCTAssertEqual(outcome.cues.map(\.start), cues.map(\.start))
        XCTAssertEqual(outcome.cues.map(\.end), cues.map(\.end))
        XCTAssertTrue(outcome.cues.allSatisfy { !$0.text.isEmpty })
        XCTAssertEqual(outcome.cues.map(\.text).joined(separator: " "), "[de] I will meet you at the train station tomorrow morning at nine.")
    }

    func testAnEmptyListAndOneCue() async throws {
        let runner = SubtitleTranslationRunner(translator: StubTranslator())
        let none = try await runner.run(cues: [], from: "en", to: "de", playhead: 0) { _ in }
        XCTAssertTrue(none.cues.isEmpty)
        let one = try await runner.run(cues: [gcue(0, 1, "Hi.")], from: "en", to: "de", playhead: 5) { _ in }
        XCTAssertEqual(one.cues.map(\.text), ["[de] Hi."])
    }
}

// MARK: - Languages and saved copies

final class TranslationLanguagesTests: XCTestCase {
    private let supported = ["en", "de", "ja", "fr", "zh", "zh-TW", "pt-PT", "es", "ar"]

    func testATrackTagFindsItsLanguage() {
        XCTAssertEqual(TranslationLanguages.match("jpn", in: supported), "ja")
        XCTAssertEqual(TranslationLanguages.match("ger", in: supported), "de")
        XCTAssertEqual(TranslationLanguages.match("en-US", in: supported), "en")
        XCTAssertEqual(TranslationLanguages.match("zh-TW", in: supported), "zh-TW")
        XCTAssertEqual(TranslationLanguages.match("por", in: supported), "pt-PT", "only a regional model exists")
        XCTAssertNil(TranslationLanguages.match("xx", in: supported))
        XCTAssertNil(TranslationLanguages.match("und", in: supported))
        XCTAssertNil(TranslationLanguages.match(nil, in: supported))
    }

    func testTheLanguageIsFoundFromTheText() {
        XCTAssertEqual(TranslationLanguages.detect(["Wo ist die Bibliothek?", "Ich habe drei Äpfel.", "Der Zug fährt um sieben Uhr ab."]), "de")
        XCTAssertEqual(TranslationLanguages.detect(["Where is the library?", "I have three apples.", "The train leaves at seven."]), "en")
        XCTAssertEqual(TranslationLanguages.detect(["図書館はどこですか？", "私はりんごを三つ持っています。"]), "ja")
        XCTAssertNil(TranslationLanguages.detect([]))
    }

    func testTheTargetStartsFromTheSubtitlePreferenceThenTheSystem() {
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "fr", systemLanguages: ["de-DE"], supported: supported, source: "ja"), "fr")
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "", systemLanguages: ["de-DE", "en-US"], supported: supported, source: "ja"), "de")
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "off", systemLanguages: ["en-US"], supported: supported, source: "ja"), "en")
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "", systemLanguages: ["en-US", "de-DE"], supported: supported, source: "en"), "de", "never the language it is already in")
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "ja", systemLanguages: ["en-US"], supported: supported, source: "ja"), "en")
        XCTAssertNil(TranslationLanguages.defaultTarget(preferred: "", systemLanguages: [], supported: [], source: nil))
    }

    func testTheTrackTitle() {
        XCTAssertEqual(TranslationLanguages.trackTitle(target: "en", source: "ja"), "English (translated from Japanese)")
    }
}

final class TranslatedSubtitleStoreTests: XCTestCase {
    private let fileKey = String(repeating: "ab", count: 32)

    func testKeysFollowTheVideoTheSourceAndTheTarget() {
        let a = TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "de")
        XCTAssertEqual(a, TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "de"))
        XCTAssertNotEqual(a, TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "fr"))
        XCTAssertNotEqual(a, TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "fedcba9876543210", target: "de"))
        XCTAssertNotEqual(a, TranslatedSubtitleKeys.key(fileKey: String(repeating: "cd", count: 32), sourceFingerprint: "0123456789abcdef", target: "de"))
        XCTAssertTrue(a.hasPrefix(TranslatedSubtitleKeys.prefix(fileKey: fileKey)))
        XCTAssertNotEqual(TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "zh-TW"),
                          TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "zh"))
        XCTAssertFalse(a.contains("/") || a.contains(" "))
    }

    func testTheHeaderRoundTripsAndTheBodyReadsBack() throws {
        let cues = [gcue(1, 2, "Hallo & <Welt>"), gcue(3, 4, "Zweite\nZeile")]
        let header = TranslatedSubtitleKeys.Header(target: "de", source: "en", fingerprint: "0123456789abcdef", sourceKind: "track")
        let text = TranslatedSubtitleKeys.webVTT(cues, header: header)
        XCTAssertTrue(text.hasPrefix("WEBVTT - Reel translated de from en of track #0123456789abcdef\n"))
        XCTAssertEqual(TranslatedSubtitleKeys.header(inVTT: text), header)
        XCTAssertEqual(GeneratedSubtitleStore.parse(text)?.cues, cues)
        XCTAssertNil(TranslatedSubtitleKeys.header(inVTT: SubtitleExport.webVTT(cues, language: "en-US")), "a generated list is not a translation")
        XCTAssertNil(TranslatedSubtitleKeys.header(inVTT: "WEBVTT\n\n"))
    }

    func testAVideosTranslationsAreFoundFromTheVideoAlone() throws {
        let store = GeneratedSubtitleStore()
        let header = { (t: String) in TranslatedSubtitleKeys.Header(target: t, source: "en", fingerprint: "0123456789abcdef", sourceKind: "track") }
        for target in ["de", "fr"] {
            try store.saveText(TranslatedSubtitleKeys.webVTT([gcue(1, 2, "x")], header: header(target)), key: TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: target))
        }
        try store.save([gcue(1, 2, "generated")], language: "en-US", key: fileKey)
        try store.saveText(TranslatedSubtitleKeys.webVTT([gcue(1, 2, "other")], header: header("de")), key: TranslatedSubtitleKeys.key(fileKey: String(repeating: "cd", count: 32), sourceFingerprint: "0123456789abcdef", target: "de"))
        let keys = store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey))
        XCTAssertEqual(keys.count, 2)
        // On disk too.
        let dir = Fixtures.dir.appendingPathComponent("tr-store-\(UUID().uuidString)")
        let disk = GeneratedSubtitleStore(directory: dir)
        try disk.saveText(TranslatedSubtitleKeys.webVTT([gcue(1, 2, "x")], header: header("de")), key: TranslatedSubtitleKeys.key(fileKey: fileKey, sourceFingerprint: "0123456789abcdef", target: "de"))
        XCTAssertEqual(disk.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).count, 1)
        XCTAssertEqual(disk.keys(withPrefix: "nothing").count, 0)
    }
}

// MARK: - The window

@MainActor
final class TranslatedSubtitlesModelTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func srt(_ name: String, _ lines: [(Double, Double, String)]) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        func t(_ s: Double) -> String { SubtitleExport.srtTime(s) }
        let body = lines.enumerated().map { "\($0.offset + 1)\n\(t($0.element.0)) --> \(t($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n")
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private let lines: [(Double, Double, String)] = [(0.5, 2, "Hello, my name is Anna."), (2.5, 4, "I will meet you at the"), (4.1, 6, "train station tomorrow."), (6.5, 8, "- Where is it?\n- Over there."), (8.5, 9.5, "♪♪")]

    private var longLines: [(Double, Double, String)] { (0..<60).map { (Double($0) * 0.15, Double($0) * 0.15 + 0.12, "Sentence number \($0) is here.") } }

    private func model(_ translator: StubTranslator, store: GeneratedSubtitleStore, withSubtitle: Bool = true, long: Bool = false) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tr-film.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 10)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = store
        m.subtitleTranslator = translator
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        if withSubtitle {
            m.loadSubtitleFile(try srt(long ? "tr-long.en.srt" : "tr-film.en.srt", long ? longLines : lines))
            await waitUntil { m.selectedSubtitleTrackID != nil }
        }
        return (m, url)
    }

    func testTranslatingTheSelectedTrackAddsATranslatedTrackSavesItAndReopenOffersIt() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranslator()
        let (m, url) = try await model(stub, store: store)
        defer { m.shutdown() }
        XCTAssertNil(m.translateSubtitlesUnavailableReason)
        m.translateSubtitles(from: "en", to: "de")
        XCTAssertTrue(m.translated.isRunning || m.translated.tracks.count == 1)
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertFalse(m.translated.isRunning)
        let track = try XCTUnwrap(m.translated.tracks.first)
        XCTAssertEqual(track.title, "German (translated from English)")
        XCTAssertEqual(track.cues.count, 5)
        XCTAssertEqual(track.cues.map(\.start), [0.5, 2.5, 4.1, 6.5, 8.5])
        XCTAssertEqual(track.cues[3].text, "- [de] Where is it?\n- [de] Over there.")
        XCTAssertEqual(track.cues[4].text, "♪♪")
        XCTAssertEqual(m.subtitleTracks.first { $0.id == track.menuID }?.title, "German (translated from English)")
        XCTAssertEqual(m.selectedSubtitleTrackID, track.menuID, "the translation is shown at once")
        XCTAssertNotNil(m.translateSubtitlesUnavailableReason, "the selected track is now a translation, which is not translated again")
        XCTAssertTrue(m.canSaveTranslatedSubtitles)
        // Saved beside the generated copies' store, keyed by the video, the source and the target.
        let fileKey = try XCTUnwrap(GeneratedSubtitleStore.key(for: url))
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).count, 1)
        m.shutdown()

        // A new window on the same file offers it at once, with no translating.
        let again = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        again.generatedStore = store
        again.subtitleTranslator = stub
        defer { again.shutdown() }
        let batchesBefore = stub.batches.count
        again.open(url, autoplay: false)
        await waitUntil { again.translated.tracks.count == 1 }
        XCTAssertEqual(again.translated.tracks.first?.cues, track.cues)
        XCTAssertTrue(again.subtitleTracks.contains { $0.title == "German (translated from English)" })
        XCTAssertEqual(stub.batches.count, batchesBefore)

        // Remove deletes the track and the saved copy.
        again.selectSubtitleTrack(track.menuID)
        XCTAssertTrue(again.canRemoveTranslatedSubtitles)
        again.removeTranslatedSubtitles()
        XCTAssertTrue(again.translated.tracks.isEmpty)
        XCTAssertFalse(again.subtitleTracks.contains { $0.title.contains("translated") })
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).count, 0)
    }

    func testTheTranslatedLinesShowWhileTheRestIsStillBeingTranslated() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 250_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), long: true)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        XCTAssertEqual(m.translated.menuLine, "Translating… 0%")
        await waitUntil { (m.translated.tracks.first?.cues.count ?? 0) > 0 }
        XCTAssertTrue(m.translated.isRunning, "still going when the first lines are there")
        XCTAssertNotNil(m.translated.statisticsText)
        XCTAssertTrue(m.translated.statisticsText?.hasPrefix("translating on device · English to German") == true)
        await waitUntil { !m.translated.isRunning }
        XCTAssertNil(m.translated.menuLine)
        XCTAssertNil(m.translated.statisticsText)
    }

    func testCancelKeepsWhatWasTranslatedAndSavesNothing() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranslator()
        stub.delayNanoseconds = 300_000_000
        let (m, url) = try await model(stub, store: store, long: true)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { (m.translated.tracks.first?.cues.count ?? 0) > 0 }
        m.cancelTranslatingSubtitles()
        XCTAssertFalse(m.translated.isRunning)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: try XCTUnwrap(GeneratedSubtitleStore.key(for: url)))).count, 0)
        m.selectSubtitleTrack(m.subtitleTracks.first { !$0.title.contains("translated") }?.id)
        XCTAssertNil(m.translateSubtitlesUnavailableReason, "it can be started again after the cancel")
    }

    func testAFailureIsSaidAndNothingIsSaved() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranslator()
        stub.failAfterBatches = 0
        let (m, url) = try await model(stub, store: store)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { !m.translated.isRunning }
        XCTAssertEqual(m.translated.lastError, "stub translation failure")
        XCTAssertEqual(m.hud?.text, "stub translation failure")
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: try XCTUnwrap(GeneratedSubtitleStore.key(for: url)))).count, 0)
    }

    func testTheMenuReasonsAreSpecific() async throws {
        let m0 = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(m0.translateSubtitlesUnavailableReason, "Open a video first")
        let (m, _) = try await model(StubTranslator(), store: GeneratedSubtitleStore(), withSubtitle: false)
        defer { m.shutdown() }
        // No subtitles at all but sound: generating first is offered.
        XCTAssertNil(m.translateSubtitlesUnavailableReason)
        XCTAssertEqual(m.translationSourceResult.source?.kind, .generateFirst)
        // Subtitles exist but none is chosen.
        m.loadSubtitleFile(try srt("tr-film.en.srt", lines), activate: false)
        await waitUntil { !m.externalSubtitles.isEmpty }
        m.selectSubtitleTrack(nil)
        XCTAssertEqual(m.translateSubtitlesUnavailableReason, SubtitleMenuReason.chooseTrack)
    }

    func testABitmapTrackIsNotOfferedWithAReason() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/bitmap-dvdsub.mkv")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "the bitmap subtitle fixture is missing")
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        m.subtitleTranslator = StubTranslator()
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        let bitmap = try XCTUnwrap(m.embeddedSubtitleTracks.first { $0.isBitmapSubtitle })
        m.selectSubtitleTrack(bitmap.id)
        XCTAssertEqual(m.translateSubtitlesUnavailableReason, SubtitleMenuReason.pictures)
        XCTAssertThrowsError(try SubtitleFile.loadEmbedded(of: url, streamIndex: Int(bitmap.id.dropFirst(2)) ?? 0))
    }

    func testAnEmbeddedTextTrackIsReadAndTranslated() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let sub = try srt("tr-embed-source.srt", lines)
        let url = try Fixtures.make("tr-embedded.mkv", ["-i", sub.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=eng"], seconds: 10)
        let cues = try SubtitleFile.loadEmbedded(of: url, streamIndex: 2)
        XCTAssertEqual(cues.count, 5)
        XCTAssertEqual(cues.first?.start ?? -1, 0.5, accuracy: 0.01)
        XCTAssertEqual(cues.first?.text, "Hello, my name is Anna.")
        let stub = StubTranslator()
        let prefs = Preferences(defaults: MemoryDefaults())
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = GeneratedSubtitleStore()
        m.subtitleTranslator = stub
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        m.selectSubtitleTrack(m.embeddedSubtitleTracks.first?.id)
        XCTAssertEqual(m.translationSourceResult.source?.kind, .embedded(streamIndex: 2))
        XCTAssertEqual(m.translationSourceResult.source?.language, "eng")
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        let track = try XCTUnwrap(m.translated.tracks.first)
        XCTAssertEqual(track.cues.count, 5)
        XCTAssertEqual(track.sourceKind, "track")
        for (a, b) in zip(track.cues, cues) { XCTAssertEqual(a.start, b.start, accuracy: 0.011) }
    }

    func testAFileWithNoSubtitlesAndNoSoundHasNothingToTranslate() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("tr-silent.mkv", ["-an", "-c:v", "mpeg4"], seconds: 3)
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        m.subtitleTranslator = StubTranslator()
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        XCTAssertEqual(m.translateSubtitlesUnavailableReason, SubtitleMenuReason.noSubtitles)
    }

    /// No subtitles: generate them, then translate them, in one go and without waiting by hand.
    func testGenerateThenTranslateIsOneFlow() async throws {
        let stub = StubTranslator()
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 20_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), withSubtitle: false)
        defer { m.shutdown() }
        m.speechTranscriber = transcriber
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.isRunning }
        XCTAssertTrue(m.generated.isRunning)
        XCTAssertEqual(m.translated.menuLine, SubtitleMenuReason.waiting)
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertTrue(m.generated.isComplete)
        let track = try XCTUnwrap(m.translated.tracks.first)
        XCTAssertEqual(track.cues.count, m.generated.cues.count)
        XCTAssertEqual(track.cues.map(\.start), m.generated.cues.map(\.start))
        XCTAssertEqual(track.sourceKind, "generated")
        XCTAssertTrue(track.cues.allSatisfy { !$0.text.isEmpty })
        XCTAssertTrue(track.cues.map(\.text).joined(separator: " ").hasPrefix("[de] "), "a sentence split over cues was translated as one and shared back")
    }

    func testCancellingTheGenerationCancelsTheTranslationThatWaitsForIt() async throws {
        let stub = StubTranslator()
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 150_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), withSubtitle: false)
        defer { m.shutdown() }
        m.speechTranscriber = transcriber
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.hasTrack }
        m.cancelGeneratingSubtitles()
        XCTAssertNil(m.translated.waiting)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(m.translated.tracks.isEmpty)
        XCTAssertEqual(stub.batches.count, 0)
    }

    func testClosingTheWindowStopsTheTranslationAndLeavesNoThreads() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 200_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), long: true)
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { stub.batches.count >= 1 }
        m.shutdown()
        let calls = stub.batches.count
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertLessThanOrEqual(stub.batches.count, calls + 1)
        ThreadProbe.settle { ThreadProbe.reelThreadsRemaining().isEmpty }
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "")
    }

    func testOpeningAnotherFileForgetsTheTranslation() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 200_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), long: true)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { (m.translated.tracks.first?.cues.count ?? 0) > 0 }
        m.open(try Fixtures.make("tr-other.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3), autoplay: false)
        XCTAssertTrue(m.translated.tracks.isEmpty)
        XCTAssertFalse(m.translated.isRunning)
        XCTAssertFalse(m.subtitleTracks.contains { $0.title.contains("translated") })
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(m.translated.tracks.isEmpty, "a late result never lands in the new file")
    }

    func testTranslatedTrackWorksWithSubtitleDelayAndSeries() async throws {
        let (m, _) = try await model(StubTranslator(), store: GeneratedSubtitleStore())
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        m.setSubtitleDelay(1.0)
        m.seek(to: 1.8)
        await waitUntil { m.currentTime > 1.5 }
        // A translated pick is a language-level series choice naming the original.
        let track = try XCTUnwrap(m.translated.tracks.first)
        m.selectSubtitleTrack(track.menuID)
        let entry = m.preferences.rememberedTracks(for: try XCTUnwrap(m.url))
        XCTAssertEqual(entry?.subtitle?.id, track.id)
    }

    func testSeriesChoiceReadsAnOlderStoredChoiceAndRoundTrips() throws {
        let old = try JSONDecoder().decode(SeriesSubtitleChoice.self, from: Data(#"{"kind":"track","language":"en","isForced":false,"isHearingImpaired":false}"#.utf8))
        XCTAssertNil(old.target)
        let choice = SeriesSubtitleChoice(kind: .translated, language: "ja", isForced: false, isHearingImpaired: false, target: "en", sourceKind: "track")
        let back = try JSONDecoder().decode(SeriesSubtitleChoice.self, from: JSONEncoder().encode(choice))
        XCTAssertEqual(back, choice)
        XCTAssertEqual(SeriesMatching.subtitle(choice, in: []), .none)
    }
}

// MARK: - The real thing

/// Apple's Translation framework on this Mac, with a small SRT whose translations are predictable. Skips (saying exactly why) when none of the
/// pairs the test knows words for is installed: nothing is downloaded from a test run.
final class RealSubtitleTranslationTests: RealServiceTestCase {
    private struct Expectation { var target: String; var words: [[String]] }
    private static let expectations = [
        Expectation(target: "de", words: [["hallo", "anna"], ["7", "4", "zug"], ["bahnhof"], ["drei", "äpfel"], ["bibliothek"]]),
        Expectation(target: "es", words: [["hola", "anna"], ["7", "4", "tren"], ["estación"], ["tres", "manzanas"], ["biblioteca"]]),
        Expectation(target: "fr", words: [["bonjour", "anna"], ["7", "4", "train"], ["gare"], ["trois", "pommes"], ["bibliothèque"]]),
    ]

    private let source = [gcue(0.5, 2, "Hello, my name is Anna."), gcue(2.5, 5, "The train leaves at 7:30 from platform 4."), gcue(5.5, 7, "I will meet you at the"),
                          gcue(7.1, 9, "train station tomorrow morning."), gcue(9.5, 11, "I have three apples."), gcue(11.5, 13, "Where is the library?")]

    private func installed() async throws -> (GuardedSubtitleTranslator, Expectation) {
        let translator = RealServices.translator()
        let supported = await translator.supportedLanguages()
        RealServices.failOnStall(translator)
        try reelSkipUnless(supported.contains("en"), "this Mac's Translation framework lists no English")
        for expectation in Self.expectations where supported.contains(expectation.target) {
            if await translator.status(from: "en", to: expectation.target) == .installed { return (translator, expectation) }
        }
        throw reelSkip("none of the English to German, Spanish or French language models is installed on this Mac, and a command-line test run cannot install one")
    }

    func testEndToEndOnDeviceTranslationOfASmallSubtitleFile() async throws {
        let (translator, expectation) = try await installed()
        let started = Date()
        let outcome = try await SubtitleTranslationRunner(translator: translator).run(cues: source, from: "en", to: expectation.target, playhead: 0) { _ in }
        let seconds = Date().timeIntervalSince(started)
        print("REAL-TRANSLATION en>\(expectation.target): \(outcome.cues.count) cues in \(String(format: "%.2f", seconds)) s, \(outcome.requests) requests, on device \(outcome.onDevice), speed \(outcome.progress.speed) sentences/s")
        for cue in outcome.cues { print("  \(cue.start) \(cue.text)") }
        XCTAssertEqual(outcome.cues.count, source.count)
        XCTAssertEqual(outcome.untranslated, 0)
        XCTAssertEqual(outcome.cues.map(\.start), source.map(\.start))
        XCTAssertEqual(outcome.cues.map(\.end), source.map(\.end))
        XCTAssertTrue(outcome.cues.allSatisfy { !$0.text.isEmpty })
        XCTAssertTrue(outcome.onDevice)
        // The groups of cues that hold the key words: 0, 1, 2+3 (a sentence split over two cues), 4, 5.
        let groups = [[0], [1], [2, 3], [4], [5]]
        for (group, words) in zip(groups, expectation.words) {
            let text = group.map { outcome.cues[$0].text }.joined(separator: " ").lowercased()
            let hits = words.filter { text.contains($0) }
            XCTAssertGreaterThanOrEqual(hits.count, max(1, words.count - 1), "\(words) in \"\(text)\"")
        }
        // The translation of the split sentence is shared over both of its cues.
        XCTAssertFalse(outcome.cues[2].text.isEmpty); XCTAssertFalse(outcome.cues[3].text.isEmpty)
        XCTAssertNotEqual(outcome.cues[2].text, outcome.cues[3].text)
    }

    func testTheRealTranslatorSaysWhatIsInstalledAndRefusesWhatIsNot() async throws {
        let translator = RealServices.translator()
        let supported = await translator.supportedLanguages()
        RealServices.failOnStall(translator)
        try reelSkipUnless(supported.count > 5, "this Mac's Translation framework lists no languages")
        let same = await translator.status(from: "en", to: "en")
        XCTAssertEqual(same, .unsupported)
        let made = await translator.status(from: "en", to: "qq")
        XCTAssertEqual(made, .unsupported)
    }

    func testCancellingARealRunAnswersQuickly() async throws {
        let (translator, expectation) = try await installed()
        let many = (0..<400).map { gcue(Double($0) * 3, Double($0) * 3 + 2, "This is sentence number \($0) of a long subtitle file.") }
        let task = Task { try await SubtitleTranslationRunner(translator: translator).run(cues: many, from: "en", to: expectation.target, playhead: 0) { _ in } }
        try await Task.sleep(for: .milliseconds(1500))
        let begun = Date()
        task.cancel()
        do { _ = try await RealServices.value(of: task, within: 20, "the cancelled real run"); XCTFail("a cancelled run does not finish") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(begun), 3)
    }
}

// MARK: - Series memory

@MainActor
final class TranslatedSeriesTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func episode(_ number: Int, subtitle: URL) throws -> URL {
        try Fixtures.make("trshow S01E0\(number).mkv", ["-i", subtitle.path, "-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "mpeg4", "-c:a", "aac", "-c:s", "srt", "-metadata:s:s:0", "language=eng"], seconds: 6)
    }

    private func run(switchOn: Bool) async throws -> (stub: StubTranslator, second: PlayerModel, announced: String?) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let sub = Fixtures.dir.appendingPathComponent("trshow.srt")
        try "1\n00:00:00,500 --> 00:00:02,000\nHello there, my friend.\n\n2\n00:00:02,500 --> 00:00:04,000\nHow are you today?\n".write(to: sub, atomically: true, encoding: .utf8)
        let one = try episode(1, subtitle: sub), two = try episode(2, subtitle: sub)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        prefs.carrySeriesTranslation = switchOn
        let stub = StubTranslator()
        let store = GeneratedSubtitleStore()
        let first = PlayerModel(preferences: prefs)
        first.generatedStore = store
        first.subtitleTranslator = stub
        first.open(one, autoplay: false)
        await waitUntil { first.status == .ready }
        try reelSkipUnless(first.status == .ready, "fixture did not load")
        first.selectSubtitleTrack(first.embeddedSubtitleTracks.first?.id)
        first.translateSubtitles(from: "en", to: "de")
        await waitUntil { first.translated.tracks.first?.isComplete == true }
        let translatedTrack = try XCTUnwrap(first.translated.tracks.first)
        first.selectSubtitleTrack(translatedTrack.menuID)
        first.shutdown()
        let batchesAfterFirst = stub.batches.count

        let second = PlayerModel(preferences: prefs)
        second.generatedStore = store
        second.subtitleTranslator = stub
        second.open(two, autoplay: false)
        await waitUntil { second.status == .ready }
        try reelSkipUnless(second.status == .ready, "second fixture did not load")
        try await Task.sleep(for: .milliseconds(switchOn ? 2500 : 600))
        XCTAssertGreaterThanOrEqual(stub.batches.count, batchesAfterFirst)
        return (stub, second, second.hud?.text)
    }

    func testWithTheSwitchOffTheNextEpisodeStartsOnTheOriginalTrackAndTranslatesNothing() async throws {
        let (stub, second, _) = try await run(switchOn: false)
        defer { second.shutdown() }
        XCTAssertEqual(second.selectedEmbeddedSubtitleID, second.embeddedSubtitleTracks.first?.id, "the original track, carried by its language")
        XCTAssertNil(second.activeExternalSubtitleID)
        XCTAssertTrue(second.translated.tracks.isEmpty)
        XCTAssertFalse(second.translated.isRunning)
        XCTAssertFalse((second.hud?.text ?? "").lowercased().contains("translat"), "nothing is said about translating: \(second.hud?.text ?? "")")
        XCTAssertEqual(stub.batches.count, 1, "only the first episode's single request")
    }

    func testWithTheSwitchOnTheNextEpisodeTranslatesItsEquivalentTrack() async throws {
        let (_, second, _) = try await run(switchOn: true)
        defer { second.shutdown() }
        await waitUntil { second.translated.tracks.first?.isComplete == true }
        let track = try XCTUnwrap(second.translated.tracks.first, "the next episode's track was translated by itself")
        XCTAssertEqual(track.target, "de")
        XCTAssertEqual(track.cues.count, 2)
    }
}

// MARK: - Display (round 27)

@MainActor
final class BugHunt27DisplayTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testGeneratedCuesFollowTheSubtitleDelayAndAnExternalFileCanTakeOver() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let stub = StubTranscriber()
        let url = try Fixtures.make("bh27-display.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 10)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = GeneratedSubtitleStore()
        m.speechTranscriber = stub
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        defer { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.generated.isComplete && !m.generated.isRunning }
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        XCTAssertEqual(m.subtitleTracks.filter { $0.id == GeneratedSubtitlesState.trackMenuID }.count, 1, "one entry, whatever the number of updates")
        // Delay: the cue that starts at 0.02 s is not up at 0.3 s once the subtitles are 1 s late.
        m.seek(to: 0.3)
        await waitUntil { m.currentTime >= 0.25 }
        m.refreshCues(at: 0.3)
        XCTAssertFalse(m.activeCues.isEmpty)
        m.setSubtitleDelay(1.0)
        m.refreshCues(at: 0.3)
        XCTAssertTrue(m.activeCues.isEmpty, "late subtitles are not shown early")
        // An external file picked afterwards takes over; the generated track stays in the list, unselected, and comes back by choice.
        let sub = try Fixtures.srt()
        m.loadSubtitleFile(sub)
        await waitUntil { m.selectedSubtitleTrackID?.hasPrefix("ext:file") == true }
        XCTAssertNotEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        XCTAssertTrue(m.subtitleTracks.contains { $0.id == GeneratedSubtitlesState.trackMenuID })
        m.selectSubtitleTrack(GeneratedSubtitlesState.trackMenuID)
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        // The menu line has fixed digits and never mentions a width-changing word.
        var state = GeneratedSubtitlesState()
        state.isRunning = true
        XCTAssertEqual(state.menuLine, "Generating… 0%")
        state.progress = .init(fraction: 0.425, audioSeconds: 1, elapsed: 1, cueCount: 1, wordCount: 1, pass: 1)
        XCTAssertEqual(state.menuLine, "Generating… 42%")
    }
}

// MARK: - The sheet

@MainActor
final class TranslateSubtitlesSheetTests: XCTestCase {
    func testTheSheetKeepsItsSizeAndRenders() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.subtitleTranslator = StubTranslator()
        let view = NSHostingView(rootView: TranslateSubtitlesSheet(model: model).environment(\.colorScheme, .dark).background(Color.black))
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 340)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(25)); view.layoutSubtreeIfNeeded() }
        XCTAssertEqual(view.fittingSize.width, 460, accuracy: 1)
        XCTAssertEqual(view.fittingSize.height, 340, accuracy: 1, "the sheet's size is fixed: nothing grows when the status line changes")
        if let dir = ProcessInfo.processInfo.environment["REEL_SHEET_PNG_DIR"], let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("translate-sheet.png"))
        }
    }

    func testChoicesSayWhetherThePairIsInstalledAndOfferTheDownloadOnlyThen() async throws {
        let stub = StubTranslator()
        let choices = TranslateSubtitlesChoices(translator: stub, sourceTitle: "English", generatesFirst: false)
        XCTAssertTrue(choices.statusText.hasPrefix("Looking for"))
        await choices.load(sourceLanguage: "eng", preferredTarget: "de") { [] }
        XCTAssertEqual(choices.sourceID, "en")
        XCTAssertEqual(choices.targetID, "de")
        await choices.refreshStatus()
        XCTAssertEqual(choices.status, .installed)
        XCTAssertTrue(choices.canTranslate)
        XCTAssertFalse(choices.canDownload)
        XCTAssertTrue(choices.statusText.contains("Nothing is sent anywhere"))
        choices.targetID = "fr"
        await choices.refreshStatus()
        XCTAssertEqual(choices.status, .needsDownload)
        XCTAssertFalse(choices.canTranslate, "never translates over a missing model")
        XCTAssertTrue(choices.canDownload)
        XCTAssertTrue(choices.statusText.contains("not on this Mac yet"), choices.statusText)
        XCTAssertNil(choices.downloadConfiguration, "nothing downloads until the button is pressed")
        choices.requestDownload()
        XCTAssertNotNil(choices.downloadConfiguration)
        XCTAssertTrue(choices.isDownloading)
        await choices.downloadEnded(error: nil)
        XCTAssertNil(choices.downloadConfiguration)
        choices.targetID = "en"
        await choices.refreshStatus()
        XCTAssertFalse(choices.canTranslate)
        XCTAssertEqual(choices.statusText, "Choose two different languages.")
    }

    func testTheSourceLanguageIsDetectedWhenTheTrackDoesNotSayAndATargetNeverEqualsIt() async throws {
        let choices = TranslateSubtitlesChoices(translator: StubTranslator(), sourceTitle: "x", generatesFirst: false)
        await choices.load(sourceLanguage: nil, preferredTarget: "de") { ["Wo ist die Bibliothek?", "Ich habe drei Äpfel.", "Der Zug fährt um sieben Uhr ab."] }
        XCTAssertEqual(choices.sourceID, "de")
        XCTAssertNotEqual(choices.targetID, "de")
    }
}
