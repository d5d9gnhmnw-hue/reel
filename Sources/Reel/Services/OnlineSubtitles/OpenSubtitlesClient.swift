import Foundation

/// One subtitle the service offered.
struct OnlineSubtitleResult: Identifiable, Equatable, Sendable {
    var id: Int { fileID }
    var fileID: Int
    var fileName: String
    var language: String
    var release: String
    var downloadCount: Int
    var hearingImpaired: Bool
    var fromTrusted: Bool
    var hashMatch: Bool
}

struct OnlineSubtitleQuery: Equatable, Sendable {
    var movieHash: String?
    var title: String?
    var year: Int?
    var season: Int?
    var episode: Int?
    /// ISO 639-1 codes ("en", "pt-br"); empty means any language.
    var languages: [String] = []

    /// The query string as it goes out: lower-case names in alphabetical order, which is how the service wants them.
    var items: [URLQueryItem] {
        var out: [URLQueryItem] = []
        if let episode { out.append(.init(name: "episode_number", value: String(episode))) }
        if !languages.isEmpty { out.append(.init(name: "languages", value: languages.sorted().joined(separator: ","))) }
        if let movieHash { out.append(.init(name: "moviehash", value: movieHash)) }
        if let title, !title.isEmpty { out.append(.init(name: "query", value: String(title.prefix(200)))) }
        if let season { out.append(.init(name: "season_number", value: String(season))) }
        if let year { out.append(.init(name: "year", value: String(year))) }
        return out
    }
}

/// Everything that can go wrong, in words a viewer can act on.
enum OnlineSubtitleError: Error, Equatable, LocalizedError {
    case notConfigured
    case rejectedKey
    case rejectedLogin
    case needsLogin
    case rateLimited(seconds: Int?)
    case quotaExceeded(message: String?)
    case notFound
    case server(Int)
    case network
    case malformed
    case tooLarge
    case unsupportedFile
    case blockedAddress
    case secretsNotRead

    var errorDescription: String? {
        switch self {
        case .notConfigured: "Add your OpenSubtitles API key in Settings first."
        case .rejectedKey: "OpenSubtitles did not accept the API key. Check it in Settings."
        case .rejectedLogin: "OpenSubtitles did not accept the user name or password. Check them in Settings."
        case .needsLogin: "Downloading needs your OpenSubtitles user name and password. Add them in Settings."
        case .rateLimited(let s): s.map { "OpenSubtitles asked for a pause. Try again in \($0) seconds." } ?? "OpenSubtitles asked for a pause. Try again in a minute."
        case .quotaExceeded(let m): m.map { "You have used your download limit on OpenSubtitles for now. (\($0))" } ?? "You have used your download limit on OpenSubtitles for now. It resets after a day."
        case .notFound: "OpenSubtitles does not have that file any more."
        case .server(let code): "OpenSubtitles had a problem (\(code)). Try again later."
        case .network: "Could not reach OpenSubtitles. Check the internet connection."
        case .malformed: "OpenSubtitles sent something Reel could not read."
        case .tooLarge: "OpenSubtitles sent more than a subtitle file should be, so Reel stopped."
        case .unsupportedFile: "This download is a zip or another kind of file, not a plain subtitle."
        case .blockedAddress: "OpenSubtitles pointed to an address Reel does not use, so nothing was downloaded."
        case .secretsNotRead: "macOS did not let Reel read what you saved for OpenSubtitles. Try again and choose Always Allow."
        }
    }
}

/// A small client for the OpenSubtitles.com REST API (https://api.opensubtitles.com/api/v1). Every request goes to that one host over HTTPS with the
/// owner's own API key; a redirect to any other host is refused; the answers are size-bounded. It was written from the published API description and
/// tested against a local stand-in server only: it has never talked to the real service.
final class OpenSubtitlesClient: @unchecked Sendable {
    static let host = "api.opensubtitles.com"
    static let basePath = "/api/v1"
    static let maxJSONBytes = 2 * 1024 * 1024
    static let maxSubtitleBytes = 2 * 1024 * 1024
    static let maxResults = 100

