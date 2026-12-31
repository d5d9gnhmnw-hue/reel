import AppKit
import CFFmpeg
import Darwin
import XCTest
@testable import Reel

/// The check of lane K207, with a server of another kind than the builder's: it keeps its connections open, sends the headers and the body in pieces of any
/// size, hangs up in the ordinary way (not with a reset) in the middle or while nobody reads, says "busy" now and then, and can have a place it cannot read.
final class K207CheckServer: @unchecked Sendable {
    struct Way {
        /// One answer in so many: is cut off by an ordinary close, is a 503.
        var cutsOneIn = 0, busyOneIn = 0
        /// The longest answer it gives (a range narrower than asked for).
        var most = Int.max
        /// Bytes from here on cannot be read: an answer that gets there ends with a reset, one that begins there is a 500.
        var broken = Int.max
        /// While nobody takes what it sends for so long, it hangs up.
        var patience = 60.0
        /// Before each answer, and bytes a second (0: as fast as it goes).
        var rtt = 0.0, rate = 0
        var status: Int?
        /// So many requests after the one-byte question get "busy".
        var busyAfterQuestion = 0
        var type = "application/octet-stream"
        /// The first piece of the body has this many bytes and the rest comes a little later.
        var firstPiece = 0
        var size: Int?
    }
    private let lock = NSLock(), dice: K6.Dice
    private var way = Way(), data: Data
    private var _asked: [(range: String, headers: [String: String])] = [], _sent = 0, _hangUps = 0
    private var listener: Int32, open: Set<Int32> = [], stopped = false
    let url: URL
    var asked: [(range: String, headers: [String: String])] { lock.withLock { _asked } }
    var sent: Int { lock.withLock { _sent } }
    var hangUps: Int { lock.withLock { _hangUps } }
    var connections: Int { lock.withLock { open.count } }
    func set(_ change: (inout Way) -> Void) { lock.withLock { change(&way) } }
    func replace(_ new: Data) { lock.withLock { data = new } }

    init(_ film: Data, seed: UInt64 = 77, name: String = "film", _ change: (inout Way) -> Void = { _ in }) throws {
        data = film
        dice = K6.Dice(seed)
        change(&way)
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
        setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = listener
        let ok = withUnsafeMutablePointer(to: &a) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 32) == 0 && getsockname(fd, $0, &length) == 0 } }
        guard ok else { throw FFmpegError(-1, "no server") }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: a.sin_port))/\(name)")!
        Thread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                guard let self, self.lock.withLock({ if !self.stopped { self.open.insert(c) }; return !self.stopped }) else { Darwin.close(c); return }
                Thread { [weak self] in self?.serve(c) }.start()
            }
        }.start()
    }
    func stop() {
        let fds: Set<Int32> = lock.withLock { stopped = true; return open }
        Darwin.shutdown(listener, SHUT_RDWR); Darwin.close(listener)
        for f in fds { Darwin.shutdown(f, SHUT_RDWR) }
    }

    private func serve(_ fd: Int32) {
        var reset = false
        defer {
            lock.withLock { _ = open.remove(fd) }
            if reset { var l = linger(l_onoff: 1, l_linger: 0); setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size)) }
            Darwin.close(fd)
        }
        var rest = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            while rest.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n <= 0 { return }
                rest.append(buffer, count: n)
            }
            let end = rest.range(of: Data("\r\n\r\n".utf8))!
            let lines = String(decoding: rest[rest.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            rest = Data(rest[end.upperBound...])
            var headers: [String: String] = [:]
            for l in lines.dropFirst() { if let c = l.firstIndex(of: ":") { headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces) } }
            let range = headers["range"] ?? ""
            let (way, data): (Way, Data) = lock.withLock {
                _asked.append((range, headers))
                var now = self.way
                if now.busyAfterQuestion > 0, now.status == nil, range != "bytes=0-0" { self.way.busyAfterQuestion -= 1; now.status = 503 }
                return (now, self.data)
            }
            if way.rtt > 0 { Thread.sleep(forTimeInterval: way.rtt) }
            let bounds = range.replacingOccurrences(of: "bytes=", with: "").split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            let from = bounds.first.flatMap { $0 } ?? 0
            func say(_ t: String) -> Bool { send(fd, Data(t.utf8), .infinity) }
            if let status = way.status ?? (way.busyOneIn > 0 && dice.next(way.busyOneIn) == 0 ? 503 : from >= way.broken ? 500 : from >= data.count ? 416 : nil) {
                if !say("HTTP/1.1 \(status) No\r\nContent-Length: 3\r\n\r\nno\n") { return }
                continue
            }
            var to = min(data.count, bounds.count > 1 ? bounds[1].map { $0 + 1 } ?? data.count : data.count)
            to = min(to, from + min(way.most, data.count))
            if !say("HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\nContent-Type: \(way.type)\r\nContent-Length: \(to - from)\r\n") || !say("Content-Range: bytes \(from)-\(to - 1)/\(way.size ?? data.count)\r\n\r\n") { return }
            let cut = way.cutsOneIn > 0 && dice.next(way.cutsOneIn) == 0 ? from + dice.next(max(1, min(3 << 20, to - from))) : Int.max
            var at = from
            if way.firstPiece > 0 { at = min(to, from + way.firstPiece); if !send(fd, data.subdata(in: from..<at), way.patience) { return }; Thread.sleep(forTimeInterval: 0.05) }
            while at < to {
                if at >= cut { lock.withLock { _hangUps += 1 }; return }
                if at >= way.broken { reset = true; return }
                let n = min(1 + dice.next(48 << 10), to - at, max(1, cut - at), max(1, way.broken - at))
                if !send(fd, data.subdata(in: at..<at + n), way.patience) { return }
                at += n
                if way.rate > 0 { Thread.sleep(forTimeInterval: Double(n) / Double(way.rate)) }
            }
        }
    }
    private func send(_ fd: Int32, _ data: Data, _ patience: Double) -> Bool {
        var offset = 0
        var wait = timeval(tv_sec: patience.isFinite ? Int(patience) : 60, tv_usec: patience.isFinite ? Int32((patience - floor(patience)) * 1e6) : 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        while offset < data.count {
            let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
            if n <= 0 { if errno == EAGAIN { lock.withLock { _hangUps += 1 } }; return false }
            offset += n
            lock.withLock { _sent += n }
        }
        return true
    }
}

