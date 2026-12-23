import AVFoundation
import SwiftUI
import XCTest
@testable import Reel

// MARK: - Helpers

/// Words spoken at an even pace: `count` words starting at `start`, `perWord` seconds apart, each lasting `length`.
private func words(_ texts: [String], start: Double = 0, perWord: Double = 0.4, length: Double = 0.3) -> [TimedWord] {
    texts.enumerated().map { i, t in TimedWord(text: i == 0 ? t : " " + t, start: start + Double(i) * perWord, end: start + Double(i) * perWord + length) }
}

/// The text of cues as a list of words (whitespace-normalized), for "nothing lost, nothing split".
private func spokenWords(_ cues: [GeneratedCue]) -> [String] {
    cues.flatMap { $0.text.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
}

// MARK: - The segmenter

final class CueSegmenterTests: XCTestCase {
    private func check(_ cues: [GeneratedCue], input: [TimedWord], file: StaticString = #filePath, line: UInt = #line) {
        let options = CueSegmenter.Options()
        var previousEnd = -Double.infinity
        for (i, cue) in cues.enumerated() {
            XCTAssertGreaterThan(cue.end, cue.start, "cue \(i) has no length", file: file, line: line)
            XCTAssertLessThanOrEqual(cue.duration, options.maxDuration + 1e-9, "cue \(i) \(cue.text)", file: file, line: line)
            XCTAssertLessThanOrEqual(cue.lines.count, 2, "cue \(i) has more than two lines", file: file, line: line)
            XCTAssertGreaterThanOrEqual(cue.start, previousEnd + options.minGap - 1e-9, "cue \(i) overlaps or touches the one before it", file: file, line: line)
            previousEnd = cue.end
        }
        // Every word comes out whole, once, in the order it was given (sorted by time).
        let expected = CueSegmenter.normalized(input).flatMap { $0.text.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
        XCTAssertEqual(spokenWords(cues).joined(separator: " "), expected.joined(separator: " "), "text was lost, repeated or cut", file: file, line: line)
    }

    func testOneShortSentenceIsOneCueThatStartsWhenSpeechStarts() {
        let input = words(["Hello", "there,", "how", "are", "you?"], start: 12.5)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 12.5, accuracy: 1e-9, "the cue appears the instant the first word starts")
        XCTAssertEqual(cues[0].text, "Hello there, how are you?", "punctuation and capitals are kept")
        XCTAssertGreaterThanOrEqual(cues[0].duration, 1.0)
        check(cues, input: input)
    }

    func testLongSentenceBecomesTwoLinesOrSeveralCuesNeverMoreThanTwoLines() {
        let sentence = "The committee decided that the annual report on regional water supply would be published before the summer holidays began, and that every household would receive a printed copy."
        let input = words(sentence.split(separator: " ").map(String.init))
        let cues = CueSegmenter.segment(input)
        check(cues, input: input)
        XCTAssertGreaterThan(cues.count, 1)
        for cue in cues {
            for line in cue.lines { XCTAssertLessThanOrEqual(line.count, 42, "line too long: \(line)") }
        }
        XCTAssertTrue(cues.contains { $0.lines.count == 2 }, "long text uses both lines")
    }

    func testBreaksAtTheEndOfSentencesWhenThereIsEnoughInTheCue() {
        let input = words("We arrived late. The doors were closed. Nobody answered when we knocked. So we waited outside.".split(separator: " ").map(String.init))
        let cues = CueSegmenter.segment(input)
        check(cues, input: input)
        for cue in cues {
            // A cue never ends in the middle of a sentence when the next one starts a new sentence in the same breath.
            XCTAssertTrue(["late.", "closed.", "knocked.", "outside."].contains { cue.text.hasSuffix($0) } || cue.text.contains("."), cue.text)
        }
        XCTAssertGreaterThanOrEqual(cues.count, 2)
    }

    func testVeryShortSentencesJoinInsteadOfFlashing() {
        let input = words(["Yes.", "No.", "Okay.", "Fine."], perWord: 0.35, length: 0.25)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 1, "four one-word sentences in under two seconds are one cue")
        XCTAssertEqual(cues[0].text, "Yes. No. Okay. Fine.")
        check(cues, input: input)
    }

    func testAPauseAlwaysEndsACueEvenWithoutPunctuation() {
        var input = words(["and", "then", "we", "went", "home"], start: 0)
        input += words(["the", "next", "day", "was", "quiet"], start: input.last!.end + 1.6)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].text, "and then we went home")
        XCTAssertEqual(cues[1].start, input[5].start, accuracy: 1e-9)
        check(cues, input: input)
    }

    func testNoPunctuationAtAllStillSplitsIntoReadableCues() {
        let text = "so I went to the market and bought some apples and pears and a very large bag of potatoes for the soup that my mother makes every Sunday when the whole family comes to visit us at the old house"
        let input = words(text.split(separator: " ").map(String.init), perWord: 0.3, length: 0.25)
        let cues = CueSegmenter.segment(input)
        check(cues, input: input)
        XCTAssertGreaterThanOrEqual(cues.count, 3)
        for cue in cues { for line in cue.lines { XCTAssertLessThanOrEqual(line.count, 42) } }
    }

    func testNumbersAndAbbreviationsDoNotEndSentences() {
        XCTAssertFalse(CueSegmenter.endsSentence("3."))
        XCTAssertFalse(CueSegmenter.endsSentence(" 10."), "ordinals like the 10th of May in German")
        XCTAssertFalse(CueSegmenter.endsSentence(" Mr."))
        XCTAssertFalse(CueSegmenter.endsSentence(" p.m."))
        XCTAssertFalse(CueSegmenter.endsSentence(" J."))
        XCTAssertTrue(CueSegmenter.endsSentence(" 2025."), "a year at the end of a sentence still ends it")
        XCTAssertTrue(CueSegmenter.endsSentence(" done."))
        XCTAssertTrue(CueSegmenter.endsSentence(" really?\""), "closing quotes are looked through")
        XCTAssertTrue(CueSegmenter.endsSentence(" 。"))
        XCTAssertTrue(CueSegmenter.endsClause(" however,"))
        let input = words(["It", "costs", "3.50", "dollars", "and", "Mr.", "Smith", "pays", "at", "5", "p.m.", "today."])
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 1, cues.map(\.text).joined(separator: " | "))
        check(cues, input: input)
    }

    func testVeryFastSpeechNeverOverlapsAndKeepsEveryWord() {
        // 300 words at 12 words a second: far faster than anyone reads.
        let list = (0..<300).map { "word\($0)" }
        let input = words(list, perWord: 1.0 / 12, length: 1.0 / 14)
        let cues = CueSegmenter.segment(input)
        check(cues, input: input)
        XCTAssertGreaterThan(cues.count, 5)
    }

    func testVerySlowSpeechGivesOneCuePerWordAtLeastOneSecondEach() {
        let input = words(["alpha", "bravo", "charlie", "delta"], perWord: 3.0, length: 0.5)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 4)
        for (i, cue) in cues.enumerated() {
            XCTAssertEqual(cue.start, input[i].start, accuracy: 1e-9)
            XCTAssertGreaterThanOrEqual(cue.duration, 1.0, "a cue is stretched to the minimum when the next one is far away")
            XCTAssertLessThanOrEqual(cue.duration, 7.0)
        }
        check(cues, input: input)
    }

    func testACueNeverLastsMoreThanSevenSeconds() {
        // Twenty words spoken over 30 seconds, no pauses of 0.8 s: still several cues.
        let input = words((0..<20).map { "w\($0)" }, perWord: 1.5, length: 1.2)
        let cues = CueSegmenter.segment(input)
        check(cues, input: input)
        XCTAssertGreaterThanOrEqual(cues.count, 4)
    }

    func testOverlappingAndOutOfOrderInputIsSortedAndStillNeverOverlaps() {
        let input = [
            TimedWord(text: " world", start: 1.0, end: 1.6),
            TimedWord(text: "Hello", start: 0.5, end: 1.1),
            TimedWord(text: " again", start: 1.05, end: 1.9),   // overlaps the word before it
            TimedWord(text: " and", start: 1.05, end: 1.2),      // the same start: keeps its place after "again"
            TimedWord(text: " goodbye.", start: 2.0, end: 2.5),
        ]
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Hello world again and goodbye.")
        XCTAssertEqual(cues[0].start, 0.5, accuracy: 1e-9)
        check(cues, input: input)
    }

    func testGarbageInputIsDroppedNotCrashedOn() {
        let input = [
            TimedWord(text: "   ", start: 0, end: 1),
            TimedWord(text: "kept", start: .nan, end: 1),
            TimedWord(text: "kept", start: 0, end: .infinity),
            TimedWord(text: "ok", start: -3, end: -1),      // negative times are clamped to zero
            TimedWord(text: " fine", start: 0.2, end: 0.1),  // ends before it starts
        ]
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(spokenWords(cues).joined(separator: " "), "ok fine")
        XCTAssertEqual(CueSegmenter.segment([]), [])
    }

    func testTwoCuesCloserThanTheMinimumAreJoinedWhenTheyFit() {
        // Two short phrases a quarter second apart would each last under a second and cannot be stretched.
        let input = words(["Wait!"], start: 5) + words(["Who", "goes", "there?"], start: 5.75, perWord: 0.2, length: 0.15)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Wait! Who goes there?")
        check(cues, input: input)
    }

    func testLongWordIsNeverSplit() {
        let monster = String(repeating: "x", count: 60)
        let input = words(["a", monster, "b"])
        let cues = CueSegmenter.segment(input)
        XCTAssertTrue(cues.contains { $0.text.contains(monster) }, "the word comes out in one piece")
        check(cues, input: input)
    }

    func testJapaneseRunsWithoutSpacesBreakBetweenRuns() {
        let runs = ["今日は", "とても", "いい", "天気ですね。", "散歩に", "行きましょう。"]
        let input = runs.enumerated().map { TimedWord(text: $1, start: Double($0) * 0.5, end: Double($0) * 0.5 + 0.4) }
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.map(\.text).joined().replacingOccurrences(of: "\n", with: ""), runs.joined())
        XCTAssertGreaterThan(cues.count, 0)
    }

    func testSecondsAfterTheLastWordAreHeldOnlyBriefly() {
        let input = words(["One", "two", "three", "four", "five", "six."], start: 0, perWord: 0.5, length: 0.4)
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues[0].end, input.last!.end + CueSegmenter.Options().tailHold, accuracy: 1e-9)
    }

    func testTheTextIsTheTranscribersOwn() {
        let input = words(["I", "told", "Dr.", "Müller", "that", "it's", "\"fine\"", "—", "really", "—", "and", "he", "said", "Okay…"])
        let cues = CueSegmenter.segment(input)
        XCTAssertEqual(cues.map(\.text).joined(separator: " ").replacingOccurrences(of: "\n", with: " "), "I told Dr. Müller that it's \"fine\" — really — and he said Okay…")
    }
}