    /// A session that never keeps cookies or caches, times out, and follows a redirect only to the same host over HTTPS.
    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 40
        c.waitsForConnectivity = false
        c.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let protocolClasses { c.protocolClasses = protocolClasses }
        return URLSession(configuration: c, delegate: RedirectGuard(), delegateQueue: nil)
    }

    /// Refuses any redirect that leaves the service (opensubtitles.com and its sub-domains), drops HTTPS or carries a login.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            // The same rule as the first request, on every hop: HTTPS, no login in the address, and the service's own host or one of its sub-domains.
            guard let target = request.url, OpenSubtitlesClient.isAllowedDownload(target) else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    let session: URLSession
    private let ownsSession: Bool
    private let apiKey: String
    private let userAgent: String
    private var token: String?

    init(apiKey: String, session: URLSession? = nil, userAgent: String = OpenSubtitlesClient.defaultUserAgent) {
        self.apiKey = apiKey
        self.session = session ?? Self.makeSession()
        ownsSession = session == nil
        self.userAgent = userAgent
    }

    /// A session holds on to its delegate until it is invalidated.
    deinit { if ownsSession { session.finishTasksAndInvalidate() } }

    /// "Reel v0.1.40": the app's name and version, as the service asks of its clients.
    static var defaultUserAgent: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "Reel v\(v)"
    }

    // MARK: Requests

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) throws -> URLRequest {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = Self.host
        parts.path = Self.basePath + path
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { throw OnlineSubtitleError.malformed }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        r.httpShouldHandleCookies = false
        return r
    }

    /// Runs a request and returns the body, at most `limit` bytes; maps status codes to plain errors.
    private func send(_ request: URLRequest, limit: Int, login: Bool = false) async throws -> Data {
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(for: request) } catch is CancellationError { throw CancellationError() } catch { throw OnlineSubtitleError.network }
        guard let http = response as? HTTPURLResponse else { throw OnlineSubtitleError.malformed }
        if response.expectedContentLength > Int64(limit) { throw OnlineSubtitleError.tooLarge }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { throw OnlineSubtitleError.tooLarge }
            }
        } catch let e as OnlineSubtitleError { throw e } catch is CancellationError { throw CancellationError() } catch { throw OnlineSubtitleError.network }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw login ? OnlineSubtitleError.rejectedLogin : (token == nil ? OnlineSubtitleError.rejectedKey : OnlineSubtitleError.rejectedLogin)
        case 403: throw OnlineSubtitleError.rejectedKey
        case 404: throw OnlineSubtitleError.notFound
        case 406: throw OnlineSubtitleError.quotaExceeded(message: Self.message(in: data))
        case 429: throw OnlineSubtitleError.rateLimited(seconds: Int(http.value(forHTTPHeaderField: "Retry-After") ?? "").flatMap { (1...3600).contains($0) ? $0 : nil })
        case 500..<600: throw OnlineSubtitleError.server(http.statusCode)
        default: throw OnlineSubtitleError.server(http.statusCode)
        }
    }

    private static func message(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let m = object["message"] as? String else { return nil }
        return String(m.prefix(160))
    }

    // MARK: Login, search, download

    /// Logs in with the owner's account; the token is kept for this client only.
    func login(username: String, password: String) async throws {
        let data = try await send(try request("POST", "/login", body: ["username": username, "password": password]), limit: Self.maxJSONBytes, login: true)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let t = object["token"] as? String, !t.isEmpty, t.count < 4096 else { throw OnlineSubtitleError.malformed }
        token = t
    }

    func search(_ query: OnlineSubtitleQuery) async throws -> [OnlineSubtitleResult] {
        let data = try await send(try request("GET", "/subtitles", query: query.items), limit: Self.maxJSONBytes)
        return try Self.parseResults(data)
    }

    static func parseResults(_ data: Data) throws -> [OnlineSubtitleResult] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = object["data"] as? [[String: Any]] else { throw OnlineSubtitleError.malformed }
        var out: [OnlineSubtitleResult] = []
        for item in list.prefix(maxResults) {
            guard let a = item["attributes"] as? [String: Any], let files = a["files"] as? [[String: Any]], let first = files.first,
                  let fileID = (first["file_id"] as? Int) ?? (first["file_id"] as? NSNumber)?.intValue else { continue }
            let moviehashMatch = (a["moviehash_match"] as? Bool) ?? false
            out.append(OnlineSubtitleResult(fileID: fileID, fileName: String(((first["file_name"] as? String) ?? "").prefix(200)),
                                            language: String(((a["language"] as? String) ?? "").prefix(12)), release: String(((a["release"] as? String) ?? "").prefix(200)),
                                            downloadCount: (a["download_count"] as? Int) ?? 0, hearingImpaired: (a["hearing_impaired"] as? Bool) ?? false,
                                            fromTrusted: (a["from_trusted"] as? Bool) ?? false, hashMatch: moviehashMatch))
        }
        return out
    }

    /// Asks for the file's address (needs the login), then fetches the text. The file must be plain text (a zip is refused), at most 2 MB.
    func download(fileID: Int) async throws -> (data: Data, name: String) {
        guard token != nil else { throw OnlineSubtitleError.needsLogin }
        let answer = try await send(try request("POST", "/download", body: ["file_id": fileID, "sub_format": "srt"]), limit: Self.maxJSONBytes)
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any], let link = object["link"] as? String, let url = URL(string: link) else { throw OnlineSubtitleError.malformed }
        guard Self.isAllowedDownload(url) else { throw OnlineSubtitleError.blockedAddress }
        var r = URLRequest(url: url)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.httpShouldHandleCookies = false
        let data = try await send(r, limit: Self.maxSubtitleBytes)
        guard Self.looksLikeText(data) else { throw OnlineSubtitleError.unsupportedFile }
        return (data, String(((object["file_name"] as? String) ?? "subtitle.srt").prefix(120)))
    }

    /// The file link must be HTTPS on opensubtitles.com or one of its sub-domains.
    static func isAllowedDownload(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil else { return false }
        return host == host_root || host.hasSuffix("." + host_root)
    }
    private static let host_root = "opensubtitles.com"

    /// Not a zip, gzip, PDF or picture; mostly text.
    static func looksLikeText(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0x50, 0x4B]) || head.starts(with: [0x1F, 0x8B]) || head.starts(with: [0x25, 0x50]) || head.starts(with: [0x89, 0x50]) || head.starts(with: [0xFF, 0xD8]) { return false }
        let sample = data.prefix(4096)
        // UTF-16 text has NULs by design; anything else with NULs is binary.
        if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) { return true }
        return !sample.contains(0)
    }
}
