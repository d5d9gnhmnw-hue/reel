import Foundation

/// A text encoding a subtitle (or playlist) file may be written in. The list is what Subtitles ▸ Text Encoding offers.
struct SubtitleTextEncoding: Hashable, Identifiable, Sendable {
    /// The IANA name ("windows-1251"); also what is remembered for a file.
    let id: String
    let title: String
    let encoding: String.Encoding

    init?(id: String, title: String) {
        let cf = CFStringConvertIANACharSetNameToEncoding(id as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        self.id = id
        self.title = title
        self.encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    static let utf8 = SubtitleTextEncoding(id: "utf-8", title: "Unicode (UTF-8)")!
    static let utf16 = SubtitleTextEncoding(id: "utf-16", title: "Unicode (UTF-16)")!

    /// Everything the menu offers, in the order it shows them.
    static let all: [SubtitleTextEncoding] = [
        ("utf-8", "Unicode (UTF-8)"), ("utf-16", "Unicode (UTF-16)"),
        ("windows-1252", "Western European (Windows-1252)"), ("iso-8859-1", "Western European (ISO 8859-1)"), ("iso-8859-15", "Western European (ISO 8859-15)"),
        ("windows-1250", "Central European (Windows-1250)"), ("iso-8859-2", "Central European (ISO 8859-2)"),
        ("windows-1251", "Cyrillic (Windows-1251)"), ("koi8-r", "Cyrillic (KOI8-R)"), ("koi8-u", "Ukrainian (KOI8-U)"), ("iso-8859-5", "Cyrillic (ISO 8859-5)"),
        ("windows-1253", "Greek (Windows-1253)"), ("iso-8859-7", "Greek (ISO 8859-7)"),
        ("windows-1254", "Turkish (Windows-1254)"), ("iso-8859-9", "Turkish (ISO 8859-9)"),
        ("windows-1255", "Hebrew (Windows-1255)"), ("iso-8859-8", "Hebrew (ISO 8859-8)"),
        ("windows-1256", "Arabic (Windows-1256)"), ("iso-8859-6", "Arabic (ISO 8859-6)"),
        ("windows-1257", "Baltic (Windows-1257)"), ("windows-1258", "Vietnamese (Windows-1258)"), ("windows-874", "Thai (Windows-874)"),
        ("shift_jis", "Japanese (Shift JIS)"), ("euc-jp", "Japanese (EUC-JP)"), ("iso-2022-jp", "Japanese (ISO 2022-JP)"),
        ("euc-kr", "Korean (EUC-KR)"), ("gb18030", "Simplified Chinese (GB 18030)"), ("big5", "Traditional Chinese (Big5)"),
    ].compactMap { SubtitleTextEncoding(id: $0.0, title: $0.1) }

    static func named(_ id: String?) -> SubtitleTextEncoding? { id.flatMap { id in all.first { $0.id == id } } }
}

/// What reading a text file found: the text, the encoding it was read as, and whether that was a guess.
struct DecodedText: Equatable, Sendable {
    var text: String
    var encoding: SubtitleTextEncoding
    /// True when the file was not valid UTF-8 or marked with a byte-order mark and the encoding was worked out from the bytes.
    var wasDetected: Bool
}

/// Reads text files of unknown encoding the way VLC does: by byte-order mark, by UTF-8 validity, then by trying the legacy encodings that the
/// file's language makes likely and keeping the one whose result reads most like real text.
enum SubtitleEncodingDetector {
    /// The most bytes looked at while choosing between legacy encodings (the whole file is then decoded with the winner).
    static let sampleBytes = 96 * 1024

    // MARK: Language to likely encodings

    /// Windows and ISO encodings by language, most likely first.
    static func likelyEncodings(forLanguage code: String?, tag: String? = nil) -> [String] {
        let lowered = (tag ?? code ?? "").lowercased()
        switch LanguageCodes.normalize(code) ?? "" {
        case "ru": return ["windows-1251", "koi8-r", "iso-8859-5"]
        case "uk": return ["windows-1251", "koi8-u"]
        case "bg", "sr", "mk", "be", "kk", "mn": return ["windows-1251", "iso-8859-5", "koi8-r"]
        case "pl", "cs", "sk", "hu", "hr", "sl", "ro", "sq", "bs": return ["windows-1250", "iso-8859-2"]
        case "el": return ["windows-1253", "iso-8859-7"]
        case "tr", "az": return ["windows-1254", "iso-8859-9"]
        case "he", "yi": return ["windows-1255", "iso-8859-8"]
        case "ar", "fa", "ur": return ["windows-1256", "iso-8859-6"]
        case "lt", "lv", "et": return ["windows-1257", "iso-8859-13", "iso-8859-4"]
        case "vi": return ["windows-1258"]
        case "th": return ["windows-874"]
        case "ja": return ["shift_jis", "euc-jp", "iso-2022-jp"]
        case "ko": return ["euc-kr"]
        case "zh": return lowered.contains("hant") || lowered.contains("tw") || lowered.contains("hk") ? ["big5", "gb18030"] : ["gb18030", "big5"]
        default: return []
        }
    }

    /// Candidates in the order they are tried: those the languages make likely, then the usual legacy encodings.
    static func candidateOrder(languages: [String]) -> [String] {
        var order: [String] = []
        for language in languages { order.append(contentsOf: likelyEncodings(forLanguage: language, tag: language)) }
        order.append(contentsOf: ["windows-1252", "windows-1250", "windows-1251", "windows-1253", "windows-1254", "windows-1255", "windows-1256", "windows-1257",
                                  "shift_jis", "euc-kr", "gb18030", "big5", "koi8-r", "iso-8859-2", "iso-8859-7", "iso-8859-9", "iso-8859-15", "windows-874", "euc-jp", "iso-2022-jp"])
        var seen = Set<String>()
        return order.filter { seen.insert($0).inserted }
    }

    // MARK: Decoding

    /// The text of `data`. `forced` reads it in that encoding whatever the bytes say (bytes it cannot represent become U+FFFD). Without it:
    /// a byte-order mark wins, then valid UTF-8, then UTF-16 without a mark, then the best legacy encoding for `languages` (primary language
    /// codes, most important first; a file's own language tag belongs first).
    static func decode(_ data: Data, languages: [String] = [], forced: SubtitleTextEncoding? = nil) -> DecodedText {
        if let forced {
            // "UTF-16" with no byte-order mark: the system assumes big-endian, but nearly every file is little-endian (Windows). The zero bytes of Latin text say which.
            if forced.encoding == .utf16, !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF]) {
                var even = 0, odd = 0
                for (i, byte) in data.prefix(4096).enumerated() where byte == 0 { if i % 2 == 0 { even += 1 } else { odd += 1 } }
                let order: String.Encoding = even > odd ? .utf16BigEndian : .utf16LittleEndian
                let half = data.count % 2 == 1 ? data.dropLast() : data
                return DecodedText(text: String(data: half, encoding: order) ?? lossy(half, order), encoding: forced, wasDetected: false)
            }
            let body = stripBOM(data, for: forced)
            return DecodedText(text: String(data: body, encoding: forced.encoding) ?? lossy(body, forced.encoding), encoding: forced, wasDetected: false)
        }
        if data.isEmpty { return DecodedText(text: "", encoding: .utf8, wasDetected: false) }
        if data.starts(with: [0xEF, 0xBB, 0xBF]), let text = String(data: data.dropFirst(3), encoding: .utf8) {
            return DecodedText(text: text, encoding: .utf8, wasDetected: false)
        }
        if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) || data.starts(with: [0x00, 0x00, 0xFE, 0xFF]), let text = String(data: data, encoding: .utf32) {
            return DecodedText(text: text, encoding: .utf16, wasDetected: false)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let little = data.starts(with: [0xFF, 0xFE])
            if let text = String(data: data.dropFirst(2), encoding: little ? .utf16LittleEndian : .utf16BigEndian) {
                return DecodedText(text: text, encoding: .utf16, wasDetected: false)
            }
        }
        // Latin text in UTF-16 is valid UTF-8 too (every other byte is a zero), so the zero pattern is checked first.
        if data.prefix(4096).contains(0), let text = utf16WithoutMark(data) { return DecodedText(text: text, encoding: .utf16, wasDetected: true) }
        if let text = String(data: data, encoding: .utf8) { return DecodedText(text: text, encoding: .utf8, wasDetected: false) }
        // Mostly UTF-8 with a few stray bytes (a bad paste, a cut-off character): keep the good lines.
        if let mended = SubtitleFile.legacyTextIfMostlyUTF8(data) { return DecodedText(text: mended, encoding: .utf8, wasDetected: true) }
        return detectLegacy(data, languages: languages)
    }

    private static func stripBOM(_ data: Data, for encoding: SubtitleTextEncoding) -> Data {
        if encoding == .utf8, data.starts(with: [0xEF, 0xBB, 0xBF]) { return data.dropFirst(3) }
        return data
    }

    private static func lossy(_ data: Data, _ encoding: String.Encoding) -> String {
        if let text = NSString(data: data, encoding: encoding.rawValue) { return text as String }
        return String(decoding: data, as: UTF8.self)
    }

    /// UTF-16 text with no mark: every other byte is zero (Latin text) in a long enough sample.
    static func utf16WithoutMark(_ data: Data) -> String? {
        let sample = data.prefix(4096)
        guard sample.count >= 8 else { return nil }
        var evenZero = 0, oddZero = 0
        for (i, byte) in sample.enumerated() where byte == 0 { if i % 2 == 0 { evenZero += 1 } else { oddZero += 1 } }
        let pairs = sample.count / 2
        if oddZero * 10 >= pairs * 3, evenZero * 20 <= pairs { return String(data: data, encoding: .utf16LittleEndian) }
        if evenZero * 10 >= pairs * 3, oddZero * 20 <= pairs { return String(data: data, encoding: .utf16BigEndian) }
        return nil
    }

    /// The legacy encoding that makes the most sense of `data`, chosen among the language's likely ones and the usual list.
    static func detectLegacy(_ data: Data, languages: [String]) -> DecodedText {
        let order = candidateOrder(languages: languages)
        let hinted = Set(languages.flatMap { likelyEncodings(forLanguage: $0, tag: $0) }).count
        let sample = data.count > sampleBytes ? data.prefix(sampleBytes) : data
        var best: (encoding: SubtitleTextEncoding, score: Double)?
        var apple: String?
        // The system's own guess is one vote among the others (it is right most of the time, but takes Hebrew for Cyrillic and KOI8-R for ISO 8859-5).
        do {
            let suggested = order.compactMap { SubtitleTextEncoding(id: $0, title: $0)?.encoding.rawValue as NSNumber? }
            var converted: NSString?
            var lossyUsed = ObjCBool(false)
            let raw = NSString.stringEncoding(for: Data(sample), encodingOptions: [.suggestedEncodingsKey: suggested, .allowLossyKey: false, .useOnlySuggestedEncodingsKey: false],
                                              convertedString: &converted, usedLossyConversion: &lossyUsed)
            if raw != 0, !lossyUsed.boolValue { apple = encodingID(raw) }
        }
        for (rank, id) in order.enumerated() {
            guard let candidate = SubtitleTextEncoding(id: id, title: id), let text = strictDecode(sample, candidate.encoding) else { continue }
            var score = quality(of: text)
            // The viewer's language decides between encodings that read equally well (Hebrew bytes are lowercase Cyrillic too); the system's guess comes second.
            score += (rank < hinted ? 0.08 : 0) + 0.02 * Double(order.count - rank) / Double(order.count)
            if let apple, apple == id { score += 0.03 }
            if best == nil || score > best!.score { best = (SubtitleTextEncoding.named(id) ?? candidate, score) }
        }
        let chosen = best?.encoding ?? SubtitleTextEncoding.named("windows-1252")!
        let text = String(data: data, encoding: chosen.encoding) ?? String(data: data, encoding: .isoLatin1) ?? lossy(data, chosen.encoding)
        return DecodedText(text: text, encoding: chosen, wasDetected: true)
    }

    private static func encodingID(_ nsRaw: UInt) -> String? {
        let cf = CFStringConvertNSStringEncodingToEncoding(nsRaw)
        guard let name = CFStringConvertEncodingToIANACharSetName(cf) as String? else { return nil }
        return name.lowercased()
    }

    /// Decodes without replacing anything; a sample cut in the middle of a multi-byte character loses up to three bytes at its end.
    private static func strictDecode(_ data: Data, _ encoding: String.Encoding) -> String? {
        if let text = String(data: data, encoding: encoding) { return text }
        for cut in 1...3 where data.count > cut {
            if let text = String(data: data.dropLast(cut), encoding: encoding) { return text }
        }
        return nil
    }

    // MARK: Does it read like text?

    private enum Script { case latin, cyrillic, greek, hebrew, arabic, thai, han, kana, hangul, other }

    private static func script(of scalar: Unicode.Scalar) -> Script {
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: return .latin
        case 0x400...0x52F: return .cyrillic
        case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
        case 0x590...0x5FF: return .hebrew
        case 0x600...0x6FF, 0x750...0x77F: return .arabic
        case 0xE00...0xE7F: return .thai
        case 0x4E00...0x9FFF: return .han
        case 0x3040...0x30FF: return .kana
        case 0xAC00...0xD7AF: return .hangul
        default: return .other
        }
    }

    /// How much `text` reads like real writing, per character: near 1 for ordinary text, far below 0 for mojibake (replacement characters, control
    /// codes, symbols where letters belong, letters of two scripts inside one word, capitals in the middle of lowercase words, rare Han characters, a
    /// Latin text where almost every letter carries an accent). Used to choose between encodings; only the order of two scores means anything.
    static func quality(of text: String) -> Double {
        var total = 0, penalty = 0.0, letters = 0, accented = 0, asciiLetters = 0, kana = 0, hangul = 0, han = 0
        var previousScript: Script?, previousLower = false
        var wordLength = 0
        for scalar in text.unicodeScalars.prefix(60_000) {
            let v = scalar.value
            total += 1
            if v == 0xFFFD { penalty += 12; continue }
            if v < 0x20, v != 0x0A, v != 0x0D, v != 0x09 { penalty += 12; continue }
            if (0x7F...0x9F).contains(v) || (0xE000...0xF8FF).contains(v) || v == 0xFFFE || v == 0xFFFF { penalty += 12; continue }
            let props = scalar.properties
            if props.isAlphabetic {
                letters += 1
                let s = script(of: scalar)
                if s == .latin { if v < 0x80 { asciiLetters += 1 } else { accented += 1 } }
                // Eth, thorn and y-acute are what Turkish, Baltic and Cyrillic bytes look like in Western encodings (Icelandic is the only language that uses them much).
                if [0xD0, 0xF0, 0xDE, 0xFE].contains(v) { penalty += 1.6 } else if v == 0xDD || v == 0xFD { penalty += 0.8 }
                if s == .kana { kana += 1 }
                if s == .hangul { hangul += 1 }
                if s == .han { han += 1; if v > 0x9FA5 { penalty += 3 } }
                if s == .other { penalty += 2 }
                if let previous = previousScript, wordLength > 0 {
                    // Two scripts inside one word (kana after Han is normal Japanese, Latin digits and names beside CJK are not words).
                    let japanese = (previous == .han && s == .kana) || (previous == .kana && s == .han) || (previous == .kana && s == .kana)
                    if previous != s, !japanese, previous != .other, s != .other { penalty += 5 }
                }
                if props.isLowercase { previousLower = true } else if props.isUppercase {
                    // A capital right after a lowercase letter: "рРИВЕТ" from KOI8-R read as Windows-1251 (a camel-case name is rare in dialogue).
                    if previousLower, wordLength > 0, s != .latin { penalty += 3 } else if previousLower, wordLength > 0 { penalty += 1.2 }
                    previousLower = false
                } else { previousLower = false }
                previousScript = s
                wordLength += 1
            } else {
                previousScript = nil; previousLower = false; wordLength = 0
                switch props.generalCategory {
                case .otherSymbol, .modifierSymbol, .mathSymbol, .currencySymbol:
                    // Latin-1 symbols (¿ « » ° · are text; the rest is what Cyrillic bytes look like in Windows-1252).
                    penalty += [0xA1, 0xBF, 0xAB, 0xBB, 0xB0, 0xB7, 0x24, 0x2B, 0x3D, 0x3C, 0x3E, 0x7E, 0x5E, 0x20AC, 0xA3, 0xA5, 0x2260, 0x2264, 0x2265, 0xD7, 0xF7, 0xB1].contains(v) ? 0.2 : 2.5
                case .otherLetter where script(of: scalar) == .other: penalty += 2
                case .unassigned, .surrogate, .privateUse, .format: penalty += 6
                case .otherNumber: penalty += 2.5   // ¹ ² ³ ¼ ½ ¾ in running text are other encodings' accented letters
                default: break
                }
                if (0x2500...0x259F).contains(v) { penalty += 4 }
            }
        }
        guard total > 0 else { return 0 }
        // Almost every Latin letter accented: Cyrillic or Greek bytes read as Windows-1252 ("Ïðèâåò").
        let latinLetters = asciiLetters + accented
        if latinLetters >= 6, Double(accented) / Double(latinLetters) > 0.45 { penalty += Double(latinLetters) * 1.2 }
        // Japanese text always has kana; Han characters without any, beside Hangul, or in rare ranges are another encoding's accident.
        if han > 20, kana == 0, hangul > 0 { penalty += Double(han) * 0.5 }
        let letterShare = Double(letters) / Double(total)
        return 1 - penalty / Double(total) - (letterShare < 0.3 ? (0.3 - letterShare) : 0)
    }
}
