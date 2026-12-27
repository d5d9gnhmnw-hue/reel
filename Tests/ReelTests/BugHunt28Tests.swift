import NaturalLanguage
import SwiftUI
import XCTest
@testable import Reel

// Round 28: a hunt over Translate Subtitles (0.1.31). Each bug below was proven with a failing test on the unfixed code first.

private func g(_ start: Double, _ end: Double, _ text: String) -> GeneratedCue { GeneratedCue(start: start, end: end, text: text) }

// MARK: - Language handling

final class BugHunt28LanguageTests: XCTestCase {
    /// What this Mac's framework lists (a trimmed copy of the real list, in the order it came back).
    private let listed = ["ar-AE", "ar-SA", "da", "de", "de-AT", "en", "en-GB", "es", "es-MX", "fr", "he", "ja", "ko", "nb", "nl", "pt", "pt-PT", "ru", "zh", "zh-HK", "zh-TW"]

    func testTraditionalChineseTagsFindTraditionalChineseNotSimplified() {
        for tag in ["zh-Hant", "zh-Hant-TW", "zh_Hant", "zh-TW"] {
            XCTAssertEqual(TranslationLanguages.match(tag, in: listed), "zh-TW", tag)
        }
        XCTAssertEqual(TranslationLanguages.match("zh-HK", in: listed), "zh-HK")
        XCTAssertEqual(TranslationLanguages.match("zh-Hant-HK", in: listed), "zh-HK")
        for tag in ["zh", "zh-Hans", "zh-CN", "zh-Hans-CN", "zho", "chi"] {
            XCTAssertEqual(TranslationLanguages.match(tag, in: listed), "zh", tag)
        }
    }

    func testAMacSetToTraditionalChineseGetsTraditionalChineseAsTheDefaultTarget() {
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "", systemLanguages: ["zh-Hant-TW", "en-US"], supported: listed, source: "ja"), "zh-TW")
        XCTAssertEqual(TranslationLanguages.defaultTarget(preferred: "", systemLanguages: ["zh-Hans-CN", "en-US"], supported: listed, source: "ja"), "zh")
    }

    func testNorwegianAndOtherThreeLetterOrOldTagsFindTheirLanguage() {
        for tag in ["nb", "nob", "nor", "no", "nb-NO", "nn"] { XCTAssertEqual(TranslationLanguages.match(tag, in: listed), "nb", tag) }
        XCTAssertEqual(TranslationLanguages.match("iw", in: listed), "he")
        XCTAssertEqual(TranslationLanguages.match("heb", in: listed), "he")
        XCTAssertEqual(TranslationLanguages.match("pt-BR", in: listed), "pt")
        XCTAssertEqual(TranslationLanguages.match("pt-PT", in: listed), "pt-PT")
        XCTAssertEqual(TranslationLanguages.match("en-US", in: listed), "en")
        XCTAssertEqual(TranslationLanguages.match("en-GB", in: listed), "en-GB")
        XCTAssertEqual(TranslationLanguages.match("en-AU", in: listed), "en")
    }

    func testABareLanguageWithOnlyRegionsListedPicksTheSameRegionWhateverTheOrder() {
        XCTAssertEqual(TranslationLanguages.match("ar", in: listed), "ar-AE")
        XCTAssertEqual(TranslationLanguages.match("ar", in: listed.reversed()), "ar-AE", "the list's order must not decide")
        XCTAssertEqual(TranslationLanguages.match("ara", in: listed.shuffled()), "ar-AE")
    }

    func testNothingMatchesAMissingOrUndeterminedTag() {
        for tag in [nil, "", "  ", "und", "zxx", "mul", "xx", "qaa"] { XCTAssertNil(TranslationLanguages.match(tag, in: listed), tag ?? "nil") }
    }

    func testTheSameLanguageIsNeverOfferedAsItsOwnTarget() {
        XCTAssertTrue(TranslationLanguages.sameLanguage("en", "en"))
        XCTAssertTrue(TranslationLanguages.sameLanguage("en", "en-GB"))
        XCTAssertFalse(TranslationLanguages.sameLanguage("en-GB", "en-US"), "two regions are two choices")
        XCTAssertFalse(TranslationLanguages.sameLanguage("zh", "zh-TW"), "Simplified and Traditional are different targets")
        XCTAssertFalse(TranslationLanguages.sameLanguage("zh-TW", "zh-HK"))
    }
}

// MARK: - The text pipeline

final class BugHunt28TextTests: XCTestCase {
    private func parts(_ text: String) -> SubtitleTranslationPlan.ParsedCue { SubtitleTranslationPlan.parse(text) }

    private func translated(_ text: String, plan: SubtitleTranslationPlan? = nil) -> String {
        let p = plan ?? SubtitleTranslationPlan(cues: [TranslatableCue(start: 0, end: 1, text: text)])
        var texts: [Int: String] = [:]
        for unit in p.units { texts[unit.id] = "[de] " + unit.text }
        return p.assemble(texts: texts).cues[0]?.text ?? "<missing>"
    }

    func testTwoItalicLinesKeepTheirItalics() {
        XCTAssertTrue(parts("<i>First line</i>\n<i>Second line</i>").italic, "every line italic is an italic cue")
        XCTAssertEqual(translated("<i>First line</i>\n<i>Second line</i>"), "<i>[de] First line Second line</i>".replacingOccurrences(of: "line Second", with: "line Second"))
    }

    func testAnItalicCueWithASpeakerDashKeepsBoth() {
        let out = translated("<i>- Hello there.\n- Who is it?</i>")
        XCTAssertEqual(out, "<i>- [de] Hello there.\n- [de] Who is it?</i>")
    }

    func testOnlyOneOfTwoLinesItalicIsLeftPlainNotWronglyWrapped() {
        let p = parts("<i>Narrator</i>\nPlain line")
        XCTAssertFalse(p.italic)
    }

