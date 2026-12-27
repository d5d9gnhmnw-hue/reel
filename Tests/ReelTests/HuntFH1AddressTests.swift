import XCTest
@testable import Reel

/// Lane FH1 (hardening of 2.0): a server's address goes to that server and to nobody else, and nothing a server sends leads Reel to another host.
@MainActor
final class HuntFH1AddressTests: XCTestCase {
    private var px: PXSeam!

    override func setUp() { px = PXSeam(); LogStore.shared.clear() }
    override func tearDown() { px.end(); px = nil }

    /// Help ▸ Check This Server opens the film's file the way the player does. A server that answers with a list of parts in place of the file
    /// names other hosts in it; the player refuses that (PlexSeamTests), and so must the check.
    func testTheCheckOfAServerAsksNoHostThatAListOfPartsNames() async throws {
        let stranger = try px.server(), server = try px.server()
        let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n\(stranger.base("/p0.ts").absoluteString)\n#EXT-X-ENDLIST\n"
        server.route("/library") { _, conn in server.respond(conn, type: "application/vnd.apple.mpegurl", text: list) }
        let found = await PlexSelfCheck.ffmpegProbe(OpenableMedia(url: PXSeam.address(on: server)))
        XCTAssertGreaterThan(server.requests.count, 0, "this test shows nothing")
        XCTAssertEqual(stranger.requests.count, 0, "a part was asked for: \(stranger.requests.map(\.path))")
        XCTAssertFalse(found.opened)
        XCTAssertFalse(found.failure.isEmpty)
    }

    /// The film itself is still opened by the check.
    func testTheCheckOfAServerStillOpensAFilm() async throws {
        let server = try px.offer()
        let found = await PlexSelfCheck.ffmpegProbe(OpenableMedia(url: PXSeam.address(on: server)))
        XCTAssertTrue(found.opened, found.failure)
        XCTAssertNotNil(found.jumpEarly)
        XCTAssertFalse(found.codec.isEmpty)
    }

    /// What FFmpeg writes while a title plays and breaks goes into the log, which a person may export and send on. A name under plex.direct is blanked there
    /// (PlexCanaryTests); a server reached by its number at home, or under a name of its owner's, must not stand there either, nor the path of the file on it.
    func testTheAddressOfATitlesServerIsNotInTheLog() throws {
        let server = try px.offer(place: nil, StubServer.FileBehavior(chunk: 16_384, pace: 0.25))
        px.source.answer { _ in .ordinary }
        NetworkSettings.shared.reconnectAutomatically = false
        defer { NetworkSettings.shared.reconnectAutomatically = true }
        let model = px.player()
        XCTAssertTrue(px.play(in: model), "\(String(describing: PXSeam.failure(model)))")
        K6.spin(1)
        server.stop()
        K6.spin(20) { PXSeam.failure(model) != nil }
        model.close()
        model.open(PXSeam.film)
        K6.spin(20) { PXSeam.failure(model) != nil }
        let lines = LogStore.shared.snapshot().map { "\($0.subsystem) \($0.message)" }
        XCTAssertGreaterThan(lines.count, 0, "an empty log proves nothing")
        let port = try XCTUnwrap(PXSeam.address(on: server).port)
        let told = lines.filter { $0.contains("127.0.0.1") || $0.contains("\(port)") || $0.contains("/library/parts") }
        XCTAssertEqual(told, [], "the log names the server")
        let exported = LogExport.text(lines: LogStore.shared.snapshot(), level: .debug, subsystem: nil, query: "", range: .all, includeFileNames: true, header: DiagnosticReport.text(model: model), now: Date())
        XCTAssertFalse(exported.contains("127.0.0.1:\(port)"), "the exported log names the server")
    }