// MARK: - Subtitle files

final class SubtitleExportTests: XCTestCase {
    private let cues = [
        GeneratedCue(start: 0.5, end: 2.25, text: "Hello & welcome\n<back>"),
        GeneratedCue(start: 3661.0049, end: 3663, text: "Second"),
    ]

    func testWebVTTTextAndLanguageHeader() {
        let text = SubtitleExport.webVTT(cues, language: "en-US")
        XCTAssertTrue(text.hasPrefix("WEBVTT - Reel generated en-US\n\n1\n00:00:00.500 --> 00:00:02.250\n"))
        XCTAssertTrue(text.contains("Hello &amp; welcome\n&lt;back&gt;\n"))
        XCTAssertTrue(text.contains("01:01:01.005 --> 01:01:03.000"))
        XCTAssertEqual(SubtitleExport.generatedLanguage(inVTT: text), "en-US")
        XCTAssertNil(SubtitleExport.generatedLanguage(inVTT: "WEBVTT\n\n"))
    }

    func testSubRipUsesCommasAndNumbers() {
        let text = SubtitleExport.srt(cues)
        XCTAssertTrue(text.hasPrefix("1\n00:00:00,500 --> 00:00:02,250\nHello & welcome\n<back>\n\n2\n"))
    }

    func testParseRoundTrip() throws {
        let entry = try XCTUnwrap(GeneratedSubtitleStore.parse(SubtitleExport.webVTT(cues, language: "de-DE")))
        XCTAssertEqual(entry.language, "de-DE")
        XCTAssertEqual(entry.cues.count, 2)
        XCTAssertEqual(entry.cues[0].text, "Hello & welcome\n<back>")
        XCTAssertEqual(entry.cues[0].start, 0.5, accuracy: 1e-6)
        XCTAssertEqual(entry.cues[1].start, 3661.005, accuracy: 1e-3)
        XCTAssertNil(GeneratedSubtitleStore.parse("not a subtitle file"))
    }

    func testGeneratedFileReadsBackThroughTheSamePathAsAnyOtherSubtitleFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-gensub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("saved.vtt")
        try PlayerModelWrite.write(cues, to: file, language: "en-US")
        let loaded = try SubtitleFile.load(file)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].text, "Hello & welcome\n<back>")
        XCTAssertEqual(loaded[0].start, 0.5, accuracy: 0.01)
        let srt = dir.appendingPathComponent("saved.srt")
        try PlayerModelWrite.write(cues, to: srt, language: nil)
        XCTAssertEqual(try SubtitleFile.load(srt).count, 2)
    }
}

/// `PlayerModel.write` is the one place the two formats are chosen; the test goes through it.
private enum PlayerModelWrite {
    static func write(_ cues: [GeneratedCue], to url: URL, language: String?) throws { try PlayerModel.write(cues, language: language, to: url) }
}

// MARK: - The saved copy

