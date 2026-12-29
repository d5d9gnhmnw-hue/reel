import XCTest
@testable import Reel

private final class PXBox<T: Sendable>: @unchecked Sendable { var result: Result<T, Error>? }

/// Lane PX-PLAY: the stand-in server, the provider of this lane, and a player for it. Everything is on 127.0.0.1, with settings and an outbox of its own.
@MainActor
final class PXPlay {
    let standIn: PlexStandIn
    let transport = PlexURLTransport()
    let client: PlexServerClient
    let account: PlexAccount
    let secrets: PlexMemorySecrets
    let server: PlexServerInfo
    let outbox: PlexOutbox
    let folder: URL
    let reporter: PlexReporter
    let queries: PlexQueries
    let pictures: PlexPictures
    let provider: PlexProvider
    private(set) var models: [PlayerModel] = []

    /// `long`: every film is the 40 second one with titled chapters; else the eight fixtures of the stand-in.
    init(long: Bool = false, clock: Double = 0.5, realDurations: Bool = false, media: [URL] = []) throws {
        var options = PlexStandIn.Options()
        if long { options.media = [try PXSeam.fixture("chapters-titled.mkv")] }
        if !media.isEmpty { options.media = media }
        options.realDurations = realDurations
        standIn = try PlexStandIn(options)
        let transport = transport, standIn = standIn
        let (account, secrets, servers) = try Self.finish { try await PXNet.signedIn(standIn, transport: transport) }
        self.account = account
        self.secrets = secrets
        server = try XCTUnwrap(servers.first)
        let id = server.id, info = server
        let client = try Self.finish { () async -> PlexServerClient in
            await account.allowUnencrypted(id)
            return await PlexNet.client(for: info, transport: transport, secrets: secrets, account: account)
        }
        self.client = client
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("PXPlay-" + UUID().uuidString)
        outbox = PlexOutbox(folder: folder)
        reporter = PlexReporter(client: client, outbox: outbox)
        let disk = PlexDisk(root: folder.appendingPathComponent("disk"))
        queries = PlexQueries(client: client, disk: disk)
        pictures = PlexPictures(client: client, disk: disk)
        provider = PlexProvider(clock: clock)
        provider.connect(PlexLink(server: server.id, client: Task { client as any PlexServing }, queries: queries, pictures: pictures, reports: reporter))
        PlexPlayer.provider = provider
        SourceItems.register(provider)
    }

    func end() {
        models.forEach { $0.shutdown() }
        models.forEach { $0.close() }
        models = []
        SourceItems.remove()
        PlexPlayer.provider = .shared
        transport.close()
        standIn.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Runs an async call to its end while the main loop goes on (10 s at most).
    static func finish<T: Sendable>(_ limit: Double = 15, _ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = PXBox<T>(), lock = NSLock()
        Task.detached {
            let result: Result<T, Error>
            do { result = .success(try await body()) } catch { result = .failure(error) }
            lock.withLock { box.result = result }
        }
        K6.spin(limit) { lock.withLock { box.result != nil } }
        return try XCTUnwrap(lock.withLock { box.result }, "no answer in \(limit) s").get()
    }

    func player() -> PlayerModel {
        let preferences = K6.preferences()
        preferences.engineMode = .automatic
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        models.append(model)
        return model
    }

    func url(_ number: String, part: Int = 0) -> URL { PlexItemAddress(server: server.id, item: PlexItemID(number)!, part: part).url }

    /// Plays and waits until it plays or has failed (20 s at most).
    @discardableResult
    func play(_ numbers: [String], from start: PlexStart = .resume, title: String? = nil, parts: Int = 1, in model: PlayerModel? = nil) -> PlayerModel {
        let model = model ?? player()
        PlexPlayer.play(numbers.map { PlexPlayable(item: PlexItemID($0)!, title: title ?? "Film \($0)", duration: 40, parts: parts) }, from: start, server: server.id, in: model)
        K6.spin(20) { model.isPlaying && model.currentTime > 0.2 || PXSeam.failure(model) != nil }
        return model
    }

    /// What another device left on the server.
    func place(_ number: String, _ seconds: Double) throws {
        let answer = try standIn.get("/:/timeline?ratingKey=\(number)&key=/library/metadata/\(number)&state=stopped&time=\(Int(seconds * 1000))", method: "POST")
        XCTAssertEqual(answer.status, 200)
    }

    func item(_ number: String) throws -> [String: Any] { try XCTUnwrap(standIn.get("/library/metadata/\(number)").items.first) }

    /// What the server was told about a title.
    func reports(_ number: String? = nil) throws -> [PlexStandIn.Seen] {
        try standIn.requests(last: 500).filter { $0.path == "/:/timeline" && $0.headers.keys.contains { $0.lowercased() == "x-plex-session-identifier" } && (number == nil || $0.query["ratingKey"] == number) }
    }

    func requests(_ path: String) throws -> [PlexStandIn.Seen] { try standIn.requests(last: 500).filter { $0.path == path } }
}
