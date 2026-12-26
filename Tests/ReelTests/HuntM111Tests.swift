import CFFmpeg
import XCTest
@testable import Reel

/// The merged code of 1.1.1 (REVIEWS/M111.md): the pieces of a streamed film (PieceOpener) and the player's own tries, one after the other.
/// Loopback only, nothing is encoded but the pieces (libx264).
@MainActor
final class HuntM111Tests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private var marked: [URL] = []

    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        marked.forEach { NetworkRetry.clear($0); NetworkRegistry.shared.forget($0) }
        marked = []
        server?.stop()
    }

    private func film(_ pieces: H8C.Fault = H8C.Fault(), list: H8C.Fault = H8C.Fault()) throws -> URL {
        try H8C.serveHLS(server, count: 60, pieces: pieces, list: list) { H8C.list(0..<60, ends: true) }
        return server.base("/list.m3u8")
    }
    private func fail(_ pieces: Range<Int>, _ way: H8C.Way) { for n in pieces { server.route(String(format: "/p%03d.ts", n)) { _, conn in H8C.fail(way, conn) } } }
    private func again(_ url: URL) { NetworkRetry.mark(url); marked.append(url) }

    /// FFmpeg takes the first piece that comes for the beginning of the film. A try to go on with it that meets the outage must not open it from there.
    func testATryInTheMiddleOfAnOutageDoesNotMoveTheBeginning() throws {
        let url = try film(), start = try Demuxer(url: url).startOffsetSeconds
        again(url)
        for (gone, way) in [(0..<1, H8C.Way.busy), (0..<5, .busy), (0..<5, .gone), (0..<60, .busy)] {
            _ = try film()
            fail(gone, way)
            let began = Date()
            XCTAssertThrowsError(try Demuxer(url: url), "\(gone) \(way): it opened behind the pieces that are missing") {
                XCTAssertTrue(ReconnectPolicy.isRetryable(code: ($0 as? FFmpegError)?.code ?? 0, addressIsGood: true), "\(gone) \(way): \($0) ends the tries")
            }
            XCTAssertLessThan(Date().timeIntervalSince(began), 5, "\(gone) \(way): it walked through the pieces")
        }
        _ = try film()
        XCTAssertEqual(try Demuxer(url: url).startOffsetSeconds, start, accuracy: 0.001)
    }

    /// A film that never had its first pieces opens behind them, the first time and every time after.
    func testAFilmWithoutItsFirstPiecesCanBeGoneOnWith() throws {
        let whole = try Demuxer(url: try film()).startOffsetSeconds, url = try film()
        fail(0..<2, .gone)
        let start = try Demuxer(url: url).startOffsetSeconds
        XCTAssertEqual(start, whole + 2, accuracy: 0.2, "the stand-in is not what it should be")
        again(url)
        for _ in 0..<2 { XCTAssertEqual(try Demuxer(url: url).startOffsetSeconds, start, accuracy: 0.001) }
        fail(0..<3, .busy)
        XCTAssertThrowsError(try Demuxer(url: url), "one more is missing: that is the outage")
    }

    /// A quality whose pieces are gone for good: FFmpeg cannot open such a film, the system player plays it, and a try has to end the same way, or it never gets it back.
    func testAFilmForTheSystemPlayerIsLeftToItInATryToo() throws {
        _ = try film()
        W16.serve(server, "/dead.m3u8", H8C.list(0..<60, ends: true).replacingOccurrences(of: "\np0", with: "\ndead0"))
        for n in 0..<60 { server.route(String(format: "/dead%03d.ts", n)) { _, conn in H8C.fail(.gone, conn) } }
        W16.serve(server, "/two.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\nlist.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000\ndead.m3u8\n")
        let url = server.base("/two.m3u8")
        XCTAssertThrowsError(try Demuxer(url: url), "the stand-in is not what it should be")
        again(url)
        XCTAssertThrowsError(try Demuxer(url: url)) {
            XCTAssertFalse(ReconnectPolicy.isRetryable(code: ($0 as? FFmpegError)?.code ?? 0, addressIsGood: true), "\($0): tried again for nothing, and the system player is not asked")
        }
    }

    /// First opened in the middle of an outage, five pieces short: once a try had them all, the next one has to have them too.
    func testTheMeasureIsSetRightByABetterTry() throws {
        let url = try film()
        fail(0..<5, .busy)
        let late = try Demuxer(url: url).startOffsetSeconds
        again(url)
        _ = try film()
        let start = try Demuxer(url: url).startOffsetSeconds
        XCTAssertEqual(late, start + 5, accuracy: 0.2, "the stand-in is not what it should be")
        fail(0..<3, .busy)
        XCTAssertThrowsError(try Demuxer(url: url), "it opened three pieces late")
    }

    /// The server is busy for longer than one piece is waited for, and is back while the player tries: the film goes on at its place, by the same clock.
    func testAFilmGoesOnByTheSameClockAfterALongOutage() throws {
        let fault = H8C.Fault(delay: 100_000), url = try film(fault)
        let model = H8K.player([url], place: 20)
        models.append(model)
        K6.spin(20) { model.isPlaying && model.currentTime > 21 }
        let start = try XCTUnwrap((model.engine as? HybridEngine)?.demuxer.startOffsetSeconds)
        fault.way = .busy
        let words = H8K.watch(model, 60) { model.networkPlayback.isAwaitingRetry }.words + H8K.watch(model, 2.5).words
        XCTAssertTrue(words.contains { $0.contains("Reconnecting") }, "no try was made: the test shows nothing. \(words)")
        fault.way = nil
        let place = model.networkPlayback.resumeAt ?? model.currentTime
        K6.spin(60) { model.isPlaying && model.status == .ready && model.currentTime > place + 1 }
        XCTAssertTrue(model.isPlaying, H8C.say("long outage", model, url))
        XCTAssertGreaterThan(model.currentTime, 20)
        XCTAssertLessThan(model.currentTime, place + 5)
        XCTAssertEqual(try XCTUnwrap((model.engine as? HybridEngine)?.demuxer.startOffsetSeconds), start, accuracy: 0.001, "the clock has moved")
    }

    // MARK: Subtitles in pieces of their own

    private func subtitledFilm() throws -> URL {
        _ = try film()
        let server = server!
        for n in 0..<60 {
            let text = String(format: "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n\n00:00:%02d.100 --> 00:00:%02d.800\nLine %d\n\n", n, n, n)
            server.route("/s\(n).vtt") { [unowned server] _, conn in server.respond(conn, type: "text/vtt", text: text) }
        }
        W16.serve(server, "/subs.m3u8", "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n" + (0..<60).map { "#EXTINF:1.0,\ns\($0).vtt\n" }.joined() + "#EXT-X-ENDLIST\n")
        W16.serve(server, "/master.m3u8", "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"English\",LANGUAGE=\"en\",AUTOSELECT=YES,URI=\"subs.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=500000,SUBTITLES=\"subs\"\nlist.m3u8\n")
        return server.base("/master.m3u8")
    }

    /// Read whole, or an error. One piece in the middle that is missing for good is a hole and no more.
    func testSubtitlesInPiecesAreWholeOrAnError() throws {
        let url = try subtitledFilm()
        let index = try XCTUnwrap(try Demuxer(url: url, sharesNetworkSession: false).info.subtitleStreams.first?.index, "no subtitle track")
        // (The first lines of such a track are lost when the reading starts, and its time map is not read: both known, BACKLOG. Here only the pieces count.)
        let whole = try SubtitleFile.loadEmbedded(of: url, streamIndex: index).count
        XCTAssertGreaterThan(whole, 55)
        server.route("/s30.vtt") { _, conn in H8C.fail(.gone, conn) }
        XCTAssertEqual(try SubtitleFile.loadEmbedded(of: url, streamIndex: index).count, whole - 1)
        for n in 30..<60 { server.route("/s\(n).vtt") { _, conn in H8C.fail(.busy, conn) } }
        XCTAssertThrowsError(try SubtitleFile.loadEmbedded(of: url, streamIndex: index), "half of the track passes for all of it")
    }

    /// A piece of a broadcast that breaks off for good hands out its last packets: that is no sign of the server.
    func testTheLastPacketsOfABrokenPieceAreNoSignOfTheServer() {
        let session = NetworkSession(address: "http://127.0.0.1/", protocolLabel: "HTTP", cacheMode: .normal)
        session.markInPieces(hasLength: false)
        session.noteRead(bytesRead: 10, pts: 1, payload: 1_000)
        session.noteReconnects(1)
        for n in 1...3 { session.noteRead(bytesRead: 10, pts: 1 + Double(n) / 25, payload: 1_000) }
        XCTAssertEqual(session.resumedReconnects, 0)
        Thread.sleep(forTimeInterval: 1.1)
        session.noteRead(bytesRead: 10, pts: 2, payload: 1_000)
        XCTAssertEqual(session.resumedReconnects, 1)
    }
}