    /// The rule itself: a name of the owner's own wherever it stands, a number only together with its port, and nothing at all for somebody who never opened a title.
    func testAServersNumberOrOwnNameIsBlankedOnlyWhereItIsMeant() {
        SourceItems.forgetServers()
        defer { SourceItems.forgetServers() }
        let untouched = "Connection to tcp://192.168.1.2:32400?timeout=5 failed: Connection refused"
        XCTAssertFalse(SourceItems.mayNameAServer(untouched))
        XCTAssertEqual(NetworkSource.redactLogLine(untouched), untouched, "nothing is known: every line is as in 1.1.1")
        XCTAssertFalse(NetworkSource.mayHoldSecrets("Stream ends prematurely at 5, should be 9"), "and no line is looked through that was not before")

        SourceItems.noteServer(URL(string: "http://192.168.1.2:32400/library/parts/1/2/file.mkv?X-Plex-Token=STAND-IN-TOKEN-1")!)
        SourceItems.noteServer(URL(string: "https://Films.Example.org/library/parts/1")!)
        SourceItems.noteServer(URL(string: "http://[fe80::1%25en0]:32400/x")!)
        let server = "a \(PlexFeature.shortName) server"
        for (text, wanted) in [
            (untouched, "Connection to tcp://\(server)?timeout=5 failed: Connection refused"),
            ("Connection attempt to 192.168.1.2 port 32400 failed: Operation timed out", "Connection attempt to \(server) failed: Operation timed out"),
            ("Host: 192.168.1.2:32400", "Host: \(server)"),
            ("192.168.1.20:32400 and 192.168.1.2:324001 and 10.192.168.1.2:32400 and 192.168.1.2:8080 are others", "192.168.1.20:32400 and 192.168.1.2:324001 and 10.192.168.1.2:32400 and 192.168.1.2:8080 are others"),
            ("192.168.1.2 alone could be anything", "192.168.1.2 alone could be anything"),
            ("[tls] Unable to verify films.example.org", "[tls] Unable to verify \(server)"),
            ("Opening 'https://FILMS.example.org:443/library/parts/1' for reading", "Opening 'https://\(server)/library/parts/1' for reading"),
            ("myfilms.example.org and films.example.org.evil.test are others", "myfilms.example.org and films.example.org.evil.test are others"),
            ("Connection to tcp://[fe80::1%25en0]:32400 failed", "Connection to tcp://\(server) failed"),
            ("Connection to tcp://[fe80::1%en0]:32400 failed", "Connection to tcp://\(server) failed"),
        ] {
            XCTAssertTrue(NetworkSource.mayHoldSecrets(text), text)
            XCTAssertEqual(NetworkSource.redactLogLine(text), wanted)
        }
        // What the person reads of a server's own words goes the same way.
        XCTAssertEqual(PlexError.plain("Ask at http://192.168.1.2:32400/web"), "Ask at http://\(server)/web")
        // More servers than are kept: the oldest goes, nothing grows.
        for number in 1...40 { SourceItems.noteServer(URL(string: "http://10.0.0.\(number):32400/")!) }
        XCTAssertEqual(NetworkSource.redactLogLine("tcp://10.0.0.40:32400"), "tcp://\(server)")
        XCTAssertEqual(NetworkSource.redactLogLine("tcp://10.0.0.1:32400"), "tcp://10.0.0.1:32400")
    }

    /// What a person can read, copy or hand to a script while a title plays names the server by nothing: not its address, not its port.
    func testNothingShownWhileATitlePlaysNamesItsServer() throws {
        let server = try px.offer()
        let model = px.player()
        XCTAssertTrue(px.play(in: model), "\(String(describing: PXSeam.failure(model)))")
        model.showsStatistics = true
        K6.spin(1.2)
        let port = try XCTUnwrap(PXSeam.address(on: server).port)
        let shown = ["statistics": "\(model.networkStatisticsRows) \(model.sourceRows) \(model.statistics)", "report": DiagnosticReport.text(model: model),
                     "scripts": "\(ExternalControl.snapshot(of: model))", "Now Playing": "\(NowPlayingController.info(for: model, artwork: nil))",
                     "Media Info": model.info.map { "\($0)" } ?? "", "title": model.title]
        for (place, text) in shown {
            print("FH1 shown \(place): \(text.prefix(1500))")
            XCTAssertFalse(text.contains("127.0.0.1"), "\(place): \(text)")
            XCTAssertFalse(text.contains("\(port)"), "\(place): \(text)")
        }
    }
}
