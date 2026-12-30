import CFFmpeg
import XCTest
@testable import Reel

/// Check of the cure in 2.0.5 (the writer holds the newest picture until the next one is known): real files through the producer, and the odd cases at the writer.
/// Test films are made with libx264; nothing here uses video hardware.
final class HuntCheckG205Tests: XCTestCase {
    private struct Seen { var pts: [Double] = [], dts: [Double] = [], sound: [Double] = [], listed: [Double] = [] ; var pieces: [Piece] = [] }
    private struct Piece { var first = 0.0, end = 0.0, count = 0; var soundFirst: Double?, soundEnd: Double? }
    private var scratch: URL!
    override func setUpWithError() throws { scratch = try X5.scratch("g205-check") }
    override func tearDown() { try? FileManager.default.removeItem(at: scratch) }

    // MARK: Reading what a viewer gets

    private func packets(_ url: URL) throws -> (video: [(pts: Double, dts: Double?, length: Double, key: Bool)], sound: [(at: Double, length: Double)]) {
        let d = try Demuxer(url: url)
        let v = d.info.primaryVideo?.index, a = d.info.audioStreams.first?.index
        var video: [(pts: Double, dts: Double?, length: Double, key: Bool)] = [], sound: [(at: Double, length: Double)] = []
        while case .packet(let p) = d.readPacket() {
            let tb = d.timeBase(p.streamIndex), q = p.pointer.pointee
            let pts = FFmpeg.seconds(q.pts, tb), dts = q.dts == REEL_AV_NOPTS_VALUE ? nil : FFmpeg.seconds(q.dts, tb), length = FFmpeg.seconds(q.duration, tb) ?? 0
            if p.streamIndex == v { video.append((pts ?? dts ?? .nan, dts, length, p.isKeyframe)) } else if p.streamIndex == a { sound.append((pts ?? dts ?? .nan, length)) }
        }
        return (video, sound)
    }

