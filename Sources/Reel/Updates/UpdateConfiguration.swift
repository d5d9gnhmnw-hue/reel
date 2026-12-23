import Foundation

/// Nil unless the built app names a feed and a well-formed key (tools/embed-sparkle.sh writes them; a build without them has no updates).
struct UpdateConfiguration: Equatable {
    let feed: URL

    init?(info: [String: Any]) {
        guard let text = info["SUFeedURL"] as? String, let url = URL(string: text), Self.isAllowed(url),
              let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32,
              info["SURequireSignedFeed"] as? Bool == true, info["SUVerifyUpdateBeforeExtraction"] as? Bool == true else { return nil }
        feed = url
    }

    private static func isAllowed(_ url: URL) -> Bool {
        #if UPDATE_TEST_HOST
        if url.scheme == "http", url.host() == "127.0.0.1" { return true }
        #endif
        return url.scheme == "https" && url.host() == "github.com" && url.user() == nil && url.port == nil
    }
}