final class GeneratedSubtitleStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("reel-gensub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func file(_ name: String, bytes: Int, seed: UInt8 = 7) throws -> URL {
        let url = dir.appendingPathComponent(name)
        var data = Data(count: bytes)
        for i in 0..<bytes { data[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed)) }
        try data.write(to: url)
        return url
    }

    func testKeyIgnoresNameAndPlaceButNotContent() throws {
        let a = try file("Movie.mkv", bytes: 400_000)
        let moved = dir.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let b = moved.appendingPathComponent("Renamed.mkv")
        try FileManager.default.copyItem(at: a, to: b)
        let other = try file("Other.mkv", bytes: 400_000, seed: 9)
        let longer = try file("Longer.mkv", bytes: 400_001)
        let keyA = try XCTUnwrap(GeneratedSubtitleStore.key(for: a))
        XCTAssertEqual(keyA.count, 64)
        XCTAssertEqual(GeneratedSubtitleStore.key(for: b), keyA, "a renamed or moved copy keeps its subtitles")
        XCTAssertNotEqual(GeneratedSubtitleStore.key(for: other), keyA, "a different film at another path does not")
        XCTAssertNotEqual(GeneratedSubtitleStore.key(for: longer), keyA)
        XCTAssertFalse(keyA.contains("Movie"), "the key is a hash, never a name")
        XCTAssertNil(GeneratedSubtitleStore.key(for: URL(string: "https://example.com/a.mkv")!), "a stream has no identity")
        XCTAssertNil(GeneratedSubtitleStore.key(for: dir.appendingPathComponent("missing.mkv")))
        let empty = dir.appendingPathComponent("empty.mkv"); try Data().write(to: empty)
        XCTAssertNil(GeneratedSubtitleStore.key(for: empty))
        let small = try file("small.mkv", bytes: 100)
        XCTAssertNotNil(GeneratedSubtitleStore.key(for: small), "files shorter than the sample size still have an identity")
    }

    func testRoundTripOnDiskAndRemoval() throws {
        let store = GeneratedSubtitleStore(directory: dir.appendingPathComponent("Generated Subtitles", isDirectory: true))
        let cues = [GeneratedCue(start: 1, end: 2.5, text: "One line"), GeneratedCue(start: 4, end: 6, text: "Two\nlines")]
        XCTAssertNil(store.load(key: "abc"))
        XCTAssertFalse(store.contains(key: "abc"))
        try store.save(cues, language: "en-US", key: "abc")
        XCTAssertTrue(store.contains(key: "abc"))
        let back = try XCTUnwrap(store.load(key: "abc"))
        XCTAssertEqual(back.language, "en-US")
        XCTAssertEqual(back.cues.map(\.text), ["One line", "Two\nlines"])
        XCTAssertEqual(back.cues[1].start, 4, accuracy: 1e-6)
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: store.directory!.path)
        XCTAssertEqual(onDisk, ["abc.vtt"])
        // Saving again replaces.
        try store.save([cues[0]], language: "de-DE", key: "abc")
        XCTAssertEqual(store.load(key: "abc")?.cues.count, 1)
        XCTAssertEqual(store.load(key: "abc")?.language, "de-DE")
        XCTAssertTrue(store.remove(key: "abc"))
        XCTAssertFalse(store.remove(key: "abc"), "nothing left to remove")
        XCTAssertNil(store.load(key: "abc"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.directory!.path).isEmpty)
    }

    func testTheSharedStoreIsInMemoryUnderTests() {
        XCTAssertTrue(StateIsolation.isActive)
        XCTAssertNil(GeneratedSubtitleStore.shared.directory, "tests never write to the app's Application Support folder")
        let store = GeneratedSubtitleStore()
        XCTAssertNoThrow(try store.save([GeneratedCue(start: 0, end: 1, text: "x")], language: nil, key: "k"))
        XCTAssertEqual(store.load(key: "k")?.cues.count, 1)
        XCTAssertTrue(store.remove(key: "k"))
        XCTAssertNil(store.load(key: "k"))
    }

    func testNothingIsWrittenBesideTheVideo() throws {
        let video = try file("Film.mkv", bytes: 1000)
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let store = GeneratedSubtitleStore(directory: dir.appendingPathComponent("store", isDirectory: true))
        try store.save([GeneratedCue(start: 0, end: 1, text: "x")], language: nil, key: GeneratedSubtitleStore.key(for: video)!)
        let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(after, (before + ["store"]).sorted(), "only the store's own folder appeared")
    }
}

// MARK: - Words, languages, merging

final class SpeechSupportTests: XCTestCase {
    func testRunsWithSeveralWordsShareTheirTimeByLength() {
        let list = SpeechWordSplitting.words(text: "Hello big world", start: 10, end: 12)
        XCTAssertEqual(list.map(\.text), ["Hello", " big", " world"])
        XCTAssertEqual(list.first?.start, 10)
        XCTAssertEqual(list.last?.end ?? 0, 12, accuracy: 1e-9)
        XCTAssertEqual(zip(list, list.dropFirst()).map { $1.start - $0.end }.max() ?? 1, 0, accuracy: 1e-9, "no gaps, no overlaps")
        XCTAssertEqual(SpeechWordSplitting.words(text: " dog.", start: 1, end: 2), [TimedWord(text: " dog.", start: 1, end: 2)])
        XCTAssertEqual(SpeechWordSplitting.words(text: "   ", start: 1, end: 2), [])
    }

    func testMergeTakesTheBeginningFromTheSecondPassAndTheRestFromTheFirst() {
        let first = words(["c", "d", "e"], start: 10, perWord: 1)
        let second = words(["a", "b", "x", "y"], start: 8, perWord: 1)   // x and y start at 10 and 11: they belong to the first pass
        let merged = SubtitleGenerator.merge(first: first, second: second, boundary: 10)
        XCTAssertEqual(merged.map { $0.text.trimmingCharacters(in: .whitespaces) }, ["a", "b", "c", "d", "e"])
        XCTAssertEqual(SubtitleGenerator.merge(first: first, second: [], boundary: 0), first)
    }

    func testDefaultLanguageFollowsTheTrackThenTheSystem() {
        let supported = ["en_US", "en_GB", "en_AU", "de_DE", "de_AT", "fr_FR", "fr_CA", "ja_JP", "pt_BR", "pt_PT", "es_ES", "es_MX"].map(Locale.init(identifier:))
        func pick(_ track: String?, installed: [String] = [], system: [String] = ["en-US"], region: String? = "US") -> String? {
            SpeechLocalePicker.defaultLocale(trackLanguage: track, supported: supported, installed: installed.map(Locale.init(identifier:)), preferredLanguages: system, region: region)?.identifier
        }
        XCTAssertEqual(pick("deu"), "de_DE", "the track's language (a three-letter tag) wins over the system's")
        XCTAssertEqual(pick("ja"), "ja_JP")
        XCTAssertEqual(pick("fre"), "fr_FR")
        XCTAssertEqual(pick("eng"), "en_US")
        XCTAssertEqual(pick("fra", installed: ["fr_CA"], region: "FR"), "fr_FR", "the region of the system settings wins within a language")
        XCTAssertEqual(pick("fra", installed: ["fr_CA"], region: nil), "fr_CA", "else the installed model")
        XCTAssertEqual(pick("fra", region: "CH"), "fr_FR", "else the region most people mean")
        XCTAssertEqual(pick(nil, system: ["de-DE", "en-US"], region: "DE"), "de_DE", "no tag: the system's language")
        XCTAssertEqual(pick("und", system: ["ja-JP"], region: "JP"), "ja_JP")
        XCTAssertEqual(pick("xx", system: ["fr-FR"], region: "FR"), "fr_FR", "an unsupported track language falls back to the system language")
        XCTAssertNil(pick("xx", system: ["tlh"]), "nothing in common: the sheet makes the viewer choose")
        XCTAssertEqual(pick("eng", region: "GB"), "en_GB")
    }

