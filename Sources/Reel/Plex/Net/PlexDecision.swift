import Foundation

/// What the server says about playing a file as it is (api.md 4.3): asked before every open, or a server may refuse the file.
struct PlexDecision: Decodable, Sendable {
    let generalCode: Int?, generalText: String?
    let directPlayCode: Int?, directPlayText: String?

    private enum Key: String, CodingKey { case MediaContainer, generalDecisionCode, generalDecisionText, directPlayDecisionCode, directPlayDecisionText }

    init(from decoder: any Decoder) throws {
        let whole = try decoder.container(keyedBy: Key.self)
        let box = (try? whole.nestedContainer(keyedBy: Key.self, forKey: .MediaContainer)) ?? whole
        generalCode = box.whole(.generalDecisionCode)
        generalText = box.words(.generalDecisionText)
        directPlayCode = box.whole(.directPlayDecisionCode)
        directPlayText = box.words(.directPlayDecisionText)
    }

    /// 1000 is "Direct play OK". Every other number would mean a conversion, which Reel never asks for. An answer without any number is no refusal: the
    /// file is asked for as it is, and what the server says then counts.
    var refusal: PlexError? {
        let code = directPlayCode ?? generalCode ?? 1000, general = generalCode ?? 1000
        if general >= 2000 { return .refused(code: general, serverSays: PlexError.plain(generalText)) }
        return code == 1000 ? nil : .refused(code: code, serverSays: PlexError.plain(directPlayText ?? generalText))
    }
}