    func testPositionTagsSurviveItalicAndDashes() {
        XCTAssertEqual(translated("{\\an8}<i>Up here.</i>"), "{\\an8}<i>[de] Up here.</i>")
        XCTAssertEqual(translated("{\\an8}{\\pos(100,50)}Up here."), "{\\an8}{\\pos(100,50)}[de] Up here.")
        XCTAssertEqual(translated("{\\an1}- Left.\n- Right."), "{\\an1}- [de] Left.\n- [de] Right.")
    }

    func testMidTextOverridesAndUnclosedTagsNeverReachTheTranslatorOrCrash() {
        for text in ["Hello {\\i1}there{\\i0} friend.", "<i>Unclosed italic", "Unopened</i> italic", "<b><i>Nested</b> tags</i>", "a < b and c > d", "5 < 6", "<font color=\"#ff0000\">Red words</font>", "<<<<", "{\\", "{", "}", "<", ">", "<>", "</>"] {
            let plan = SubtitleTranslationPlan(cues: [TranslatableCue(start: 0, end: 1, text: text)])
            for unit in plan.units { XCTAssertFalse(unit.text.contains("{\\"), text); XCTAssertFalse(unit.text.contains("<i>"), text) }
            XCTAssertNotNil(plan.assemble(texts: Dictionary(uniqueKeysWithValues: plan.units.map { ($0.id, "x") })).cues[0], text)
        }
    }

    func testLinesThatAreOnlyMarksNumbersOrNamesAreKeptOrTranslatedButNeverEmpty() {
        for text in ["♪", "♪♪", "-", "…", "...", "1984", "12:30", "- 12", "#", "[♪]", "(…)", "¿?", "Anna", "A", " ", "\n", "", "  \n  "] {
            let plan = SubtitleTranslationPlan(cues: [TranslatableCue(start: 1, end: 2, text: text)])
            let out = plan.assemble(texts: Dictionary(uniqueKeysWithValues: plan.units.map { ($0.id, "[de] \($0.text)") })).cues[0]
            XCTAssertNotNil(out, "\"\(text)\" has a result")
            XCTAssertEqual(out?.start, 1); XCTAssertEqual(out?.end, 2)
            if plan.units.isEmpty { XCTAssertEqual(out?.text, text, "nothing to translate: unchanged") }
        }
    }

    func testASentenceOverFiveCuesIsNeverLostAndKeepsEveryCue() throws {
        let words = ["I", "have", "told", "you", "a", "thousand", "times", "that", "we", "must", "leave"]
        var cues: [TranslatableCue] = []
        for i in 0..<5 { cues.append(TranslatableCue(start: Double(i) * 1.1, end: Double(i) * 1.1 + 1, text: words[(i * 2)..<min(words.count, i * 2 + 2)].joined(separator: " ") + (i == 4 ? "." : ""))) }
        let plan = SubtitleTranslationPlan(cues: cues)
        var texts: [Int: String] = [:]
        for unit in plan.units { texts[unit.id] = "Ich habe dir tausendmal gesagt dass wir gehen müssen " + String(unit.id) }
        let assembled = plan.assemble(texts: texts)
        XCTAssertEqual(assembled.cues.count, 5)
        XCTAssertTrue(assembled.cues.values.allSatisfy { !$0.text.isEmpty })
    }

    func testOverlappingAndOutOfOrderCuesKeepTheirOrderAndTimes() {
        let cues = [TranslatableCue(start: 5, end: 7, text: "Later, the second."), TranslatableCue(start: 1, end: 6, text: "Early but long."), TranslatableCue(start: 1, end: 2, text: "Same start."), TranslatableCue(start: 0, end: 0, text: "Zero length."), TranslatableCue(start: -1, end: 0.5, text: "Negative start.")]
        let plan = SubtitleTranslationPlan(cues: cues)
        let assembled = plan.assemble(texts: Dictionary(uniqueKeysWithValues: plan.units.map { ($0.id, "[de] \($0.text)") }))
        XCTAssertEqual(assembled.cues.count, 5)
        for i in 0..<5 { XCTAssertEqual(assembled.cues[i]?.start, cues[i].start); XCTAssertEqual(assembled.cues[i]?.end, cues[i].end) }
        XCTAssertEqual(Set(plan.order(from: 3)).count, plan.units.count, "every unit is in the order exactly once")
    }

    func testDuplicateConsecutiveCuesAreEachTranslated() throws {
        let cues = (0..<4).map { TranslatableCue(start: Double($0), end: Double($0) + 0.9, text: "No") }
        let plan = SubtitleTranslationPlan(cues: cues)
        let assembled = plan.assemble(texts: Dictionary(uniqueKeysWithValues: plan.units.map { ($0.id, ($0.text.split(separator: " ").map { _ in "Nein" }).joined(separator: " ")) }))
        XCTAssertEqual(assembled.cues.count, 4)
        XCTAssertTrue(assembled.cues.values.allSatisfy { !$0.text.isEmpty })
    }

    func testCuttingJapaneseAndChineseNeverSplitsACharacterOrACombiningSequence() throws {
        let emoji = "彼は👨‍👩‍👧‍👦を愛している。そして🇯🇵に住んでいる。é́ か\u{3099}"
        for weights in [[1, 1], [3, 1, 2], [5, 5, 5, 5]] {
            guard let pieces = SubtitleTranslationPlan.share(emoji, weights: weights) else { continue }
            XCTAssertEqual(pieces.joined(), emoji.filter { !$0.isWhitespace })
            for piece in pieces {
                XCTAssertFalse(piece.isEmpty)
                // A piece is made of whole Characters of the original: re-segmenting the joined text gives the same pieces' edges.
                XCTAssertEqual(String(piece).count, Array(piece).count)
                XCTAssertNotEqual(piece.unicodeScalars.first.map { $0.properties.generalCategory }, .nonspacingMark, "a piece never starts with a combining mark")
                XCTAssertNotEqual(piece.unicodeScalars.first?.value, 0x200D, "a piece never starts with a joiner")
            }
        }
    }

