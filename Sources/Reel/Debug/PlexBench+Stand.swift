import Foundation

/// The stand-in server, as the bench asks it.
struct PlexBenchStand: Sendable {
    struct Failure: Error, CustomStringConvertible { let description: String }

    let server: URL
    /// The stand-in's first server token.
    private let token = "STAND-IN-TOKEN-2"
    let session: URLSession

    init(server: URL) {
        self.server = server
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: configuration)
    }

    func data(_ path: String, query: [(String, String)] = [], headers: [String: String] = [:]) async throws -> Data {
        var parts = URLComponents(url: server, resolvingAgainstBaseURL: false)!
        parts.path = path
        if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var request = URLRequest(url: parts.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(description: "\(path): status \(status)") }
        return data
    }

    /// Nothing is asked of a server that does not say it is the stand-in.
    func identify() async throws {
        let counts = try? JSONSerialization.jsonObject(with: await data("/stand-in/counts")) as? [String: Any]
        guard counts?["total"] is Int else { throw Failure(description: "that is not the stand-in server") }
    }

    func requests() async throws -> Int {
        let counts = try JSONSerialization.jsonObject(with: await data("/stand-in/counts")) as? [String: Any]
        return counts?["total"] as? Int ?? -1
    }

    /// All films, read by the real title store.
    func films() async throws -> [PlexTitle] {
        let store = PlexTitleStore(library: PlexLibrary(id: "1", title: "Movies", kind: .movie, changedAt: -1), client: client(), disk: PlexDisk(root: Self.scratch("titles")))
        try await store.loadAgain()
        return await store.arranged(.title, show: .everything).titles
    }

    /// A folder for this run only.
    static func scratch(_ name: String) -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-plex-bench-\(ProcessInfo.processInfo.processIdentifier)-\(name)", isDirectory: true)
        ScratchFiles.removeAtExit(folder)
        return folder
    }

    /// One title as the real reading takes it.
    static func title(_ item: [String: Any]) -> PlexTitle? {
        guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
        return (try? JSONDecoder().decode(PlexItemAnswer.self, from: data))?.title
    }

    static let serverKey = PlexServerKey(machineIdentifier: "stand-in-machine-1")

    /// The real client over the real transport, with a sign-in kept in memory: what is measured is what Reel does.
    func client() -> PlexServerClient {
        let secrets = PlexMemorySecrets(PlexSecrets(clientIdentifier: "stand-in-client", accountToken: "STAND-IN-TOKEN-1", serverTokens: [Self.serverKey.raw: token]))
        let connection = PlexConnection(uri: server, address: "127.0.0.1", port: server.port ?? 0, reach: .home, isEncrypted: false)
        return PlexServerClient(server: Self.serverKey, connector: PlexBenchConnector(one: connection), transport: PlexURLTransport(), secrets: secrets)
    }
}

/// The wall's pictures and titles are Reel's own, over the stand-in.
typealias PlexBenchPictures = PlexPictures
typealias PlexBenchStore = PlexTitleStore

extension PlexPictures {
    convenience init(_ stand: PlexBenchStand, folder: URL) { self.init(client: stand.client(), disk: PlexDisk(root: folder)) }
}

extension PlexTitleStore {
    /// These titles as a library that was seen before: read from its file, nothing is asked.
    init(_ titles: [PlexTitle]) {
        let library = PlexLibrary(id: "1", title: "Movies", kind: .movie, changedAt: 1)
        let client = PlexBenchNoServer()
        let disk = PlexDisk(root: PlexBenchStand.scratch("seen"))
        let name = PlexDisk.name([client.server.raw, library.id])
        disk.write(PlexTitleFile.data(.init(changedAt: 1, titles: titles), owner: name), client.server, name, .titles, generation: disk.generation(client.server))
        self.init(library: library, client: client, disk: disk)
    }
}

private struct PlexBenchNoServer: PlexServing {
    let server = PlexBenchStand.serverKey
    func send<Answer>(_ request: PlexRequest<Answer>) async throws(PlexError) -> Answer { throw .noNetwork }
    func data(path: String, query: [(String, String)], maxBytes: Int, seconds: Double) async throws(PlexError) -> Data { throw .noNetwork }
    func openable(path: String, session: String) async throws(PlexError) -> OpenableMedia { throw .noNetwork }
    func connection() async -> PlexConnection? { nil }
}

private struct PlexBenchConnector: PlexConnecting {
    let one: PlexConnection
    func best(again: Bool) async throws(PlexError) -> PlexConnection { one }
}

/// The wall asks nothing else and reports nothing.
struct PlexBenchNothing: PlexQuerying, PlexReporting {
    func libraries() async throws(PlexError) -> [PlexLibrary] { throw .notSignedIn }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { throw .notSignedIn }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { throw .notSignedIn }
    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { throw .notSignedIn }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { throw .notSignedIn }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { throw .notSignedIn }
    func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {}
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
    func sendWaiting() async {}
    func waiting() async -> Int { 0 }
}
