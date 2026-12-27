import Foundation

/// Starts tools/stand-in-plex (Plex's media server and plex.tv on 127.0.0.1, see its README) and talks to it. Call `stop()` in tearDown.
final class PlexStandIn {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    struct Options {
        var seed = 1
        /// Files served as media parts; empty means the fixtures.
        var media: [URL] = []
        var subtitle: URL?
        var realDurations = false
        /// "full" or "missing-link": https for the media server.
        var tls: String?
        var seconds = 300.0
    }

    /// `peakAtOnce` counts what the server sees together. When answers are quick it can be less than what the client had under way:
    /// prove a limit such as "never more than six" with `fault("slow", ["delay": "20"])`, then it is exact.
    struct Counts: Decodable {
        let total: Int, atOnce: Int, peakAtOnce: Int, conversions: Int, canceled: Int, bytes: Int
        let wrongToken: Int, accountTokenAtServer: Int, trap: Int, trapWithToken: Int, sessions: Int
        let kinds: [String: Int]
        let openSessions: [String]
        /// Seconds since the last request, nil before the first.
        let idle: Double?
        /// The media server's port takes connections (not while it is gone or moving).
        let listening: Bool
    }

    struct Seen: Decodable {
        let role: String, kind: String, method: String, path: String
        let query: [String: String], headers: [String: String]
    }

    struct Answer {
        let status: Int
        let headers: [String: String]
        let body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var container: [String: Any] { json["MediaContainer"] as? [String: Any] ?? [:] }
        var items: [[String: Any]] { container["Metadata"] as? [[String: Any]] ?? [] }
    }

    static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let script = repository.appendingPathComponent("tools/stand-in-plex/stand_in.py")
    static let python = ["/opt/homebrew/bin/python3", "/usr/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }

    private(set) var server: URL
    let tv: URL
    let accountToken: String
    private(set) var serverToken: String
    let machineIdentifier: String
    /// With TLS: "root" (trust this), "link" (the one "missing-link" leaves out), "issuer".
    let certificates: [String: URL]
    private let process: Process

    /// Without a proxy, a cache or cookies: nothing leaves the Mac and nothing stays.
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    init(_ options: Options = Options()) throws {
        guard let python = Self.python else { throw Failure(description: "no python3") }
        var arguments = ["-I", Self.script.path, "--seed", "\(options.seed)", "--seconds", "\(options.seconds)",
                         "--parent", "\(ProcessInfo.processInfo.processIdentifier)"]
        for file in options.media { arguments += ["--media", file.path] }
        if let subtitle = options.subtitle { arguments += ["--subtitle", subtitle.path] }
        if options.realDurations { arguments.append("--real-durations") }
        if let tls = options.tls { arguments += ["--tls", tls] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        self.process = process
        do {
            let line = try Self.firstLine(output.fileHandleForReading, seconds: 30)
            guard let ready = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let server = (ready["server"] as? String).flatMap(URL.init(string:)),
                  let tv = (ready["tv"] as? String).flatMap(URL.init(string:)),
                  let account = ready["accountToken"] as? String, let token = ready["serverToken"] as? String,
                  let machine = ready["machineIdentifier"] as? String
            else { throw Failure(description: "the stand-in said something else: \(String(decoding: line, as: UTF8.self))") }
            self.server = server
            self.tv = tv
            accountToken = account
            serverToken = token
            machineIdentifier = machine
            certificates = (ready["certificates"] as? [String: String] ?? [:]).mapValues { URL(fileURLWithPath: $0) }
        } catch {
            Self.end(process)
            throw error
        }
    }

    private static func firstLine(_ handle: FileHandle, seconds: Double) throws -> Data {
        var line = Data()
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var waiting = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 100) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(handle.fileDescriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            line.append(contentsOf: buffer[0..<count])
            if let newline = line.firstIndex(of: 10) { return line.prefix(upTo: newline) }
        }
        throw Failure(description: "the stand-in did not start")
    }

    // MARK: Stopping

    /// Asks it to end and waits. Never by force: what does not end by itself ends with its parent or its time limit.
    @discardableResult
    func stop() -> Bool {
        session.invalidateAndCancel()
        return Self.end(process)
    }

    @discardableResult
    private static func end(_ process: Process) -> Bool {
        func wait(_ seconds: Double) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while process.isRunning, Date() < end { usleep(20_000) }
            return !process.isRunning
        }
        if !process.isRunning { return true }
        process.terminate()
        if wait(10) { return true }
        process.interrupt()
        return wait(5)
    }

