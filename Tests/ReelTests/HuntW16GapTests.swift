import CommonCrypto
import XCTest
@testable import Reel

/// Lane W16, after the check: films with a key, and films with a gap that is there for good. The reader alone; loopback only, nothing is encoded but the pieces (libx264).
final class HuntW16GapTests: XCTestCase {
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

    // MARK: Keys

    private static let key = Data(0..<16)

    private func encrypted(_ data: Data, iv: Data) -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128), written = 0
        let room = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                Self.key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, kCCKeySizeAES128, v.baseAddress, d.baseAddress, data.count, o.baseAddress, room, &written)
                    }
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        return Data(out.prefix(written))
    }

    /// A film of 20 s whose pieces have a key from piece `first` on; `parts`: they are parts of one file, as Apple's own segmenter writes them.
    private func keyedFilm(from first: Int = 0, parts: Bool) throws -> URL {
        let count = 20, folder = try H8C.pieces(count)
        var list = "#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-TARGETDURATION:1\n#EXT-X-PLAYLIST-TYPE:VOD\n", whole = Data()
        for n in 0..<count {
            let name = String(format: "p%03d.ts", n), plain = try Data(contentsOf: folder.appendingPathComponent(name))
            guard n >= first else { serve(name, plain); list += "#EXTINF:1.0,\n\(name)\n"; continue }
            let data = encrypted(plain, iv: Data(repeating: 0, count: 15) + [UInt8(n + 1)])
            list += "#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",IV=0x\(String(format: "%032x", n + 1))\n#EXTINF:1.0,\n"
            if parts { list += "#EXT-X-BYTERANGE:\(data.count)@\(whole.count)\nwhole.ts\n"; whole += data } else { serve("e\(name)", data); list += "e\(name)\n" }
        }
        if parts { serve("whole.ts", whole) }
        serve("key.bin", Self.key)
        W16.serve(server, "/film.m3u8", list + "#EXT-X-ENDLIST\n")
        return server.base("/film.m3u8")
    }

    /// Gives exactly the bytes that are asked for.
    private func serve(_ name: String, _ data: Data) {
        server.route("/\(name)") { request, conn in
            let asked = (request.headers["range"] ?? "").dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            let from = (asked.first ?? 0) ?? 0, to = min((asked.count > 1 ? asked[1] : nil) ?? data.count - 1, data.count - 1)
            guard from <= to else { conn.send("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
            conn.send("HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(from)-\(to)/\(data.count)\r\nContent-Type: video/mp2t\r\nContent-Length: \(to - from + 1)\r\nConnection: close\r\n\r\n")
            conn.send(data[from...to])
            conn.close()
        }
    }

    /// The server is well: the end of a part is no broken connection, and nothing is waited for. (Before the cure 4 to 8 s stood still at each piece.)
    func testAnEncryptedFilmInPartsOfOneFileIsReadWithoutWaiting() throws {
        let url = try keyedFilm(parts: true)
        for isPlayer in [true, false] {
            let began = Date(), demuxer = try Demuxer(url: url, sharesNetworkSession: isPlayer), r = W16.read(demuxer, within: 3)
            guard Date().timeIntervalSince(began) < 3 else { XCTFail("player \(isPlayer): it waited for a server that is well"); return }
            XCTAssertNil(r.failure)
            XCTAssertEqual(r.newest, 20, accuracy: 0.5)
            XCTAssertEqual(demuxer.pieces?.holes, 0)
        }
        XCTAssertFalse(server.requests.contains { $0.headers["range"] == nil && $0.path == "/whole.ts" }, "the list's parts were not used: this test shows nothing")
    }

    /// A film that begins without a key: when its first key is due, the key's server is busy for two seconds.
    func testAKeyThatComesLateIsWaitedFor() throws {
        let url = try keyedFilm(from: 10, parts: false), first = StubServer.Box<Date?>(nil)
        server.route("/key.bin") { [unowned server = server!] _, conn in
            let began = first.value ?? Date()
            first.value = began
            if Date().timeIntervalSince(began) < 2 { H8C.fail(.busy, conn); return }
            server.respond(conn, type: "application/octet-stream", body: Self.key)
        }
        let demuxer = try Demuxer(url: url, sharesNetworkSession: false), r = W16.read(demuxer)
        XCTAssertNotNil(first.value, "no key was asked for")
        XCTAssertNil(r.failure)
        XCTAssertEqual(r.newest, 20, accuracy: 0.5, "everything behind the key was left out")
        XCTAssertEqual(demuxer.pieces?.holes, 0)
        XCTAssertLessThan(r.took, 6)
    }

    // MARK: A gap that is there for good

    private func film(_ count: Int = 20) throws -> URL {
        try H8C.serveHLS(server, count: count, pieces: H8C.Fault(), list: H8C.Fault()) { H8C.list(0..<count, ends: true) }
        return server.base("/list.m3u8")
    }
    private func fail(_ pieces: Range<Int>, _ way: H8C.Way) { for n in pieces { server.route(String(format: "/p%03d.ts", n)) { _, conn in H8C.fail(way, conn) } } }

    /// As the player does it after a loss: the same address again, and a jump to where the film stood.
    private func openedAgain(_ url: URL, at place: Double) throws -> Demuxer {
        NetworkRetry.mark(url)
        addTeardownBlock { NetworkRetry.clear(url) }
        let demuxer = try Demuxer(url: url)
        try demuxer.seek(to: place)
        return demuxer
    }

    /// Pieces in the middle that are not there: a lost connection at first, and on the second try the film goes on behind them.
    func testAFilmGoesOnBehindAGapThatIsStillThere() throws {
        for (pieces, way) in [(10..<12, H8C.Way.busy), (5..<16, .gone)] {
            server.stop()
            server = try StubServer()
            let url = try film()
            fail(pieces, way)
            let first = W16.read(try Demuxer(url: url))
            XCTAssertEqual(first.failure, Demuxer.connectionGaveUp, "\(way)")
            XCTAssertEqual(first.newest, Double(pieces.lowerBound), accuracy: 0.5, "\(way)")
            // (Where the film stood is the end of the last piece: the jump goes into the gap, or just before it.)
            for place in [first.newest - 2, first.newest + 0.05] {
                let again = try openedAgain(url, at: place), r = W16.read(again)
                XCTAssertNil(r.failure, "\(way): the same gap ends the film once more")
                XCTAssertEqual(r.newest, 20, accuracy: 0.5, "\(way)")
                XCTAssertEqual(again.pieces?.holes, pieces.count, "\(way)")
                XCTAssertLessThan(r.took, 9, "\(way)")
            }
        }
    }

    /// Everything from one place on is missing, although the list is there: that is no gap, and never the end of the film.
    func testAFilmWithoutItsRestStaysALoss() throws {
        for way in [H8C.Way.busy, .gone] {
            server.stop()
            server = try StubServer()
            let url = try film(30)
            fail(10..<30, way)
            var place = W16.read(try Demuxer(url: url)).newest
            for attempt in 1...3 {
                let r = W16.read(try openedAgain(url, at: place))
                XCTAssertEqual(r.failure, Demuxer.connectionGaveUp, "\(way), try \(attempt)")
                XCTAssertLessThan(r.took, 14, "\(way), try \(attempt)")
                if r.newest > 0 { place = r.newest }
                XCTAssertEqual(place, 10, accuracy: 0.5, "\(way), try \(attempt)")
            }
        }
    }

    /// The server is only away and comes back while the end of the gap is looked for: nothing is left out, the film is opened at its place once more.
    func testAServerThatComesBackDuringTheSearchLosesNothing() throws {
        let url = try film(30), folder = try H8C.pieces(30), isWell = StubServer.Box(false)
        for n in 10..<30 {
            let name = String(format: "p%03d.ts", n), data = try Data(contentsOf: folder.appendingPathComponent(name))
            server.route("/\(name)") { [unowned server = server!] _, conn in
                if n == 14 { isWell.value = true }   // only the search asks for this one
                if isWell.value { server.respond(conn, type: "video/mp2t", body: data) } else { H8C.fail(.busy, conn) }
            }
        }
        XCTAssertEqual(W16.read(try Demuxer(url: url)).failure, Demuxer.connectionGaveUp)
        XCTAssertFalse(isWell.value)
        let second = W16.read(try openedAgain(url, at: 9.5))
        XCTAssertTrue(isWell.value, "nothing was looked for")
        XCTAssertEqual(second.failure, Demuxer.connectionGaveUp, "four seconds were left out although the server has them again")
        XCTAssertLessThan(second.newest, 11)
        let third = try openedAgain(url, at: 9.5), r = W16.read(third)
        XCTAssertNil(r.failure)
        XCTAssertEqual(r.newest, 30, accuracy: 0.5)
        XCTAssertEqual(third.pieces?.holes, 0)
    }

    // MARK: Picture and sound in lists of their own

    /// 30 s with sound in a list of its own, over connections that stay open (StubServer itself answers one request on each). The sound is missing from second 10 on.
    private func filmWithoutItsSoundFromTen() throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let folder = Fixtures.dir.appendingPathComponent("w16-two-lists", isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("done").path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            func out(_ name: String) -> [String] { ["-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod", "-hls_segment_filename", folder.appendingPathComponent("\(name)%03d.ts").path, "-y", folder.appendingPathComponent("\(name).m3u8").path] }
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=30", "-f", "lavfi", "-i", "sine=duration=30",
                           "-map", "0:v", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "400k", "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p"] + out("v") + ["-map", "1:a", "-c:a", "aac"] + out("a"))
            try Data("#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"English\",DEFAULT=YES,URI=\"a.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=600000,AUDIO=\"a\"\nv.m3u8\n".utf8)
                .write(to: folder.appendingPathComponent("two.m3u8"))
            try Data().write(to: folder.appendingPathComponent("done"))
        }
        server.route("/two/") { request, conn in
            var name = (request.path as NSString).lastPathComponent
            while true {
                let isMissing = name.hasPrefix("a") && name.hasSuffix(".ts") && (Int(name.dropFirst().prefix(3)) ?? 0) >= 10
                if !isMissing, let data = try? Data(contentsOf: folder.appendingPathComponent(name)) {
                    conn.send("HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Type: \(name.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t")\r\nContent-Length: \(data.count)\r\n\r\n")
                    conn.send(data)
                } else { conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n") }
                var head = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while head.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let n = recv(conn.fd, &buffer, buffer.count, 0)
                    guard n > 0 else { conn.close(); return }
                    head.append(buffer, count: n)
                }
                let words = String(decoding: head, as: UTF8.self).split(separator: " ")
                guard words.count > 1 else { conn.close(); return }
                name = (String(words[1]) as NSString).lastPathComponent
            }
        }
        return server.base("/two/two.m3u8")
    }

    /// The picture's connection goes on. The loss is told where the sound ends, not after twenty silent seconds at the end of the film, and it stays a loss.
    func testAFilmWhoseSoundIsMissingIsLostWhereTheSoundEnds() throws {
        let url = try filmWithoutItsSoundFromTen()
        let first = W16.read(try Demuxer(url: url))
        XCTAssertEqual(first.failure, Demuxer.connectionGaveUp)
        XCTAssertEqual(first.newest, 10, accuracy: 1)
        let again = W16.read(try openedAgain(url, at: 9))
        XCTAssertEqual(again.failure, Demuxer.connectionGaveUp)
        XCTAssertLessThan(again.newest, 11.5)
    }

    func testARecordingWhoseSoundIsMissingEndsThereAndSaysSo() throws {
        let folder = try X5.scratch("w16-sound")
        defer { try? FileManager.default.removeItem(at: folder) }
        let r = LiveRecorder(source: try filmWithoutItsSoundFromTen(), folder: folder, baseName: "rec")
        r.start()
        let summary = try XCTUnwrap(r.waitUntilFinished(timeout: 60) ?? r.stop(timeout: 10), "hang").get()
        XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage)
        XCTAssertEqual(try MediaProbe.probe(summary.url).duration, 10, accuracy: 1.5)
    }
}

