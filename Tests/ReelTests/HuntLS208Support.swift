import AVFoundation
import AppKit
import CFFmpeg
import XCTest
@testable import Reel

/// Lane LV208: made broadcasts from 127.0.0.1, and what a player window shows and hands to the speakers of them. (Taken over by lane LS208; only `folder` is another: the films are made by the tests.)
enum LV208 {
    static var folder: URL { Fixtures.dir.appendingPathComponent("ls208-media", isDirectory: true) }
    static var now: Double { ProcessInfo.processInfo.systemUptime }
    static func say(_ text: String) { print("LV208 " + text); fflush(stdout) }
    static func file(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try reelSkipUnless(FileManager.default.fileExists(atPath: url.path), "run LV208/media-lv208/make.sh first")
        return url
    }

    /// One of the films, in pieces of a second.
    final class Film: @unchecked Sendable {
        let name: String, seconds: Int, first: Int
        private let lock = NSLock()
        private var kept: [Int: Data] = [:]
        init(_ name: String, seconds: Int, first: Int) { self.name = name; self.seconds = seconds; self.first = first }
        func second(_ n: Int) -> Data {
            lock.withLock {
                if let d = kept[n] { return d }
                let d = (try? Data(contentsOf: LV208.folder.appendingPathComponent(String(format: "%@/s%04d.ts", name, n)))) ?? Data()
                kept[n] = d
                return d
            }
        }
    }
    static let base = Film("base", seconds: 600, first: 0)
    static let ad = Film("ad", seconds: 30, first: 512)
    static let ac3 = Film("ac3", seconds: 30, first: 512)

    /// A piece of a broadcast: which seconds of which film, and how far the broadcast's clock is from the film's.
    struct Piece {
        var film = LV208.base
        var at: Int, long: Int
        var clock = 0.0
        var breaks = false
        var data: Data {
            var all = Data()
            for n in at..<at + long { all.append(film.second(n % film.seconds)) }
            let ticks = Int64((clock * 90_000).rounded())
            return ticks == 0 ? all : LV208.shifted(all, by: ticks)
        }
    }
    /// The film from second `from` on in pieces of `long` seconds, over and over with a clock that goes on.
    static func show(_ seconds: Int, long: Int, from: Int = 0, clock: Double = 0) -> [Piece] {
        stride(from: from, to: from + seconds, by: long).map { Piece(at: $0 % 600, long: long, clock: clock + Double($0 / 600 * 600)) }
    }

    /// The same packets with their clock (PCR, PTS, DTS) moved.
    static func shifted(_ data: Data, by ticks: Int64) -> Data {
        var b = [UInt8](data)
        let mask: Int64 = 1 << 33 - 1
        var i = 0
        func moveStamp(_ p: Int) {
            let old = Int64(b[p] >> 1 & 7) << 30 | Int64(b[p + 1]) << 22 | Int64(b[p + 2] >> 1) << 15 | Int64(b[p + 3]) << 7 | Int64(b[p + 4] >> 1)
            let new = (old &+ ticks) & mask
            b[p] = b[p] & 0xF1 | UInt8(new >> 30 & 7) << 1
            b[p + 1] = UInt8(new >> 22 & 0xFF)
            b[p + 2] = UInt8(new >> 15 & 0x7F) << 1 | 1
            b[p + 3] = UInt8(new >> 7 & 0xFF)
            b[p + 4] = UInt8(new & 0x7F) << 1 | 1
        }
        while i + 188 <= b.count {
            guard b[i] == 0x47 else { i += 1; continue }
            let kind = b[i + 3] >> 4 & 3
            var p = i + 4
            if kind & 2 != 0 {
                let long = Int(b[i + 4])
                if long >= 7, b[i + 5] & 0x10 != 0 {
                    let q = i + 6
                    let old = Int64(b[q]) << 25 | Int64(b[q + 1]) << 17 | Int64(b[q + 2]) << 9 | Int64(b[q + 3]) << 1 | Int64(b[q + 4] >> 7)
                    let new = (old &+ ticks) & mask
                    b[q] = UInt8(new >> 25 & 0xFF); b[q + 1] = UInt8(new >> 17 & 0xFF); b[q + 2] = UInt8(new >> 9 & 0xFF); b[q + 3] = UInt8(new >> 1 & 0xFF)
                    b[q + 4] = b[q + 4] & 0x7F | UInt8(new & 1) << 7
                }
                p = i + 5 + long
            }
            if b[i + 1] & 0x40 != 0, kind & 1 != 0, p + 19 <= i + 188, b[p] == 0, b[p + 1] == 0, b[p + 2] == 1, b[p + 3] >= 0xC0 || b[p + 3] == 0xBD {
                if b[p + 7] & 0x80 != 0 { moveStamp(p + 9) }
                if b[p + 7] & 0xC0 == 0xC0 { moveStamp(p + 14) }
            }
            i += 188
        }
        return Data(b)
    }

