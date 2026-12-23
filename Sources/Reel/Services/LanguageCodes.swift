import Foundation

/// One place that turns the many spellings of a language into a primary two-letter code:
/// ISO 639-1 ("en"), ISO 639-2 bibliographic ("ger", "fre") and terminologic ("deu", "fra") codes,
/// and BCP 47 tags ("en-US", "zh-Hans", "pt_BR").
enum LanguageCodes {
    /// Three-letter code (either variant) to the two-letter code. Only languages that have a two-letter code.
    private static let alpha3: [String: String] = {
        let pairs: [(String, [String])] = [
            ("en", ["eng"]), ("de", ["deu", "ger"]), ("fr", ["fra", "fre"]), ("es", ["spa"]), ("it", ["ita"]),
            ("pt", ["por"]), ("nl", ["nld", "dut"]), ("sv", ["swe"]), ("no", ["nor", "nob", "nno"]), ("da", ["dan"]),
            ("fi", ["fin"]), ("pl", ["pol"]), ("ru", ["rus"]), ("tr", ["tur"]), ("ar", ["ara"]), ("hi", ["hin"]),
            ("ja", ["jpn"]), ("ko", ["kor"]), ("zh", ["zho", "chi", "cmn", "yue", "wuu"]),
            ("cs", ["ces", "cze"]), ("el", ["ell", "gre"]), ("is", ["isl", "ice"]), ("mk", ["mkd", "mac"]),
            ("ms", ["msa", "may"]), ("fa", ["fas", "per"]), ("ro", ["ron", "rum"]), ("sk", ["slk", "slo"]),
            ("bo", ["bod", "tib"]), ("cy", ["cym", "wel"]), ("hy", ["hye", "arm"]), ("eu", ["eus", "baq"]),
            ("my", ["mya", "bur"]), ("ka", ["kat", "geo"]), ("sq", ["sqi", "alb"]), ("he", ["heb"]),
            ("hu", ["hun"]), ("uk", ["ukr"]), ("bg", ["bul"]), ("hr", ["hrv"]), ("sr", ["srp"]), ("sl", ["slv"]),
            ("lt", ["lit"]), ("lv", ["lav"]), ("et", ["est"]), ("th", ["tha"]), ("vi", ["vie"]), ("id", ["ind"]),
            ("ca", ["cat"]), ("gl", ["glg"]), ("ga", ["gle"]), ("af", ["afr"]), ("bn", ["ben"]), ("ta", ["tam"]),
            ("te", ["tel"]), ("ur", ["urd"]), ("fil", ["fil"]), ("la", ["lat"]), ("sw", ["swa"]),
            ("tl", ["tgl"]), ("yi", ["yid"]), ("ml", ["mal"]), ("kn", ["kan"]), ("mr", ["mar"]), ("ne", ["nep"]), ("si", ["sin"]),
            ("be", ["bel"]), ("bs", ["bos"]), ("kk", ["kaz"]), ("lb", ["ltz"]), ("mt", ["mlt"]), ("pa", ["pan"]), ("gu", ["guj"]),
            ("km", ["khm"]), ("lo", ["lao"]), ("mn", ["mon"]), ("az", ["aze"]), ("uz", ["uzb"]), ("am", ["amh"]), ("mi", ["mri", "mao"]),
            ("eo", ["epo"]), ("gd", ["gla"]), ("oc", ["oci"]), ("br", ["bre"]), ("fo", ["fao"]), ("so", ["som"]), ("zu", ["zul"]),
        ]
        var map: [String: String] = [:]
        for (two, threes) in pairs { for three in threes { map[three] = two } }
        return map
    }()

    /// Every code a name can be taken for a language by (SubtitleSidecars).
    static let known = Set(alpha3.values)

    /// Legacy two-letter codes that were renamed.
    private static let legacy = ["iw": "he", "in": "id", "ji": "yi", "nb": "no", "nn": "no"]

    /// "eng", "ger", "deu", "en-US", "pt_BR", "zh-Hans" → "en", "de", "de", "en", "pt", "zh".
    /// Unknown codes come back lowercased and cut at the first subtag; "und", "zxx", "mul" and empty input give nil.
    static func normalize(_ raw: String?) -> String? {
        guard var code = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !code.isEmpty else { return nil }
        if let cut = code.firstIndex(where: { $0 == "-" || $0 == "_" }) { code = String(code[..<cut]) }
        if code.isEmpty || code == "und" || code == "zxx" || code == "mul" { return nil }
        if let renamed = legacy[code] { return renamed }
        return alpha3[code] ?? code
    }

    /// The best language code for a native track: the extended tag ("de-AT"), then the locale, then the plain code.
    static func normalize(extendedTag: String?, locale: Locale?, code: String? = nil) -> String? {
        if let tag = normalize(extendedTag) { return tag }
        if let id = locale?.language.languageCode?.identifier, let tag = normalize(id) { return tag }
        return normalize(code)
    }
}
