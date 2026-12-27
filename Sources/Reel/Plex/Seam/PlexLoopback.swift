import Foundation

/// The debug commands talk to the stand-in server on this Mac and to nobody else.
enum PlexLoopback {
    /// Where a person's own server answers, also on this Mac. The stand-in has a random port.
    static let realServer = 32400
    static let refusal = "Only the stand-in server is allowed here: http://127.0.0.1:PORT"

    static func address(after flag: String, in args: [String]) -> URL? {
        guard let at = args.firstIndex(of: flag), at + 1 < args.count, let url = URL(string: args[at + 1]) else { return nil }
        return isLoopback(url) ? url : nil
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host() == "127.0.0.1" && url.user() == nil
            && url.port != nil && url.port != realServer
    }
}
