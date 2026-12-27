import AppKit
import XCTest
@testable import Reel

/// A stand-in for a server's file on 127.0.0.1, the invented source that hands it out, and a player for it. Nothing here leaves the Mac.
@MainActor
final class PXSeam {
    nonisolated static let token = PlexSample.token
    /// "0" as the last part of the address: what the player would show without a title.
    nonisolated static let film = PlexItemAddress(server: PlexServerKey(machineIdentifier: "an invented server"), item: PlexItemID("4711")!, part: 0).url
    nonisolated static let other = PlexItemAddress(server: PlexServerKey(machineIdentifier: "an invented server"), item: PlexItemID("4712")!, part: 0).url
    nonisolated static let title = "The Paper Lighthouse"
    nonisolated static var serverKey: String { film.host() ?? "?" }

    let source = PlexSampleProvider()
    private(set) var servers: [StubServer] = []
    private(set) var models: [PlayerModel] = []

    init() { SourceItems.register(source) }

    func end() {
        models.forEach { $0.shutdown() }
        models = []
        SourceItems.remove()
        servers.forEach { $0.stop() }
        servers = []
    }

    static func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "\(name) is missing")
        return url
    }

    func server() throws -> StubServer {
        let server = try StubServer()
        servers.append(server)
        return server
    }

    /// The film on a server of its own, 40 seconds with titled chapters. The address ends in "0" and carries the invented token.
    @discardableResult
    func offer(_ item: URL = PXSeam.film, file: String = "chapters-titled.mkv", place: Double? = nil, name: String? = PXSeam.title, needsExtendedEngine: Bool = false,
               _ behavior: StubServer.FileBehavior? = nil, change: (inout PlexSampleProvider.Item) -> Void = { _ in }) throws -> StubServer {
        let server = try server()
        var how = behavior ?? StubServer.FileBehavior(chunk: 65_536)
        how.contentType = file.hasSuffix("mp4") ? "video/mp4" : "video/x-matroska"
        server.serve("/library/parts/0/1700000000/0", data: try Data(contentsOf: Self.fixture(file)), how)
        var entry = PlexSampleProvider.Item(media: OpenableMedia(url: Self.address(on: server), needsExtendedEngine: needsExtendedEngine), name: name, place: place)
        change(&entry)
        source.offer(item, entry)
        return server
    }

    /// Answers exactly the bytes that were asked for: the system player plays from nothing less.
    func serveExactly(_ file: String, on server: StubServer) throws {
        let data = try Data(contentsOf: Self.fixture(file))
        server.route("/library") { [server] request, conn in
            let bounds = request.headers["range"]?.dropFirst(6).split(separator: "-").compactMap { Int($0) } ?? []
            let from = bounds.first ?? 0, to = min(data.count - 1, bounds.count > 1 ? bounds[1] : data.count - 1)
            guard from <= to else { server.respond(conn, status: "416 Range Not Satisfiable", type: "text/plain", text: ""); return }
            server.respond(conn, status: bounds.isEmpty ? "200 OK" : "206 Partial Content", type: "video/mp4", body: data[from...to],
                           extra: "Accept-Ranges: bytes\r\n" + (bounds.isEmpty ? "" : "Content-Range: bytes \(from)-\(to)/\(data.count)\r\n"))
        }
    }

    static func address(on server: StubServer, token: String = PXSeam.token) -> URL { server.base("/library/parts/0/1700000000/0?X-Plex-Token=\(token)") }

    func player(_ mode: EngineSelector.Mode = .extended) -> PlayerModel {
        let preferences = K6.preferences()
        preferences.engineMode = mode
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        models.append(model)
        return model
    }

    /// Opens and waits until it plays (15 s at most).
    @discardableResult
    func play(_ url: URL = PXSeam.film, in model: PlayerModel, _ limit: Double = 15) -> Bool {
        model.open(url)
        K6.spin(limit) { model.isPlaying && model.currentTime > 0.2 || Self.failure(model) != nil }
        return model.isPlaying
    }

    static func failure(_ model: PlayerModel) -> String? { if case .failed(let text) = model.status { return text }; return nil }
}
