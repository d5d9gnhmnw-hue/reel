import AppKit
import CFFmpeg
import SwiftUI
import XCTest
@testable import Reel

/// Lane K207: a server on 127.0.0.1 that hands out one file and can be made to do each of the things a server does wrong.
final class K207Server: @unchecked Sendable {
    struct Way {
        var ranges = true
        /// nil: says the true size. Else this many bytes too many (or too few, negative).
        var sizeOff = 0
        var saysNoSize = false
        var chunked = false
        /// Every so many answers break off after this many bytes, with a reset.
        var cutsEvery = 0, cutsAfter = 0
        /// Answers no more than this at a time (a range shorter than asked for).
        var mostAtOnce = Int.max
        /// Every request is answered with this status.
        var status: Int?
        var redirects = false
        var type = "video/x-matroska"
        var silent = false
        /// Every request is hung up on, without an answer.
        var hangsUp = false
    }
    private let lock = NSLock()
    private var way = Way()
    private var data: Data
    private var answers = 0
    private var log: [StubServer.Request] = []
    private var sent = 0
    let server: StubServer
    let url: URL

    var requests: [StubServer.Request] { lock.withLock { log } }
    var bytesSent: Int { lock.withLock { sent } }
    func set(_ change: (inout Way) -> Void) { lock.withLock { change(&way) } }
    func replace(_ new: Data) { lock.withLock { data = new } }
    func stop() { server.stop() }

    init(_ film: Data, name: String = "film.mkv") throws {
        data = film
        server = try StubServer()
        url = server.base("/\(name)")
        server.route("/") { [weak self] request, connection in self?.answer(request, connection) ?? connection.close() }
    }

    private func answer(_ request: StubServer.Request, _ connection: StubServer.Connection) {
        let (way, data, number): (Way, Data, Int) = lock.withLock { log.append(request); answers += 1; return (self.way, self.data, answers) }
        if way.hangsUp { connection.drop(); return }
        if way.silent {
            var byte: UInt8 = 0, wait = timeval(tv_sec: 12, tv_usec: 0)
            setsockopt(connection.fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            _ = recv(connection.fd, &byte, 1, 0)
            connection.close(); return
        }
        if let status = way.status {
            connection.send("HTTP/1.1 \(status) No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); connection.close(); return
        }
        if way.redirects, !request.path.hasPrefix("/moved") {
            connection.send("HTTP/1.1 302 Found\r\nLocation: /moved\(request.path)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); connection.close(); return
        }
        let range = request.headers["range"].map { $0.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) } } ?? []
        let from = way.ranges ? min(range.first.flatMap { $0 } ?? 0, data.count) : 0
        var to = way.ranges && range.count > 1 ? min(data.count, range[1].map { $0 + 1 } ?? data.count) : data.count
        to = min(to, from + min(way.mostAtOnce, data.count))
        var head = way.ranges ? "HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\n" : "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(way.type)\r\nConnection: close\r\n"
        if way.chunked { head += "Transfer-Encoding: chunked\r\n" }
        else if !way.saysNoSize {
            head += "Content-Length: \(to - from + (way.ranges ? 0 : way.sizeOff))\r\n"
            if way.ranges { head += "Content-Range: bytes \(from)-\(max(from, to - 1))/\(data.count + way.sizeOff)\r\n" }
        }
        connection.send(head + "\r\n")
        let cut = way.cutsEvery > 0 && number % way.cutsEvery == 0 ? from + way.cutsAfter : Int.max
        for at in stride(from: from, to: to, by: 16 << 10) {
            if at >= cut { connection.drop(); return }
            let piece = data[data.startIndex + at..<data.startIndex + min(to, at + 16 << 10, cut)]
            if way.chunked { connection.send(String(piece.count, radix: 16) + "\r\n") }
            guard connection.send(Data(piece)) else { break }
            if way.chunked { connection.send("\r\n") }
            lock.withLock { sent += piece.count }
        }
        if way.chunked { connection.send("0\r\n\r\n") }
        connection.close()
    }
}

/// The address opened as the player opens it, and the keeper put in front of it.
final class K207Line {
    private(set) var inner: UnsafeMutablePointer<AVIOContext>?
    private(set) var io: UnsafeMutablePointer<AVIOContext>?
    let interrupt = IOInterruptToken()
    var isKept: Bool { reel_kept_is(io) != 0 }