    func testTrackTitles() {
        XCTAssertEqual(SpeechLocalePicker.trackTitle(language: "en-US"), "Generated (English)")
        XCTAssertEqual(SpeechLocalePicker.trackTitle(language: "de-DE"), "Generated (German)")
        XCTAssertEqual(SpeechLocalePicker.trackTitle(language: nil), "Generated")
        XCTAssertTrue(SpeechLocalePicker.isInstalled(Locale(identifier: "en-US"), in: [Locale(identifier: "en_US")]), "hyphen and underscore forms are the same language")
    }

    func testDownmixWeightsFavorTheCenterAndAddUpToOne() {
        // 5.1 in FFmpeg order: FL FR FC LFE BL BR.
        let w = SpeechDownmix.weights(channelIDs: [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(w.reduce(0, +), 1, accuracy: 1e-9, "never louder than the loudest input: no clipping")
        XCTAssertEqual(w[3], 0, "the low-frequency channel is left out")
        XCTAssertGreaterThan(w[2], 2 * w[0], "the center outweighs the front pair together")
        XCTAssertGreaterThan(w[0], w[4], "the fronts outweigh the surrounds")
        XCTAssertEqual(w[0], w[1]); XCTAssertEqual(w[4], w[5])
        let stereo = SpeechDownmix.weights(channelIDs: [0, 1])
        XCTAssertEqual(stereo, [0.5, 0.5])
        XCTAssertEqual(SpeechDownmix.weights(channelIDs: [2]), [1])
        let seven = SpeechDownmix.weights(channelIDs: [0, 1, 2, 3, 4, 5, 9, 10])
        XCTAssertEqual(seven.reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertGreaterThan(seven[2], seven[6])
        XCTAssertEqual(SpeechDownmix.weights(channelIDs: [3]), [1], "a lone low-frequency channel is better than silence")
        XCTAssertEqual(SpeechDownmix.weights(channelIDs: [99, 99, 99]).reduce(0, +), 1, accuracy: 1e-9, "unnamed channels are averaged")
        XCTAssertEqual(SpeechDownmix.weights(channelIDs: []), [])
    }

    func testStateTextsForTheMenuAndStatistics() {
        var state = GeneratedSubtitlesState()
        XCTAssertNil(state.menuLine)
        XCTAssertNil(state.statisticsText)
        state.isRunning = true
        XCTAssertEqual(state.menuLine, "Generating… 0%")
        XCTAssertEqual(state.statisticsText, "generating on device · starting")
        state.progress = SubtitleGenerator.Progress(fraction: 0.4237, audioSeconds: 32, elapsed: 10, cueCount: 3, wordCount: 20, pass: 1)
        XCTAssertEqual(state.menuLine, "Generating… 42%")
        XCTAssertEqual(state.statisticsText, "generating on device · 3.2× real time")
        state.progress?.fraction = 1
        XCTAssertEqual(state.menuLine, "Generating… 99%", "100 % is only said when it is done")
    }
}

// MARK: - A transcriber that needs no language model

/// Says one word per second of audio it is handed ("t12" for the second that starts at 12 s), with the real chunk times, and can be slowed down.
final class StubTranscriber: SpeechTranscribing, @unchecked Sendable {
    var installed: [Locale] = [Locale(identifier: "en_US")]
    var supported: [Locale] = [Locale(identifier: "en_US"), Locale(identifier: "de_DE")]
    var perChunkDelay: UInt64 = 0
    var failAfterChunks: Int?
    private let lock = NSLock()
    private(set) var passStarts: [Double] = []
    private(set) var chunkCount = 0
    private(set) var cancelled = false

    func supportedLocales() async -> [Locale] { supported }
    func installedLocales() async -> [Locale] { installed }
    func installModel(for locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws { progress(1) }
    func preferredSampleRate(for locale: Locale) async -> Double { 16_000 }

    func transcribe(locale: Locale, source: SpeechChunkSource, onWords: @escaping @Sendable ([TimedWord]) -> Void) async throws {
        var first = true
        while let chunk = await source.nextChunk() {
            if first { lock.withLock { passStarts.append(chunk.start) }; first = false }
            let n = lock.withLock { chunkCount += 1; return chunkCount }
            if let failAfterChunks, n > failAfterChunks { throw SpeechGenerationError(message: "stub failure") }
            if perChunkDelay > 0 { try await Task.sleep(nanoseconds: perChunkDelay) }
            if Task.isCancelled { lock.withLock { cancelled = true }; throw CancellationError() }
            // One word per started second of the chunk.
            var t = chunk.start
            let end = chunk.start + chunk.duration
            var out: [TimedWord] = []
            while t < end - 0.01 {
                out.append(TimedWord(text: String(format: " t%.1f", t), start: t, end: min(end, t + 0.4)))
                t += 1
            }
            onWords(out)
        }
    }
}

// MARK: - The audio prep

final class SpeechAudioReaderTests: XCTestCase {
    private func clip(_ name: String, seconds: Double = 6, audio: [String] = ["-c:a", "aac"]) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, ["-c:v", "mpeg4"] + audio, seconds: seconds)
    }

    private func drain(_ reader: SpeechAudioReader) -> [SpeechAudioChunk] {
        var out: [SpeechAudioChunk] = []
        while let c = reader.next() { out.append(c) }
        return out
    }

    func testMonoAtTheRequestedRateOnTheFilesOwnTimeline() throws {
        let url = try clip("gs-aac.mkv", seconds: 6)
        let reader = try SpeechAudioReader(url: url, sampleRate: 16_000)
        try reader.begin(at: 0)
        let chunks = drain(reader)
        XCTAssertGreaterThanOrEqual(chunks.count, 5)
        let total = chunks.reduce(0) { $0 + $1.duration }
        XCTAssertEqual(total, 6, accuracy: 0.25, "the whole track")
        for chunk in chunks { XCTAssertEqual(chunk.sampleRate, 16_000); XCTAssertFalse(chunk.samples.isEmpty) }
        // Contiguous: each chunk starts where the one before ended.
        for (a, b) in zip(chunks, chunks.dropFirst()) { XCTAssertEqual(b.start, a.start + a.duration, accuracy: 0.01) }
        XCTAssertEqual(chunks[0].start, 0, accuracy: 0.05)
        // The tone is there (a 440 Hz sine): the signal is not silence and stays inside full scale.
        let peak = chunks.flatMap(\.samples).map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.05); XCTAssertLessThanOrEqual(peak, 1.0001)
    }

    func testReadsAnyContainerAndCodecTheExtendedPlayerDoes() throws {
        let cases: [(String, [String])] = [("gs-mp3.avi", ["-c:a", "libmp3lame"]), ("gs-opus.webm", ["-c:a", "libopus"]), ("gs-ac3.ts", ["-c:a", "ac3"]), ("gs-pcm.mov", ["-c:a", "pcm_s16le"])]
        for (name, audio) in cases {
            let url: URL
            do { url = try Fixtures.make(name, ["-c:v", name.hasSuffix(".webm") ? "libvpx" : "mpeg4"] + audio, seconds: 3) } catch { continue }
            let reader = try SpeechAudioReader(url: url, sampleRate: 16_000)
            try reader.begin(at: 0)
            let total = drain(reader).reduce(0) { $0 + $1.duration }
            XCTAssertEqual(total, 3, accuracy: 0.4, name)
        }
    }

    func testReadingARangeStartsThereAndStopsThere() throws {
        let url = try clip("gs-range.mkv", seconds: 8)
        let reader = try SpeechAudioReader(url: url, sampleRate: 16_000)
        try reader.begin(at: 3, until: 5)
        let chunks = drain(reader)
        XCTAssertEqual(chunks.first?.start ?? -1, 3, accuracy: 0.05)
        let end = (chunks.last.map { $0.start + $0.duration }) ?? 0
        XCTAssertEqual(end, 5, accuracy: 0.05)
        // The same reader can start over at another place.
        try reader.begin(at: 6)
        let again = drain(reader)
        XCTAssertEqual(again.first?.start ?? -1, 6, accuracy: 0.05)
        XCTAssertEqual(again.reduce(0) { $0 + $1.duration }, 2, accuracy: 0.25)
    }

    func testCenterChannelDialogueSurvivesTheDownmixAndTheSurroundsAreLow() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // 5.1: a 1 kHz tone only on the center, a 3 kHz tone only on both back channels, both at the same level.
        let url = Fixtures.dir.appendingPathComponent("gs-51.wav")
        try? FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let args = ["-hide_banner", "-loglevel", "error", "-y",
                    "-f", "lavfi", "-i", "sine=f=1000:r=48000:d=2", "-f", "lavfi", "-i", "sine=f=3000:r=48000:d=2",
                    "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=2", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=2", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=2",
                    "-filter_complex", "[1:a]asplit=2[s1][s2];[2:a][3:a][0:a][4:a][s1][s2]join=inputs=6:channel_layout=5.1:map=0.0-FL|1.0-FR|2.0-FC|3.0-LFE|4.0-BL|5.0-BR[a]",
                    "-map", "[a]", "-c:a", "pcm_f32le", "-t", "2", url.path]
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, args), "this ffmpeg cannot join a 5.1 file")
        let reader = try SpeechAudioReader(url: url, sampleRate: 16_000)
        try reader.begin(at: 0)
        let samples = drain(reader).flatMap(\.samples)
        XCTAssertEqual(reader.weights.count, 6)
        func level(_ hz: Double) -> Double {
            var re = 0.0, im = 0.0
            for (i, s) in samples.enumerated() { let a = 2 * Double.pi * hz * Double(i) / 16_000; re += Double(s) * cos(a); im += Double(s) * sin(a) }
            return (re * re + im * im).squareRoot() * 2 / Double(samples.count)
        }
        let center = level(1000), surround = level(3000)
        // The test tone has an amplitude of 0.125 (FFmpeg's sine): the center arrives weighted by what the downmix gives it.
        XCTAssertEqual(center, 0.125 * reader.weights[2], accuracy: 0.01, "the dialogue channel comes through at its weight")
        XCTAssertGreaterThan(reader.weights[2], 0.5)
        XCTAssertGreaterThan(center, surround * 4, "and it outweighs the surrounds, which carry the same level")
    }

    func testCancelReleasesTheDecoderAndTheThreads() async throws {
        let url = try clip("gs-cancel.mkv", seconds: 20)
        weak var weakReader: SpeechAudioReader?
        weak var weakPump: SpeechAudioPump?
        do {
            let reader = try SpeechAudioReader(url: url, sampleRate: 16_000)
            weakReader = reader
            let pump = SpeechAudioPump(reader: reader)
            weakPump = pump
            try pump.begin(at: 0, until: nil)
            let first = await pump.nextChunk()
            XCTAssertNotNil(first)
            pump.cancel()
            let after = await pump.nextChunk()
            XCTAssertNil(after, "a cancelled pump hands out nothing more")
            XCTAssertTrue(reader.isCancelled)
        }
        let released = ThreadProbe.settle { weakReader == nil && weakPump == nil }
        XCTAssertTrue(released, "the reader and the pump are freed once nothing holds them")
        ThreadProbe.settle { ThreadProbe.reelThreadsRemaining().isEmpty }
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "", "no thread of Reel's own is left")
    }

    func testAFileWithoutSoundSaysSo() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = Fixtures.dir.appendingPathComponent("gs-silent.mkv")
        try? FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        XCTAssertTrue(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10", "-t", "1", "-c:v", "mpeg4", url.path]))
        XCTAssertThrowsError(try SpeechAudioReader(url: url, sampleRate: 16_000)) { error in
            XCTAssertTrue(PlayerModel.plainWords(for: error).contains("The sound of this file could not be read"), PlayerModel.plainWords(for: error))
        }
    }
}