    struct Trouble {
        enum Kind {
            /// The encoder stops and goes on later where it was: nothing is lost, everything is later by that much.
            case stands
            /// The connection is silent, and what was made meanwhile comes at once afterward.
            case jams
            /// The server hangs up and refuses; the broadcast goes on without us.
            case away(H8C.Way)
        }
        var from: Double, long: Double, kind: Kind
        func holds(_ t: Double) -> Bool { t >= from && t < from + long }
        /// How much of the time up to `t` the encoder stood.
        func stood(_ t: Double) -> Double { if case .stands = kind { return min(max(0, t - from), long) }; return 0 }
    }

    /// A broadcast in pieces with a sliding list. Its time begins with the first question for the list.
    final class HLS: @unchecked Sendable {
        let server: StubServer
        private let lock = NSLock()
        private let pieces: [Piece], window: Int, lead: Int, speed: Double
        private var began: Double?
        var trouble: [Trouble] = []
        /// Pieces the server never has.
        var missing: Set<Int> = []
        private(set) var asked: [(at: Double, what: String)] = []
        /// The broadcast is over once all pieces were sent.
        var ends = false
        var url: URL { server.base("/live.m3u8") }
        init(_ pieces: [Piece], window: Int = 6, lead: Int = 6, speed: Double = 1, trouble: [Trouble] = [], missing: Set<Int> = []) throws {
            self.pieces = pieces; self.window = window; self.lead = lead; self.speed = speed; self.trouble = trouble; self.missing = missing
            server = try StubServer()
            server.route("/live.m3u8") { [weak self] _, conn in
                guard let self else { conn.close(); return }
                let t = self.time("list")
                if self.fails(t, conn) { return }
                self.server.respond(conn, type: "application/vnd.apple.mpegurl", text: self.list(at: t))
            }
            server.route("/p") { [weak self] request, conn in
                guard let self, let n = Int(request.path.dropFirst(2).dropLast(3)), n < pieces.count else { conn.close(); return }
                let t = self.time("p\(n)")
                if self.fails(t, conn) { return }
                if self.missing.contains(n) { H8C.fail(.gone, conn); return }
                self.server.respond(conn, type: "video/mp2t", body: pieces[n].data)
            }
        }
        func time(_ what: String? = nil) -> Double {
            lock.withLock {
                if began == nil { began = LV208.now }
                let t = LV208.now - began!
                if let what { asked.append((t, what)) }
                return t
            }
        }
        private func fails(_ t: Double, _ conn: StubServer.Connection) -> Bool {
            for x in trouble where x.holds(t) {
                if case .away(let way) = x.kind { H8C.fail(way, conn); return true }
                if case .jams = x.kind { while x.holds(time()) { usleep(20_000) } }
            }
            return false
        }
        func count(at t: Double) -> Int {
            let ran = (t - trouble.reduce(0) { $0 + $1.stood(t) }) * speed
            var n = lead, left = ran
            while n < pieces.count, left >= Double(pieces[n].long) { left -= Double(pieces[n].long); n += 1 }
            return min(n, pieces.count)
        }
        private func list(at t: Double) -> String {
            let end = count(at: t), first = max(0, end - window)
            var s = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(pieces.map(\.long).max()!)\n#EXT-X-MEDIA-SEQUENCE:\(first)\n#EXT-X-DISCONTINUITY-SEQUENCE:\(pieces[..<first].filter(\.breaks).count)\n"
            for n in first..<end { s += (pieces[n].breaks ? "#EXT-X-DISCONTINUITY\n" : "") + "#EXTINF:\(pieces[n].long).0,\np\(n).ts\n" }
            if ends, end == pieces.count { s += "#EXT-X-ENDLIST\n" }
            return s
        }
        func stop() { server.stop() }
    }