    init(_ url: URL, keeps: Bool = true) throws {
        _ = FFmpeg.configure
        var options: OpaquePointer?
        let entry = try XCTUnwrap(NetworkSource.entries.first { $0.id == "web" })
        NetworkOptions.apply(to: &options, url: url, entry: entry)
        defer { av_dict_free(&options) }
        var callback = AVIOInterruptCB(callback: reel_interrupt_callback, opaque: UnsafeMutableRawPointer(interrupt.flag))
        try FFmpeg.check(avio_open2(&inner, url.absoluteString, AVIO_FLAG_READ, &callback, &options), "open")
        io = keeps ? reel_kept_open(inner) ?? inner : inner
    }
    /// Reads at most `count` bytes at `place`, as FFmpeg's readers do.
    func read(at place: Int, _ count: Int) -> (data: Data, error: Int32) {
        guard let io else { return (Data(), -1) }
        io.pointee.error = 0
        io.pointee.eof_reached = 0
        if avio_seek(io, Int64(place), SEEK_SET) < 0 { return (Data(), -5) }
        var out = [UInt8](repeating: 0, count: max(1, count)), got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { avio_read(io, $0.baseAddress!.advanced(by: got).assumingMemoryBound(to: UInt8.self), Int32(count - got)) }
            if n <= 0 { return (Data(out[0..<got]), n) }
            got += Int(n)
        }
        return (Data(out[0..<got]), 0)
    }
    func close() {
        if let back = reel_kept_close(io) { var b: UnsafeMutablePointer<AVIOContext>? = back; avio_closep(&b); inner = nil }
        else if inner != nil { avio_closep(&inner) }
        io = nil
    }
    deinit { close() }
}

enum K207 {
    /// Bytes that say at every place where they are, behind the first four of a Matroska file.
    static func film(_ count: Int, seed: UInt64 = 1) -> Data {
        var data = Data(count: count), state = seed
        data.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                if i & 7 == 0 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }
                p[i] = UInt8(truncatingIfNeeded: state >> UInt64(8 * (i & 7)))
            }
        }
        data.replaceSubrange(0..<4, with: [0x1A, 0x45, 0xDF, 0xA3])
        return data
    }
}

/// The keeper itself: every byte, and what it leaves alone.
@MainActor
final class HuntK207KeeperTests: XCTestCase {
    private var server: K207Server?
    override func tearDown() { server?.stop(); server = nil }

    private func serve(_ data: Data, name: String = "film.mkv") throws -> K207Server {
        let s = try K207Server(data, name: name)
        server = s
        return s
    }

    /// Thousands of jumps and reads, forward, back, over block edges and over the end, with a server that hangs up now and then.
    private func hammer(_ line: K207Line, _ film: Data, rounds: Int, seed: UInt64) {
        let dice = K6.Dice(seed)
        var place = 0
        for round in 0..<rounds {
            switch dice.next(10) {
            case 0: place = dice.next(film.count)
            case 1: place = max(0, place - dice.next(3 << 20))
            case 2: place = max(0, place - dice.next(70_000))
            case 3: place = min(film.count - 1, ((dice.next(film.count) >> 16) << 16) + [-1, 0, 1][dice.next(3)] + 65536)
            case 4: place = film.count - 1 - dice.next(100_000)
            case 5: place = min(film.count - 1, place + dice.next(200_000))
            default: break
            }
            let count = [1, 7, 4096, 32768, 65536, 65537, 200_000][dice.next(7)]
            let want = film[place..<min(film.count, place + count)]
            let got = line.read(at: place, count)
            guard got.data == want else {
                XCTFail("round \(round): at \(place) asked \(count), got \(got.data.count) of \(want.count), error \(got.error), first wrong \(zip(got.data, want).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1)")
                return
            }
            place = min(film.count - 1, place + want.count)
        }
    }

    func testEveryByteIsTheFilesOwn() throws {
        // (More than the 32 MB a keeper starts with, so that blocks take each other's slots; raised to 40 MB on the way.)
        let film = K207.film(48 << 20)
        let s = try serve(film)
        s.set { $0.cutsEvery = 23; $0.cutsAfter = 150_000 }
        let line = try K207Line(s.url)
        XCTAssertTrue(line.isKept)
        hammer(line, film, rounds: 700, seed: 3)
        reel_kept_limit(line.io, 40 << 20)
        hammer(line, film, rounds: 700, seed: 4)
        // Read on from the start to the end and back, in one piece each.
        var place = 0
        while place < film.count {
            let got = line.read(at: place, 300_000)
            guard got.data == film[place..<min(film.count, place + 300_000)] else { return XCTFail("wrong at \(place)") }
            place += got.data.count
        }
        hammer(line, film, rounds: 700, seed: 5)
        XCTAssertGreaterThan(s.requests.count, 100, "the server was asked and cut off many times")
    }

    func testWhatWasJustReadIsNotAskedForAgain() throws {
        let film = K207.film(4 << 20)
        let s = try serve(film)
        let line = try K207Line(s.url)
        for at in stride(from: 0, to: 3 << 20, by: 100_000) { _ = line.read(at: at, 100_000) }
        let asked = s.requests.count, received = reel_kept_received(line.io)
        for at in stride(from: 3_000_000, through: 0, by: -250_000) { XCTAssertEqual(line.read(at: at, 100_000).data, film[at..<at + 100_000]) }
        XCTAssertEqual(s.requests.count, asked)
        XCTAssertEqual(reel_kept_received(line.io), received, "what comes from memory did not come from the server")
    }