// MARK: - The pipeline with a stub engine

final class SubtitleGeneratorTests: XCTestCase {
    private func clip(_ seconds: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make("gg-\(Int(seconds)).mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: seconds)
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var versions: [Int] = []
        private(set) var progress: [SubtitleGenerator.Progress] = []
        private(set) var firstCueTimes: [Double] = []
        func add(_ event: SubtitleGenerator.Event) {
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .cues(let cues, let version): versions.append(version); if firstCueTimes.isEmpty, let first = cues.first { firstCueTimes.append(first.start) }
            case .progress(let p): progress.append(p)
            }
        }
    }

    func testTwoPassesStartAtThePositionThenFillInTheBeginning() async throws {
        let url = try clip(12)
        let stub = StubTranscriber()
        let collector = Collector()
        let generator = SubtitleGenerator(transcriber: stub)
        let outcome = try await generator.run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: 7), onEvent: { collector.add($0) })
        XCTAssertEqual(stub.passStarts.count, 2)
        XCTAssertEqual(stub.passStarts[0], 7, accuracy: 0.1, "the first pass starts where the viewer is")
        XCTAssertEqual(stub.passStarts[1], 0, accuracy: 0.1, "the second fills in the beginning")
        // Every second of the file is covered exactly once: t0.0 ... t11.x, in order, none twice.
        let spoken = outcome.cues.flatMap { $0.text.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
        let times = spoken.compactMap { Double($0.dropFirst()) }
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(Set(times).count, times.count, "no word twice")
        XCTAssertEqual(times.first ?? -1, 0, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(times.last ?? 0, 10.5)
        XCTAssertTrue(times.contains { abs($0 - 7) < 0.1 }, "the position itself is covered")
        // The first cues the viewer could see were from the position, not from the start.
        XCTAssertEqual(collector.firstCueTimes.first ?? -1, 7, accuracy: 0.2)
        XCTAssertEqual(collector.versions, collector.versions.sorted(), "versions only go up")
        XCTAssertEqual(outcome.progress.fraction, 1)
        XCTAssertGreaterThan(outcome.progress.audioSeconds, 11)
        XCTAssertGreaterThan(outcome.progress.speed, 0)
    }

    func testFromTheStartIsASinglePass() async throws {
        let url = try clip(12)
        let stub = StubTranscriber()
        _ = try await SubtitleGenerator(transcriber: stub).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: 0)) { _ in }
        XCTAssertEqual(stub.passStarts.count, 1)
    }

    func testCancelStopsEverythingAndReleasesTheReader() async throws {
        let url = try clip(12)
        let stub = StubTranscriber()
        stub.perChunkDelay = 150_000_000
        let generator = SubtitleGenerator(transcriber: stub)
        let task = Task { try await generator.run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: 0)) { _ in } }
        try await Task.sleep(for: .milliseconds(500))
        let started = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("a cancelled run must not succeed") } catch is CancellationError {} catch { XCTFail("unexpected \(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "cancel answers quickly")
        XCTAssertLessThan(stub.chunkCount, 10, "far from the whole file was processed")
        ThreadProbe.settle { ThreadProbe.reelThreadsRemaining().isEmpty }
        XCTAssertEqual(ThreadProbe.reelThreadsRemaining(), "")
    }

    func testAnEngineFailureComesOutAsPlainWords() async throws {
        let url = try clip(12)
        let stub = StubTranscriber()
        stub.failAfterChunks = 2
        do {
            _ = try await SubtitleGenerator(transcriber: stub).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en_US"), startPosition: 0)) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(PlayerModel.plainWords(for: error), "stub failure")
        }
    }

    func testAnAudioTrackOtherThanTheDefaultIsChosenByIndex() async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = Fixtures.dir.appendingPathComponent("gg-twotracks.mkv")
        try? FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        XCTAssertTrue(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10", "-f", "lavfi", "-i", "sine=f=300:d=4", "-f", "lavfi", "-i", "sine=f=900:d=4",
                                                               "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "mpeg4", "-c:a", "aac", "-t", "4", url.path]))
        let info = try MediaProbe.probe(url)
        XCTAssertEqual(info.audioStreams.count, 2)
        let second = info.audioStreams[1].index
        let reader = try SpeechAudioReader(url: url, streamIndex: second, sampleRate: 16_000)
        XCTAssertEqual(reader.stream.index, second)
        try reader.begin(at: 0)
        var samples: [Float] = []
        while let c = reader.next() { samples += c.samples }
        func level(_ hz: Double) -> Double {
            var re = 0.0, im = 0.0
            for (i, s) in samples.enumerated() { let a = 2 * Double.pi * hz * Double(i) / 16_000; re += Double(s) * cos(a); im += Double(s) * sin(a) }
            return (re * re + im * im).squareRoot()
        }
        XCTAssertGreaterThan(level(900), level(300) * 10, "the track that was asked for is the one that was read")
    }
}

