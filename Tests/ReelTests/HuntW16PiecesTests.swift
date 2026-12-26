import CFFmpeg
import XCTest
@testable import Reel

enum W16 {
    /// Reads to the first thing that is no packet, or for `within` seconds: how it ended, how many seconds came, and how long that took.
    static func read(_ demuxer: Demuxer, atMost limit: Double = .infinity, within patience: Double = 90) -> (failure: Int32?, newest: Double, took: Double) {
        let began = Date()
        var newest = 0.0
        while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                newest = max(newest, (FFmpeg.seconds(p.pts, demuxer.timeBase(p.streamIndex)) ?? 0) - demuxer.startOffsetSeconds)
                if newest > limit || Date().timeIntervalSince(began) > patience { return (nil, newest, Date().timeIntervalSince(began)) }
            case .endOfStream: return (nil, newest, Date().timeIntervalSince(began))
            case .failure(let code): return (code, newest, Date().timeIntervalSince(began))
            }
        }
    }

    static func serve(_ server: StubServer, _ path: String, _ list: String) {
        server.route(path) { [unowned server] _, conn in server.respond(conn, type: "application/vnd.apple.mpegurl", text: list) }
    }
}

/// Lane W16: the branches of PieceOpener that the HUNT8 tests do not reach. The reader alone, without a window; loopback only, nothing is encoded but the pieces (libx264).
final class HuntW16PiecesTests: XCTestCase {
    private var server: StubServer!
    private var keptMode = NetworkCacheMode.normal

    override func setUpWithError() throws {
        keptMode = NetworkSettings.shared.cacheMode
        NetworkSettings.shared.cacheMode = .lowLatency   // 6 s of patience
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        NetworkSettings.shared.cacheMode = keptMode
    }

    private func film(_ count: Int = 60, list: H8C.Fault = H8C.Fault(), pieces: H8C.Fault = H8C.Fault()) throws -> URL {
        try H8C.serveHLS(server, count: count, pieces: pieces, list: list) { H8C.list(0..<count, ends: true) }
        return server.base("/list.m3u8")
    }

    private func fail(_ piece: Int, _ way: H8C.Way) { server.route(String(format: "/p%03d.ts", piece)) { _, conn in H8C.fail(way, conn) } }

    private func read(_ demuxer: Demuxer, atMost limit: Double = .infinity) -> (failure: Int32?, newest: Double, took: Double) { W16.read(demuxer, atMost: limit) }

    func testAWholeFilmMissesNothing() throws {
        let demuxer = try Demuxer(url: try film(20), sharesNetworkSession: false)
        let r = read(demuxer)
        XCTAssertNil(r.failure)
        XCTAssertEqual(r.newest, 20, accuracy: 0.5)
        XCTAssertEqual(demuxer.pieces?.holes, 0)
        XCTAssertEqual(demuxer.network?.isInPieces, true)
        XCTAssertEqual(demuxer.network?.isBroadcastInPieces, false)
        XCTAssertNil(demuxer.network?.listFailure)
        // Once is enough; more than twice means that the loading ahead is no longer told from the real request (another layout in FFmpeg).
        let asked = Dictionary(grouping: server.requests, by: \.path).mapValues(\.count)
        XCTAssertEqual(asked.count, 21)
        XCTAssertLessThanOrEqual(asked.values.max() ?? 0, 2, "\(asked)")
    }

    /// Most lists are made for each viewer and come without "Accept-Ranges". That says nothing about the film, which goes on at its place after a loss.
    /// (A single file from such a server: NetworkSourceTests.testAServerWithoutRangesNeverReplaysTheFileFromTheStart.)
    func testAListWithoutRangesDoesNotMakeAFilmBeginAgain() throws {
        let demuxer = try Demuxer(url: try film(5), sharesNetworkSession: false)
        let pb = try XCTUnwrap(demuxer.context.pointee.pb)
        XCTAssertEqual(pb.pointee.seekable & AVIO_SEEKABLE_NORMAL, 0, "this list comes with ranges: the test shows nothing")
        XCTAssertGreaterThan(demuxer.info.duration, 0)
        XCTAssertEqual(demuxer.network?.cannotResume, false)
    }