@MainActor
final class HuntK207CheckTests: XCTestCase {
    private var servers: [K207CheckServer] = []
    override func tearDown() { servers.forEach { $0.stop() }; servers = [] }
    private func serve(_ d: Data, seed: UInt64 = 77, _ change: (inout K207CheckServer.Way) -> Void = { _ in }) throws -> K207CheckServer {
        let s = try K207CheckServer(d, seed: seed, change); servers.append(s); return s
    }

    // MARK: Bytes

    /// The size is no multiple of anything, the line is kept open, answers end early in the ordinary way.
    func testEveryByteOverAKeptLine() throws {
        let film = K207.film((37 << 20) + 4321, seed: 99)
        for (name, change) in [("calm", { (_: inout K207CheckServer.Way) in }), ("hangs up", { $0.cutsOneIn = 6 })] as [(String, (inout K207CheckServer.Way) -> Void)] {
            let s = try serve(film, seed: 1234, change)
            let line = try K207Line(s.url)
            XCTAssertTrue(line.isKept, name)
            let io = try XCTUnwrap(line.io), dice = K6.Dice(4711)
            var place = 0, buffer = [UInt8](repeating: 0, count: 400_000), compared = 0
            let began = Date()
            for round in 0..<2500 {
                if -began.timeIntervalSinceNow > 100 { XCTFail("\(name), round \(round): slow; last asked \(s.asked.suffix(6).map(\.range)), connections \(s.connections)"); break }
                if round == 800 { reel_kept_limit(io, 34 << 20) }
                if round == 1600 { reel_kept_limit(io, 36 << 20) }
                switch dice.next(9) {
                case 0: place = dice.next(film.count)
                case 1: place -= dice.next(5 << 20)
                case 2: place += dice.next(2 << 20)
                case 3: place = (dice.next(film.count) / 65536) * 65536 - 1 + dice.next(3)
                case 4: place = film.count - dice.next(70_000)
                case 5: place -= dice.next(40_000)
                default: break
                }
                // (Now and then to the very end, or behind it: a film whose index should stand there and does not.)
                if round % 9 == 4 { place = film.count + [0, 0, 1, 40_000, 5 << 20][dice.next(5)] }
                place = max(0, place)
                io.pointee.error = 0; io.pointee.eof_reached = 0
                let landed = avio_seek(io, Int64(place), SEEK_SET)
                // (A short way ahead FFmpeg reads instead of jumping, and says that the end came first. So it does without the memory.)
                if place > film.count, landed == Int64(REEL_AVERROR_EOF) { place = dice.next(film.count); continue }
                guard landed == Int64(place) else { return XCTFail("\(name), round \(round): no jump to \(place)") }
                let n = Int32([1, 5, 188, 32768, 65535, 131_073, 400_000][dice.next(7)])
                var got = 0
                while got < Int(n), place + got < film.count {
                    let k = buffer.withUnsafeMutableBytes { b in let p = b.baseAddress!.advanced(by: got).assumingMemoryBound(to: UInt8.self); return round % 2 == 0 ? avio_read(io, p, n - Int32(got)) : avio_read_partial(io, p, n - Int32(got)) }
                    guard k > 0 else { return XCTFail("\(name), round \(round): \(k) at \(place + got) of \(film.count)") }
                    got += Int(k)
                }
                XCTAssertEqual(got, max(0, min(Int(n), film.count - place)), name)
                if place >= film.count {
                    XCTAssertEqual(buffer.withUnsafeMutableBytes { avio_read(io, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), n) }, Int32(truncatingIfNeeded: REEL_AVERROR_EOF), "\(name), round \(round): at \(place)")
                    place = dice.next(film.count)
                    continue
                }
                guard buffer[0..<got].elementsEqual(film[place..<place + got]) else { return XCTFail("\(name), round \(round): wrong bytes at \(place)") }
                place += got; compared += got
            }
            print("K207C bytes \(name): \(compared >> 20) MB compared, \(s.asked.count) requests, \(s.sent >> 20) MB sent, \(s.hangUps) hang-ups")
        }
    }

    /// To the end of the film or behind it (its index should stand there and is not there), and on to another place: FFmpeg's web reader loses count
    /// on a line that is kept open and waits 20 s for bytes that are not coming. The film stood still just before its end.
    func testAJumpBehindTheEndIsNoWait() throws {
        let film = K207.film((9 << 20) + 777, seed: 5)
        for (behind, most) in [(0, Int.max), (1, 2 << 20), (67_700, 2 << 20), (3 << 20, Int.max), (0, 2 << 20)] {
            let s = try serve(film, seed: 8) { $0.most = most }
            let line = try K207Line(s.url), io = try XCTUnwrap(line.io)
            XCTAssertTrue(line.isKept)
            var buffer = [UInt8](repeating: 0, count: 200_000)
            func read(at place: Int) -> Int {
                io.pointee.error = 0; io.pointee.eof_reached = 0
                guard avio_seek(io, Int64(place), SEEK_SET) == Int64(place) else { return -1 }
                let n = buffer.withUnsafeMutableBytes { avio_read(io, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), 200_000) }
                return Int(n)
            }
            let began = Date()
            for place in [film.count / 2, film.count - 900_000, film.count / 3] {
                XCTAssertEqual(read(at: place), 200_000)
                XCTAssertEqual(read(at: film.count + behind), Int(REEL_AVERROR_EOF), "\(behind) behind the end")
                XCTAssertEqual(read(at: place + 400_000), 200_000)
                XCTAssertTrue(buffer.elementsEqual(film[(place + 400_000)..<(place + 600_000)]), "wrong bytes after \(behind) behind the end")
            }
            XCTAssertLessThan(-began.timeIntervalSinceNow, 5, "\(behind) behind the end")
        }
    }

    // MARK: Containers

    private static let kinds: [(String, [String])] = [
        ("cues-at-end.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]),
        ("cues-first.mkv", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-cues_to_front", "1", "-reserve_index_space", "50k"]),
        ("a.webm", ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus"]),
        ("end.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]),
        ("front.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-movflags", "+faststart"]),
        ("parts.mp4", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-movflags", "+frag_keyframe+empty_moov"]),
        ("a.mov", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]),
        ("a.avi", ["-c:v", "mpeg4", "-c:a", "mp3"]),
        ("a.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]),
        ("a.m2ts", ["-c:v", "libx264", "-preset", "ultrafast", "-c:a", "ac3"]),
        ("a.mpg", ["-c:v", "mpeg2video", "-c:a", "mp2"]),
        ("a.ogg", ["-vn", "-c:a", "libopus"]),
        ("a.flv", ["-c:v", "flv", "-c:a", "mp3", "-ar", "44100"]),
        ("a.wmv", ["-c:v", "wmv2", "-c:a", "wmav2"]),
        ("a.flac", ["-vn", "-c:a", "flac"]),
        ("a.mp3", ["-vn", "-c:a", "mp3"]),
    ]

    private static func sum(_ p: UnsafePointer<UInt8>, _ n: Int) -> UInt32 {
        var h: UInt32 = 2_166_136_261
        for i in 0..<n { h = (h ^ UInt32(p[i])) &* 16_777_619 }
        return h
    }
    private struct Look: Equatable { var stream: Int, pts: Int64, dts: Int64, size: Int, sum: UInt32 }
    private func packets(_ d: Demuxer, _ most: Int) -> [Look] {
        var all: [Look] = []
        while all.count < most, case .packet(let p) = d.readPacket() {
            let r = p.pointer.pointee
            all.append(Look(stream: p.streamIndex, pts: r.pts, dts: r.dts, size: Int(r.size), sum: r.data.map { Self.sum($0, Int(r.size)) } ?? 0))
        }
        return all
    }

    /// Every kind of file: the same packets after the same jumps with the memory as without it, not one request more, and the first request the same.
    func testEveryContainerGivesTheSamePackets() throws {
        for (name, args) in Self.kinds {
            guard let file = try? Fixtures.make("k207c-\(name)", args, seconds: 40) else { print("K207C \(name): not made"); continue }
            let data = try Data(contentsOf: file)
            for calm in [true, false] {
                let one = try serve(data, seed: 5) { if !calm { $0.cutsOneIn = 5 } }, two = try serve(data, seed: 5) { if !calm { $0.cutsOneIn = 5 } }
                let plain = try Demuxer(url: one.url), kept = try Demuxer(url: two.url, keeps: true)
                let isKept = reel_kept_is(kept.context.pointee.pb) != 0
                XCTAssertEqual(isKept, !name.hasSuffix("flac") && !name.hasSuffix("mp3"), name)
                if calm { XCTAssertEqual(one.asked.first?.headers.filter { $0.key != "host" }, two.asked.first?.headers.filter { $0.key != "host" }, name); if isKept, name != "parts.mp4" { XCTAssertLessThanOrEqual(two.asked.count, one.asked.count, "\(name): \(two.asked.map(\.range)) for \(one.asked.map(\.range))") } }
                XCTAssertEqual(kept.info.duration, plain.info.duration, accuracy: 0.001, name)
                let dice = K6.Dice(21), local = try Demuxer(url: file); var others = 0
                for jump in 0..<14 {
                    let to = jump == 0 ? nil : Double(dice.next(39_000)) / 1000
                    if let to { XCTAssertEqual((try? local.seek(to: to)) != nil, (try? kept.seek(to: to)) != nil, "\(name) to \(to)"); try? plain.seek(to: to) }
                    let most = jump % 5 == 4 ? 100_000 : 40 + dice.next(300)
                    let a = packets(local, most), b = packets(kept, most); if packets(plain, most) != a { others += 1 }
                    if a != b { XCTFail("\(name)\(calm ? "" : " with hang-ups"), jump \(jump) to \(to ?? 0): \(a.count) and \(b.count) packets, first other one \(zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }.map { "\($0)" } ?? "-")"); break }
                }
                // In all, a calm run never asks more with the memory. (At the open of parts.mp4 it was once one more: how much the socket holds decides there.)
                // (A sound file is not kept: then both are the same reader, and how much the socket holds decides which one asks once more: 27 and 29.)
                if calm, isKept { XCTAssertLessThanOrEqual(two.asked.count, one.asked.count, "\(name), in all") }
                print("K207C \(name)\(calm ? "" : " with hang-ups") kept \(isKept), \(others) other jumps without it: requests \(one.asked.count) without, \(two.asked.count) with; MB sent \(one.sent / 100_000 * 100 / 1000) and \(two.sent / 100_000 * 100 / 1000)")
            }
        }
    }

    // MARK: A pause

    /// The server hangs up while nobody reads (a long pause); then the film goes on, whole, and back.
    func testAPauseInWhichTheServerHangsUp() throws {
        let file = try Fixtures.make("k207c-pause.mkv", ["-vf", "noise=alls=40:allf=t,scale=640:360", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "12M", "-c:a", "aac"], seconds: 40)
        let data = try Data(contentsOf: file), s = try serve(data) { $0.patience = 0.5 }
        XCTAssertGreaterThan(data.count, 25 << 20)
        let local = try Demuxer(url: file), d = try Demuxer(url: s.url, keeps: true)
        let whole = packets(local, .max)
        var got = packets(d, whole.count / 4)
        Thread.sleep(forTimeInterval: 1.6)
        XCTAssertGreaterThan(s.hangUps, 0)
        got += packets(d, whole.count / 4)
        Thread.sleep(forTimeInterval: 1.6)
        // Back in what is here while the line is dead, and on past its end.
        try d.seek(to: 12); try local.seek(to: 12)
        XCTAssertEqual(packets(d, .max), packets(local, .max))
        XCTAssertEqual(got, Array(whole.prefix(got.count)))
        print("K207C pause: \(s.asked.map(\.range)), reconnects \(d.network?.snapshot().reconnects ?? -1)")
    }

}

/// The player: how far ahead it reads, and the film of a server that is back.
@MainActor
final class HuntK207CheckPlayerTests: XCTestCase {
    private var servers: [K207CheckServer] = [], models: [PlayerModel] = []
    override func setUp() { PlayerModel.serverQuestionPause = 0.5 }
    override func tearDown() {
        models.forEach { $0.shutdown() }; models = []
        servers.forEach { $0.stop() }; servers = []
        PlayerModel.serverQuestionPause = 10
        PlayerModel.returnPlaysWithin = 60
    }
    private func serve(_ d: Data, _ change: (inout K207CheckServer.Way) -> Void = { _ in }) throws -> K207CheckServer { let s = try K207CheckServer(d, change); servers.append(s); return s }
    private func play(_ url: URL, until: Double = 1.5) -> PlayerModel {
        let m = PlayerModel(preferences: K6.preferences()); models.append(m); m.volume = 0
        m.open(url, playlist: Playlist.explicit([url]), autoplay: true)
        K6.spin(20) { m.isPlaying && m.currentTime > until }
        return m
    }
    private func failed(_ m: PlayerModel) -> String? { if case .failed(let t) = m.status { t } else { nil } }

    /// Settings say "about 12 seconds ahead". What a film has with the sound that is usual on a server.
    func testHowFarAheadWithEachSound() throws {
        for (name, args, ext) in [("AAC", ["-c:a", "aac"], "mkv"), ("AC-3", ["-c:a", "ac3"], "mkv"), ("Opus", ["-c:a", "libopus"], "mkv"), ("DTS", ["-c:a", "dca", "-strict", "-2", "-ac", "2"], "mkv"), ("TrueHD", ["-c:a", "truehd", "-strict", "-2"], "mkv"),
                                  ("AAC 96 kHz", ["-c:a", "aac", "-ar", "96000"], "mkv"), ("FLAC", ["-c:a", "flac"], "mkv"), ("PCM", ["-c:a", "pcm_s24le"], "mkv")] {
            guard let file = try? Fixtures.make("k207c-ahead-\(name.filter(\.isLetter)).\(ext)", ["-c:v", "libx264", "-preset", "ultrafast"] + args, seconds: 45) else { print("K207C ahead \(name): not made"); continue }
            let s = try serve(try Data(contentsOf: file)), m = play(s.url)
            K6.spin(2)
            let ahead = m.networkSession?.snapshot(playhead: m.currentTime).readAheadSeconds ?? -1
            print("K207C ahead \(name): \(String(format: "%.1f", ahead)) s · \((m.engine as? HybridEngine)?.statistics().buffers ?? "-")")
            XCTAssertGreaterThan(ahead, 9, name)
            m.shutdown()
        }
    }

    /// A film whose file cannot be read from one place on (a bad spot on the server's disk) breaks off there each time. It may not start again by itself without end.
    /// (One return here in place of three, so that it takes a minute and not three.)
    func testAFilmThatAlwaysBreaksAtTheSamePlace() throws {
        PlayerModel.mostReturns = 1
        defer { PlayerModel.mostReturns = 3 }
        let data = try Data(contentsOf: K6.film()), s = try serve(data) { $0.broken = data.count / 2 }
        let m = play(s.url)
        m.seek(to: 22)
        K6.spin(90) { self.failed(m) != nil }
        XCTAssertTrue(m.networkPlayback.isAwaitingServer, "the first card asks")
        K6.spin(10) { self.failed(m) == nil }
        XCTAssertNil(failed(m), "it goes on by itself once")
        K6.spin(90) { self.failed(m) != nil }
        XCTAssertNotNil(failed(m), "the card comes again")
        XCTAssertFalse(m.networkPlayback.isAwaitingServer, "and it stays: nothing more is asked")
        let asked = s.asked.count
        K6.spin(3)
        XCTAssertNotNil(failed(m), "the card stays")
        XCTAssertEqual(s.asked.count, asked)
        // Try Again starts the count anew.
        s.set { $0.broken = .max }
        m.retryFailedOpen()
        K6.spin(15) { m.status == .ready && m.isPlaying }
        XCTAssertEqual(m.networkPlayback.returns, 0)
    }

    /// The server answers the question, and the opening right after it gets "busy" (it is still starting): that is not the end of it.
    func testAServerThatStumblesWhenItIsBack() throws {
        let s = try serve(try Data(contentsOf: K6.film())), m = play(s.url)
        s.set { $0.status = 503 }
        m.seek(to: 40)
        K6.spin(90) { self.failed(m) != nil }
        XCTAssertTrue(m.networkPlayback.isAwaitingServer)
        s.set { $0.status = nil; $0.busyAfterQuestion = 2 }
        K6.spin(40) { m.isPlaying && m.currentTime > 40.5 }
        XCTAssertNil(failed(m), "requests: \(s.asked.suffix(6).map(\.range))")
        XCTAssertGreaterThan(m.currentTime, 40)
    }

    /// Another film was opened in the window while the first one's server was away, also while the question was on its way: it stays.
    func testAnotherFilmStays() throws {
        let data = try Data(contentsOf: K6.film()), s = try serve(data), other = try serve(data)
        let m = play(s.url)
        s.set { $0.status = 503 }
        m.seek(to: 40)
        K6.spin(90) { self.failed(m) != nil }
        XCTAssertTrue(m.networkPlayback.isAwaitingServer)
        s.set { $0.status = nil; $0.rtt = 1.5 }   // (the answer to the question takes its time)
        let asked = s.asked.count
        K6.spin(5) { s.asked.count > asked }
        m.open(other.url, playlist: Playlist.explicit([other.url]), autoplay: true)
        K6.spin(15) { m.isPlaying && m.currentTime > 1 }
        K6.spin(4)
        XCTAssertEqual(m.url, other.url)
        XCTAssertTrue(m.isPlaying)
        XCTAssertGreaterThan(m.currentTime, 3)
        XCTAssertFalse(m.networkPlayback.isAwaitingServer)
        XCTAssertNil(m.networkPlayback.waitingCard)
    }

    /// The window closes while the question waits for a silent server: nothing holds the main thread, and the connection is let go.
    func testClosingWhileTheQuestionWaits() throws {
        let s = try serve(try Data(contentsOf: K6.film())), m = play(s.url)
        s.set { $0.status = 503 }
        m.seek(to: 40)
        K6.spin(90) { self.failed(m) != nil }
        s.set { $0.rtt = 7 }
        let asked = s.asked.count
        K6.spin(5) { s.asked.count > asked }
        let t = Date()
        m.close()
        XCTAssertLessThan(-t.timeIntervalSinceNow, 0.3)
        K6.spin(9)
        XCTAssertEqual(s.asked.count, asked + 1)
        XCTAssertEqual(m.status, .empty)
    }
}