    /// A broadcast (or a station) that sends without an end over one connection. Its time begins with the first connection. `burst` seconds come at once.
    final class Pipe: @unchecked Sendable {
        let server: StubServer
        private let lock = NSLock()
        private var began: Double?
        private let speed: Double, burst: Double, data: @Sendable (_ from: Double, _ to: Double) -> Data
        var trouble: [Trouble]
        private(set) var connections: [Double] = []
        /// How many seconds of the broadcast have been sent (the newest connection).
        private(set) var sent = 0.0
        let path: String
        var url: URL { server.base(path) }
        init(path: String = "/live.ts", type: String = "video/mp2t", head: String = "", speed: Double = 1, burst: Double = 1, trouble: [Trouble] = [], data: @escaping @Sendable (Double, Double) -> Data) throws {
            self.path = path; self.speed = speed; self.burst = burst; self.trouble = trouble; self.data = data
            server = try StubServer()
            server.route(path) { [weak self] _, conn in
                guard let self else { conn.close(); return }
                let start = self.time(connecting: true)
                if let x = self.trouble.first(where: { $0.holds(start) }), case .away(let way) = x.kind { H8C.fail(way, conn); return }
                guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n\(head)Connection: close\r\n\r\n") else { conn.close(); return }
                func reached(_ t: Double) -> Double { (t - self.trouble.reduce(0) { $0 + $1.stood(t) }) * speed }
                var at = (reached(start) * 25).rounded(.down) / 25
                while true {
                    let t = self.time()
                    if let x = self.trouble.first(where: { $0.holds(t) }) {
                        if case .away = x.kind { conn.drop(); return }
                        if case .jams = x.kind { usleep(20_000); continue }
                    }
                    let to = min(((reached(t) + burst) * 25).rounded(.down) / 25, at + 1)
                    if to <= at { usleep(10_000); continue }
                    if !conn.send(data(at, to)) { conn.close(); return }
                    at = to
                    self.lock.withLock { self.sent = at }
                }
            }
        }
        func time(connecting: Bool = false) -> Double {
            lock.withLock {
                if began == nil { began = LV208.now }
                if connecting { connections.append(LV208.now - began!) }
                return LV208.now - began!
            }
        }
        func stop() { server.stop() }

        /// A film in transport packets.
        static func film(_ pieces: [Piece], speed: Double = 1, burst: Double = 1, trouble: [Trouble] = []) throws -> Pipe {
            let cache = StubServer.Box<[Int: Data]>([:])
            var starts: [Int] = [], sum = 0
            for p in pieces { starts.append(sum); sum += p.long }
            let begins = starts, all = sum
            return try Pipe(speed: speed, burst: burst, trouble: trouble) { from, to in
                var out = Data(), at = from
                while at < to - 0.0001, at < Double(all) {
                    let n = begins.lastIndex { Double($0) <= at + 0.0001 }!
                    let d = cache.value[n] ?? { let d = pieces[n].data; cache.value = cache.value.filter { $0.key >= n - 2 }.merging([n: d]) { $1 }; return d }()
                    let long = Double(pieces[n].long), end = min(to, Double(begins[n]) + long)
                    func byte(_ s: Double) -> Int { min(d.count, Int(((s - Double(begins[n])) / long * Double(d.count) / 188).rounded()) * 188) }
                    out.append(d[byte(at)..<byte(end)])
                    at = end
                }
                return out
            }
        }
        /// A file of sound with as many bytes in every second.
        static func sound(_ name: String, bytesPerSecond: Double, type: String = "audio/mpeg", head: String = "", path: String = "/radio", speed: Double = 1, burst: Double = 2, trouble: [Trouble] = []) throws -> Pipe {
            let all = try Data(contentsOf: file(name))
            return try Pipe(path: path, type: type, head: head, speed: speed, burst: burst, trouble: trouble) { from, to in
                let a = Int(from * bytesPerSecond) % all.count, b = a + Int(to * bytesPerSecond) - Int(from * bytesPerSecond)
                return b <= all.count ? all[a..<b] : all[a...] + all[..<min(a, b - all.count)]
            }
        }
    }
}