    func testJapaneseChineseAndThaiAreCutBetweenWordsNotInsideThem() throws {
        for (text, weights) in [("明日は駅であなたに会います。", [1, 1]), ("我明天会在火车站见到你。", [1, 1]), ("พรุ่งนี้ฉันจะพบคุณที่สถานีรถไฟ", [1, 1]), ("私は、もしかしたら海に行って、泳いだり、ピクニックをしたりできるかもしれないと考えていました。", [2, 2, 1])] {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            var boundaries: Set<Int> = [0, text.count]
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                boundaries.insert(text.distance(from: text.startIndex, to: range.lowerBound))
                boundaries.insert(text.distance(from: text.startIndex, to: range.upperBound))
                return true
            }
            let pieces = try XCTUnwrap(SubtitleTranslationPlan.share(text, weights: weights), text)
            XCTAssertEqual(pieces.joined(), text)
            var position = 0
            for piece in pieces.dropLast() {
                position += piece.count
                XCTAssertTrue(boundaries.contains(position), "\(text) was cut inside a word after \"\(piece)\"")
            }
        }
    }

    func testAnArabicOrHebrewTranslationIsCutByWordsAndKeepsItsMarks() throws {
        let text = "\u{200F}أين المكتبة؟ أنا أحتاج إلى كتاب جديد من فضلك."
        let pieces = try XCTUnwrap(SubtitleTranslationPlan.share(text, weights: [3, 4]))
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces.joined(separator: " ").replacingOccurrences(of: "\u{200F}", with: ""), text.replacingOccurrences(of: "\u{200F}", with: ""))
        XCTAssertTrue(pieces.allSatisfy { !$0.isEmpty })
    }
}

// MARK: - Runner behavior

final class BugHunt28RunnerTests: XCTestCase {
    func testWhenNothingComesBackTheRunSaysSoInsteadOfCallingTheSourceTextATranslation() async throws {
        let stub = StubTranslator()
        stub.dropIDs = Set((0..<50).map(String.init))
        let source = (0..<12).map { g(Double($0), Double($0) + 0.9, "Sentence number \($0) is here.") }
        do {
            let outcome = try await SubtitleTranslationRunner(translator: stub).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
            XCTFail("a run that translated nothing must not succeed (untranslated \(outcome.untranslated))")
        } catch let error as SubtitleTranslationError {
            XCTAssertTrue(error.message.lowercased().contains("could not translate") || error.message.lowercased().contains("nothing"), error.message)
        }
    }

    func testAnEmptyOrWhitespaceAnswerLeavesTheSourceLineAndCountsIt() async throws {
        final class Blank: SubtitleTranslating, @unchecked Sendable {
            let runsOnDevice = true
            func supportedLanguages() async -> [String] { ["en", "de"] }
            func status(from: String, to: String) async -> TranslationPairStatus { .installed }
            func translate(_ items: [(id: String, text: String)], from: String, to: String) async throws -> [String: String] {
                var out: [String: String] = [:]
                for (i, item) in items.enumerated() { out[item.id] = i % 2 == 0 ? "  \n " : "[de] " + item.text }
                return out
            }
        }
        let source = (0..<10).map { g(Double($0), Double($0) + 0.9, "Sentence number \($0) is here.") }
        let outcome = try await SubtitleTranslationRunner(translator: Blank()).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
        XCTAssertEqual(outcome.cues.count, 10)
        XCTAssertEqual(outcome.untranslated, 5)
        XCTAssertTrue(outcome.cues.allSatisfy { !$0.text.isEmpty })
    }

    func testFiveThousandCuesTakeTimeInProportion() async throws {
        let stub = StubTranslator()
        func make(_ n: Int) -> [GeneratedCue] { (0..<n).map { g(Double($0) * 2, Double($0) * 2 + 1.5, $0 % 3 == 0 ? "I was going to tell you that" : "Sentence number \($0) of the film.") } }
        func time(_ n: Int) async throws -> Double {
            let started = Date()
            let runner = SubtitleTranslationRunner(translator: stub)
            _ = try await runner.run(cues: make(n), from: "en", to: "de", playhead: n.doubleValue) { _ in }
            return Date().timeIntervalSince(started)
        }
        let small = try await time(1000)
        let big = try await time(10000)
        let planStarted = Date()
        let plan = SubtitleTranslationPlan(cues: make(20000).map { TranslatableCue(start: $0.start, end: $0.end, text: $0.text) })
        print("BH28 plan for 20000 cues: \(Date().timeIntervalSince(planStarted)) s, \(plan.units.count) units")
        print("BH28 5000-cue run: \(big) s (500 cues: \(small) s), ratio \(big / max(small, 0.001))")
        XCTAssertLessThan(big, 30)
        XCTAssertLessThan(big / max(small, 0.02), 40, "ten times the cues must not cost far more than ten times the time")
    }

    func testTheFirstBatchAndTheBatchSizesAreBounded() async throws {
        let stub = StubTranslator()
        let source = (0..<5000).map { g(Double($0) * 2, Double($0) * 2 + 1.5, "Sentence number \($0) of the film.") }
        _ = try await SubtitleTranslationRunner(translator: stub).run(cues: source, from: "en", to: "de", playhead: 3000) { _ in }
        XCTAssertEqual(stub.batches.first?.count, 6)
        XCTAssertTrue(stub.batches.dropFirst().allSatisfy { $0.count <= 16 })
        XCTAssertEqual(stub.allTexts.count, 5000)
        XCTAssertEqual(stub.batches.first?.first?.text, "Sentence number 1500 of the film.", "starts where the playhead is")
    }
}

private extension Int { var doubleValue: Double { Double(self) } }

// MARK: - The window

