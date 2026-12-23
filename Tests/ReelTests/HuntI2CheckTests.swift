import CFFmpeg
import XCTest
@testable import Reel

/// The check of lane I2: what is said when something is left out, the station message, very long log lines, and two paths run from end to end. Loopback only.
@MainActor
final class HuntI2CheckTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-i2c-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(folder)
        folder = folder.resolvingSymlinksInPath()
    }

    @discardableResult
    private func write(_ name: String, _ text: String = "x") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
    }

    private func wait(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: What is said when something is left out

    func testPlaylistsLeftOutInsideAPlaylistAreCounted() async throws {
        let count = PlaylistFile.maximumNestedFiles + 5
        for i in 0..<count { try write("album\(i).m3u", "song.mp3\n") }
        try write("song.mp3")
        let top = try write("all.m3u", (0..<count).map { "album\($0).m3u" }.joined(separator: "\n"))
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.openPlaylistFile(top)
        await wait(10) { model.url != nil }
        XCTAssertEqual(model.hud?.text, "Playlist opened: 5 playlists inside it left out")
        let plan = await LaunchPlan.load(options: LaunchOptions(), inputs: [top], languages: [])
        XCTAssertEqual(plan.leftOut, "5 playlists inside it left out")
    }

    func testAListDroppedOnThePanelSaysWhatWasLeftOut() async throws {
        try write("a.mkv")
        let refused = try write("refused.m3u", "ftp://127.0.0.1/a.mp3\nsmb://127.0.0.1/b.mp3\n")
        let some = try write("some.m3u", "a.mkv\nftp://127.0.0.1/a.mp3\n")
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.addToPlaylist([refused])
        await wait(3) { model.hud != nil }
        XCTAssertEqual(model.hud?.text, "Nothing in this playlist can be played")
        model.addToPlaylist([some])
        await wait(3) { model.hud?.text?.hasPrefix("Playlist added") == true }
        XCTAssertEqual(model.hud?.text, "Playlist added: 1 left out")
    }

    func testAFeedSaysThatItHasMoreEpisodesThanAreListed() throws {
        func feed(_ count: Int) -> Data {
            Data(("<rss><channel><title>L</title>" + (0..<count).map { "<item><title>E\($0)</title><enclosure url=\"http://127.0.0.1/\($0).mp3\"/></item>" }.joined() + "</channel></rss>").utf8)
        }
        XCTAssertEqual(try PodcastFeed.parse(feed(1500)).countText, "First 500 of 1500 episodes")
        XCTAssertEqual(try PodcastFeed.parse(feed(500)).countText, "500 episodes")
        XCTAssertEqual(try PodcastFeed.parse(feed(3)).countText, "3 episodes")
    }

    func testAddingFromTheCommandLineSaysWhatWasLeftOut() async throws {
        try write("a.mkv")
        try write("b.mkv")
        let some = try write("some.m3u", "b.mkv\nftp://127.0.0.1/a.mp3\n")
        let manager = WindowManager()
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.open(fixture("pattern-mpeg2-mp2.ts"))
        await wait(10) { model.hasMedia }
        XCTAssertTrue(model.hasMedia)
        manager.current = model
        var options = LaunchOptions()
        options.enqueue = true
        let plan = await LaunchPlan.load(options: options, inputs: [some], languages: [])
        manager.performLaunch(plan)
        XCTAssertEqual(model.hud?.text, "Added to the playlist, 1 left out")
    }

    func testOpeningFromTheCommandLineSaysWhatWasLeftOut() async throws {
        let some = try write("some.m3u", fixture("pattern-mpeg2-mp2.ts").path + "\nftp://127.0.0.1/a.mp3\ngone.mkv\n")
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        let plan = await LaunchPlan.load(options: LaunchOptions(), inputs: [some], languages: [])
        WindowManager().performLaunch(plan, into: model)
        XCTAssertEqual(model.hud?.text, "Playlist opened: 1 missing, 1 left out")
    }

    func testAListOnThePanelThatAddsNothingDoesNotSayItWasAdded() async throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("broken.m3u"), withIntermediateDirectories: true)
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.addToPlaylist([try write("outer.m3u", "broken.m3u\n")])
        await wait(3) { model.hud != nil }
        XCTAssertEqual(model.hud?.text, "This playlist is empty")
    }

    /// `ls > all.m3u` writes the list's own name into it. Nothing is lost by passing over it, so nothing is said.
    func testAListThatIsAlreadyInIsNotCountedAsLeftOut() throws {
        try write("a.mkv")
        try write("one.m3u", "a.mkv\n")
        for list in [try write("all.m3u", "a.mkv\nall.m3u\n"), try write("twice.m3u", "one.m3u\none.m3u\n")] {
            let contents = PlaylistImport.contents(of: [list], languages: [])
            XCTAssertEqual(contents.groups.flatMap(\.urls).map(\.lastPathComponent), ["a.mkv"])
            XCTAssertNil(contents.leftOut, list.lastPathComponent)
        }
        try write("broken.xspf", "not a list")
        let withBroken = try write("some.m3u", "a.mkv\nbroken.xspf\n")
        XCTAssertEqual(PlaylistImport.contents(of: [withBroken], languages: []).leftOut, "1 playlist inside it left out")
    }

    // MARK: The station message

    func testTheStationMessageGoesWhenAMovieIsOpenedInstead() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/slow.pls") { [server] _, conn in Thread.sleep(forTimeInterval: 1); server.respond(conn, status: "404 Not Found", type: "text/plain", text: "") }
        let symbol = "dot.radiowaves.left.and.right"
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.openNetworkStream(server.base("/slow.pls"))
        XCTAssertEqual(model.hud?.symbol, symbol)
        model.open(fixture("pattern-mpeg2-mp2.ts"))
        XCTAssertNotEqual(model.hud?.symbol, symbol)
    }

    func testTheStationMessageGoesWhenTheAnswerIsThereOrSomethingNewerIsOpened() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.route("/gone.pls") { [server] _, conn in Thread.sleep(forTimeInterval: 0.3); server.respond(conn, status: "404 Not Found", type: "text/plain", text: "") }
        let symbol = "dot.radiowaves.left.and.right"
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.openNetworkStream(server.base("/gone.pls"))
        XCTAssertEqual(model.hud?.symbol, symbol)
        await wait(5) { if case .failed = model.status { return true }; return false }
        XCTAssertNotEqual(model.hud?.symbol, symbol, "the error is on screen, nothing is being read any more")
        model.openNetworkStream(server.base("/gone.pls"))
        XCTAssertEqual(model.hud?.symbol, symbol)
        model.openNetworkStream(server.base("/stream.mp3"))
        XCTAssertNotEqual(model.hud?.symbol, symbol, "a plain stream was opened instead")
    }

    // MARK: The log

    func testTheMessageAfterAVeryLongOneIsKept() {
        _ = FFmpeg.configure
        let marker = "i2-after-\(UUID().uuidString.prefix(8))"
        _ = ReconnectLog.take()
        reel_log_emit(AV_LOG_ERROR, String(repeating: "x", count: 1200))
        reel_log_emit(AV_LOG_ERROR, marker)
        reel_log_emit(AV_LOG_ERROR, String(repeating: "x", count: 1200))
        reel_log_emit(AV_LOG_WARNING, "Will reconnect at 5 in 0 second(s), error=End of file.")
        XCTAssertEqual(LogStore.shared.snapshot().filter { $0.message == marker }.count, 1)
        XCTAssertEqual(ReconnectLog.take(), 1)
    }

    /// FFmpeg's own lines at Debug: a stored login, a redirect with another login, cookies, a key address and segments with tokens.
    func testNoSecretReachesTheLogFromARealStream() throws {
        _ = FFmpeg.configure
        let server = try StubServer()
        defer { server.stop(); LogStore.setViewerLevel(nil) }
        let port = server.port
        let media = try Data(contentsOf: fixture("pattern-mpeg2-mp2.ts"))
        server.route("/start") { [server] _, conn in
            server.respond(conn, status: "302 Found", type: "text/plain", text: "", extra: "Set-Cookie: id=SECRETc; Path=/\r\nLocation: http://usr:SECRETr@127.0.0.1:\(port)/live/list.m3u8?token=SECRETt\r\n")
        }
        server.route("/live/list.m3u8") { [server] _, conn in
            server.respond(conn, type: "application/vnd.apple.mpegurl", text: "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXT-X-KEY:METHOD=AES-128,URI=\"http://own:SECRETk@127.0.0.1:\(port)/key?key=SECRETk\"\n#EXTINF:6,\nhttp://own:SECRETk@127.0.0.1:\(port)/seg0.ts?sig=SECRETs\n#EXT-X-ENDLIST\n")
        }
        server.route("/key") { [server] _, conn in server.respond(conn, type: "x", body: Data(count: 16)) }
        server.route("/seg") { [server] _, conn in server.respond(conn, type: "video/mp2t", body: media) }
        LogStore.setViewerLevel(.debug)
        LogStore.shared.clear()
        CredentialVault.shared.store(.init(user: "own", password: "SECRETp"), for: server.base("/start"), remember: false)
        _ = try? MediaProbe.open(server.base("/start?token=SECRETt"), interrupt: IOInterruptToken())
        let lines = LogStore.shared.snapshot().map(\.message)
        XCTAssertTrue(server.requests.contains { $0.path == "/seg0.ts" }, "the whole chain ran")
        XCTAssertTrue(lines.contains { $0.contains("/live/list.m3u8") }, "the lines are kept")
        let logins = ["own:SECRETp", "usr:SECRETr", "own:SECRETk"].map { Data($0.utf8).base64EncodedString() }
        for line in lines { XCTAssertFalse((["SECRET"] + logins).contains { line.contains($0) }, line) }
    }

    // MARK: A live stream description under a .m3u name

    func testAnHLSStreamNamedM3UReallyPlays() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let media = try Data(contentsOf: fixture("pattern-mpeg2-mp2.ts"))
        for i in 0...1 { server.serve("/tv/seg\(i).ts", data: media, .init(contentType: "video/mp2t")) }
        server.route("/tv/live.m3u") { [server] _, conn in
            server.respond(conn, type: "audio/x-mpegurl", text: "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:3,\nseg0.ts\n#EXTINF:3,\nseg1.ts\n#EXT-X-ENDLIST\n")
        }
        let model = PlaylistHarness.makeModel()
        defer { model.shutdown() }
        model.openNetworkStream(server.base("/tv/live.m3u"))
        await wait(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.duration, 6, accuracy: 0.5)
    }
}