    /// What the boxes themselves say, as a TV reads them (FFmpeg's own reader moves pictures with B frames in fragments by their delay).
    private func read(_ store: StreamStore) throws -> Seen {
        var out = Seen()
        let head = [UInt8](try XCTUnwrap(store.initializationData))
        func number(_ b: [UInt8], _ at: Int, _ count: Int = 4) -> Int { b[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) } }
        func boxes(_ b: [UInt8], _ from: Int, _ to: Int) -> [(name: String, from: Int, to: Int)] {
            var at = from, found: [(name: String, from: Int, to: Int)] = []
            while at + 8 <= to {
                let size = number(b, at)
                guard size >= 8, at + size <= to else { break }
                found.append((String(decoding: b[(at + 4)..<(at + 8)], as: UTF8.self), at + 8, at + size))
                at += size
            }
            return found
        }
        func inside(_ b: [UInt8], _ box: (name: String, from: Int, to: Int), _ name: String) -> (name: String, from: Int, to: Int)? { boxes(b, box.from, box.to).first { $0.name == name } }
        var scale: [Int: Double] = [:], video = 0
        let moov = try XCTUnwrap(boxes(head, 0, head.count).first { $0.name == "moov" })
        for trak in boxes(head, moov.from, moov.to) where trak.name == "trak" {
            let tkhd = try XCTUnwrap(inside(head, trak, "tkhd")), mdia = try XCTUnwrap(inside(head, trak, "mdia"))
            XCTAssertNil(inside(head, trak, "edts"), "an edit list moves the track")
            let mdhd = try XCTUnwrap(inside(head, mdia, "mdhd")), hdlr = try XCTUnwrap(inside(head, mdia, "hdlr"))
            let id = number(head, tkhd.from + (head[tkhd.from] == 1 ? 20 : 12))
            scale[id] = Double(number(head, mdhd.from + (head[mdhd.from] == 1 ? 20 : 12)))
            if String(decoding: head[(hdlr.from + 8)..<(hdlr.from + 12)], as: UTF8.self) == "vide" { video = id }
        }
        for i in 0..<store.segmentCount {
            let b = [UInt8](try XCTUnwrap(store.segment(i)))
            var piece = Piece()
            piece.first = .nan; piece.end = .nan
            for moof in boxes(b, 0, b.count) where moof.name == "moof" {
                for traf in boxes(b, moof.from, moof.to) where traf.name == "traf" {
                    let tfhd = try XCTUnwrap(inside(b, traf, "tfhd")), tfdt = try XCTUnwrap(inside(b, traf, "tfdt"))
                    let flags = number(b, tfhd.from, 4) & 0xFFFFFF, id = number(b, tfhd.from + 4), tick = try XCTUnwrap(scale[id])
                    var at = tfhd.from + 8, usual = 0
                    if flags & 1 != 0 { at += 8 }
                    if flags & 2 != 0 { at += 4 }
                    if flags & 8 != 0 { usual = number(b, at) }
                    var time = b[tfdt.from] == 1 ? number(b, tfdt.from + 4, 8) : number(b, tfdt.from + 4)
                    let from = Double(time) / tick
                    for trun in boxes(b, traf.from, traf.to) where trun.name == "trun" {
                        let f = number(b, trun.from) & 0xFFFFFF, count = number(b, trun.from + 4)
                        var q = trun.from + 8
                        if f & 1 != 0 { q += 4 }
                        if f & 4 != 0 { q += 4 }
                        for _ in 0..<count {
                            var length = usual, later = 0
                            if f & 0x100 != 0 { length = number(b, q); q += 4 }
                            if f & 0x200 != 0 { q += 4 }
                            if f & 0x400 != 0 { q += 4 }
                            if f & 0x800 != 0 { later = Int(Int32(truncatingIfNeeded: number(b, q))); q += 4 }
                            if id == video { out.pts.append(Double(time + later) / tick); out.dts.append(Double(time) / tick); piece.count += 1 } else { out.sound.append(Double(time + later) / tick) }
                            time += length
                        }
                    }
                    if id == video { piece.first = from; piece.end = Double(time) / tick } else { piece.soundFirst = from; piece.soundEnd = Double(time) / tick }
                }
            }
            out.pieces.append(piece)
        }
        out.listed = try XCTUnwrap(store.playlist()).components(separatedBy: "\n").filter { $0.hasPrefix("#EXTINF:") }.compactMap { Double($0.dropFirst(8).dropLast()) }
        return out
    }

    // MARK: Files on the way to a TV

    private func film(_ name: String, rate: String = "30", seconds: Int = 14, filter: String? = nil, b: Int = 2, g: Int = 48, sound: [String]? = ["-c:a", "aac"], more: [String] = []) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var args = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=\(rate)"]
        if sound != nil { args += ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000"] }
        args += ["-t", "\(seconds)"]
        if let filter { args += ["-vf", filter] }
        args += ["-fps_mode", "vfr", "-c:v", "libx264", "-preset", "veryfast", "-g", "\(g)", "-keyint_min", "\(g)", "-sc_threshold", "0", "-bf", "\(b)", "-pix_fmt", "yuv420p"]
        try X5.ffmpeg(args + (sound ?? []) + more + ["-y", url.path])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    private func send(_ url: URL, startAt: Double = 0) throws -> Seen {
        let plan = StreamPlan.make(info: try Demuxer(url: url).info), store = StreamStore(listed: 400, retained: 400)
        XCTAssertTrue(plan.isCopy, "\(url.lastPathComponent): \(plan.summary)")
        let producer = FileStreamProducer(url: url, plan: plan, store: store, startAt: startAt, paced: false)
        producer.start()
        let ended = producer.waitUntilFinished(timeout: 30)
        if !ended { producer.stop() }
        XCTAssertTrue(ended)
        XCTAssertNil(producer.stats.failure, url.lastPathComponent)
        return try read(store)
    }

    /// Pictures and sound of `url` against what the TV gets: the largest difference of each, from the first picture on.
    private func compare(_ url: URL, _ made: Seen, limit: Double = 0.0015, file: StaticString = #filePath, line: UInt = #line) throws {
        let source = try packets(url), name = url.lastPathComponent
        guard made.pts.count == source.video.count, let from = source.video.first?.pts, let start = made.pts.first else {
            return XCTFail("\(name): \(made.pts.count) pictures of \(source.video.count)", file: file, line: line)
        }
        let worst = zip(made.pts, source.video).map { abs(($0 - start) - ($1.pts - from)) }
        // The sound: the same distance to the first picture as in the film. The lead-in may be missing, so it is matched from the end.
        let heard = zip(made.sound.reversed(), source.sound.reversed()).map { abs(($0 - start) - ($1.at - from)) }
        // The length in the list against the pictures of each piece. The first piece counts from the picture's shown time when a film gives it no decode time
        // (Matroska with B pictures): it is listed that much shorter, as before 2.0.5; from the second piece on both must agree.
        var at = made.pieces.dropFirst().first?.first ?? 0, list = 0.0, inside = 0.0
        let short = (made.pieces.first?.end ?? 0) - (made.pieces.first?.first ?? 0) - (made.listed.first ?? 0)
        for (n, (piece, length)) in zip(made.pieces, made.listed).enumerated().dropFirst() {
            list = max(list, abs(piece.first - at)); at += length
            if n < made.pieces.count - 1 { inside = max(inside, abs(piece.end - at)) }
        }
        print(String(format: "G205 %@: %d pictures, %d pieces, %d wrong, worst %.1f ms; sound worst %.1f ms (%d); list and piece begin %.1f ms, end %.1f ms, first listed %.1f ms short", name, made.pts.count, made.listed.count,
                     worst.filter { $0 > limit }.count, (worst.max() ?? 0) * 1000, (heard.max() ?? 0) * 1000, heard.count, list * 1000, inside * 1000, short * 1000))
        XCTAssertGreaterThan(made.listed.count, 2, name, file: file, line: line)
        XCTAssertLessThanOrEqual(worst.max() ?? 1, limit, "\(name): pictures", file: file, line: line)
        if !source.sound.isEmpty { XCTAssertLessThanOrEqual(heard.max() ?? 1, 0.003, "\(name): sound", file: file, line: line) }
        XCTAssertLessThanOrEqual(list, 0.003, "\(name): the list says another beginning", file: file, line: line)
        XCTAssertLessThanOrEqual(inside, 0.003, "\(name): the list says another length", file: file, line: line)
    }

    private static let uneven = "select='lt(mod(n,48),14)+not(mod(n,9))'"

    func testUnevenFilmsWithBPicturesKeepEveryTime() throws {
        for name in ["uneven.mp4", "uneven.mkv", "uneven.ts"] {
            let url = try film(name, filter: Self.uneven, more: name.hasSuffix("ts") ? ["-bsf:v", "h264_mp4toannexb"] : [])
            try compare(url, send(url))
        }
    }

    /// The most common film there is in Matroska: its times are rounded to thousandths, so a stated length is now longer, now shorter than the distance.
    func testACinemaFilmInMatroskaKeepsEveryTime() throws {
        for (rate, b) in [("24000/1001", 3), ("24000/1001", 0), ("30000/1001", 2), ("60000/1001", 2)] {
            let url = try film("film-\(rate.prefix(2))-\(b).mkv", rate: rate, seconds: 20, b: b, g: 50)
            try compare(url, send(url))
        }
    }

    func testAHundredAndTwentyPicturesASecondAndASlideShow() throws {
        let fast = try film("fast.mp4", rate: "120", seconds: 9, g: 250)
        try compare(fast, send(fast))
        let slow = try film("slides.mp4", rate: "10", seconds: 30, filter: "select='not(mod(n,33))'", b: 0, g: 1)
        try compare(slow, send(slow))
        let slowB = try film("slides-b.mkv", rate: "10", seconds: 40, filter: "select='not(mod(n,17))'", b: 2, g: 4)
        try compare(slowB, send(slowB))
    }

    /// The header waits for the first sound.
    func testAFilmWithDolbySoundKeepsEveryTime() throws {
        for name in ["dolby.mkv", "dolby.ts"] {
            let url = try film(name, rate: "24000/1001", filter: Self.uneven, sound: ["-c:a", "ac3", "-ac", "2"])
            try compare(url, send(url))
        }
    }

    // MARK: The writer alone

    private struct Shot { var pts: Int64, dts: Int64?, length: Int64 = 40, key = false }

    private func writer(_ tb: AVRational, exact: Bool = false, delay: Bool = false, sound: Bool = false) throws -> (FragmentWriter, StreamStore, UnsafeMutablePointer<AVPacket>, UnsafeMutablePointer<AVPacket>, Int, Int) {
        let source = try Demuxer(url: X5.fixture("pattern-h264-aac.mp4"))
        let v = try XCTUnwrap(source.info.primaryVideo).index, a = try XCTUnwrap(source.info.audioStreams.first).index
        var picture: UnsafeMutablePointer<AVPacket>?, noise: UnsafeMutablePointer<AVPacket>?
        while picture == nil || noise == nil, case .packet(let p) = source.readPacket() {
            if p.streamIndex == v, picture == nil { picture = av_packet_clone(p.pointer) }
            if p.streamIndex == a, noise == nil { noise = av_packet_clone(p.pointer) }
        }
        let store = StreamStore(listed: 400, retained: 400)
        let w = try FragmentWriter(store: store, target: 2, exactTimes: exact, delayHeader: delay)
        let vo = try w.addCopiedStream(parameters: source.context.pointee.streams[v]!.pointee.codecpar, timeBase: tb)
        let ao = sound ? try w.addCopiedStream(parameters: source.context.pointee.streams[a]!.pointee.codecpar, timeBase: tb) : -1
        try w.begin()
        return (w, store, try XCTUnwrap(picture), try XCTUnwrap(noise), vo, ao)
    }

    private func put(_ w: FragmentWriter, _ packet: UnsafeMutablePointer<AVPacket>, _ index: Int, _ s: Shot, _ tb: AVRational) throws {
        var copy = av_packet_clone(packet)
        defer { av_packet_free(&copy) }
        let p = try XCTUnwrap(copy)
        p.pointee.pts = s.pts; p.pointee.dts = s.dts ?? REEL_AV_NOPTS_VALUE; p.pointee.duration = s.length; p.pointee.flags = s.key ? AV_PKT_FLAG_KEY : 0
        try w.write(p, outputIndex: index, timeBase: tb)
    }

    /// A gap of hours keeps its length. One longer than the muxer takes as one length (2^31 ticks: 6.6 hours at 90 kHz, 37 hours of a live picture) may be refused, but
    /// must not go out wrong: before the cure every picture after it was written one tick after the last, in a piece listed as that many hours long.
    func testAGapOfHoursKeepsItsLengthOrIsRefused() throws {
        for (name, tb, gap, fits) in [("90 kHz, 6 h", AVRational(num: 1, den: 90_000), 6 * 3600.0, true), ("90 kHz, 7 h", AVRational(num: 1, den: 90_000), 7 * 3600.0, false),
                                      ("1 kHz, 36 h", AVRational(num: 1, den: 1000), 36 * 3600.0, true), ("1 kHz, 38 h", AVRational(num: 1, den: 1000), 38 * 3600.0, false)] {
            for exact in [false, true] {
                let (w, store, picture, noise, v, _) = try writer(tb, exact: exact)
                defer { var a: UnsafeMutablePointer<AVPacket>? = picture, b: UnsafeMutablePointer<AVPacket>? = noise; av_packet_free(&a); av_packet_free(&b) }
                let tick = Double(tb.den)
                var refused: String?, asked: [Double] = []
                for n in 0..<200 {
                    let t = 1 + Double(n) * 0.04 + (n >= 70 ? gap : 0)
                    do { try put(w, picture, v, Shot(pts: Int64((t * tick).rounded()), dts: Int64((t * tick).rounded()), length: Int64(0.04 * tick), key: n % 60 == 0), tb) } catch { refused = "picture \(n): \(error.localizedDescription)"; break }
                    asked.append(t)
                }
                w.finish()
                let made = try read(store)
                let worst = zip(made.pts, asked).map { abs(($0 - made.pts[0]) - ($1 - asked[0])) }.max() ?? 1
                print("G205 gap \(name), exact \(exact): \(refused ?? "went on"), \(made.pts.count) pictures, worst \(worst), \(made.listed.map { String(format: "%.2f", $0) })")
                if fits { XCTAssertNil(refused, name) }
                XCTAssertEqual(made.pts.count, asked.count - (refused == nil ? 0 : 1), name)
                XCTAssertLessThan(worst, 0.002, name)
            }
        }
    }

    /// A recording whose clock jumps seven hours ahead, and a Matroska film with one part some seconds late.
    func testFilesWhoseClockJumpsAhead() throws {
        let a = try film("a.ts", seconds: 10, b: 0), b = try film("b.ts", seconds: 10, b: 0, more: ["-output_ts_offset", "25200"])
        let both = scratch.appendingPathComponent("jump.ts")
        try (Data(contentsOf: a) + Data(contentsOf: b)).write(to: both)
        for (url, count) in [(both, 600), (try P1.damaged(try P1.film("near.mkv", in: scratch), cluster: 7, time: 9_000), 100)] {
            let plan = StreamPlan.make(info: try Demuxer(url: url).info), store = StreamStore(listed: 400, retained: 400)
            XCTAssertTrue(plan.isCopy)
            let producer = FileStreamProducer(url: url, plan: plan, store: store, paced: false)
            producer.start()
            let ended = producer.waitUntilFinished(timeout: 30)
            if !ended { producer.stop() }
            XCTAssertTrue(ended)
            XCTAssertNil(producer.stats.failure)
            let made = try read(store)
            print("G205 file \(url.lastPathComponent): \(made.pts.count) pictures to \(made.pts.last ?? 0), sound to \(made.sound.last ?? 0), list \(made.listed.map { String(format: "%.1f", $0) })")
            XCTAssertEqual(made.pts.count, count)
        }
    }

    /// The caller's packet is its own again after the call: overwritten, unreferenced or never reference counted. Nothing stays behind when a stream is dropped.
    func testThePictureHeldBackIsTheWritersOwn() throws {
        let tb = AVRational(num: 1, den: 1000)
        let (w0, store, picture, noise, v, _) = try writer(tb)
        var w: FragmentWriter? = w0
        defer { var a: UnsafeMutablePointer<AVPacket>? = picture, b: UnsafeMutablePointer<AVPacket>? = noise; av_packet_free(&a); av_packet_free(&b) }
        let size = Int(picture.pointee.size)
        var expected: [[UInt8]] = []
        // Not reference counted, in one buffer that is written over after every call.
        let shared = UnsafeMutablePointer<UInt8>.allocate(capacity: size + 64)
        shared.initialize(repeating: 0, count: size + 64)
        defer { shared.deallocate() }
        for n in 0..<120 {
            memcpy(shared, picture.pointee.data, size)
            shared[size - 1] = UInt8(n)
            expected.append(Array(UnsafeBufferPointer(start: shared, count: size)))
            var p = av_packet_alloc()
            p!.pointee.data = shared; p!.pointee.size = Int32(size)
            p!.pointee.pts = Int64(1000 + n * 40); p!.pointee.dts = p!.pointee.pts; p!.pointee.duration = 33; p!.pointee.flags = n % 60 == 0 ? AV_PKT_FLAG_KEY : 0
            try w!.write(p!, outputIndex: v, timeBase: tb)
            memset(shared, 0xEE, size)
            av_packet_free(&p)
        }
        w!.finish()
        var all = try XCTUnwrap(store.initializationData)
        for i in 0..<store.segmentCount { all.append(try XCTUnwrap(store.segment(i))) }
        let url = scratch.appendingPathComponent("own.mp4")
        try all.write(to: url)
        let d = try Demuxer(url: url)
        var n = 0
        while case .packet(let p) = d.readPacket() {
            XCTAssertEqual(Array(UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size))), expected[n], "picture \(n)")
            n += 1
        }
        XCTAssertEqual(n, 120)
        w = nil
        // A stream dropped in the middle gives the picture back.
        let before = av_buffer_get_ref_count(picture.pointee.buf)
        var (x, _, p2, n2, v2, _): (FragmentWriter?, StreamStore, UnsafeMutablePointer<AVPacket>, UnsafeMutablePointer<AVPacket>, Int, Int) = try writer(tb)
        for n in 0..<5 { try put(x!, picture, v2, Shot(pts: Int64(n * 40), dts: Int64(n * 40), key: n == 0), tb) }
        x = nil
        XCTAssertEqual(av_buffer_get_ref_count(picture.pointee.buf), before)
        var a: UnsafeMutablePointer<AVPacket>? = p2, b: UnsafeMutablePointer<AVPacket>? = n2
        av_packet_free(&a); av_packet_free(&b)
        _ = (p2, n2)
    }

    /// The end with nothing, with one picture, with sound only, and with a last picture the muxer refuses.
    func testEveryKindOfEnd() throws {
        let tb = AVRational(num: 1, den: 1000)
        for delay in [false, true] {
            func run(_ name: String, _ body: (FragmentWriter, UnsafeMutablePointer<AVPacket>, UnsafeMutablePointer<AVPacket>, Int, Int) throws -> Void, _ after: (FragmentWriter, StreamStore) throws -> Void) throws {
                let (w, store, picture, noise, v, a) = try writer(tb, exact: true, delay: delay, sound: true)
                defer { var a: UnsafeMutablePointer<AVPacket>? = picture, b: UnsafeMutablePointer<AVPacket>? = noise; av_packet_free(&a); av_packet_free(&b) }
                try body(w, picture, noise, v, a)
                w.finish()
                print("G205 end, header waits \(delay), \(name): \(store.segmentCount) pieces, failure \(w.failure?.localizedDescription ?? "none"), ended \(store.isFinished)")
                try after(w, store)
            }
            try run("nothing", { _, _, _, _, _ in }) { w, s in XCTAssertNil(w.failure); XCTAssertEqual(s.segmentCount, 0); XCTAssertTrue(s.isFinished) }
            try run("one picture and sound", { w, p, n, v, a in
                try put(w, n, a, Shot(pts: 1000, dts: 1000, length: 21, key: true), tb)
                try put(w, p, v, Shot(pts: 1000, dts: 1000, key: true), tb)
                try put(w, n, a, Shot(pts: 1021, dts: 1021, length: 21, key: true), tb)
            }) { w, s in
                XCTAssertNil(w.failure)
                let made = try read(s)
                XCTAssertEqual(made.pts.count, 1); XCTAssertEqual(made.sound.count, 2)
            }
            try run("the only picture is refused", { w, p, _, v, _ in try? put(w, p, v, Shot(pts: 900, dts: 1000, key: true), tb) }) { w, s in
                XCTAssertEqual(s.segmentCount, 0)
                XCTAssertNotNil(w.failure, "nobody is told"); XCTAssertFalse(s.isFinished, "the second try finds an ended list")
            }
            try run("the last picture is refused", { w, p, _, v, _ in
                for n in 0..<70 { try put(w, p, v, Shot(pts: Int64(1000 + n * 40), dts: Int64(1000 + n * 40), key: n % 60 == 0), tb) }
                try? put(w, p, v, Shot(pts: 900, dts: 1000 + 70 * 40), tb)
            }) { w, s in
                XCTAssertNil(w.failure); XCTAssertTrue(s.isFinished)
                XCTAssertEqual(s.segmentCount, delay ? 1 : 2, "a header that waits for sound waits ten seconds")
                XCTAssertEqual(try read(s).pts.count, 70)
            }
        }
    }

    private func fixtureDelay() throws -> Int32 {
        let d = try Demuxer(url: X5.fixture("pattern-h264-aac.mp4"))
        return d.context.pointee.streams[try XCTUnwrap(d.info.primaryVideo).index]!.pointee.codecpar.pointee.video_delay
    }

    /// Pictures without a decode time (some, or all), equal ones and falling ones: what the writer says and writes.
    func testOddDecodeTimes() throws {
        let tb = AVRational(num: 1, den: 1000)
        func run(_ name: String, _ shots: [Shot]) throws -> (String?, Seen?) {
            let (w, store, picture, noise, v, _) = try writer(tb, exact: true)
            defer { var a: UnsafeMutablePointer<AVPacket>? = picture, b: UnsafeMutablePointer<AVPacket>? = noise; av_packet_free(&a); av_packet_free(&b) }
            var refused: String?
            for (n, s) in shots.enumerated() { do { try put(w, picture, v, s, tb) } catch { refused = "picture \(n): \(error.localizedDescription)"; break } }
            if refused == nil { w.finish() }
            let made = store.segmentCount > 0 ? try read(store) : nil
            let gaps = made.map { m in zip(m.pts, m.pts.dropFirst()).map { Int((($1 - $0) * 1000).rounded()) } } ?? []
            print("G205 times \(name): \(refused ?? "went on"), \(store.segmentCount) pieces, \(made?.pts.count ?? 0) pictures, gaps \(Set(gaps).sorted())")
            return (refused, made)
        }
        /// 120 pictures 40 ms apart, a key picture at 0 and 60; `place` says at which place picture `n` stands, `timed` whether it has a decode time.
        func shots(later: Int64 = 0, place: (Int) -> Int = { $0 }, timed: (Int) -> Bool = { _ in true }) -> [Shot] {
            var out: [Shot] = []
            for n in 0..<120 {
                let t = Int64(1000 + place(n) * 40)
                out.append(Shot(pts: t + later, dts: timed(n) ? t : nil, length: 40, key: n % 60 == 0))
            }
            return out
        }
        // As far behind the shown time as the fixture's own pictures: that is what the muxer counts back.
        let delay = 40 * Int64(try fixtureDelay())
        let none = try run("no decode time at all", shots(timed: { _ in false }))
        XCTAssertNil(none.0); XCTAssertEqual(none.1?.pts.count, 120)
        // Where only some have one the muxer counts back from too few and refuses the picture, before the cure and after it.
        _ = try run("every second one without", shots(later: delay, timed: { $0 % 2 == 0 }))
        _ = try run("equal at the cut", shots(place: { $0 == 60 ? 59 : $0 }))
        _ = try run("falling at the cut", shots(place: { $0 == 60 ? 50 : $0 }))
    }

    /// Ten minutes of a still screen with sound: nothing drifts.
    func testPictureAndSoundStayTogetherOverManyPieces() throws {
        let tb = AVRational(num: 1, den: 1000)
        let (w, store, picture, noise, v, a) = try writer(tb, sound: true)
        defer { var a: UnsafeMutablePointer<AVPacket>? = picture, b: UnsafeMutablePointer<AVPacket>? = noise; av_packet_free(&a); av_packet_free(&b) }
        let sound48 = AVRational(num: 1, den: 48_000)
        var next: Int64 = 48_000, asked: [Double] = []
        var due = false
        for n in 0..<1900 {
            let t = 1000 + Int64(n) * 317 + Int64(n % 3)
            while Double(next) / 48_000 < Double(t) / 1000 { try put(w, noise, a, Shot(pts: next, dts: next, length: 1024, key: true), sound48); next += 1024 }
            try put(w, picture, v, Shot(pts: t, dts: t, length: 33, key: n == 0 || due), tb)
            due = w.cutDue
            asked.append(Double(t) / 1000)
        }
        w.finish()
        let made = try read(store)
        // A live stream counts every track from its own first packet; both begin together here.
        let worst = zip(made.pts, asked).map { abs(($0 - made.pts[0]) - ($1 - asked[0])) }.max() ?? 1
        var list = 0.0, at = try XCTUnwrap(made.pieces.first).first
        for (p, l) in zip(made.pieces, made.listed) { list = max(list, abs(p.first - at)); at += l }
        let soundWorst = made.sound.enumerated().map { abs($1 - made.sound[0] - Double($0) * 1024 / 48_000) }.max() ?? 1
        print(String(format: "G205 ten minutes: %d pictures, %d pieces, pictures worst %.2f ms, sound worst %.2f ms, list worst %.2f ms", made.pts.count, made.listed.count, worst * 1000, soundWorst * 1000, list * 1000))
        XCTAssertEqual(made.pts.count, 1900)
        XCTAssertGreaterThan(made.listed.count, 200)
        XCTAssertLessThan(worst, 0.002); XCTAssertLessThan(soundWorst, 0.002); XCTAssertLessThan(list, 0.02)
    }
}