    func testWhatIsNoFilmIsNotTouched() throws {
        let filler = String(repeating: "#EXTINF:4,\nsegment.ts\n", count: 400)
        let lists: [(String, String)] = [("#EXTM3U\n" + filler, "application/vnd.apple.mpegurl"), ("\u{FEFF}#EXTM3U\n" + filler, "text/plain"),
                                         ("<?xml version=\"1.0\"?><MPD>" + filler, "application/dash+xml"), ("<MPD>" + filler, "video/mp4"),
                                         ("[playlist]\n" + filler, "audio/x-scpls"), ("<!DOCTYPE html>" + filler, "text/html")]
        for (text, type) in lists {
            let data = Data(text.utf8)
            // (No ending: nothing is told by the address.)
            let s = try K207Server(data, name: "list")
            defer { s.stop() }
            s.set { $0.type = type }
            let line = try K207Line(s.url)
            XCTAssertFalse(line.isKept, type)
            XCTAssertEqual(avio_tell(line.io), 0, type)
            var out = [UInt8](repeating: 0, count: data.count)
            XCTAssertEqual(avio_read(line.io, &out, Int32(out.count)), Int32(data.count), type)
            XCTAssertEqual(Data(out), data, type)
            XCTAssertEqual(s.requests.count, 1, "no request more than without the look: \(type)")
        }
    }