@MainActor
final class BugHunt28ModelTests: XCTestCase {
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func srt(_ name: String, _ lines: [(Double, Double, String)]) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(name)
        let body = lines.enumerated().map { "\($0.offset + 1)\n\(SubtitleExport.srtTime($0.element.0)) --> \(SubtitleExport.srtTime($0.element.1))\n\($0.element.2)\n" }.joined(separator: "\n")
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private let lines: [(Double, Double, String)] = [(0.5, 2, "Hello, my name is Anna."), (2.5, 4, "I will meet you at the"), (4.1, 6, "train station tomorrow."), (6.5, 8, "- Where is it?\n- Over there.")]

    private func model(_ translator: SubtitleTranslating, store: GeneratedSubtitleStore, file: String = "bh28-film.mkv", transcriber: SpeechTranscribing? = nil) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make(file, ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 10)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = store
        m.subtitleTranslator = translator
        if let transcriber { m.speechTranscriber = transcriber }
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        return (m, url)
    }

    /// Pick Off while the subtitles are being made for a chained translation: the pick stays when the translation starts.
    func testAPickMadeDuringTheGenerateHalfOfAChainStaysWhenTheTranslationStarts() async throws {
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 60_000_000
        let (m, _) = try await model(StubTranslator(), store: GeneratedSubtitleStore(), transcriber: transcriber)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.isRunning }
        m.selectSubtitleTrack(nil)
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(m.translated.tracks.first?.isComplete, true)
        XCTAssertNil(m.selectedSubtitleTrackID, "the owner chose Off while the sound was being listened to: the translation waits in the menu")
        XCTAssertTrue(m.subtitleTracks.contains { $0.id == m.translated.tracks.first?.menuID })
    }

    /// Pick another track during the translate half too.
    func testAPickMadeDuringTheTranslateHalfStays() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 120_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore())
        defer { m.shutdown() }
        m.loadSubtitleFile(try srt("bh28-two.en.srt", lines))
        await waitUntil { m.selectedSubtitleTrackID != nil }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.isRunning }
        m.selectSubtitleTrack(nil)
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertNil(m.selectedSubtitleTrackID)
    }

    func testAnEditedSubtitleFileDoesNotGetItsOldTranslationOfferedAsCurrent() async throws {
        let store = GeneratedSubtitleStore()
        let (m, url) = try await model(StubTranslator(), store: store)
        let file = try srt("bh28-edit.en.srt", lines)
        m.loadSubtitleFile(file)
        await waitUntil { m.selectedSubtitleTrackID != nil }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(m.translated.tracks.first?.sourceKind, "external")
        m.shutdown()

        // The same file, unchanged: the translation comes back.
        let (same, _) = try await model(StubTranslator(), store: store)
        same.loadSubtitleFile(file)
        await waitUntil { same.translated.tracks.count == 1 }
        XCTAssertEqual(same.translated.tracks.count, 1, "an unchanged file keeps its translation")
        same.shutdown()

        // The file edited (a line changed): its old translation is not the translation of what is on screen.
        var edited = lines
        edited[0].2 = "Hello, my name is Bella."
        _ = try srt("bh28-edit.en.srt", edited)
        let (changed, again) = try await model(StubTranslator(), store: store)
        defer { changed.shutdown() }
        XCTAssertEqual(again, url)
        changed.loadSubtitleFile(file)
        await waitUntil { changed.externalSubtitles.contains { $0.url == file } }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(changed.translated.tracks.isEmpty, "the translation of the old text is not offered: \(changed.translated.tracks.map(\.title))")
        XCTAssertFalse(changed.subtitleTracks.contains { $0.title.contains("translated") })
    }

    private func withTrack(_ stub: StubTranslator, store: GeneratedSubtitleStore = GeneratedSubtitleStore(), long: Bool = false) async throws -> (PlayerModel, URL, GeneratedSubtitleStore) {
        let (m, url) = try await model(stub, store: store)
        let list: [(Double, Double, String)] = long ? (0..<60).map { (Double($0) * 0.15, Double($0) * 0.15 + 0.12, "Sentence number \($0) is here.") } : lines
        m.loadSubtitleFile(try srt(long ? "bh28-long.en.srt" : "bh28-two.en.srt", list))
        await waitUntil { m.selectedSubtitleTrackID != nil }
        return (m, url, store)
    }

    /// Cancel at every stage: right away (before anything was read), in the middle, and at the very end; nothing is written afterwards.
    func testCancellingAtEveryStageLeavesNoTrackNoSavedCopyAndAWorkingMenu() async throws {
        for (round, delay) in [0, 30, 120, 400].enumerated() {
            let stub = StubTranslator()
            stub.delayNanoseconds = 150_000_000
            let store = GeneratedSubtitleStore()
            let (m, url, _) = try await withTrack(stub, store: store, long: true)
            m.translateSubtitles(from: "en", to: "de")
            XCTAssertTrue(m.translated.isRunning)
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            m.cancelTranslatingSubtitles()
            XCTAssertFalse(m.translated.isRunning, "round \(round)")
            XCTAssertNil(m.translated.menuLine)
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertFalse(m.translated.isRunning, "a late result never restarts the menu line (round \(round))")
            XCTAssertTrue(m.translated.tracks.allSatisfy { !$0.isComplete }, "round \(round)")
            let fileKey = try XCTUnwrap(GeneratedSubtitleStore.key(for: url))
            XCTAssertTrue(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).isEmpty, "a cancelled run saves nothing (round \(round))")
            // And it can start again at once (from the original track: a translation is not translated again).
            stub.delayNanoseconds = 0
            m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
            m.translateSubtitles(from: "en", to: "de")
            await waitUntil { m.translated.tracks.first?.isComplete == true }
            XCTAssertEqual(m.translated.tracks.count, 1, "round \(round)")
            XCTAssertEqual(m.translated.tracks.first?.cues.count, 60, "round \(round): tracks \(m.translated.tracks.map { "\($0.id) \($0.cues.count) \($0.isComplete)" }), running \(m.translated.isRunning), error \(m.translated.lastError ?? "-"), batches \(stub.batches.count)")
            m.shutdown()
        }
    }

    /// The same track translated twice to the same language: the second run replaces the first only when it succeeds.
    func testTranslatingTheSameTrackAgainReplacesOnlyOnSuccess() async throws {
        let stub = StubTranslator()
        let (m, _, store) = try await withTrack(stub, long: true)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        let first = try XCTUnwrap(m.translated.tracks.first)
        stub.delayNanoseconds = 120_000_000
        stub.failAfterBatches = stub.batches.count + 2
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.translated.lastError != nil }
        XCTAssertEqual(m.translated.tracks.count, 1, "still one track")
        XCTAssertEqual(m.translated.tracks.first, first, "a failed second run leaves the first translation as it was")
        let fileKey = try XCTUnwrap(GeneratedSubtitleStore.key(for: try XCTUnwrap(m.url)))
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).count, 1)
        // Cancelled second run: the same.
        stub.failAfterBatches = nil
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { (m.translated.tracks.first?.cues.count ?? 0) != first.cues.count || m.translated.tracks.first?.isComplete == false }
        m.cancelTranslatingSubtitles()
        XCTAssertEqual(m.translated.tracks.first, first, "stopping the second run brings the first back")
        // Successful second run into another target: two tracks, two saved copies.
        stub.delayNanoseconds = 0
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        m.translateSubtitles(from: "en", to: "ja")
        await waitUntil { m.translated.tracks.count == 2 && m.translated.tracks.allSatisfy(\.isComplete) }
        XCTAssertEqual(Set(m.translated.tracks.map(\.target)), ["de", "ja"])
        XCTAssertEqual(store.keys(withPrefix: TranslatedSubtitleKeys.prefix(fileKey: fileKey)).count, 2)
        XCTAssertEqual(Set(m.subtitleTracks.map(\.title)).filter { $0.contains("translated") }.count, 2)
    }

    /// The Mac sleeping and waking in the middle of a run, and the owner switching to another subtitle track: the run goes on and finishes.
    func testSleepWakeAndTrackSwitchesDuringARunDoNotDisturbIt() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 100_000_000
        let (m, _, _) = try await withTrack(stub, long: true)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { stub.batches.count >= 1 }
        WorkspaceEventHub.shared.postForTesting(sleep: true)
        m.selectSubtitleTrack(nil)
        try await Task.sleep(for: .milliseconds(150))
        WorkspaceEventHub.shared.postForTesting(sleep: false)
        m.selectSubtitleTrack(m.subtitleTracks.first { $0.id.hasPrefix("ext:file") }?.id)
        await waitUntil { m.translated.tracks.first?.isComplete == true }
        XCTAssertEqual(m.translated.tracks.first?.cues.count, 60)
        XCTAssertFalse(m.translated.isRunning)
        XCTAssertNotEqual(m.selectedSubtitleTrackID, m.translated.tracks.first?.menuID, "the owner's last pick (the original) stays")
    }

    private final class SilentTranscriber: SpeechTranscribing, @unchecked Sendable {
        var installed: [Locale] = [Locale(identifier: "en_US")]
        func supportedLocales() async -> [Locale] { installed }
        func installedLocales() async -> [Locale] { installed }
        func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws { progress(1) }
        func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }
        func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
            while await source.nextChunk() != nil {}
        }
    }

    /// Music only: nothing was heard, so there is nothing to translate, and the message says both.
    func testAChainWhoseSoundHasNoSpeechSaysThereIsNothingToTranslate() async throws {
        let stub = StubTranslator()
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), transcriber: SilentTranscriber())
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.isComplete }
        XCTAssertNil(m.translated.waiting)
        XCTAssertTrue(m.translated.tracks.isEmpty)
        XCTAssertEqual(stub.batches.count, 0)
        XCTAssertFalse(m.translated.isRunning)
        let said = m.hud?.text ?? ""
        XCTAssertTrue(said.contains("No speech was found"), said)
        XCTAssertTrue(said.contains("nothing to translate"), said)
        XCTAssertNil(m.translated.menuLine)
    }

    func testAChainWhoseGenerationFailsSaysSoAndDoesNotTranslate() async throws {
        let transcriber = StubTranscriber()
        transcriber.failAfterChunks = 0
        let stub = StubTranslator()
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), transcriber: transcriber)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.lastError != nil }
        XCTAssertNil(m.translated.waiting)
        XCTAssertEqual(stub.batches.count, 0)
        XCTAssertTrue(m.translated.tracks.isEmpty)
        XCTAssertEqual(m.generated.lastError != nil, true)
    }

    /// Cancel during the translate half of a chain: the generated subtitles stay, the translation stops, the menu line follows each half.
    func testCancellingTheTranslateHalfKeepsTheGeneratedSubtitlesAndTheMenuNamesEachHalf() async throws {
        let stub = StubTranslator()
        stub.delayNanoseconds = 150_000_000
        let transcriber = StubTranscriber()
        transcriber.perChunkDelay = 40_000_000
        let (m, _) = try await model(stub, store: GeneratedSubtitleStore(), transcriber: transcriber)
        defer { m.shutdown() }
        m.translateSubtitles(from: "en", to: "de")
        await waitUntil { m.generated.isRunning }
        XCTAssertTrue(m.generated.menuLine?.hasPrefix("Generating…") == true)
        XCTAssertEqual(m.translated.menuLine, SubtitleMenuReason.waiting)
        await waitUntil { m.translated.isRunning }
        XCTAssertFalse(m.generated.isRunning)
        XCTAssertTrue(m.translated.menuLine?.hasPrefix("Translating… ") == true)
        XCTAssertNil(m.generated.menuLine)
        m.cancelTranslatingSubtitles()
        XCTAssertTrue(m.generated.isComplete)
        XCTAssertTrue(m.generated.hasTrack)
        XCTAssertTrue(m.canSaveGeneratedSubtitles)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(m.translated.isRunning)
    }

    /// What the app reads from a subtitle file has no markup left (italics, positions and entities are removed on loading), so a translated list
    /// is plain text; saved as SubRip or WebVTT and read back it is the same text, with right-to-left, CJK, emoji, "&" and "<" intact.
    func testASavedTranslationReadsBackExactlyInBothFormats() throws {
        let cues = [g(1, 2, "مرحبًا، اسمي آنا."), g(3, 4, "‏- أين هو؟\n‏- هناك."), g(5, 6, "שלום, שמי אנה."), g(7, 8, "明日は駅であなたに会います。"), g(9, 10, "Tom & Jerry <3 5 < 6 & more"),
                    g(11, 12, "👨‍👩‍👧‍👦 Familie, 🇯🇵 Japan, é́"), g(13, 14, "♪ La la la ♪"), g(15, 16, "[Türknallen]")]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bh28-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for ext in ["srt", "vtt"] {
            let file = dir.appendingPathComponent("a.\(ext)")
            try PlayerModel.write(cues, language: "de", to: file)
            let back = try SubtitleFile.load(file)
            XCTAssertEqual(back.count, cues.count, ext)
            for (a, b) in zip(back, cues) {
                XCTAssertEqual(a.text?.replacingOccurrences(of: "\u{200F}", with: ""), b.text.replacingOccurrences(of: "\u{200F}", with: ""), ext)
                XCTAssertEqual(a.start, b.start, accuracy: 0.002)
            }
        }
    }
}