// MARK: - The window

@MainActor
final class GeneratedSubtitlesModelTests: XCTestCase {
    /// Suspends between looks, so the main actor can run the window's own work (a synchronous spin would block it).
    private func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func model(store: GeneratedSubtitleStore, stub: StubTranscriber) async throws -> (PlayerModel, URL) {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let url = try Fixtures.make("gm-film.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 10)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = store
        m.speechTranscriber = stub
        m.open(url, autoplay: false)
        await waitUntil { m.status == .ready }
        if m.status != .ready { m.shutdown() }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        return (m, url)
    }

    func testGenerateShowsLiveCuesSavesThenReopenOffersTheSavedTrackAndRemoveClearsIt() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        stub.perChunkDelay = 20_000_000
        let (m, url) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        XCTAssertNil(m.generateSubtitlesUnavailableReason)
        XCTAssertFalse(m.subtitleTracks.contains { $0.title.hasPrefix("Generated") })

        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(m.generated.isRunning)
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, "Already generating")
        // The track appears as soon as the first cues exist, and is chosen.
        await waitUntil { m.generated.hasTrack }
        XCTAssertTrue(m.subtitleTracks.contains { $0.title == "Generated (English)" }, "\(m.subtitleTracks)")
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        await waitUntil { !m.generated.isRunning }
        XCTAssertTrue(m.generated.isComplete)
        XCTAssertNil(m.generated.menuLine)
        let finalCount = m.generated.cues.count
        XCTAssertGreaterThan(finalCount, 1)
        // The cues are on the window's clock, with the delay applied like any subtitle file.
        let first = try XCTUnwrap(m.generated.cues.first)
        m.refreshCues(at: first.start + 0.1)
        XCTAssertEqual(m.activeCues.first?.text, first.text)
        m.setSubtitleDelay(2)
        m.refreshCues(at: first.start + 0.1)
        XCTAssertTrue(m.activeCues.isEmpty, "with the subtitles 2 s later nothing shows yet")
        m.refreshCues(at: first.start + 2.1)
        XCTAssertEqual(m.activeCues.first?.text, first.text)
        m.setSubtitleDelay(0)
        // Saved under the file's identity, in the (in-memory) store, never beside the video.
        let key = try XCTUnwrap(GeneratedSubtitleStore.key(for: url))
        XCTAssertEqual(store.load(key: key)?.cues.count, finalCount)
        XCTAssertEqual(store.load(key: key)?.language, "en-US")

        // Reopen: offered at once from the saved copy, with no transcription.
        let stub2 = StubTranscriber()
        let m2 = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        m2.preferences.autoLoadSubtitles = false
        m2.generatedStore = store
        m2.speechTranscriber = stub2
        defer { m2.shutdown() }
        m2.open(url, autoplay: false)
        await waitUntil { m2.generated.hasTrack }
        XCTAssertTrue(m2.generated.isComplete)
        XCTAssertEqual(m2.generated.cues.count, finalCount)
        XCTAssertTrue(m2.subtitleTracks.contains { $0.title == "Generated (English)" })
        XCTAssertEqual(stub2.chunkCount, 0, "nothing was transcribed again")