    /// A list at an address without an ending, with a token in the query and segments named relative to it: opened as without the keeper.
    func testAListWithoutAnEndingPlaysAsBefore() throws {
        let segment = try Data(contentsOf: try Fixtures.make("k207-segment.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], seconds: 3))
        let server = try StubServer()
        defer { server.stop() }
        let lock = NSLock()
        nonisolated(unsafe) var asked: [String] = []
        server.route("/") { request, connection in
            lock.withLock { asked.append(request.path) }
            let isList = request.path.hasPrefix("/live/channel")
            let body = isList ? Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:3,\nparts/one.ts?token=test\n#EXT-X-ENDLIST\n".utf8) : segment
            connection.send("HTTP/1.1 200 OK\r\nContent-Type: \(isList ? "application/vnd.apple.mpegurl" : "video/mp2t")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n")
            connection.send(body)
            connection.close()
        }
        var counts: [Int] = [], requests: [Int] = []
        for keeps in [false, true] {
            lock.withLock { asked = [] }
            let demuxer = try Demuxer(url: server.base("/live/channel?token=test"), keeps: keeps)
            XCTAssertEqual(reel_kept_is(try XCTUnwrap(demuxer.context.pointee.pb)), 0)
            var count = 0
            while case .packet = demuxer.readPacket() { count += 1 }
            counts.append(count)
            requests.append(lock.withLock { asked.count })
            XCTAssertTrue(lock.withLock { asked.contains { $0.hasPrefix("/live/parts/one.ts") } })
        }
        XCTAssertGreaterThan(counts[0], 100)
        XCTAssertEqual(counts[1], counts[0])
        XCTAssertEqual(requests[1], requests[0], "not one request more")
    }

    func testAServerThatCannotIsUsedAsItIs() throws {
        let film = K207.film(1 << 20)
        for (name, change) in [("no ranges", { (w: inout K207Server.Way) in w.ranges = false }), ("no size", { $0.ranges = false; $0.saysNoSize = true }),
                               ("chunked", { $0.ranges = false; $0.chunked = true })] as [(String, (inout K207Server.Way) -> Void)] {
            let s = try K207Server(film)
            defer { s.stop() }
            s.set(change)
            let line = try K207Line(s.url)
            if line.isKept { XCTAssertEqual(name, "no ranges", "\(name) is kept") }
            var out = Data(), part = [UInt8](repeating: 0, count: 65536)
            while out.count < film.count { let n = avio_read(line.io, &part, 65536); if n <= 0 { break }; out.append(contentsOf: part[0..<Int(n)]) }
            XCTAssertEqual(out, film, name)
            XCTAssertEqual(s.requests.count, 1, name)
        }
    }

    func testRedirectsAndShortAnswersAndAWrongSize() throws {
        let film = K207.film(3 << 20)
        for (name, change) in [("redirect", { (w: inout K207Server.Way) in w.redirects = true }), ("short answers", { $0.mostAtOnce = 300_000 }),
                               ("size too large", { $0.sizeOff = 5000 }), ("size too small", { $0.sizeOff = -5000 })] as [(String, (inout K207Server.Way) -> Void)] {
            let s = try K207Server(film)
            defer { s.stop() }
            s.set(change)
            // The same jumps and reads with and without the keeper give the same bytes, and they are the file's.
            let kept = try K207Line(s.url), plain = try K207Line(s.url, keeps: false)
            for at in [0, 200_000, 1 << 20, 5000, 2 << 20, (3 << 20) - 100, 400_000, 0] {
                let a = kept.read(at: at, 500_000).data, b = plain.read(at: at, 500_000).data
                XCTAssertEqual(a, film[at..<at + a.count], "\(name) at \(at)")
                XCTAssertGreaterThanOrEqual(a.count, min(b.count, max(0, film.count - 5000 - at)), "\(name) at \(at): no less than without it")
            }
        }
    }

    /// A server that says no in the middle, or takes no connection: what is in memory plays on, and afterward the line with a keeper reads what the
    /// same line without one reads. (FFmpeg's web reader is done for after an error answer; the player opens the film anew, with a keeper or without.)
    func testAnErrorInTheMiddleIsAsWithoutIt() throws {
        let film = K207.film(4 << 20)
        for (name, breakIt) in [("500", { (w: inout K207Server.Way) in w.status = 500 }), ("404", { $0.status = 404 }), ("hangs up", { $0.hangsUp = true })] as [(String, (inout K207Server.Way) -> Void)] {
            let s = try K207Server(film)
            defer { s.stop() }
            let kept = try K207Line(s.url), plain = try K207Line(s.url, keeps: false)
            _ = kept.read(at: 0, 500_000); _ = plain.read(at: 0, 500_000)
            s.set(breakIt)
            let a = kept.read(at: 3 << 20, 1000), b = plain.read(at: 3 << 20, 1000)
            XCTAssertLessThan(a.data.count, 1000, name)
            XCTAssertLessThan(b.data.count, 1000, name)
            XCTAssertEqual(kept.read(at: 100_000, 100_000).data, film[100_000..<200_000], "what is in memory plays on: \(name)")
            XCTAssertEqual(reel_kept_answers(kept.io), 0, "asked past the memory: \(name)")
            s.set { $0.status = nil; $0.hangsUp = false }
            for at in [3 << 20, 2 << 20, 700_000, 100_000, (4 << 20) - 5000] {
                let now = kept.read(at: at, 1000).data, without = plain.read(at: at, 1000).data
                XCTAssertEqual(now, film[at..<at + now.count], "\(name) at \(at): the file's bytes and no others")
                XCTAssertGreaterThanOrEqual(now.count, without.count, "\(name) at \(at): no worse than without the keeper")
                print("K207 after \(name) at \(at): with \(now.count) without \(without.count)")
            }
        }
    }

    /// A connection that broke off in the middle of an answer is made again at the right byte.
    func testACutInTheMiddleGoesOn() throws {
        let film = K207.film(4 << 20)
        let s = try serve(film)
        s.set { $0.cutsEvery = 1; $0.cutsAfter = 600_000 }
        let line = try K207Line(s.url)
        XCTAssertEqual(line.read(at: 0, 2 << 20).data, film[0..<2 << 20])
        XCTAssertGreaterThan(s.requests.count, 3)
    }

    func testAnotherFileAtTheSameAddressIsNeverMixedIn() throws {
        let old = K207.film(4 << 20), new = K207.film(5 << 20, seed: 9)
        let s = try serve(old)
        let line = try K207Line(s.url)
        XCTAssertEqual(line.read(at: 0, 1 << 20).data, old[0..<1 << 20])
        s.replace(new)
        XCTAssertEqual(line.read(at: 3 << 20, 1000).data, new[(3 << 20)..<(3 << 20) + 1000])
        XCTAssertEqual(line.read(at: 100_000, 100_000).data, new[100_000..<200_000], "old bytes after the server said another size")
    }

    func testForgettingAsksAgain() throws {
        let film = K207.film(2 << 20)
        let s = try serve(film)
        let line = try K207Line(s.url)
        _ = line.read(at: 0, 1 << 20)
        let asked = s.requests.count
        reel_kept_forget(line.io)
        XCTAssertEqual(line.read(at: 1000, 1000).data, film[1000..<2000])
        XCTAssertGreaterThan(s.requests.count, asked)
    }

    func testHowMuchIsKept() {
        let gigabyte: UInt64 = 1 << 30
        func kept(_ megabit: Double, _ mode: NetworkCacheMode, _ memory: UInt64) -> Int64 { mode.keptBytes(size: Int64(megabit * 1e6 / 8 * 3600), duration: 3600, memory: memory) }
        XCTAssertEqual(kept(8, .normal, 36 * gigabyte), 32 << 20)
        XCTAssertEqual(kept(25, .normal, 36 * gigabyte), Int64(25e6 / 8 * 27))
        XCTAssertEqual(kept(80, .normal, 36 * gigabyte), 192 << 20)
        XCTAssertEqual(kept(80, .normal, 8 * gigabyte), 96 << 20)
        XCTAssertEqual(kept(25, .long, 36 * gigabyte), Int64(25e6 / 8 * 47))
        XCTAssertEqual(NetworkCacheMode.normal.keptBytes(size: 0, duration: 0), 32 << 20)
    }

    /// Only for the player's own reader, with the same requests at the start, and Copy Report's speed counts the server only.
    func testOnlyThePlayersReaderKeepsAndAsksNothingMore() throws {
        let film = try Data(contentsOf: try K6.film())
        let s = try serve(film)
        func start(_ keeps: Bool) throws -> (asked: [[String: String]], kept: Bool) {
            let before = s.requests.count
            let d = try Demuxer(url: s.url, keeps: keeps)
            var n = 0
            while n < 50, case .packet = d.readPacket() { n += 1 }
            return (s.requests.dropFirst(before).map { var h = $0.headers; h["range"] = nil; return h }, reel_kept_is(d.context.pointee.pb) != 0)
        }
        let plain = try start(false), kept = try start(true)
        XCTAssertFalse(plain.kept)
        XCTAssertTrue(kept.kept)
        XCTAssertLessThanOrEqual(kept.asked.count, plain.asked.count)
        XCTAssertEqual(kept.asked.first, plain.asked.first, "the request at the start")
        XCTAssertFalse(try reel_kept_is(Demuxer(url: s.url).context.pointee.pb) != 0, "off unless asked for")
    }

    func testWhatComesFromMemoryIsNotCountedAsReceived() throws {
        let s = try serve(try Data(contentsOf: try K6.film()))
        let d = try Demuxer(url: s.url, keeps: true)
        while case .packet = d.readPacket() {}
        let first = try XCTUnwrap(d.network?.snapshot().bytes)
        for _ in 0..<3 {
            try d.seek(to: 0)
            while case .packet = d.readPacket() {}
        }
        XCTAssertLessThan(try XCTUnwrap(d.network?.snapshot().bytes), first + 200_000, "three plays from memory")
    }

    /// Closing while the server is silent, with the keeper in front: as fast as without it, also while opening.
    func testASilentServerIsLetGoAtOnce() throws {
        let s = try serve(K207.film(4 << 20))
        let line = try K207Line(s.url)
        _ = line.read(at: 0, 100_000)
        s.set { $0.silent = true }
        for (name, work) in [("a jump", { _ = line.read(at: 3 << 20, 100) }), ("opening", { _ = try? K207Line(s.url) })] as [(String, () -> Void)] {
            let token = name == "a jump" ? line.interrupt : IOInterruptToken()
            let start = Date()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { token.cancel() }
            if name == "a jump" { work() } else { XCTAssertThrowsError(try Demuxer(url: s.url, interrupt: token, keeps: true)) }
            XCTAssertLessThan(-start.timeIntervalSinceNow, 2, name)
        }
    }

    /// Open, read, jump and close, a hundred times, and another thread calls it off now and then.
    func testAHundredOpenings() throws {
        let s = try serve(try Data(contentsOf: try K6.film()))
        let dice = K6.Dice(7)
        for round in 0..<100 {
            weak var gone: Demuxer?
            try autoreleasepool {
                let token = IOInterruptToken()
                if round % 3 == 0 { DispatchQueue.global().asyncAfter(deadline: .now() + Double(dice.next(30)) / 1000) { token.cancel() } }
                guard let d = try? Demuxer(url: s.url, interrupt: token, keeps: true) else { return XCTAssertEqual(round % 3, 0, "did not open") }
                gone = d
                for _ in 0..<3 {
                    try? d.seek(to: Double(dice.next(55)))
                    for _ in 0..<dice.next(40) { if case .packet = d.readPacket() {} else { break } }
                }
            }
            XCTAssertNil(gone, "round \(round)")
        }
    }

    /// After the line was made anew, nothing from before is used: the server may have another file of the very same size.
    func testAfterAReconnectNothingOldIsUsed() throws {
        let film = try Data(contentsOf: try K6.film())
        let s = try serve(film)
        let d = try Demuxer(url: s.url, keeps: true)
        for _ in 0..<20 { _ = d.readPacket() }
        let io = try XCTUnwrap(d.context.pointee.pb)
        XCTAssertNotEqual(reel_kept_is(io), 0)
        s.set { $0.cutsEvery = 1; $0.cutsAfter = 200_000 }
        try d.seek(to: 30)
        while case .packet = d.readPacket() {}
        XCTAssertGreaterThan(try XCTUnwrap(d.network?.snapshot().reconnects), 0, "no reconnect")
        s.set { $0.cutsEvery = 0 }
        let asked = s.requests.count
        try d.seek(to: 0)
        for _ in 0..<20 { _ = d.readPacket() }
        XCTAssertGreaterThan(s.requests.count, asked, "the beginning came from memory although the server was connected to anew")
    }

    /// The pictures that wait are bounded in bytes too.
    func testTheQueueIsFullByWeight() {
        let queue = BoundedQueue<Int>(capacity: 1000, usual: 500, byteLimit: 1000, fewest: 4, weight: { $0 })
        for _ in 0..<3 { queue.push(400) }
        XCTAssertFalse(queue.isFull, "never with fewer than the usual few")
        queue.push(1)
        XCTAssertTrue(queue.isFull)
        _ = queue.tryPop(); _ = queue.tryPop()
        XCTAssertFalse(queue.isFull)
        let pushed = expectation(description: "room")
        queue.push(600); queue.push(600)
        DispatchQueue.global().async { queue.push(1); pushed.fulfill() }
        Thread.sleep(forTimeInterval: 0.05)
        _ = queue.tryPop(); _ = queue.tryPop(); _ = queue.tryPop()
        wait(for: [pushed], timeout: 2)
        queue.close()
    }
}

/// The player, with a web address: read ahead, and a server that is back.
@MainActor
final class HuntK207PlayerTests: XCTestCase {
    private var server: K207Server?
    private var models: [PlayerModel] = []

    override func setUp() {
        PlayerModel.serverQuestionPause = 0.5
    }
    override func tearDown() {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop(); server = nil
        PlayerModel.serverQuestionPause = 10
        PlayerModel.serverReturnsWithin = 600
        PlayerModel.returnPlaysWithin = 60
        NetworkSettings.shared.reconnectAutomatically = true
    }

    private func playing() throws -> (PlayerModel, K207Server) {
        let s: K207Server
        if let server { s = server } else { s = try K207Server(try Data(contentsOf: try K6.film())); server = s }
        let model = PlayerModel(preferences: K6.preferences())
        models.append(model)
        model.volume = 0
        model.open(s.url, playlist: Playlist.explicit([s.url]), autoplay: true)
        K6.spin(15) { model.isPlaying && model.currentTime > 1.5 }
        XCTAssertGreaterThan(model.currentTime, 1.5)
        return (model, s)
    }

    private func failed(_ model: PlayerModel) -> String? { if case .failed(let m) = model.status { m } else { nil } }

    /// The server is gone until the card stands. (A status is quicker than a silent or missing server, and the tries are the same.)
    private func loseIt(_ model: PlayerModel, _ s: K207Server) {
        s.set { $0.status = 503 }
        model.seek(to: 40)
        K6.spin(90) { self.failed(model) != nil }
        XCTAssertNotNil(failed(model), "no card")
        XCTAssertTrue(model.networkPlayback.isAwaitingServer)
    }

    func testTenSecondsAreReadAheadInAFilm() throws {
        let (model, _) = try playing()
        K6.spin(2)
        let ahead = try XCTUnwrap(model.networkSession?.snapshot(playhead: model.currentTime).readAheadSeconds)
        XCTAssertGreaterThan(ahead, 10)
        XCTAssertLessThan(ahead, 16)
        // Paused, it goes on until the queue is full and then asks no more.
        model.pause()
        K6.spin(1.5)
        let read = try XCTUnwrap(model.networkSession?.snapshot().bytes)
        K6.spin(1.5)
        XCTAssertEqual(model.networkSession?.snapshot().bytes, read)
    }

    func testAFilmGoesOnByItselfWhenTheServerIsBack() throws {
        let (model, s) = try playing()
        loseIt(model, s)
        let place = try XCTUnwrap(model.networkPlayback.resumeAt)
        s.set { $0.status = nil }
        K6.spin(10) { model.isPlaying && model.status == .ready }
        XCTAssertNil(failed(model))
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.currentTime, place, accuracy: 2)
        XCTAssertFalse(model.networkPlayback.isAwaitingServer)
        XCTAssertTrue(model.networkPlayback.cardMayAlsoSay.isEmpty)
    }

    func testBackLateItStandsPaused() throws {
        let (model, s) = try playing()
        PlayerModel.returnPlaysWithin = 0
        loseIt(model, s)
        s.set { $0.status = nil }
        K6.spin(10) { model.status == .ready }
        K6.spin(1)
        XCTAssertNil(failed(model))
        XCTAssertFalse(model.isPlaying)
    }

    /// Nobody is there (the screen locked, the sleep timer ran out): the film that comes back stands.
    func testWithNobodyThereItStandsPaused() throws {
        let (model, s) = try playing()
        loseIt(model, s)
        model.keepLostFilmStanding()
        s.set { $0.status = nil }
        K6.spin(10) { model.status == .ready }
        K6.spin(1)
        XCTAssertNil(failed(model))
        XCTAssertFalse(model.isPlaying)
    }

    func testTheAskingEnds() throws {
        for way in ["try again", "another film", "close", "time", "switched off"] {
            let (model, s) = try playing()
            if way == "time" { PlayerModel.serverReturnsWithin = 1.2 }
            if way == "switched off" {
                NetworkSettings.shared.reconnectAutomatically = false
                s.set { $0.status = 503 }
                model.seek(to: 40)
                K6.spin(20) { self.failed(model) != nil }
                XCTAssertFalse(model.networkPlayback.isAwaitingServer)
            } else {
                loseIt(model, s)
            }
            switch way {
            case "try again":
                s.set { $0.status = nil }
                model.retryFailedOpen()
                // (Until it plays: "ready" comes before the film has asked for its place, and a server that is gone at that moment is tried again, rightly.)
                K6.spin(20) { model.isPlaying && model.currentTime > 40.3 }
                XCTAssertGreaterThan(model.currentTime, 40.3)
            case "another film": model.open(URL(fileURLWithPath: "/nowhere/else.mkv"))
            case "close": model.close()
            case "time": K6.spin(3)
            default: break
            }
            s.set { $0.status = 503 }
            K6.spin(1.5)
            let asked = s.requests.count
            K6.spin(2)
            XCTAssertEqual(s.requests.count, asked, "still asking after \(way)")
            XCTAssertFalse(model.networkPlayback.isAwaitingServer, way)
            s.set { $0.status = nil }
            models.forEach { $0.shutdown() }
            models = []
            NetworkSettings.shared.reconnectAutomatically = true
            PlayerModel.serverReturnsWithin = 600
        }
    }

    /// A server that answers and says no: the card says that, once, and nothing more is asked.
    func testANoIsSaidOnce() throws {
        for status in [401, 403, 404] {
            let (model, s) = try playing()
            loseIt(model, s)
            let first = try XCTUnwrap(failed(model))
            s.set { $0.status = status }
            K6.spin(8) { self.failed(model) != first }
            let said = try XCTUnwrap(failed(model))
            XCTAssertTrue(said.hasPrefix(PlayerModel.serverAnswersAgain), said)
            XCTAssertTrue(model.networkPlayback.cardMayAlsoSay.contains(said), "the card kept room for it: \(said)")
            XCTAssertFalse(model.networkPlayback.isAwaitingServer)
            K6.spin(1)
            let asked = s.requests.count
            K6.spin(2)
            XCTAssertEqual(s.requests.count, asked, "\(status)")
            s.set { $0.status = nil }
            models.forEach { $0.shutdown() }
            models = []
        }
    }

    /// The question is one byte, with the same name and login as the film's own requests.
    func testTheQuestionIsSmall() throws {
        let (model, s) = try playing()
        loseIt(model, s)
        let before = s.requests.count
        K6.spin(1.3)
        let asked = s.requests.dropFirst(before)
        XCTAssertGreaterThan(asked.count, 0)
        XCTAssertLessThanOrEqual(asked.count, 3, "one for each pause")
        XCTAssertEqual(Set(asked.map { $0.headers["range"] ?? "" }), ["bytes=0-0"])
        XCTAssertEqual(asked.first?.headers["user-agent"], "Reel")
    }

    func testTwoWindowsEachGoOn() throws {
        let (one, s) = try playing()
        let (two, _) = try playing()
        s.set { $0.status = 503 }
        one.seek(to: 40); two.seek(to: 30)
        K6.spin(90) { self.failed(one) != nil && self.failed(two) != nil }
        s.set { $0.status = nil }
        K6.spin(10) { one.status == .ready && two.status == .ready && one.isPlaying && two.isPlaying }
        XCTAssertEqual(one.currentTime, 40, accuracy: 3)
        XCTAssertEqual(two.currentTime, 30, accuracy: 3)
    }

    /// The card's size, and with it the place of its buttons, is the same for everything it may come to say.
    func testTheCardKeepsItsSize() {
        let first = "The connection was lost and 5 tries to reconnect did not work. Could not open film.mkv: Server returned 5XX Server Error reply"
        let all = [first] + [NetworkError.unauthorized, NetworkError.forbidden, NetworkError.notFound].map { "\(PlayerModel.serverAnswersAgain) \(NetworkError.plain(code: $0)!)" }
        let sizes = all.map { NSHostingView(rootView: FailureCard(message: $0, fileName: "film.mkv", isRemote: true, retry: {}, mayAlsoSay: all).fixedSize()).fittingSize }
        XCTAssertEqual(Set(sizes.map { "\($0.width)x\($0.height)" }).count, 1, "\(sizes)")
        let words = [first, PlexError.signInExpired.sentence, PlexError.gone.sentence]
        let titles = words.map { NSHostingView(rootView: SourceFailureCard(card: SourceCard(heading: "“A” cannot be played right now", text: $0, button: "Try Again"), mayAlsoSay: words, retry: {}).fixedSize()).fittingSize }
        XCTAssertEqual(Set(titles.map { "\($0.width)x\($0.height)" }).count, 1, "\(titles)")
    }

    /// A hundred times: open, choose, jump and close, at any moment.
    func testAHundredWindows() throws {
        let s = try K207Server(try Data(contentsOf: try K6.film()))
        server = s
        let dice = K6.Dice(11)
        let model = PlayerModel(preferences: K6.preferences())
        models.append(model)
        model.volume = 0
        for _ in 0..<100 {
            model.open(s.url, playlist: Playlist.explicit([s.url]), autoplay: true)
            K6.spin(Double(dice.next(250)) / 1000)
            if model.audioTracks.count > 1 { model.selectAudioTrack(model.audioTracks[1].id) }
            model.seek(to: Double(dice.next(55)))
            K6.spin(Double(dice.next(60)) / 1000)
            model.close()
        }
        K6.spin(1)
        XCTAssertNil(model.engine)
        model.open(s.url, playlist: Playlist.explicit([s.url]), autoplay: true)
        K6.spin(15) { model.isPlaying && model.currentTime > 1 }
        XCTAssertGreaterThan(model.currentTime, 1)
    }
}

/// The hunter's tests of lane V206 for what K207 cures: the stand-in server behind a made way, with a film made here (nothing of the lane is needed).
@MainActor
final class HuntK207WayTests: XCTestCase {
    private var room: V206Room!
    override func tearDown() { room?.end(); room = nil; PlayerModel.serverQuestionPause = 10 }

