import XCTest
@testable import Reel

/// Subtitle text encodings: a file in each legacy encoding decodes to its text, mojibake scores worse than the right reading, and the
/// settled "what does Reel do with a non-UTF-8 file" question stays settled.
final class SubtitleEncodingTests: XCTestCase {
    /// A realistic file: several cues of ordinary dialogue in one language.
    static let samples: [(encoding: String, language: String, lines: [String])] = [
        ("windows-1251", "ru", ["Привет, как твои дела?", "Я думаю, что завтра будет хорошая погода.", "Мы пойдем гулять в парк, если не будет дождя."]),
        ("koi8-r", "ru", ["Привет, как твои дела?", "Я думаю, что завтра будет хорошая погода.", "Мы пойдем гулять в парк, если не будет дождя."]),
        ("windows-1250", "pl", ["Zażółć gęślą jaźń.", "To jest przykładowy tekst, który pokazuje polskie znaki.", "Dziś jest piękny dzień, więc wszyscy idą na spacer."]),
        ("iso-8859-2", "cs", ["Příliš žluťoučký kůň úpěl ďábelské ódy.", "Dnes je krásný den a všichni jdou ven.", "Kdo by to byl řekl, že to dopadne takhle?"]),
        ("windows-1253", "el", ["Καλημέρα κόσμε.", "Αυτό είναι ένα δείγμα κειμένου για υπότιτλους.", "Σήμερα ο καιρός είναι πολύ ωραίος."]),
        ("windows-1254", "tr", ["Çok güzel bir gün, ışık ve şeker.", "Bugün hava çok güzel ve herkes dışarıda yürüyüş yapıyor.", "Işıkları kapatmayı unutma, lütfen."]),
        ("windows-1255", "he", ["שלום עולם, זה טקסט לדוגמה של כתוביות בעברית.", "אני מקווה שזה יעבוד טוב מאוד.", "מה שלומך היום? הכול בסדר אצלך?"]),
        ("windows-1256", "ar", ["مرحبا بالعالم، هذا نص تجريبي للترجمة.", "آمل أن يعمل هذا جيدا في كل مرة.", "كيف حالك اليوم؟ كل شيء على ما يرام."]),
        ("windows-1252", "fr", ["Où êtes-vous allé hier soir ?", "J'ai été très surpris de voir ça, c'est à la fois étrange et amusant.", "Il n'y a pas de mal, mon cher ami."]),
        ("windows-1252", "de", ["Wir müssen über die Straße gehen, bevor es dunkel wird.", "Das ist größer als erwartet, aber schön.", "Schließlich haben wir es geschafft."]),
        ("shift_jis", "ja", ["こんにちは世界。これは字幕のサンプルです。", "日本語のテキストが正しく表示されることを確認します。", "今日はとてもいい天気ですね。"]),
        ("euc-jp", "ja", ["こんにちは世界。これは字幕のサンプルです。", "日本語のテキストが正しく表示されることを確認します。", "今日はとてもいい天気ですね。"]),
        ("euc-kr", "ko", ["안녕하세요 세계. 이것은 자막의 샘플 텍스트입니다.", "한국어 텍스트가 올바르게 표시되는지 확인합니다.", "오늘은 날씨가 정말 좋네요."]),
        ("gb18030", "zh", ["你好世界。这是字幕的示例文本。", "我们确认简体中文文字能够正确显示出来。", "今天天气真好，我们去公园散步吧。"]),
        ("big5", "zh-Hant", ["你好世界。這是字幕的範例文字。", "我們確認繁體中文文字能夠正確顯示出來。", "今天天氣真好，我們去公園散步吧。"]),
        ("windows-874", "th", ["สวัสดีชาวโลก นี่คือข้อความตัวอย่างสำหรับคำบรรยาย", "วันนี้อากาศดีมาก เราไปเดินเล่นที่สวนสาธารณะกันเถอะ"]),
    ]

    static func srt(_ lines: [String]) -> String {
        lines.enumerated().map { i, line in "\(i + 1)\n00:00:\(String(format: "%02d", i * 3 + 1)),000 --> 00:00:\(String(format: "%02d", i * 3 + 3)),000\n\(line)\n" }.joined(separator: "\n")
    }

    private func encoded(_ text: String, _ id: String) throws -> Data {
        let encoding = try XCTUnwrap(SubtitleTextEncoding(id: id, title: id)).encoding
        return try XCTUnwrap(text.data(using: encoding), "\(id) cannot hold the sample")
    }

    func testEveryEncodingRoundTripsWithItsLanguageHint() throws {
        for sample in Self.samples {
            let text = Self.srt(sample.lines)
            let result = SubtitleEncodingDetector.decode(try encoded(text, sample.encoding), languages: [sample.language])
            XCTAssertEqual(result.text, text, "\(sample.encoding) / \(sample.language) read as \(result.encoding.id)")
            XCTAssertTrue(result.wasDetected)
        }
    }