/// The same gap in the player.
@MainActor
final class HuntW16GapPlayerTests: XCTestCase {
    /// Before the cure the film ran into the gap five times and ended on a card.
    func testThePlayerGoesOnBehindAGapThatIsThereForGood() throws {
        let kept = NetworkSettings.shared.cacheMode
        NetworkSettings.shared.cacheMode = .lowLatency   // 6 s of patience
        defer { NetworkSettings.shared.cacheMode = kept }
        let server = try StubServer(), next = try K6.film("mkv")
        defer { server.stop() }
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: H8C.Fault()) { H8C.list(0..<60, ends: true) }
        for n in 24..<26 { server.route("/p0\(n).ts") { _, conn in H8C.fail(.busy, conn) } }
        let url = server.base("/list.m3u8"), model = H8K.player([url, next], place: 20)
        defer { model.shutdown() }
        K6.spin(20) { model.isPlaying && model.currentTime > 20.5 }
        XCTAssertTrue(model.isPlaying, "it never played")
        // Twice 6 s, the pause before the retry, and the gap itself.
        let r = H8K.watch(model, 60) { model.currentTime > 30 || model.url != url || H8K.failure(model) != nil }
        h8cLog(H8C.say("W16: a gap for good", model, url), "after \(r.seconds) s", r.words)
        XCTAssertEqual(model.url, url)
        XCTAssertNil(H8K.failure(model))
        XCTAssertGreaterThan(model.currentTime, 30)
        XCTAssertFalse(r.words.contains { $0.contains("try 2") }, "\(r.words)")
    }
}