    /// 720p H.264, about 8 Mbit/s, 10 s between key pictures (what most encodes have), two sound tracks and one subtitle track, a minute long.
    private static let seconds = 60.0
    private static func film() throws -> URL {
        let folder = Fixtures.dir.appendingPathComponent("k207-way"), url = folder.appendingPathComponent("way.mkv"), lines = folder.appendingPathComponent("in.srt")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try (1..<30).map { "\($0)\n00:00:\(String(format: "%02d", $0 * 2)),000 --> 00:00:\(String(format: "%02d", $0 * 2 + 1)),600\nInside \($0)\n" }.joined(separator: "\n").write(to: lines, atomically: true, encoding: .utf8)
        let half = folder.appendingPathComponent("half.mkv")   // (a name that is never taken for the finished film)
        try X5.ffmpeg(["-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=25:duration=60", "-f", "lavfi", "-i", "anoisesrc=color=pink:seed=1:sample_rate=48000:duration=60:amplitude=0.3",
                       "-f", "lavfi", "-i", "anoisesrc=color=pink:seed=2:sample_rate=48000:duration=60:amplitude=0.3", "-i", lines.path,
                       "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=ger", "-metadata:s:s:0", "language=eng", "-disposition:s:0", "0",
                       "-vf", "noise=alls=22:allf=t", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "8M", "-maxrate", "10M", "-bufsize", "16M", "-g", "250", "-keyint_min", "250", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
                       "-c:a", "aac", "-b:a", "192k", "-c:s", "srt", "-t", "60", half.path])
        try FileManager.default.moveItem(at: half, to: url)
        return url
    }

