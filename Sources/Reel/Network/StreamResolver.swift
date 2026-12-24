import Foundation

/// Turns a station or stream playlist address (.pls, .m3u, .xspf, .asx on a web server) into the first stream it
/// lists. Internet radio sites hand out these small files; the player needs the stream. Playlist FILES on disk, saving
/// them and playing them as a list belong to the playlist feature; this only resolves one remote entry. The download is
/// small (256 KB), time limited (10 s), follows at most 5 redirects, only to http or https, and the result must itself
/// be an address Reel allows.
enum StreamResolver {
    static let extensions: Set<String> = ["pls", "m3u", "xspf", "asx"]
    static let maxBytes = 262_144

    static func needsResolving(_ url: URL) -> Bool {
        let scheme = NetworkSource.scheme(of: url)
        return (scheme == "http" || scheme == "https") && extensions.contains(url.pathExtension.lowercased())
    }

    enum Failure: Error, LocalizedError {
        case nothingInside, notAllowed(String), network(String)
        var errorDescription: String? {
            switch self {
            case .nothingInside: "The playlist does not list a stream"
            case .notAllowed(let why): why
            case .network(let why): why
            }
        }
    }

    // MARK: Parsing (pure, bounded)

    /// The first stream address in the text of a playlist of the given kind (`pls`, `m3u`, `xspf`, `asx`), resolved against `base`.
    static func firstEntry(in data: Data, kind: String, base: URL) -> URL? {
        guard data.count <= maxBytes else { return nil }
        var candidate: String?
        switch kind.lowercased() {
        case "xspf":
            guard let root = try? BoundedXML.parse(data) else { return nil }
            candidate = root.descendants().first { $0.local == "location" && !$0.trimmed.isEmpty }?.trimmed
        case "asx":
            guard let root = try? BoundedXML.parse(data) else { return nil }
            candidate = root.descendants().first { $0.local == "ref" && $0.attribute("href") != nil }?.attribute("href")
        default:
            // An HLS description under a .m3u name is the stream itself: its lines are pieces of it, not stations.
            if kind.lowercased() == "m3u", PlaylistFile.isHLSManifest(data) { return base }
            let text = String(decoding: data, as: UTF8.self)
            for raw in text.split(whereSeparator: \.isNewline).prefix(2000) {
                let line = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
                if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
                if kind.lowercased() == "pls" {
                    if line.lowercased().hasPrefix("file"), let eq = line.firstIndex(of: "=") { candidate = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces); break }
                } else { candidate = line; break }
            }
        }
        guard let candidate, candidate.count <= 4096, let url = URL(string: candidate, relativeTo: base)?.absoluteURL, url.scheme != nil else { return nil }
        return url
    }

    // MARK: Fetching

    static func resolve(_ url: URL) async throws -> URL {
        let data = try await fetch(url)
        guard let entry = firstEntry(in: data, kind: url.pathExtension, base: url) else { throw Failure.nothingInside }
        // A playlist cannot lead to a local file or to a protocol Reel does not allow.
        switch NetworkSource.decision(for: entry) {
        case .allowed: return entry
        case .unavailable(let why), .refused(let why): throw Failure.notAllowed(why)
        }
    }

    /// A small bounded download for text the app parses itself (playlists, feeds, device descriptions). A longer answer is an error, or with
    /// `truncates` it is cut off at `maxBytes` and returned.
    static func fetch(_ url: URL, maxBytes: Int = StreamResolver.maxBytes, timeout: TimeInterval = 10, extraHeaders: [String: String] = [:], method: String = "GET", body: Data? = nil, truncates: Bool = false,
                      staysOnHost: Bool = false) async throws -> Data {
        let scheme = NetworkSource.scheme(of: url)
        guard scheme == "http" || scheme == "https" else { throw Failure.notAllowed("Only web addresses can be read here") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 1.5
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let delegate = RedirectLimit(staysOnHost: staysOnHost)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: NetworkSource.stripped(url))
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Reel", forHTTPHeaderField: "User-Agent")
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        if let login = CredentialVault.shared.credentials(for: url) {
            request.setValue("Basic " + Data("\(login.user):\(login.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw Failure.network(http.statusCode == 401 ? "The server wants a user name and password" : http.statusCode == 404 ? "The server does not have anything at this address" : "The server answered \(http.statusCode)")
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if truncates, data.count >= maxBytes { return data }
                if data.count > maxBytes { throw Failure.network("The answer was larger than \(maxBytes / 1024) KB, so it was not read") }
            }
            return data
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.network((error as NSError).code == NSURLErrorTimedOut ? "The server did not answer in time" : "Could not reach the server")
        }
    }

    /// At most 5 redirects, only to web addresses.
    final class RedirectLimit: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        /// For what a device on the network said about itself: it may move its pages, not send this Mac to another address.
        private let staysOnHost: Bool
        init(staysOnHost: Bool = false) { self.staysOnHost = staysOnHost }

        static func dropsLogin(from: URL?, to: URL?) -> Bool {
            from?.host?.lowercased() != to?.host?.lowercased() || from?.port != to?.port || (from?.scheme?.lowercased() == "https" && to?.scheme?.lowercased() != "https")
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            let n = lock.withLock { count += 1; return count }
            guard n <= 5, let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            if staysOnHost, request.url?.host?.lowercased() != task.originalRequest?.url?.host?.lowercased() { return nil }
            var next = request
            // A login belongs to the server it was typed for, not to wherever that server sends the request.
            // Nor to the same server on another port, or without the encryption it was sent under.
            if Self.dropsLogin(from: task.originalRequest?.url, to: request.url) { next.setValue(nil, forHTTPHeaderField: "Authorization") }
            return next
        }
    }
}