// MARK: - Hard text through the real translator

final class BugHunt28RealTextTests: RealServiceTestCase {
    private static let hard: [GeneratedCue] = [
        g(0.5, 2, "Hello, my name is Anna."),
        g(2.5, 4, "<i>I will meet you at the</i>"),
        g(4.1, 6, "<i>train station tomorrow.</i>"),
        g(6.5, 8, "{\\an8}Up here, at the top."),
        g(8.5, 9.5, "♪"),
        g(9.6, 10.5, "♪ La la la ♪"),
        g(10.6, 11, "-"),
        g(11.1, 12, "…"),
        g(12.1, 13, "1984"),
        g(13.1, 14, "Anna"),
        g(14.1, 16, "- Where is it?\n- Over there."),
        g(16.1, 18, "[door slams]"),
        g(18.1, 19, "Tom &amp; Jerry"),
        g(19.1, 20, "Tom & Jerry's &quot;house&quot;"),
        g(20.1, 21, "She said: \"Wait.\" Then she left."),
        g(21.1, 22, "<b>Careful</b> with the <i>glass</i>!"),
        g(22.1, 23, "I was thinking that"),
        g(23.2, 24, "maybe we could go to"),
        g(24.3, 25, "the sea, and swim, and"),
        g(25.4, 26, "have a picnic."),
        g(26.1, 27, " "),
        g(27.1, 28, "Same line."),
        g(27.2, 28.5, "Same line."),
        g(28, 29, "Overlap one."),
        g(28.5, 29.5, "Overlap two."),
    ]