/// Everything that is handed to the renderers of the process, with the clock at that moment.
final class LV208Ear: @unchecked Sendable {
    nonisolated(unsafe) static var current: LV208Ear?
    struct Bit { let host: Double, clock: Double, from: Double, to: Double; var until = Double.infinity; let renderer: ObjectIdentifier }
    private let lock = NSLock()
    private var kept: [(Method, IMP)] = []
    private var _sound: [Bit] = [], _pictures: [Bit] = []
    private var _clock: (@Sendable () -> Double)?
    var clock: (@Sendable () -> Double)? { get { lock.withLock { _clock } } set { lock.withLock { _clock = newValue } } }
    var sound: [Bit] { lock.withLock { _sound } }
    var pictures: [Bit] { lock.withLock { _pictures } }

    init() {
        Self.current = self
        swap(AVSampleBufferAudioRenderer.self, isSound: true)
        swap(AVSampleBufferVideoRenderer.self, isSound: false)
    }
    private func swap(_ type: AnyClass, isSound: Bool) {
        replace(type, "enqueueSampleBuffer:") { old in
            let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void).self)
            let block: @convention(block) (AnyObject, CMSampleBuffer) -> Void = { me, buffer in
                LV208Ear.current?.take(buffer, by: me, isSound: isSound)
                call(me, NSSelectorFromString("enqueueSampleBuffer:"), buffer)
            }
            return block
        }
        replace(type, "flush") { old in
            let call = unsafeBitCast(old, to: (@convention(c) (AnyObject, Selector) -> Void).self)
            let block: @convention(block) (AnyObject) -> Void = { me in
                LV208Ear.current?.flushed(me, isSound: isSound)
                call(me, NSSelectorFromString("flush"))
            }
            return block
        }
    }
    private func replace(_ type: AnyClass, _ name: String, _ make: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { XCTFail("no \(name)"); return }
        let old = method_getImplementation(method)
        kept.append((method, old))
        method_setImplementation(method, imp_implementationWithBlock(make(old)))
    }
    func end() {
        for (m, i) in kept.reversed() { method_setImplementation(m, i) }
        kept = []
        Self.current = nil
    }
    private func take(_ buffer: CMSampleBuffer, by renderer: AnyObject, isSound: Bool) {
        let from = buffer.outputPresentationTimeStamp.seconds, long = buffer.outputDuration.seconds, clock = self.clock?() ?? .nan
        let bit = Bit(host: LV208.now, clock: clock, from: from, to: from + (long.isFinite ? long : 0), renderer: ObjectIdentifier(renderer))
        lock.withLock { if isSound { _sound.append(bit) } else { _pictures.append(bit) } }
    }
    private func flushed(_ renderer: AnyObject, isSound: Bool) {
        let id = ObjectIdentifier(renderer), at = LV208.now
        func mark(_ all: inout [Bit]) {
            var i = all.count - 1
            while i >= 0, all[i].until == .infinity { if all[i].renderer == id { all[i].until = at }; i -= 1 }
        }
        lock.withLock { if isSound { mark(&_sound) } else { mark(&_pictures) } }
    }
}