    /// With no language to go on, the unambiguous ones still come out right (the ones that share bytes need the language, which is what the setting and the file name give).
    func testDistinctScriptsNeedNoLanguageHint() throws {
        let needsNoHint = ["windows-1253", "windows-1256", "shift_jis", "euc-kr", "gb18030", "windows-874", "windows-1251", "windows-1252", "windows-1250", "windows-1254"]
        for sample in Self.samples where needsNoHint.contains(sample.encoding) {
            let text = Self.srt(sample.lines)
            let result = SubtitleEncodingDetector.decode(try encoded(text, sample.encoding), languages: [])
            XCTAssertEqual(result.text, text, "\(sample.encoding) without a hint read as \(result.encoding.id)")
        }
    }

    func testFileNameLanguageTagIsAHint() {
        XCTAssertEqual(SubtitleFile.languageHints(for: URL(fileURLWithPath: "/a/Movie.ru.srt")), ["ru"])
        XCTAssertEqual(SubtitleFile.languageHints(for: URL(fileURLWithPath: "/a/Movie_zh-Hant.srt")), ["zh-Hant"])
        XCTAssertEqual(SubtitleFile.languageHints(for: URL(fileURLWithPath: "/a/Movie.srt")), [])
        XCTAssertEqual(SubtitleFile.languageHints(for: URL(fileURLWithPath: "/a/Movie.forced.srt")), [])
    }

    func testByteOrderMarksAndValidUTF8WinOverGuessing() throws {
        let text = Self.srt(["Привет, мир", "Café crème"])
        var bom = Data([0xEF, 0xBB, 0xBF]); bom.append(Data(text.utf8))
        let a = SubtitleEncodingDetector.decode(bom)
        XCTAssertEqual(a.text, text); XCTAssertEqual(a.encoding, .utf8); XCTAssertFalse(a.wasDetected)
        let b = SubtitleEncodingDetector.decode(Data(text.utf8), languages: ["ru"])
        XCTAssertEqual(b.text, text); XCTAssertEqual(b.encoding, .utf8); XCTAssertFalse(b.wasDetected)
        var le = Data([0xFF, 0xFE]); le.append(text.data(using: .utf16LittleEndian)!)
        var be = Data([0xFE, 0xFF]); be.append(text.data(using: .utf16BigEndian)!)
        XCTAssertEqual(SubtitleEncodingDetector.decode(le).text, text)
        XCTAssertEqual(SubtitleEncodingDetector.decode(be).text, text)
        // UTF-16 with no mark at all (Latin text: every other byte is zero).
        let plain = Self.srt(["Hello there", "Another line of dialogue"])
        XCTAssertEqual(SubtitleEncodingDetector.decode(plain.data(using: .utf16LittleEndian)!).text, plain)
        XCTAssertEqual(SubtitleEncodingDetector.decode(plain.data(using: .utf16BigEndian)!).text, plain)
    }

    func testForcedEncodingReadsTheBytesThatWay() throws {
        let text = Self.srt(Self.samples[0].lines)
        let data = try encoded(text, "windows-1251")
        let wrong = SubtitleEncodingDetector.decode(data, forced: SubtitleTextEncoding.named("windows-1252"))
        XCTAssertNotEqual(wrong.text, text)
        XCTAssertFalse(wrong.wasDetected)
        let right = SubtitleEncodingDetector.decode(data, forced: SubtitleTextEncoding.named("windows-1251"))
        XCTAssertEqual(right.text, text)
        // Forcing UTF-8 on bytes that are not UTF-8 never crashes and never loses the file.
        XCTAssertFalse(SubtitleEncodingDetector.decode(data, forced: .utf8).text.isEmpty)
    }