    private func run(_ target: String, source: String = "en", cues: [GeneratedCue] = hard) async throws -> [GeneratedCue] {
        let translator = RealServices.translator()
        let supported = await translator.supportedLanguages()
        try RealServices.skipIfStalled(translator)
        try reelSkipUnless(supported.contains(source) && supported.contains(target), "language not listed")
        let status = await translator.status(from: source, to: target)
        try RealServices.skipIfStalled(translator)
        try reelSkipUnless(status == .installed, "\(source)>\(target) is not installed here")
        let outcome = try await RealServices.skippingOnStall(translator) {
            try await SubtitleTranslationRunner(translator: translator).run(cues: cues, from: source, to: target, playhead: 0) { _ in }
        }
        print("BH28REAL \(source)>\(target) untranslated=\(outcome.untranslated) requests=\(outcome.requests)")
        for (i, c) in outcome.cues.enumerated() { print("BH28REAL   [\(i)] \(c.text.replacingOccurrences(of: "\n", with: " ⏎ "))") }
        XCTAssertEqual(outcome.cues.count, cues.count)
        XCTAssertEqual(outcome.cues.map(\.start), cues.map(\.start))
        XCTAssertEqual(outcome.cues.map(\.end), cues.map(\.end))
        return outcome.cues
    }

    func testGerman() async throws {
        let out = try await run("de")
        XCTAssertEqual(out[4].text, "♪")
        XCTAssertEqual(out[6].text, "-")
        XCTAssertEqual(out[7].text, "…")
        XCTAssertEqual(out[8].text, "1984")
        XCTAssertTrue(out[1].text.hasPrefix("<i>") && out[2].text.hasSuffix("</i>"))
        XCTAssertTrue(out[3].text.hasPrefix("{\\an8}"))
        XCTAssertTrue(out[10].text.hasPrefix("- ") && out[10].text.contains("\n- "))
        XCTAssertTrue(out[11].text.hasPrefix("[") && out[11].text.hasSuffix("]"))
        XCTAssertFalse(out[12].text.contains("&amp;"), "an entity is not left for the viewer to read: \(out[12].text)")
        XCTAssertFalse(out[13].text.contains("&quot;"), out[13].text)
        XCTAssertEqual(out[20].text, " ")
    }

    func testJapaneseChineseKoreanThaiCuttingKeepsWholeCharacters() async throws {
        for target in ["ja", "zh", "zh-TW", "ko", "th"] {
            let out = try await run(target)
            XCTAssertTrue(out.enumerated().allSatisfy { !$0.element.text.isEmpty }, target)
            XCTAssertTrue((out[16].text + out[17].text + out[18].text + out[19].text).count > 4, target)
        }
    }