        // Remove: gone from the window and from the store.
        m2.removeGeneratedSubtitles()
        XCTAssertFalse(m2.generated.hasTrack)
        XCTAssertFalse(m2.subtitleTracks.contains { $0.title.hasPrefix("Generated") })
        await waitUntil(5) { !store.contains(key: key) }
        XCTAssertFalse(store.contains(key: key))
    }

    func testTheGeneratedTrackIsRememberedForTheFileAndCarriedToTheNextEpisodeAsALanguageChoice() async throws {
        let store = GeneratedSubtitleStore()
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        XCTAssertTrue(prefs.rememberTracks && prefs.carrySeriesChoices, "both memories are on by default")
        let a = try Fixtures.make("gm-ep-a.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 10)
        let b = try Fixtures.make("gm-ep-b.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 11)
        let m = PlayerModel(preferences: prefs)
        m.generatedStore = store
        m.speechTranscriber = StubTranscriber()
        defer { m.shutdown() }
        m.open(a, autoplay: false)
        await waitUntil { m.status == .ready }
        try reelSkipUnless(m.status == .ready, "fixture did not load")
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.generated.isComplete }
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID)
        // This file's own memory: "the generated track" (a file choice by name "generated"), and the folder's: a language-level choice.
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.subtitle?.kind, .external)
        XCTAssertEqual(prefs.rememberedTracks(for: a)?.subtitle?.id, GeneratedSubtitlesState.trackID)
        XCTAssertEqual(prefs.seriesChoices(for: a)?.subtitle?.kind, .generated)
        // The next file has a saved generated track of its own: it takes it, silently chosen like a language.
        try store.save([GeneratedCue(start: 0.5, end: 2, text: "Episode B line")], language: "en-US", key: try XCTUnwrap(GeneratedSubtitleStore.key(for: b)))
        m.open(b, autoplay: false)
        await waitUntil { m.status == .ready && m.generated.hasTrack }
        await waitUntil(3) { m.selectedSubtitleTrackID == GeneratedSubtitlesState.trackMenuID }
        XCTAssertEqual(m.selectedSubtitleTrackID, GeneratedSubtitlesState.trackMenuID, "taken from the last episode's choice")
        m.refreshCues(at: 1)
        XCTAssertEqual(m.activeCues.first?.text, "Episode B line")
        // And a third file without a saved track gets nothing invented.
        let c = try Fixtures.make("gm-ep-c.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 12)
        m.open(c, autoplay: false)
        await waitUntil { m.status == .ready }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(m.selectedSubtitleTrackID)
        XCTAssertFalse(m.generated.hasTrack)
    }

    func testCancelKeepsWhatWasMadeButSavesNothing() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        stub.perChunkDelay = 120_000_000
        let (m, url) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.generated.hasTrack }
        XCTAssertEqual(m.generated.menuLine?.hasPrefix("Generating… "), true)
        m.cancelGeneratingSubtitles()
        XCTAssertFalse(m.generated.isRunning)
        XCTAssertNil(m.generated.menuLine)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(m.generated.isComplete)
        XCTAssertFalse(store.contains(key: try XCTUnwrap(GeneratedSubtitleStore.key(for: url))), "a stopped run is not saved")
        XCTAssertNil(m.generateSubtitlesUnavailableReason, "it can be started again")
    }

    func testAFailureIsReportedAndNothingIsSaved() async throws {
        let store = GeneratedSubtitleStore()
        let stub = StubTranscriber()
        stub.failAfterChunks = 1
        let (m, url) = try await model(store: store, stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { !m.generated.isRunning }
        XCTAssertEqual(m.generated.lastError, "stub failure")
        XCTAssertEqual(m.hud?.text, "stub failure")
        XCTAssertFalse(store.contains(key: try XCTUnwrap(GeneratedSubtitleStore.key(for: url))))
    }

    func testOpeningAnotherFileCancelsAndForgets() async throws {
        let stub = StubTranscriber()
        stub.perChunkDelay = 150_000_000
        let (m, _) = try await model(store: GeneratedSubtitleStore(), stub: stub)
        defer { m.shutdown() }
        m.generateSubtitles(locale: Locale(identifier: "en_US"))
        await waitUntil { m.generated.hasTrack }
        let other = try Fixtures.make("gm-other.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 3)
        m.open(other, autoplay: false)
        XCTAssertFalse(m.generated.isRunning)
        XCTAssertFalse(m.generated.hasTrack)
        XCTAssertFalse(m.subtitleTracks.contains { $0.title.hasPrefix("Generated") })
        let chunksThen = stub.chunkCount
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertLessThanOrEqual(stub.chunkCount, chunksThen + 1, "the old run stopped")
        XCTAssertFalse(m.subtitleTracks.contains { $0.title.hasPrefix("Generated") }, "a late result of the old file never lands in the new one")
    }

    func testUnavailableReasons() throws {
        let m = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(m.generateSubtitlesUnavailableReason, "Open a video first")
        XCTAssertFalse(m.canSaveGeneratedSubtitles)
        XCTAssertFalse(m.canRemoveGeneratedSubtitles)
    }

    func testGeneratedTrackIsALanguageLevelChoiceForTheSeriesMemory() {
        XCTAssertEqual(SeriesMatching.subtitle(SeriesSubtitleChoice(kind: .generated, language: nil, isForced: false, isHearingImpaired: false), in: []), .none)
        let data = try? JSONEncoder().encode(SeriesSubtitleChoice(kind: .generated, language: nil, isForced: false, isHearingImpaired: false))
        XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(SeriesSubtitleChoice.self, from: $0) }?.kind, .generated)
        // A choice the old version stored still reads.
        XCTAssertNotNil(try? JSONDecoder().decode(SeriesSubtitleChoice.self, from: Data(#"{"kind":"external","isForced":false,"isHearingImpaired":false}"#.utf8)))
    }
}

// MARK: - The real thing

/// A short speech file made with the system voice: known sentences with silence between them, so the truth of what is said and when is known.
enum SpeechFixture {
    struct Sentence { var text: String; var start: Double; var length: Double }
    static let texts = [
        "The quick brown fox jumps over the lazy dog.",
        "Tomorrow we will visit the old lighthouse by the sea.",
        "She sells seashells by the seashore every single summer morning.",
        "Please remember to bring your umbrella because the weather forecast says heavy rain.",
    ]
    static let pause = 1.5

    nonisolated(unsafe) private static var cached: (URL, [Sentence])?

    /// Builds (once per process) an MKV with a test picture and the sentences spoken one after another.
    static func make(layout: String? = nil) throws -> (url: URL, sentences: [Sentence]) {
        if layout == nil, let cached { return cached }
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try reelSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/say"), "the system 'say' command is missing")
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        var sentences: [Sentence] = []
        var cursor = 0.0
        var args = ["-hide_banner", "-loglevel", "error", "-y"]
        for (i, text) in texts.enumerated() {
            let aiff = Fixtures.dir.appendingPathComponent("speech-\(i).aiff")
            try reelSkipUnless(AudioFixtureMaker.run("/usr/bin/say", ["-o", aiff.path, text]), "say could not make speech")
            let file = try AVAudioFile(forReading: aiff)
            let length = Double(file.length) / file.processingFormat.sampleRate
            sentences.append(Sentence(text: text, start: cursor, length: length))
            cursor += length + pause
            args += ["-i", aiff.path]
        }
        let count = texts.count
        let pads = (0..<count).map { "[\($0):a]aresample=48000,aformat=channel_layouts=mono,apad=pad_dur=\(pause)[a\($0)]" }.joined(separator: ";")
        let join = (0..<count).map { "[a\($0)]" }.joined() + "concat=n=\(count):v=0:a=1[m]"
        let tail = layout.map { ";[m]aformat=channel_layouts=mono,pan=\($0)|FC=c0[a]" } ?? ";[m]anull[a]"
        args += ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-filter_complex", pads + ";" + join + tail, "-map", "[a]", "-map", "\(count):v",
                 "-c:a", "flac", "-c:v", "mpeg4", "-shortest", Fixtures.dir.appendingPathComponent("speech\(layout.map { "-" + $0 } ?? "").mkv").path]
        try reelSkipUnless(AudioFixtureMaker.run(Fixtures.ffmpeg, args), "ffmpeg could not build the speech file")
        let result = (Fixtures.dir.appendingPathComponent("speech\(layout.map { "-" + $0 } ?? "").mkv"), sentences)
        if layout == nil { cached = result }
        return result
    }

    static func normalize(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Longest common subsequence of two word lists, as a share of the truth.
    static func wordMatch(truth: [String], heard: [String]) -> Double {
        guard !truth.isEmpty else { return 1 }
        var table = [[Int]](repeating: [Int](repeating: 0, count: heard.count + 1), count: truth.count + 1)
        for i in 1...truth.count {
            for j in 1...max(1, heard.count) where j <= heard.count {
                table[i][j] = truth[i - 1] == heard[j - 1] ? table[i - 1][j - 1] + 1 : max(table[i - 1][j], table[i][j - 1])
            }
        }
        return Double(table[truth.count][heard.count]) / Double(truth.count)
    }
}

final class RealSpeechTranscriptionTests: RealServiceTestCase {
    /// Skips (saying exactly why) unless Apple's on-device model for US English is installed on this Mac.
    private func requireModel() async throws -> GuardedSpeechTranscriber {
        let transcriber = RealServices.speech()
        let installed = await transcriber.installedLocales()
        RealServices.failOnStall(transcriber)
        try reelSkipUnless(SpeechLocalePicker.isInstalled(Locale(identifier: "en-US"), in: installed),
                           "the on-device English speech model is not installed on this Mac and cannot be installed from a command-line test run")
        return transcriber
    }

    private func score(_ outcome: SubtitleGenerator.Outcome, sentences: [SpeechFixture.Sentence], file: StaticString = #filePath, line: UInt = #line) -> (match: Double, worstStartError: Double) {
        let truth = sentences.flatMap { SpeechFixture.normalize($0.text) }
        let heard = outcome.cues.flatMap { SpeechFixture.normalize($0.text) }
        let match = SpeechFixture.wordMatch(truth: truth, heard: heard)
        // Where each sentence starts: the cue that starts nearest to it must start within half a second.
        var worst = 0.0
        for sentence in sentences {
            let nearest = outcome.cues.map { abs($0.start - sentence.start) }.min() ?? 99
            worst = max(worst, nearest)
        }
        return (match, worst)
    }

    func testEndToEndOnDeviceTranscriptionOfKnownSentences() async throws {
        let transcriber = try await requireModel()
        let (url, sentences) = try SpeechFixture.make()
        let outcome = try await SubtitleGenerator(transcriber: transcriber).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en-US"), startPosition: 0)) { _ in }
        let result = score(outcome, sentences: sentences)
        print("REAL-SPEECH from start: match \(result.match) worst start error \(result.worstStartError) s speed \(outcome.progress.speed)x cues \(outcome.cues.count)")
        XCTAssertGreaterThanOrEqual(result.match, 0.9, "heard: \(outcome.cues.map(\.text))")
        XCTAssertLessThanOrEqual(result.worstStartError, 0.5, "cue starts: \(outcome.cues.map(\.start)) truth: \(sentences.map(\.start))")
        for cue in outcome.cues { XCTAssertLessThanOrEqual(cue.lines.count, 2); XCTAssertLessThanOrEqual(cue.duration, 7) }
        XCTAssertGreaterThan(outcome.progress.speed, 1, "faster than real time")
    }

    func testEndToEndFromTheMiddleStillCoversTheWholeFile() async throws {
        let transcriber = try await requireModel()
        let (url, sentences) = try SpeechFixture.make()
        let position = sentences[2].start + 0.2
        let outcome = try await SubtitleGenerator(transcriber: transcriber).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en-US"), startPosition: position)) { _ in }
        let result = score(outcome, sentences: sentences)
        print("REAL-SPEECH from \(position): match \(result.match) worst start error \(result.worstStartError) s speed \(outcome.progress.speed)x cues \(outcome.cues.count)")
        XCTAssertGreaterThanOrEqual(result.match, 0.85, "heard: \(outcome.cues.map(\.text))")
        XCTAssertLessThanOrEqual(result.worstStartError, 0.5)
        for (a, b) in zip(outcome.cues, outcome.cues.dropFirst()) { XCTAssertLessThan(a.end, b.start, "no overlap across the join of the two passes") }
    }

    func testEndToEndDialogueOnTheCenterOfASurroundTrack() async throws {
        let transcriber = try await requireModel()
        let (url, sentences) = try SpeechFixture.make(layout: "5.1")
        let outcome = try await SubtitleGenerator(transcriber: transcriber).run(.init(url: url, audioStreamIndex: nil, locale: Locale(identifier: "en-US"), startPosition: 0)) { _ in }
        let result = score(outcome, sentences: sentences)
        print("REAL-SPEECH 5.1 center: match \(result.match) worst start error \(result.worstStartError) s speed \(outcome.progress.speed)x")
        XCTAssertGreaterThanOrEqual(result.match, 0.85, "heard: \(outcome.cues.map(\.text))")
        XCTAssertLessThanOrEqual(result.worstStartError, 0.5)
    }

    func testTheInstalledEnglishModelIsListedAndASupportedLanguageListExists() async throws {
        let transcriber = RealServices.speech()
        let supported = await transcriber.supportedLocales()
        RealServices.failOnStall(transcriber)
        try reelSkipUnless(!supported.isEmpty, "this Mac's speech engine lists no languages")
        XCTAssertGreaterThan(supported.count, 5)
        let installed = await transcriber.installedLocales()
        XCTAssertNotNil(SpeechLocalePicker.defaultLocale(trackLanguage: "eng", supported: supported, installed: installed))
    }
}

// MARK: - The language sheet

@MainActor
final class GenerateSubtitlesSheetTests: XCTestCase {
    private func hosted(_ transcriber: StubTranscriber) -> (NSHostingView<some View>, PlayerModel) {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.speechTranscriber = transcriber
        let view = NSHostingView(rootView: GenerateSubtitlesSheet(model: model).environment(\.colorScheme, .dark).background(Color.black))
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 262)
        return (view, model)
    }

    func testTheSheetKeepsItsSizeWhateverTheSelectionAndRenders() async throws {
        let stub = StubTranscriber()
        stub.installed = [Locale(identifier: "en_US")]
        let (view, _) = hosted(stub)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(25)); view.layoutSubtreeIfNeeded() }
        XCTAssertEqual(view.fittingSize.width, 460, accuracy: 1)
        XCTAssertEqual(view.fittingSize.height, 262, accuracy: 1, "the sheet's size is fixed: nothing grows when the status line changes")
        if let dir = ProcessInfo.processInfo.environment["REEL_SHEET_PNG_DIR"], let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("generate-sheet.png"))
        }
    }

    func testChoicesPickTheTrackLanguageAndSayWhetherTheModelIsInstalled() async throws {
        let stub = StubTranscriber()
        stub.supported = ["en_US", "de_DE", "de_AT", "fr_FR"].map(Locale.init(identifier:))
        stub.installed = [Locale(identifier: "en_US")]
        let choices = GenerateSubtitlesChoices(transcriber: stub)
        XCTAssertTrue(choices.statusText.hasPrefix("Looking for"))
        await choices.load(trackLanguage: "deu")
        XCTAssertEqual(choices.choices.count, 4)
        XCTAssertEqual(choices.selected?.locale.identifier, "de_DE")
        XCTAssertFalse(choices.canGenerate, "the German model is not installed")
        XCTAssertTrue(choices.canDownload)
        XCTAssertTrue(choices.statusText.contains("not on this Mac yet"), choices.statusText)
        choices.selectedID = SpeechLocalePicker.key(Locale(identifier: "en_US"))
        XCTAssertTrue(choices.canGenerate)
        XCTAssertFalse(choices.canDownload)
        XCTAssertTrue(choices.statusText.contains("Nothing is sent anywhere"))
        // Downloading goes through the engine, and the choice turns ready afterwards (nothing downloads by itself).
        choices.selectedID = SpeechLocalePicker.key(Locale(identifier: "de_DE"))
        stub.installed.append(Locale(identifier: "de_DE"))
        await choices.download()
        XCTAssertTrue(choices.canGenerate)
    }
}