    func testMojibakeScoresWorseThanTheRightReading() throws {
        for sample in Self.samples {
            let text = Self.srt(sample.lines)
            let data = try encoded(text, sample.encoding)
            let good = SubtitleEncodingDetector.quality(of: text)
            for wrongID in ["windows-1252", "windows-1251", "koi8-r", "windows-1250", "iso-8859-7"] where wrongID != sample.encoding {
                guard let wrongEncoding = SubtitleTextEncoding(id: wrongID, title: wrongID)?.encoding, let wrong = String(data: data, encoding: wrongEncoding) else { continue }
                if wrong == text { continue }   // plain Latin text reads the same in both
                // Two Latin (or two Cyrillic…) encodings differ in a handful of letters; across scripts the wrong reading must lose clearly.
                let bad = SubtitleEncodingDetector.quality(of: wrong)
                // Hebrew letters are the same bytes as lowercase Cyrillic and Greek ones: all-lowercase text of either reads as well as the other.
                let collision = sample.encoding == "windows-1255" && ["windows-1251", "koi8-r", "iso-8859-7"].contains(wrongID)
                if collision || Self.family(sample.encoding) == Self.family(wrongID) { XCTAssertGreaterThanOrEqual(good, bad - 0.02, "\(sample.encoding) read as \(wrongID)") }
                else { XCTAssertGreaterThan(good, bad, "\(sample.encoding) read as \(wrongID) scores no worse") }
            }
        }
        // UTF-8 read as Windows-1252: the classic "Ã©".
        let utf8Text = "Où êtes-vous allé hier soir ? Très étrange et amusant, déjà vu."
        let mojibake = String(data: Data(utf8Text.utf8), encoding: .windowsCP1252)!
        XCTAssertGreaterThan(SubtitleEncodingDetector.quality(of: utf8Text), SubtitleEncodingDetector.quality(of: mojibake))
        XCTAssertGreaterThan(SubtitleEncodingDetector.quality(of: "plain ascii dialogue"), SubtitleEncodingDetector.quality(of: "plain \u{FFFD}\u{FFFD} dialogue"))
    }

    private static func family(_ id: String) -> String {
        switch id {
        case "windows-1252", "windows-1250", "windows-1254", "iso-8859-2", "iso-8859-9": return "latin"
        case "windows-1251", "koi8-r": return "cyrillic"
        default: return id
        }
    }

    func testMenuListIsCompleteAndUnique() {
        let ids = SubtitleTextEncoding.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for needed in ["utf-8", "utf-16", "windows-1250", "windows-1251", "windows-1252", "windows-1253", "windows-1254", "windows-1255", "windows-1256", "iso-8859-2", "shift_jis", "euc-kr", "gb18030", "big5", "koi8-r"] {
            XCTAssertTrue(ids.contains(needed), needed)
        }
        XCTAssertEqual(SubtitleTextEncoding.all.count, 28, "an encoding the system does not know was dropped from the list")
    }

    func testHostileBytesAreBoundedAndNeverCrash() {
        var random = SeededRandom(11)
        for size in [1, 2, 3, 100, 5000, 400_000] {
            var data = Data(count: size)
            for i in 0..<size { data[i] = UInt8(truncatingIfNeeded: random.next()) }
            let started = Date()
            let result = SubtitleEncodingDetector.decode(data, languages: ["ru", "ja"])
            XCTAssertNotNil(result.text)
            XCTAssertLessThan(Date().timeIntervalSince(started), 5, "\(size) bytes took too long")
        }
    }

    // MARK: Loading real files through FFmpeg

    private func write(_ name: String, _ data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent("enc-\(UUID().uuidString.prefix(6))-\(name)")
        try data.write(to: url)
        return url
    }

    func testFilesInEveryEncodingLoadAsCues() throws {
        for sample in Self.samples where sample.encoding != "windows-874" {
            let tag = sample.language.split(separator: "-").first.map(String.init) ?? sample.language
            let url = try write("Movie.\(tag).srt", try encoded(Self.srt(sample.lines), sample.encoding))
            let loaded = try SubtitleFile.loadDetailed(url)
            XCTAssertEqual(loaded.cues.compactMap(\.text), sample.lines, "\(sample.encoding)")
            XCTAssertEqual(loaded.decoded?.wasDetected, true, sample.encoding)
        }
    }

    func testLoadingWithAForcedEncodingChangesTheCues() throws {
        let sample = Self.samples[0]
        let url = try write("Movie.srt", try encoded(Self.srt(sample.lines), "windows-1251"))
        let forced = try SubtitleFile.loadDetailed(url, forced: SubtitleTextEncoding.named("windows-1252"))
        XCTAssertNotEqual(forced.cues.compactMap(\.text), sample.lines)
        XCTAssertEqual(forced.decoded?.encoding.id, "windows-1252")
        let back = try SubtitleFile.loadDetailed(url, forced: SubtitleTextEncoding.named("windows-1251"))
        XCTAssertEqual(back.cues.compactMap(\.text), sample.lines)
    }

    func testPlainUTF8FileNeedsNoConversion() throws {
        let url = try write("plain.srt", Data(Self.srt(["Café crème", "Привет"]).utf8))
        let loaded = try SubtitleFile.loadDetailed(url)
        XCTAssertEqual(loaded.cues.compactMap(\.text), ["Café crème", "Привет"])
        XCTAssertEqual(loaded.decoded?.encoding, .utf8)
        XCTAssertEqual(loaded.decoded?.wasDetected, false)
    }
}
