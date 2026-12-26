import XCTest
@testable import Reel

/// What the first round left open.
@MainActor
final class Hunt8CMoreTests: XCTestCase {
    private var servers: [HuntR1LostServerTests.Server] = []
    private var stub: StubServer?
    private var models: [PlayerModel] = []

    override func setUp() { NetworkSettings.shared.cacheMode = .lowLatency }
    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        servers.forEach { $0.stub.stop() }
        servers = []
        stub?.stop(); stub = nil
        NetworkSettings.shared.cacheMode = .normal
    }

    private func player(_ urls: [URL], place: Double? = nil) -> PlayerModel {
        let model = PlayerModel(preferences: K6.preferences())
        models.append(model)
        model.volume = 0
        if let place { model.preferences.savePosition(place, for: urls[0], duration: 60) }
        model.open(urls[0], playlist: Playlist.explicit(urls), autoplay: true)
        return model
    }

    /// The film comes to its end by itself, and the server says "busy" for the next one, for two seconds.
    func testTheListMovesOnByItselfAndTheNextFilmIsBusy() throws {
        let film = try Data(contentsOf: K6.film("mkv")), server = try StubServer(), fault = H8C.Fault()
        stub = server
        server.serve("/one.mkv", data: film, .init(contentType: "video/x-matroska", chunk: 65_536))
        server.route("/two.mkv") { _, c in if let way = fault.way { fault.hit(); H8C.fail(way, c); return }; server.respond(c, type: "video/x-matroska", body: film) }
        let one = server.base("/one.mkv"), two = server.base("/two.mkv"), model = player([one, two, server.base("/one.mkv?again")], place: 55)
        fault.way = .busy
        K6.spin(30) { model.url == two }
        K6.spin(2)
        fault.way = nil
        K6.spin(10)
        h8cLog(H8C.say("automatic next, busy for 2 s", model, two), "asked \(fault.failed)")
        XCTAssertTrue(model.isPlaying)
    }

    /// A film whose server is away for longer than all the tries: what is said, what stays of the place, and what Play does afterwards.
    func testAFilmWhoseServerIsAwayForAMinute() throws {
        for way in [HuntR1LostServerTests.Way.hangsUp, .gone] {
            let server = try HuntR1LostServerTests.Server(try K6.film("mkv"))
            servers.append(server)
            let model = player([server.url, try K6.film("mp4")], place: 20)
            K6.spin(20) { model.isPlaying && model.currentTime > 21 }
            server.way = way
            model.seek(to: 40)
            let began = Date()
            var words: [String] = []
            K6.spin(80) {
                if let t = model.hud?.text, words.last != t { words.append(t) }
                if case .failed = model.status { return true }
                return model.url != server.url
            }
            h8cLog(H8C.say("film \(way) for a minute", model, server.url), "after \(Int(Date().timeIntervalSince(began))) s, refused \(server.failed)", words)
            server.way = nil
            K6.spin(3)
            model.togglePlayPause()
            K6.spin(12) { model.isPlaying && model.currentTime > 41 }
            h8cLog(H8C.say("film \(way), server well again, Play pressed", model, server.url))
            XCTAssertEqual(model.url, server.url)
            XCTAssertNotNil(model.preferences.savedPosition(for: server.url))
            model.shutdown()
        }
    }

    /// The film is "not found" for three seconds in the middle (a file server that restarts), then it is there again.
    func testAFilmThatIsNotFoundForAMoment() throws {
        for way in [HuntR1LostServerTests.Way.gone, .busy] {
            let server = try HuntR1LostServerTests.Server(try K6.film("mkv"))
            servers.append(server)
            let model = player([server.url], place: 20)
            K6.spin(20) { model.isPlaying && model.currentTime > 21 }
            server.way = way
            model.seek(to: 40)
            var words: [String] = []
            K6.spin(3) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
            server.way = nil
            K6.spin(25) { if let t = model.hud?.text, words.last != t { words.append(t) }; return model.isPlaying && model.currentTime > 42 }
            h8cLog(H8C.say("film \(way) for 3 s", model, server.url), "refused \(server.failed)", words)
            XCTAssertTrue(model.isPlaying, "\(way)")
            model.shutdown()
        }
    }

    /// The file host sends something that is no subtitle, or a subtitle that was cut off (its length says so).
    func testASubtitleDownloadThatIsAWebPage() throws {
        for (name, body) in [("page", "<!DOCTYPE html><html><head><title>Just a moment...</title></head><body><p>Checking your browser</p></body></html>"), ("nothing in it", "\n\n")] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("h8c-online-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let model = player([try K6.film("mkv")])
            model.onlineEnv.credentials = OpenSubtitlesCredentials(store: MemorySecretStore())
            model.onlineEnv.credentials.save(apiKey: "K", username: "u", password: "p")
            model.onlineEnv.store = OnlineSubtitleStore(directory: dir)
            model.onlineEnv.makeClient = { OpenSubtitlesClient(apiKey: $0, session: OpenSubtitlesClient.makeSession(protocolClasses: [StubSubtitleProtocol.self]), userAgent: "Reel v9.9") }
            StubSubtitleProtocol.reset { r in
                switch r.url?.path {
                case "/api/v1/login": return (200, [:], Data("{\"token\":\"T\"}".utf8))
                case "/api/v1/download": return (200, [:], Data("{\"link\":\"https://www.opensubtitles.com/d/x.srt\"}".utf8))
                default: return (200, [:], Data(body.utf8))
                }
            }
            K6.spin(15) { model.isPlaying }
            model.downloadOnlineSubtitle(OnlineSubtitleResult(fileID: 5, fileName: "x.srt", language: "en", release: "Rel", downloadCount: 0, hearingImpaired: false, fromTrusted: false, hashMatch: false))
            var words: [String] = []
            K6.spin(6) { if let t = model.hud?.text, words.last != t { words.append(t) }; return false }
            let saved = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            h8cLog("H8C subtitle \(name): sheet says \(model.online.phase) \(model.online.savedName ?? "-") message \(model.online.message ?? "-"), picture says \(words), saved files \(saved.count), tracks \(model.externalSubtitles.map { "\($0.track.count) lines" }), active \(model.activeExternalSubtitleID != nil)")
            XCTAssertNotEqual(model.online.phase, .done, name)
            XCTAssertEqual(model.online.message, OnlineSubtitleError.unsupportedFile.errorDescription, name)
            XCTAssertEqual(saved, [], name)
            model.shutdown()
        }
    }
}
