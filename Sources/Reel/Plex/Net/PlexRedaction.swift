import Foundation

/// Tokens in the spellings that the general pass over log lines does not see: JSON inside JSON, printed headers of an answer,
/// XML elements and a printed `URLQueryItem` (REVIEWS/PX-SEAM.md, 5).
enum PlexRedaction {
    private static let spelled = try! NSRegularExpression(pattern:
        #"(?i)((?:authToken|auth_token|accessToken|authenticationToken|X-Plex-Token)(?:\\*["'])?\)?(?:\s*[:=]\s*|>|\\*,\s*value:\s*)(?:(?:AnyHashable|Optional)\()?(?:\\*["'])?)(?!hidden|null\b|nil\b|AnyHashable|Optional)[^\s\\"'<>,;&(){}\[\]]+"#)

    static func blank(_ text: String) -> String {
        guard text.range(of: "token", options: .caseInsensitive) != nil else { return text }
        return spelled.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1hidden")
    }
}