/// A player in its real window, everything it shows and hands over, second by second.
@MainActor
final class LV208Room {
    struct Look { var host = 0.0, clock = 0.0, rate: Float = 0, start = 0.0, end = 0.0, hud = "", status = "", playing = false }
    let room: U206Room
    let ear = LV208Ear()
    private(set) var eye: U206Eye?
    private(set) var looks: [Look] = []
    var model: PlayerModel { room.model }
    private weak var known: HybridEngine?
    private(set) var zero = LV208.now
    var now: Double { LV208.now - zero }
    private(set) var engines = 0

    init(_ mode: EngineSelector.Mode = .automatic, eyes: Bool = true, _ change: (Preferences) -> Void = { _ in }) {
        room = U206Room(mode, change)
        if eyes { eye = U206Eye(room.window) }
        if eyes, eye == nil { LV208.say("NO EYE: the system does not show windows here") }
    }
    /// Opens it and waits until it plays.
    @discardableResult
    func open(_ url: URL, limit: Double = 40) -> Double {
        zero = LV208.now
        model.open(url, playlist: .explicit([url]), autoplay: true)
        watch(limit) { self.model.status == .ready && (self.looks.last?.rate ?? 0) > 0 }
        return now
    }
    func look() {
        if let h = model.engine as? HybridEngine, h !== known {
            known = h
            engines += 1
            let s = UncheckedSendable(Mirror(reflecting: h).children.first { $0.label == "synchronizer" }!.value as! AVSampleBufferRenderSynchronizer)
            ear.clock = { s.value.currentTime().seconds }
        }
        var l = Look()
        l.host = LV208.now
        l.clock = ear.clock?() ?? 0
        l.rate = room.rate
        if let t = model.liveTimeline { l.start = t.start; l.end = t.end }
        l.hud = model.hud.map { $0.text ?? $0.symbol } ?? ""
        switch model.status { case .empty: l.status = "empty"; case .loading: l.status = "loading"; case .ready: l.status = "ready"; case .failed(let m): l.status = "CARD \(m)" }
        l.playing = model.isPlaying
        looks.append(l)
    }
    @discardableResult
    func watch(_ limit: Double, until: () -> Bool = { false }) -> Bool {
        let start = LV208.now
        while LV208.now - start < limit {
            look()
            if until() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        return until()
    }
    func end() {
        eye?.stop()
        ear.end()
        room.end()
    }

    /// Of the time from `a` to `b` (seconds since the opening): how much of it had a sound that was handed over before its moment came.
    func sound(_ a: Double, _ b: Double) -> Double {
        let bits = ear.sound
        var by: [Int: [LV208Ear.Bit]] = [:]
        for x in bits where x.to > x.from { for k in Int(x.from.rounded(.down))...Int(x.to.rounded(.down)) { by[k, default: []].append(x) } }
        var there = 0.0, all = 0.0
        let l = looks.filter { $0.host - zero >= a && $0.host - zero <= b }
        for (p, q) in zip(l, l.dropFirst()) {
            let long = q.host - p.host, middle = (p.clock + q.clock) / 2
            all += long
            guard p.rate > 0, q.rate > 0, q.clock > p.clock, q.clock - p.clock < 0.5 else { continue }
            let host = (p.host + q.host) / 2
            if by[Int(middle.rounded(.down))]?.contains(where: { $0.from <= middle && $0.to >= middle && $0.host <= host && $0.until > host && ($0.clock.isNaN || $0.clock <= middle) }) == true { there += long }
        }
        return all > 0 ? there / all : 0
    }
    /// Different pictures seen in the window.
    func pictures(_ a: Double, _ b: Double) -> Int {
        guard let eye else {
            let l = ear.pictures.filter { $0.host - zero >= a && $0.host - zero <= b && $0.clock <= $0.to }
            return l.count
        }
        var n = 0, last: Int??
        for s in eye.seen where s.at - zero >= a && s.at - zero <= b { if last == nil || last! != s.number { n += 1; last = .some(s.number) } }
        return n
    }
    /// Pictures that were handed to the renderer in time, of the 25 a second. (The window is behind others, where the capture gets only some of them.)
    func punctual(_ a: Double, _ b: Double) -> Double {
        Double(ear.pictures.filter { $0.host - zero >= a && $0.host - zero <= b && $0.clock <= $0.from + 0.04 }.count) / (b - a)
    }
    /// How far the picture in the window lies behind the clock (in seconds; `first` is the number at clock 0), the middle one.
    func lateness(_ a: Double, _ b: Double, first: Int) -> Double? {
        guard let eye else { return nil }
        var l = looks.filter { $0.host - zero >= a - 0.1 && $0.host - zero <= b + 0.1 }[...]
        var all: [Double] = []
        for s in eye.seen where s.at - zero >= a && s.at - zero <= b {
            guard let n = s.number else { continue }
            while l.count > 1, l[l.startIndex + 1].host <= s.at { l = l.dropFirst() }
            guard let x = l.first else { continue }
            let clock = x.clock + (s.at - x.host) * Double(x.rate)
            var d = (Double(first) + clock * 25 - Double(n)).truncatingRemainder(dividingBy: 1024)
            if d > 512 { d -= 1024 } else if d < -512 { d += 1024 }
            all.append(d / 25)
        }
        return all.isEmpty ? nil : all.sorted()[all.count / 2]
    }
    func table(_ a: Double = 0, _ b: Double? = nil, step: Double = 1, first: Int = 0) -> String {
        let b = b ?? now
        var out = "   at    clock     edge  behind  pictures in time  sound  late"
        var t = a
        while t < b {
            let e = min(b, t + step)
            if let l = looks.last(where: { $0.host - zero <= e }) {
                let late = lateness(t, e, first: first)
                out += String(format: "\n%6.1f %8.2f %8.2f %6.2f  %5.1f/s %5.1f/s  %4.0f %%  %@  %@%@%@", e, l.clock, l.end, l.end - l.clock, Double(pictures(t, e)) / (e - t), punctual(t, e), sound(t, e) * 100,
                              late.map { String(format: "%6.2f", $0) } ?? "     ?", l.status == "ready" ? "" : l.status + " ", l.rate == 0 ? "stands " : l.rate == 1 ? "" : "x\(l.rate) ", l.hud.isEmpty ? "" : "[\(l.hud)]")
            }
            t = e
        }
        return out
    }
}

// MARK: What a recording holds

extension LV208 {
    struct Packet { let isPicture: Bool, track: Int, at: Double, seconds: Double, key: Int, isKey: Bool, bytes: Int }