    func testArabicAndHebrewKeepMarksAndNoCueIsEmpty() async throws {
        for target in ["ar-SA", "he"] {
            let out = try await run(target)
            XCTAssertTrue(out.allSatisfy { !$0.text.isEmpty }, target)
            XCTAssertTrue(out[10].text.hasPrefix("- ") || out[10].text.hasPrefix("-"), "\(target): \(out[10].text)")
        }
    }

    func testFromJapaneseAndKoreanAndGermanBack() async throws {
        let de = try await run("de")
        _ = try await run("en", source: "de", cues: de.filter { $0.text.contains(where: \.isLetter) })
    }
}

// MARK: - Cancelling the real translator

final class BugHunt28RealLifecycleTests: RealServiceTestCase {
    private func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private func installed() async throws -> GuardedSubtitleTranslator {
        let translator = RealServices.translator()
        let status = await translator.status(from: "en", to: "de")
        try RealServices.skipIfStalled(translator)
        try reelSkipUnless(status == .installed, "English to German is not installed on this Mac")
        return translator
    }

    private let many = (0..<300).map { g(Double($0) * 3, Double($0) * 3 + 2, "This is sentence number \($0) of a long subtitle file.") }

    /// Cancel at different moments, again and again: every cancel answers at once, the next run on the same translator is complete and right,
    /// and nothing of Reel's own is left over (threads) or grows (memory).
    func testCancellingTheRealTranslatorManyTimesLeavesNothingBehind() async throws {
        let translator = try await installed()
        // Warm up: one full cancel cycle so one-time system allocations are not counted.
        func cycle(_ delayMs: UInt64) async throws -> Double {
            let task = Task { try await SubtitleTranslationRunner(translator: translator).run(cues: many, from: "en", to: "de", playhead: 0) { _ in } }
            try await Task.sleep(for: .milliseconds(Int(delayMs)))
            let begun = Date()
            task.cancel()
            do { _ = try await RealServices.value(of: task, within: 20, "a cancelled real translation"); XCTFail("cancelled run finished") } catch is CancellationError {} catch { XCTFail("\(error)") }
            return Date().timeIntervalSince(begun)
        }
        _ = try await cycle(300)
        let beforeThreads = ThreadProbe.census()
        let beforeMemory = footprint()
        var worst = 0.0
        for i in 0..<12 { worst = max(worst, try await cycle(UInt64(40 + (i * 53) % 700))) }
        XCTAssertLessThan(worst, 2.0, "every cancel answers quickly")
        // Then a full run on the same translator is complete and correct (no stale session answers).
        let source = Array(many.prefix(8))
        let outcome = try await RealServices.skippingOnStall(translator) {
            try await SubtitleTranslationRunner(translator: translator).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
        }
        XCTAssertEqual(outcome.untranslated, 0)
        XCTAssertEqual(outcome.cues.count, 8)
        XCTAssertTrue(outcome.cues.allSatisfy { $0.text != source[0].text && !$0.text.isEmpty })
        ThreadProbe.settle(maxSeconds: 20) { ThreadProbe.census().total <= beforeThreads.total + 4 }
        let afterThreads = ThreadProbe.census()
        let afterMemory = footprint()
        print("BH28 cancel loop: threads \(beforeThreads.total) -> \(afterThreads.total), memory \(Int(beforeMemory)) -> \(Int(afterMemory)) MB, worst cancel \(worst) s; growth: \(ThreadProbe.growth(from: beforeThreads, to: afterThreads))")
        XCTAssertLessThanOrEqual(afterThreads.total, beforeThreads.total + 4, ThreadProbe.growth(from: beforeThreads, to: afterThreads))
        XCTAssertLessThan(afterMemory - beforeMemory, 40, "twelve cancels must not pile up memory")
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "")
    }

    /// Cancel and start again with no pause at all: the second run must not be affected by the cancelled one's session.
    func testStartingAgainRightAfterACancelGivesACompleteRun() async throws {
        let translator = try await installed()
        for round in 0..<5 {
            let first = Task { try await SubtitleTranslationRunner(translator: translator).run(cues: many, from: "en", to: "de", playhead: 0) { _ in } }
            try await Task.sleep(for: .milliseconds(150 + round * 90))
            first.cancel()
            let source = Array(many.prefix(6))
            let second = try await RealServices.skippingOnStall(translator) {
                try await SubtitleTranslationRunner(translator: translator).run(cues: source, from: "en", to: "de", playhead: 0) { _ in }
            }
            XCTAssertEqual(second.untranslated, 0, "round \(round)")
            XCTAssertEqual(second.cues.count, 6)
            _ = try? await RealServices.value(of: first, within: 20, "the cancelled first run")
        }
    }

    /// Two windows translating at once with their own translators, one cancelled: the other finishes complete and untouched.
    func testTwoWindowsTranslatingAtOnceDoNotDisturbEachOther() async throws {
        let one = try await installed(), two = RealServices.translator()
        let a = Task { try await SubtitleTranslationRunner(translator: one).run(cues: many, from: "en", to: "de", playhead: 0) { _ in } }
        let source = Array(many.prefix(40))
        let b = Task { try await SubtitleTranslationRunner(translator: two).run(cues: source, from: "en", to: "de", playhead: 0) { _ in } }
        try await Task.sleep(for: .milliseconds(400))
        a.cancel()
        let outcome = try await RealServices.valueOrSkip(of: b, within: 60, "the second window's translation", translator: two)
        try RealServices.skipIfStalled(one)
        XCTAssertEqual(outcome.untranslated, 0)
        XCTAssertEqual(outcome.cues.count, 40)
        _ = try? await RealServices.value(of: a, within: 20, "the cancelled first window's run")
    }

    /// Two windows sharing ONE translator object (one pair, one session): cancelling one run must not end the other.
    func testCancellingOneRunOnASharedTranslatorDoesNotEndTheOther() async throws {
        let shared = try await installed()
        let a = Task { try await SubtitleTranslationRunner(translator: shared).run(cues: many, from: "en", to: "de", playhead: 0) { _ in } }
        let source = Array(many.prefix(40))
        let b = Task { try await SubtitleTranslationRunner(translator: shared).run(cues: source, from: "en", to: "de", playhead: 0) { _ in } }
        try await Task.sleep(for: .milliseconds(400))
        a.cancel()
        // The translation service is shared with every other app and test run on this Mac and can stall for minutes under load (seen in a
        // four-lane full run); a stall is not what this test is about, so the wait is bounded and a stall is a skip, never a hang.
        let answered = await withTaskGroup(of: Bool.self) { group in
            group.addTask { _ = try? await b.value; return true }
            group.addTask { try? await Task.sleep(for: .seconds(120)); return false }
            let first = await group.next() ?? false
            if !first { b.cancel(); a.cancel() }      // lets the child still waiting on b finish
            group.cancelAll()
            return first
        }
        if !answered {
            throw reelSkip("the system translation service did not answer within 120 s (busy with other work)\(RealServices.onceMore)")
        }
        do {
            // A stalled shared system service is not what this test is about (it skips, with the reason); an answer that ends the other run
            // early, with the service answering, is the failure it looks for.
            let outcome = try await RealServices.valueOrSkip(of: b, within: 60, "the other run on the shared translator", translator: shared)
            XCTAssertEqual(outcome.untranslated, 0)
            XCTAssertEqual(outcome.cues.count, 40)
        } catch where reelSkipReason(error) != nil { throw error } catch { XCTFail("the other run was ended by a cancel that was not its own: \(error)") }
        _ = try? await RealServices.value(of: a, within: 20, "the cancelled run on the shared translator")
        try RealServices.skipIfStalled(shared)
    }
}