    // MARK: Asking

    /// A request as a player would send it: JSON asked for, a client identifier, the role's token. `headers` add or replace.
    func request(_ path: String, tv onTV: Bool = false, method: String = "GET", headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: URL(string: (onTV ? tv : server).absoluteString + path)!)
        request.httpMethod = method
        let standard = ["Accept": "application/json", "X-Plex-Client-Identifier": "stand-in-test-client",
                        "X-Plex-Product": "Reel", "X-Plex-Token": onTV ? accountToken : serverToken]
        for (name, value) in standard.merging(headers, uniquingKeysWith: { $1 }) where !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    func send(_ request: URLRequest, seconds: Double = 20, through other: URLSession? = nil) throws -> Answer {
        var request = request
        request.timeoutInterval = seconds
        let done = DispatchSemaphore(value: 0)
        var result: Result<Answer, Error> = .failure(Failure(description: "no answer"))
        let task = (other ?? session).dataTask(with: request) { data, response, error in
            if let response = response as? HTTPURLResponse, error == nil {
                var headers: [String: String] = [:]
                for (name, value) in response.allHeaderFields { headers["\(name)"] = "\(value)" }
                result = .success(Answer(status: response.statusCode, headers: headers, body: data ?? Data()))
            } else if let error {
                result = .failure(error)
            }
            done.signal()
        }
        task.resume()
        if done.wait(timeout: .now() + seconds + 5) == .timedOut {
            task.cancel()
            throw Failure(description: "no answer in \(seconds) s")
        }
        return try result.get()
    }

    func get(_ path: String, tv: Bool = false, method: String = "GET", headers: [String: String] = [:], seconds: Double = 20) throws -> Answer {
        try send(request(path, tv: tv, method: method, headers: headers), seconds: seconds)
    }

    /// One page, with both paging headers.
    func page(_ path: String, start: Int = 0, size: Int = 120) throws -> Answer {
        try get(path, headers: ["X-Plex-Container-Start": "\(start)", "X-Plex-Container-Size": "\(size)"])
    }

    // MARK: Telling it (on the plex.tv port, which never goes away)

    @discardableResult
    private func control(_ path: String) throws -> Data {
        let answer = try get("/stand-in/" + path, tv: true)
        guard answer.status == 200 else { throw Failure(description: "\(path): \(String(decoding: answer.body, as: UTF8.self))") }
        if let url = (answer.json["server"] as? String).flatMap(URL.init(string:)) { server = url }
        if let token = answer.json["serverToken"] as? String { serverToken = token }
        return answer.body
    }

    /// Switches a fault of the README on. "revoke" (a new server token) and "move" (another port) happen at once, and
    /// `server` and `serverToken` here follow them: keep the old values first if a test needs them. A fault is the media
    /// server's unless `role` says "tv"; a name or parameter it does not know throws.
    func fault(_ name: String, _ parameters: [String: String] = [:]) throws {
        var items = [URLQueryItem(name: "fault", value: name)]
        items += parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var query = URLComponents()
        query.queryItems = items
        try control("fault?" + (query.percentEncodedQuery ?? ""))
    }

    /// Every fault off, or the named one.
    func faultsOff(_ name: String? = nil) throws {
        try control("fault?fault=off" + (name.map { "&name=" + $0 } ?? ""))
    }

    /// Counts and faults back to nothing.
    func reset() throws { try control("reset") }

    /// Titles that have just arrived, or `days` ago, the first of them the newest: "movie", or "episode" (of the last show).
    /// The library's contentChangedAt goes up. Returns their rating keys.
    @discardableResult
    func add(_ kind: String = "movie", title: String? = nil, days: Int = 0, count: Int = 1) throws -> [String] {
        struct Added: Decodable { let added: [String] }
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "kind", value: kind), URLQueryItem(name: "days", value: "\(days)"),
                            URLQueryItem(name: "count", value: "\(count)")] + (title.map { [URLQueryItem(name: "title", value: $0)] } ?? [])
        return try JSONDecoder().decode(Added.self, from: control("add?" + (query.percentEncodedQuery ?? ""))).added
    }

    /// What the person does in the browser after Sign In.
    func claim() throws { try control("claim") }

    func counts() throws -> Counts { try JSONDecoder().decode(Counts.self, from: control("counts")) }

    func requests(last: Int = 50) throws -> [Seen] {
        struct All: Decodable { let requests: [Seen] }
        return try JSONDecoder().decode(All.self, from: control("requests?last=\(last)")).requests
    }
}