    private func begin(_ net: V206.Net) throws {
        room = try V206Room("way.mkv", seconds: Self.seconds, at: try Self.film())
        try room.net(net)
    }

    /// How long picture and sound stood after `act`, how often, and what the server had to send for it.
    private func stood(_ act: () -> Void) throws -> (seconds: Double, times: Int, requests: Int, text: String) {
        _ = try room.traffic()
        let t = room.now
        act()
        room.watchUntilItGoesOn(30, least: 3)
        let s = room.seams(since: t), all = s.reduce(0) { $0 + $1.stood }
        return (all, s.filter { $0.stood > 0.04 }.count, try room.traffic().parts.count, V206Room.text(s))
    }

    func testAnotherSoundTrackIsThereAtOnce() throws {
        try begin(V206.home)
        _ = room.play()
        room.watch(9)
        XCTAssertGreaterThan(room.model.audioTracks.count, 1)
        let r = try stood { room.model.selectAudioTrack(room.model.audioTracks.last?.id) }
        XCTAssertLessThan(r.seconds, 1, "the film stands while it is fetched again: \(r.text)")
    }

    func testSubtitlesAreThereAtOnce() throws {
        try begin(V206.home)
        _ = room.play()
        room.watch(9)
        let inside = try XCTUnwrap(room.model.subtitleTracks.first { !$0.id.hasPrefix("ext:") })
        let on = try stood { room.model.selectSubtitleTrack(inside.id) }
        XCTAssertLessThan(on.seconds, 1, "subtitles on: \(on.text)")
        let off = try stood { room.model.selectSubtitleTrack(nil) }
        XCTAssertLessThan(off.seconds, 1, "subtitles off: \(off.text)")
    }