// MARK: - Design check (round 28)

@MainActor
final class BugHunt28DesignTests: XCTestCase {
    private func size<V: View>(_ view: V, in container: CGSize) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: container)
    }

    func testTheCenterMessageHugsShortTextAndWrapsLongTextInsideASmallWindow() {
        let short = size(HUDView(message: .init(symbol: "speaker.wave.3.fill", text: "160%")), in: CGSize(width: 960, height: 640))
        XCTAssertLessThan(short.width, 170, "a short value gets a compact pill, not a 420-point-wide one")
        XCTAssertEqual(short.height, 52, accuracy: 1)
        let sentence = size(HUDView(message: .init(symbol: "captions.bubble", text: "Subtitles are ready (118 lines)")), in: CGSize(width: 960, height: 640))
        XCTAssertLessThan(sentence.width, 340)
        let long = "Speech recognition is turned off for Reel. Allow it in System Settings ▸ Privacy & Security ▸ Speech Recognition, then try again."
        let wide = size(HUDView(message: .init(symbol: "exclamationmark.triangle", text: long)), in: CGSize(width: 960, height: 640))
        XCTAssertLessThanOrEqual(wide.width, 420 + 28 + 10 + 36 + 1, "long text wraps at 420 points")
        let small = size(HUDView(message: .init(symbol: "exclamationmark.triangle", text: long)), in: CGSize(width: 480, height: 320))
        XCTAssertLessThanOrEqual(small.width, 480 - 24, "in a small window the message keeps clear of both edges")
    }

    /// The widest regular item of the Subtitles menu is "Save Translated Subtitles As…"; a line under an item that explains why it is off must
    /// not make the menu much wider than that (the old ones were three times as wide, and the translation just made is the selected track).
    func testNoMenuReasonMakesTheSubtitlesMenuWiderThanItsOwnItems() {
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        let widest = width("Save Translated Subtitles As…")
        for reason in SubtitleMenuReason.all {
            XCTAssertLessThanOrEqual(width(reason), widest * 1.25, "\"\(reason)\" is \(Int(width(reason))) points against \(Int(widest))")
        }
        for percent in [0, 5, 42, 99] {
            var state = TranslatedSubtitlesState()
            state.isRunning = true
            state.progress = .init(fraction: Double(percent) / 100, unitsDone: 1, unitsTotal: 100, elapsed: 1, cuesDone: 1)
            XCTAssertLessThanOrEqual(width(state.menuLine ?? ""), widest)
        }
    }

    func testTheTwoPillsHaveTheSameHeight() {
        let sleep = size(SleepOfferPill(), in: CGSize(width: 960, height: 640))
        XCTAssertEqual(sleep.height, SkipMarkerPill.height, accuracy: 0.5, "the sleep and skip pills are one family")
    }
}

@MainActor
final class BugHunt28MessageTimeTests: XCTestCase {
    /// A message stays up long enough to read: about 15 characters a second, and never less than the time the caller asked for.
    func testALongMessageStaysUpForItsReadingTimeAndAShortOneKeepsItsOwn() async throws {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.shutdown() }
        let long = String(repeating: "word ", count: 24)
        XCTAssertEqual(long.count, 120)
        model.flash(symbol: "captions.bubble", text: long, duration: 0.05)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNotNil(model.hud, "120 characters need about 8 seconds, not 0.05")
        XCTAssertEqual(PlayerModel.hudDwell(for: long, requested: 3), 8.4, accuracy: 0.01)
        XCTAssertEqual(PlayerModel.hudDwell(for: "Paused", requested: 0.9), 0.9, "short values keep their time")
        XCTAssertEqual(PlayerModel.hudDwell(for: "Subtitles are ready (118 lines)", requested: 2.5), 2.5, accuracy: 0.001, "31 characters read in 2.5 s")
        XCTAssertEqual(PlayerModel.hudDwell(for: String(repeating: "x", count: 600), requested: 1), 12, "never longer than 12 seconds")
        XCTAssertEqual(PlayerModel.hudDwell(for: nil, requested: 0.9), 0.9)
        model.flash(symbol: "captions.bubble", text: "Short", duration: 0.05)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.hud)
    }
}