    /// Subtitles whose pieces are missing hold picture and sound up once, not at every piece.
    func testMissingSubtitlesAreWaitedForOnce() throws {
        for (way, limit) in [(H8C.Way.busy, 10.0), (.gone, 5)] {
            server.stop()
            let subtitled = try StubServer()
            server = subtitled
            _ = try film(20)
            W16.serve(subtitled, "/master.m3u8", "#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"English\",DEFAULT=YES,URI=\"subs.m3u8\"\n"
                      + "#EXT-X-STREAM-INF:BANDWIDTH=600000,SUBTITLES=\"s\"\nlist.m3u8\n")
            W16.serve(subtitled, "/subs.m3u8", "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n" + (0..<10).map { "#EXTINF:2.0,\ntext\($0).vtt\n" }.joined() + "#EXT-X-ENDLIST\n")
            for n in 0..<10 {
                subtitled.route("/text\(n).vtt") { [unowned subtitled] _, conn in
                    if n > 1 { H8C.fail(way, conn); return }
                    subtitled.respond(conn, type: "text/vtt", text: "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000\n\n00:00:0\(n * 2).200 --> 00:00:0\(n * 2 + 1).500\nLine \(n)\n")
                }
            }
            let demuxer = try Demuxer(url: subtitled.base("/master.m3u8"), sharesNetworkSession: false)
            XCTAssertEqual(demuxer.info.subtitleStreams.count, 1)
            demuxer.setActiveStreams(Set(0..<demuxer.streamCount))
            let r = read(demuxer)
            XCTAssertNil(r.failure, "\(way): missing subtitles ended the film")
            XCTAssertEqual(r.newest, 20, accuracy: 0.5, "\(way)")
            XCTAssertEqual(demuxer.pieces?.holes, 8, "\(way)")
            XCTAssertLessThan(r.took, limit, "\(way): waited for more than one piece")
        }
    }

    /// Everything is refused from one piece on (addresses that expired): lost after the first wait of a second and a half, for every read that follows, until a jump.
    func testRefusedPiecesAreALostConnectionSoonAndAJumpBeginsAnew() throws {
        let pieces = H8C.Fault(), demuxer = try Demuxer(url: try film(pieces: pieces), sharesNetworkSession: false)
        XCTAssertGreaterThan(read(demuxer, atMost: 10).newest, 10)
        pieces.way = .forbidden
        let r = read(demuxer)
        XCTAssertEqual(r.failure, Demuxer.connectionGaveUp)
        XCTAssertLessThan(r.took, 4)
        XCTAssertLessThan(r.newest, 15)
        let asked = pieces.failed
        for _ in 0..<30 { XCTAssertEqual(read(demuxer).failure, Demuxer.connectionGaveUp, "the player gives up only after more than twenty failures in a row") }
        XCTAssertEqual(pieces.failed, asked, "it goes on asking")
        pieces.way = nil
        try demuxer.seek(to: 30)
        let again = read(demuxer)
        XCTAssertNil(again.failure)
        XCTAssertEqual(again.newest, 60, accuracy: 0.5)
        XCTAssertEqual(demuxer.pieces?.holes, 0, "what was missing before the jump counts no more")
    }

    /// The last pieces are not there: a lost connection for whoever opens the film, and its end for the player that opened it again because of that.
    func testTheSameMissingEndASecondTimeIsTheEnd() throws {
        let url = try film(20)
        for n in 17..<20 { fail(n, .gone) }
        XCTAssertEqual(read(try Demuxer(url: url)).failure, Demuxer.connectionGaveUp)
        XCTAssertEqual(read(try Demuxer(url: url)).failure, Demuxer.connectionGaveUp, "another reader is no second try")
        NetworkRetry.mark(url)
        defer { NetworkRetry.clear(url) }
        let retry = try Demuxer(url: url)
        try retry.seek(to: 16.5)
        let r = read(retry)
        XCTAssertNil(r.failure, "the third round of the same loss")
        XCTAssertLessThan(r.took, 5)
    }

    /// A server that answers "busy" for some pieces for good is waited for less each time, and the film goes on behind every one.
    func testPiecesThatAreBusyForGoodCostLessEachTime() throws {
        let url = try film(30)
        for n in [10, 15, 20] { fail(n, .busy) }
        let demuxer = try Demuxer(url: url, sharesNetworkSession: false), r = read(demuxer)
        XCTAssertNil(r.failure)
        XCTAssertEqual(r.newest, 30, accuracy: 0.5)
        XCTAssertEqual(demuxer.pieces?.holes, 3)
        XCTAssertLessThan(r.took, 14, "6 + 3 + 1.5 s")
    }

    /// The time of every packet, by stream, to the end.
    private func times(of demuxer: Demuxer) -> [Int: [Double]] {
        var all: [Int: [Double]] = [:]
        while case .packet(let p) = demuxer.readPacket() { all[p.streamIndex, default: []].append(FFmpeg.seconds(p.dts, demuxer.timeBase(p.streamIndex)) ?? -1) }
        return all
    }