    func testTenSecondsBackAreThereAtOnce() throws {
        try begin(V206.far)
        _ = room.play()
        room.watch(16)
        let r = try stood { room.model.seek(by: -10) }
        XCTAssertLessThan(r.seconds, 1, "ten seconds that were played a moment ago: \(r.text)")
        XCTAssertEqual(r.requests, 0, "asked of the server again")
    }

    func testAHoleOfSixSecondsIsNotSeen() throws {
        try begin(V206.home)
        _ = room.play()
        room.watch(14)
        let t = room.now
        try room.control("link?hole=6")
        room.watch(12)
        let s = room.seams(since: t)
        XCTAssertTrue(s.isEmpty, "the network was away for 6 s: \(V206Room.text(s))")
    }

    /// A title of Xelp Streaming: its server is away until the card stands, and then it is back.
    func testAFilmGoesOnWhenItsServerIsBack() throws {
        try begin(V206.home)
        _ = room.play()
        room.watch(6)
        try room.px.standIn.fault("gone")
        XCTAssertTrue(room.watch(80) { room.failed() }, "five tries, then the card")
        let place = try XCTUnwrap(room.model.networkPlayback.resumeAt)
        let said = room.model.status
        room.watch(12)   // (a question in between, which finds nobody)
        XCTAssertEqual(room.model.status, said, "the card stands as it was")
        XCTAssertFalse("\(said)".contains("Token"))
        try room.px.standIn.faultsOff("gone")
        XCTAssertTrue(room.watch(30) { room.plays() }, "the server is back, and the card still stands")
        if !room.failed() { XCTAssertEqual(room.model.currentTime, place, accuracy: 2) }
    }
}