    /// Every packet of picture and sound in a file, with a number made of its last bytes (they are the same in every container).
    static func packets(_ url: URL) throws -> [Packet] {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, url.path, nil, nil) >= 0, let c = ctx else { throw FFmpegError(-1, "not readable: \(url.lastPathComponent)") }
        defer { avformat_close_input(&ctx) }
        guard avformat_find_stream_info(c, nil) >= 0 else { throw FFmpegError(-1, "no streams in \(url.lastPathComponent)") }
        var out: [Packet] = []
        var p = av_packet_alloc()
        defer { av_packet_free(&p) }
        while av_read_frame(c, p) >= 0 {
            defer { av_packet_unref(p) }
            let s = c.pointee.streams[Int(p!.pointee.stream_index)]!, type = s.pointee.codecpar.pointee.codec_type
            guard type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO, p!.pointee.size > 0, let d = p!.pointee.data else { continue }
            let stamp = p!.pointee.pts != REEL_AV_NOPTS_VALUE ? p!.pointee.pts : p!.pointee.dts
            let base = Double(s.pointee.time_base.num) / Double(s.pointee.time_base.den)
            var h = 5381
            let n = Int(p!.pointee.size)
            for i in max(0, n - 48)..<n { h = h &* 33 &+ Int(d[i]) }
            out.append(Packet(isPicture: type == AVMEDIA_TYPE_VIDEO, track: Int(p!.pointee.stream_index), at: stamp == REEL_AV_NOPTS_VALUE ? .nan : Double(stamp) * base, seconds: Double(p!.pointee.duration) * base,
                              key: h, isKey: p!.pointee.flags & AV_PKT_FLAG_KEY != 0, bytes: n))
        }
        return out
    }