    /// A piece that breaks off: gone on with where the server can do that, a hole where it cannot. Never played twice.
    func testAPieceThatBreaksOffIsGoneOnWithOrCounted() throws {
        let url = try film(20), data = try Data(contentsOf: try H8C.pieces(20).appendingPathComponent("p012.ts"))
        let whole = times(of: try Demuxer(url: url, sharesNetworkSession: false))   // the same film from a server that is well
        XCTAssertEqual(whole.values.reduce(0) { $0 + $1.count } > 1_000, true)
        for ranges in [true, false] {
            let requests = StubServer.Counter()
            server.route("/p012.ts") { request, conn in
                let from = ranges ? request.headers["range"].flatMap { Int($0.dropFirst(6).prefix { $0.isNumber }) } ?? 0 : 0, isFirst = requests.next() == 1
                conn.send((from > 0 ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(from)-\(data.count - 1)/\(data.count)\r\n" : "HTTP/1.1 200 OK\r\n") + (ranges ? "Accept-Ranges: bytes\r\n" : "")
                          + "Content-Type: video/mp2t\r\nContent-Length: \(data.count - from)\r\nConnection: close\r\n\r\n")
                conn.send(isFirst ? data[from..<data.count / 2] : data[from...])
                if isFirst { Thread.sleep(forTimeInterval: 0.1); conn.drop() } else { conn.close() }
            }
            let demuxer = try Demuxer(url: url, sharesNetworkSession: false)
            let read = times(of: demuxer)
            XCTAssertEqual(demuxer.pieces?.holes, ranges ? 0 : 1, "ranges \(ranges)")
            for (stream, wanted) in whole {
                let got = read[stream] ?? []
                if ranges { XCTAssertEqual(got, wanted, "stream \(stream): something is missing or came twice") } else {
                    XCTAssertEqual(got.count, Set(got).count, "stream \(stream): something came twice")
                    XCTAssertLessThan(got.count, wanted.count)
                    XCTAssertGreaterThan(got.count, wanted.count - wanted.count / 20 - 1, "stream \(stream): more than the broken piece is missing")
                }
            }
        }
    }

    // MARK: Broadcasts

    /// How a broadcast ended, and what the witness says about its list.
    private func broadcast(_ way: H8C.Way?) throws -> (result: (failure: Int32?, newest: Double, took: Double), witness: Int32?, sticky: Bool) {
        let began = Date(), list = H8C.Fault()
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: list) {
            let newest = 10 + Int(Date().timeIntervalSince(began)), over = way == nil && newest >= 13
            return H8C.list(max(0, newest - 6)..<newest, ends: false) + (over ? "#EXT-X-ENDLIST\n" : "")
        }
        let demuxer = try Demuxer(url: server.base("/list.m3u8"), sharesNetworkSession: false)
        XCTAssertEqual(demuxer.network?.isBroadcastInPieces, true)
        if let way { XCTAssertNil(read(demuxer, atMost: 2).failure); list.way = way }
        let r = read(demuxer)
        return (r, demuxer.network?.listFailure, (0..<30).allSatisfy { _ in read(demuxer).failure == r.failure })
    }

    func testABroadcastSaysWhyItEnded() throws {
        let over = try broadcast(nil)
        XCTAssertNil(over.result.failure)
        XCTAssertNil(over.witness, "its own end")
        let busy = try broadcast(.busy)
        XCTAssertEqual(busy.result.failure, Demuxer.connectionGaveUp)
        XCTAssertEqual(busy.witness, NetworkError.server)
        XCTAssertTrue(busy.sticky)
        XCTAssertGreaterThan(busy.result.took, 5, "it was not waited for")
        XCTAssertLessThan(busy.result.took, 10.5, "6 s, and not again for every time FFmpeg asks for the list")
        let gone = try broadcast(.gone)
        XCTAssertNil(gone.result.failure, "an address that is gone is the end of a broadcast")
        XCTAssertEqual(gone.witness, NetworkError.notFound)
    }

    /// The rewind buffer hands the loss on, and not an end.
    func testTheRewindBufferTellsALossFromAnEnd() throws {
        let began = Date(), list = H8C.Fault()
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: list) {
            let newest = 10 + Int(Date().timeIntervalSince(began))
            return H8C.list(max(0, newest - 6)..<newest, ends: false)
        }
        let demuxer = try Demuxer(url: server.base("/list.m3u8"), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10))
        XCTAssertNotNil(demuxer.shift)
        list.way = .hangsUp
        let until = Date().addingTimeInterval(40)
        var failure: Int32?
        reading: while Date() < until {
            switch demuxer.readPacket() {
            case .packet, .failure(REEL_AVERROR_EAGAIN): continue
            case .endOfStream: break reading
            case .failure(let code): failure = code; break reading
            }
        }
        XCTAssertEqual(failure, Demuxer.connectionGaveUp)
    }

    // MARK: What the person reads

    /// A film with one missing piece is recorded to its end, and the message says what is missing.
    func testARecordedFilmWithAHoleSaysSo() throws {
        let folder = try X5.scratch("w16-rec")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try film(20)
        fail(9, .gone)
        let r = LiveRecorder(source: url, folder: folder, baseName: "rec")
        r.start()
        let summary = try XCTUnwrap(r.waitUntilFinished(timeout: 60) ?? r.stop(timeout: 10), "hang").get()
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.missingMessage)
        XCTAssertEqual(summary.parts.count, 1)
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 17)
    }

    func testTheCheckForMissingParts() {
        var result = ConvertResult(url: URL(fileURLWithPath: "/x.mkv"), wallSeconds: 1, mediaSeconds: 1, bytes: 1)
        XCTAssertNil(ConvertVerify.missingPartsCheck(result))
        result.missesParts = true
        XCTAssertEqual(ConvertVerify.missingPartsCheck(result)?.passed, false)
    }
}