    /// A recording laid beside the film it was made of.
    struct Compared: CustomStringConvertible {
        struct Run { var isPicture: Bool, from: Double, to: Double, shift: Double, count: Int }
        var runs: [Run] = []
        var unknown = (pictures: 0, sound: 0), twice = 0, first = 0.0, last = 0.0
        /// Sound against picture, in every stretch both have: + is sound too late.
        var apart: [(at: Double, ms: Double)] = []
        /// Seconds of the recording's own clock without a picture or a sound (longer than 80 ms).
        var holes: [(isPicture: Bool, at: Double, long: Double)] = []
        var description: String {
            var s = String(format: "from %.2f to %.2f s, not of this film: %d pictures %d sounds, twice: %d", first, last, unknown.pictures, unknown.sound, twice)
            for r in runs { s += String(format: "\n    %@ film %8.3f to %8.3f lies at %+.3f (%d packets)", r.isPicture ? "picture" : "sound  ", r.from, r.to, r.shift, r.count) }
            if !apart.isEmpty { s += "\n    sound against picture: " + apart.map { String(format: "at %.1f %+.0f ms", $0.at, $0.ms) }.joined(separator: ", ") }
            if !holes.isEmpty { s += "\n    holes: " + holes.prefix(20).map { String(format: "%@ at %.2f for %.2f s", $0.isPicture ? "picture" : "sound", $0.at, $0.long) }.joined(separator: ", ") }
            return s
        }
    }
    nonisolated(unsafe) private static var known: [String: [Int: [(Bool, Double)]]] = [:]
    static func compare(_ recording: URL, with film: String = "base/all.ts") throws -> Compared {
        if known[film] == nil {
            var m: [Int: [(Bool, Double)]] = [:]
            for p in try packets(file(film)) { m[p.key, default: []].append((p.isPicture, p.at)) }
            known[film] = m
        }
        let source = known[film]!, rec = try packets(recording)
        var c = Compared()
        c.first = rec.map(\.at).filter { $0.isFinite }.min() ?? 0
        c.last = rec.filter { $0.at.isFinite }.map { $0.at + $0.seconds }.max() ?? 0
        var seen = Set<String>()
        for isPicture in [true, false] {
            var run: Compared.Run?
            let mine = rec.filter { $0.isPicture == isPicture && $0.at.isFinite }.sorted { $0.at < $1.at }
            for p in mine {
                guard let at = source[p.key]?.first(where: { $0.0 == isPicture })?.1 else { if isPicture { c.unknown.pictures += 1 } else { c.unknown.sound += 1 }; continue }
                if !seen.insert("\(isPicture)\(p.key)").inserted { c.twice += 1 }
                let shift = p.at - at
                if var r = run, abs(shift - r.shift) < 0.012 { r.from = min(r.from, at); r.to = max(r.to, at + p.seconds); r.count += 1; run = r } else {
                    if let r = run { c.runs.append(r) }
                    run = Compared.Run(isPicture: isPicture, from: at, to: at + p.seconds, shift: shift, count: 1)
                }
            }
            if let r = run { c.runs.append(r) }
            for (a, b) in zip(mine, mine.dropFirst()) where b.at - a.at - max(a.seconds, isPicture ? 0.04 : 0.021) > 0.08 { c.holes.append((isPicture, a.at, b.at - a.at)) }
        }
        for v in c.runs where v.isPicture && v.count > 10 {
            for a in c.runs where !a.isPicture && a.count > 10 && min(a.to, v.to) - max(a.from, v.from) > 0.3 { c.apart.append((max(a.from, v.from) + v.shift, (a.shift - v.shift) * 1000)) }
        }
        return c
    }
    static func seconds(_ url: URL) -> Double { (try? MediaProbe.probe(url).duration) ?? -1 }
}
