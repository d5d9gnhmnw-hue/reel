import CFFmpeg
import XCTest
@testable import Reel

/// Lane P1: one damaged time in a file or a broadcast. Read by the player's own reader, through the rewind buffer, and as a playlist still being
/// written. Everything on 127.0.0.1.
final class HuntP1TimesTests: XCTestCase {
    private var scratch: URL!
    private var server: StubServer!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("p1times")
        server = try StubServer()
    }

    override func tearDown() {
        server?.stop()
        TimeShiftFolders.baseOverride = nil
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private typealias Read = (stream: Int, pts: Double?, dts: Double?)

    /// `limit` packets at most, for `wait` seconds at most (a broadcast has no end).
    private func read(_ demuxer: Demuxer, limit: Int = .max, wait: Double = 15) -> [Read] {
        var out: [Read] = []
        let end = Date().addingTimeInterval(wait)
        while out.count < limit, Date() < end {
            switch demuxer.readPacket() {
            case .packet(let p):
                let base = demuxer.timeBase(p.streamIndex)
                out.append((p.streamIndex, FFmpeg.seconds(p.pts, base), FFmpeg.seconds(p.dts, base)))
            case .endOfStream: return out
            case .failure(let code): if code != REEL_AVERROR_EAGAIN { XCTFail("read failed: \(code)"); return out }
            }
        }
        return out
    }

    // MARK: Files

    func testAnImpossibleTimeInAMatroskaFileComesOutAsNoTime() throws {
        let film = try P1.film(in: scratch)
        let whole = read(try Demuxer(url: film))
        for time in P1.wild {
            let packets = read(try Demuxer(url: try P1.damaged(film, cluster: 3, time: time)))
            XCTAssertEqual(packets.count, whole.count, "every packet still comes")
            let odd = packets.filter { ($0.pts ?? 0).magnitude > 1e11 || ($0.dts ?? 0).magnitude > 1e11 }
            XCTAssertEqual(odd.count, 0, "\(time): \(odd.prefix(2))")
            let untimed = packets.filter { $0.pts == nil && $0.dts == nil }.count
            XCTAssertGreaterThan(untimed, 20, "the damaged cluster")
            for (a, b) in zip(packets, whole) where a.pts != nil { XCTAssertEqual(a.pts!, b.pts!, accuracy: 0.001) }
            XCTAssertEqual(packets.filter { $0.pts != nil }.count, whole.count - untimed)
        }
    }

    /// Played: the half second with the damaged time goes by like the rest.
    @MainActor
    func testTheFilmPlaysOnThroughAnImpossibleTime() throws {
        let film = try P1.film(in: scratch)
        func spin(_ seconds: Double, _ until: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        for time in P1.wild {
            let engine = try HybridEngine(url: try P1.damaged(film, cluster: 3, time: time), options: EngineOptions())
            defer { engine.shutdown() }
            engine.volume = 0
            engine.load()
            spin(8) { engine.diagnostics.videoFrames > 0 }
            let began = Date()
            engine.play()
            spin(12) { engine.currentTime > 3.6 }
            let took = Date().timeIntervalSince(began)
            print("P1 played with \(time): at \(engine.currentTime) after \(took) s")
            XCTAssertGreaterThan(engine.currentTime, 3.5)
            XCTAssertLessThan(engine.currentTime, 4.5)
            XCTAssertGreaterThan(took, 3, "nothing was left out")
            XCTAssertLessThan(took, 7, "nothing was waited for")
        }
    }

    func testTimesABroadcastReallyHasAreKept() throws {
        let packet = try XCTUnwrap(Packet())
        let p = packet.pointer
        // Seconds since 1970, as some live streams count, in the usual steps and in the finest there are.
        for (num, den) in [(1, 90_000), (1, 1000), (1, 48_000), (1, 1_000_000_000), (1, 1), (1001, 30_000)] as [(Int32, Int32)] {
            let base = AVRational(num: num, den: den)
            let ticks = Int64(1_797_000_000 * Double(den) / Double(num))
            for value in [ticks, -ticks, 0] {
                p.pointee.pts = value; p.pointee.dts = value - 3; p.pointee.duration = 40
                Demuxer.dropImpossibleTimes(p, base)
                XCTAssertEqual(p.pointee.pts, value, "1/\(den)")
                XCTAssertEqual(p.pointee.dts, value - 3)
                XCTAssertEqual(p.pointee.duration, 40)
            }
        }
        // A subtitle whose end is not known says -1.
        p.pointee.duration = -1
        Demuxer.dropImpossibleTimes(p, AVRational(num: 1, den: 1000))
        XCTAssertEqual(p.pointee.duration, -1)
        for den in [1000, 12_800, 90_000, 1_000_000_000] as [Int32] {
            for value in [Int64.max, Int64.min + 1, 1 << 62, -(1 << 62), Int64.min] {
                p.pointee.pts = value; p.pointee.dts = value; p.pointee.duration = value
                Demuxer.dropImpossibleTimes(p, AVRational(num: 1, den: den))
                XCTAssertEqual(p.pointee.pts, REEL_AV_NOPTS_VALUE)
                XCTAssertEqual(p.pointee.dts, REEL_AV_NOPTS_VALUE)
                XCTAssertLessThanOrEqual(Double(p.pointee.duration).magnitude / Double(den), 1.000_001e11)
                XCTAssertNotEqual(av_rescale_q(p.pointee.duration, AVRational(num: 1, den: den), AVRational(num: 1, den: 1_000_000)), Int64.min, "it fits in microseconds")
            }
        }
    }

    /// A subtitle or a picture that says it lasts for ages.
    func testAnImpossibleLengthOfOnePacketIsLimited() throws {
        let film = try P1.film(in: scratch)
        for length in [Int64.max, 5_000_000_000_000_000_000] {
            let demuxer = try Demuxer(url: try P1.damaged(film, cluster: 2, pictureLasts: length))
            var longest: Int64 = 0
            while case .packet(let p) = demuxer.readPacket() { longest = max(longest, p.duration) }
            XCTAssertGreaterThan(longest, 1000, "the damaged picture was read")
            XCTAssertLessThanOrEqual(longest, 100_000_000_000_000, "1e11 seconds in milliseconds")
        }
    }

    // MARK: Broadcasts

    /// A five-second HLS broadcast in fragmented MP4, one piece of which says it is to be decoded at 1e18 (in steps of 1/12800 s).
    private func broadcast(damaged piece: Int?) throws -> URL {
        let folder = scratch.appendingPathComponent("hls-\(piece ?? -1)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-t", "5", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-c:v", "libx264", "-preset", "ultrafast",
                       "-pix_fmt", "yuv420p", "-f", "hls", "-hls_time", "1", "-hls_segment_type", "fmp4", "-hls_list_size", "0", "-hls_segment_filename", folder.appendingPathComponent("p%d.m4s").path,
                       "-y", folder.appendingPathComponent("made.m3u8").path])
        let server = server!
        let path = "/b\(piece ?? 99)"
        for name in ["init.mp4"] + (0..<5).map({ "p\($0).m4s" }) {
            var data = try Data(contentsOf: folder.appendingPathComponent(name))
            if let piece, name == "p\(piece).m4s" {
                let at = try XCTUnwrap(data.range(of: Data("tfdt".utf8))).upperBound
                XCTAssertEqual(data[at], 1, "an eight-byte time")
                let time = (0..<8).reversed().map { UInt8(truncatingIfNeeded: 1_000_000_000_000_000_000 >> (8 * $0)) }
                data.replaceSubrange(at + 4..<at + 12, with: time)
            }
            server.route("\(path)/\(name)") { _, conn in server.respond(conn, type: "video/mp4", body: data); conn.close() }
        }
        // No end mark: it is live.
        let list = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-MAP:URI=\"init.mp4\"\n" + (0..<5).map { "#EXTINF:1.0,\np\($0).m4s\n" }.joined()
        server.route("\(path)/live.m3u8") { _, conn in server.respond(conn, type: "application/vnd.apple.mpegurl", text: list); conn.close() }
        return server.base("\(path)/live.m3u8")
    }

    private func check(_ packets: [Read], _ what: String) {
        XCTAssertGreaterThan(packets.count, 60, what)
        let times = packets.compactMap(\.dts)
        XCTAssertGreaterThan(times.count, 40, what)
        XCTAssertEqual(times, times.sorted(), what)
        XCTAssertLessThan((times.last ?? 0) - (times.first ?? 0), 6, what)
    }

    /// FFmpeg joins a broadcast at its third piece from the end: that one, and the one after it.
    func testAnImpossibleTimeInALiveBroadcastDoesNotEndTheApp() throws {
        for piece in [nil, 2, 3] {
            let demuxer = try Demuxer(url: try broadcast(damaged: piece))
            demuxer.joinTimeline()
            XCTAssertNotNil(demuxer.continuity)
            check(read(demuxer, limit: 70), "piece \(piece ?? -1)")
        }
    }

    func testAnImpossibleTimeInALiveBroadcastWithRewindDoesNotEndTheApp() throws {
        TimeShiftFolders.baseOverride = scratch
        for piece in [nil, 2, 3] {
            let demuxer = try Demuxer(url: try broadcast(damaged: piece), shift: ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 28))
            XCTAssertNotNil(demuxer.shift)
            check(read(demuxer, limit: 70), "piece \(piece ?? -1)")
            demuxer.shift?.stop()
        }
    }

    /// The same at the place where the clock's jumps are taken out, as both readers call it.
    func testTheRunningClockOutlivesAnImpossibleTimeAnywhere() throws {
        let base = AVRational(num: 1, den: 12_800)
        for place in [0, 1, 40] {
            for wild: Int64 in [1_000_000_000_000_000_000, Int64.max, -(1 << 61) - 1, 1 << 61] {
                var line = TimelineContinuity(), last = -1.0
                for i in 0..<100 {
                    let p = try XCTUnwrap(Packet())
                    p.pointer.pointee.pts = i == place ? wild : Int64(i) * 512
                    p.pointer.pointee.dts = p.pointer.pointee.pts
                    Demuxer.dropImpossibleTimes(p.pointer, base)
                    line.apply(p.pointer, timeBase: base, leads: true)
                    guard let t = FFmpeg.seconds(p.pts, base) else { XCTAssertEqual(i, place); continue }
                    XCTAssertGreaterThan(t, last)
                    last = t
                }
                XCTAssertEqual(last, 99 * 0.04, accuracy: 0.001)
            }
        }
    }

    // MARK: A list that is still being written

    /// Writes `text` and goes on adding empty comment lines for `seconds`.
    private func growing(_ name: String, _ text: String, seconds: Double) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        Thread {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { try? handle.write(contentsOf: Data("#\n".utf8)); usleep(50_000) }
            try? handle.close()
        }.start()
        XCTAssertTrue(GrowthFollower.looksActive(url))
        XCTAssertTrue(GrowthFollower.confirmsGrowth(url), "the test's list does not grow")
        return url
    }

    func testAListOnDiskThatIsStillBeingWrittenReachesNoServer() throws {
        let piece = try Data(contentsOf: X5.fixture("pattern-mpeg2-mp2.ts")), server = server!
        server.route("/") { _, conn in server.respond(conn, type: "video/mp2t", body: piece); conn.close() }
        let url = try growing("list.m3u8", "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n\(server.base("/piece.ts").absoluteString)\n#EXT-X-ENDLIST\n", seconds: 3)
        let demuxer = try? Demuxer(url: url, follow: true)
        XCTAssertNil(demuxer, "there is nothing in it that may be opened")
        XCTAssertEqual(server.requests.map(\.target), [], "a file on disk reached a server")
    }

    func testAListOnDiskWithItsOwnPiecesIsStillFollowed() throws {
        try FileManager.default.copyItem(at: X5.fixture("pattern-mpeg2-mp2.ts"), to: scratch.appendingPathComponent("own.ts"))
        let url = try growing("own.m3u8", "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nown.ts\n#EXT-X-ENDLIST\n", seconds: 3)
        let demuxer = try Demuxer(url: url, follow: true)
        XCTAssertNotNil(demuxer.growth)
        XCTAssertGreaterThan(read(demuxer, limit: 50).count, 40)
    }

    // MARK: Decode times after a dropped one

    /// Only a time that was there and cannot be counts as dropped: a packet that never had one says nothing about the file.
    func testOnlyATimeThatWasTakenAwayCountsAsDropped() throws {
        let packet = try XCTUnwrap(Packet()), millis = AVRational(num: 1, den: 1000)
        func drops(_ pts: Int64, _ dts: Int64, ogg: Bool = false) -> Bool {
            packet.pointer.pointee.pts = pts; packet.pointer.pointee.dts = dts
            return Demuxer.dropImpossibleTimes(packet.pointer, millis, ogg: ogg)
        }
        XCTAssertFalse(drops(REEL_AV_NOPTS_VALUE, REEL_AV_NOPTS_VALUE))
        XCTAssertFalse(drops(1_000, REEL_AV_NOPTS_VALUE))
        XCTAssertFalse(drops(1_800_000_000_000, -40))
        for time in P1.wild {
            XCTAssertTrue(drops(time, REEL_AV_NOPTS_VALUE))
            XCTAssertTrue(drops(1_000, time))
            XCTAssertEqual(packet.pts, 1_000)
            XCTAssertEqual(packet.dts, REEL_AV_NOPTS_VALUE)
        }
        XCTAssertTrue(drops(1 << 56, 1 << 56, ogg: true))
    }

    /// What FFmpeg gives for a film with two B-pictures: `dts` as it was, and `dts == pts` for the rest once a time far ahead has gone by. `dropping`: Reel took
    /// the first missing time away, and remembers it as the demuxer does.
    private func ordered(_ times: [(pts: Int64?, dts: Int64?)], delay: Int32 = 2, dropping: Bool = true, dropped before: Bool = false) throws -> [(pts: Int64, dts: Int64)?] {
        var order = DecodeTimes(), dropped = before
        return try times.map { time in
            let packet = try XCTUnwrap(Packet())
            packet.pointer.pointee.pts = time.pts ?? REEL_AV_NOPTS_VALUE
            packet.pointer.pointee.dts = time.dts ?? REEL_AV_NOPTS_VALUE
            if dropping, time.pts == nil, time.dts == nil { dropped = true }
            return order.order(packet.pointer, delay: delay, dropped: dropped) ? (packet.pts, packet.dts) : nil
        }
    }

    func testDecodeTimesGoOnAfterADroppedTime() throws {
        let before: [(Int64?, Int64?)] = [(1240, 1080), (1160, 1120), (1200, 1160), (1320, 1200), (1280, 1240)]
        let lost: [(Int64?, Int64?)] = [(nil, 1280), (nil, 1320), (nil, nil), (nil, nil)]
        let after: [Int64] = [1880, 1800, 1840, 1960, 1920, 2000, 2120, 2040, 2080]
        let all = try ordered(before + lost + after.map { ($0, $0) })
        XCTAssertEqual(all[..<5].map { $0?.dts }, [1080, 1120, 1160, 1200, 1240], "as they were")
        XCTAssertEqual(all[7..<9].map { $0 == nil }, [true, true])
        let rest = try all[9...].map { try XCTUnwrap($0) }
        XCTAssertEqual(rest.map(\.pts), after, "when a picture is shown never changes")
        for one in rest { XCTAssertLessThanOrEqual(one.dts, one.pts) }
        for (a, b) in zip(rest, rest.dropFirst()) { XCTAssertLessThan(a.dts, b.dts) }
        XCTAssertGreaterThan(rest[0].dts, 1320)
    }

    /// After a jump back in such a file FFmpeg has no decode time for the first pictures, and the right one from the third on: nothing is made up in front of it.
    func testTheFirstPicturesAfterAJumpInADamagedFileAreLeftToTheWriter() throws {
        let times: [(Int64?, Int64?)] = [(80, nil), (200, nil), (120, 80), (160, 120), (320, 160)]
        XCTAssertEqual(try ordered(times, dropped: true).map { $0?.dts }, times.map { $0.1 ?? REEL_AV_NOPTS_VALUE })
    }

    /// A broadcast has pictures without any time as well, and good decode times of its own; those stay, also when its clock starts over.
    func testGoodDecodeTimesAreNotTouched() throws {
        let times: [(Int64?, Int64?)] = [(1240, 1080), (nil, nil), (1200, 1160), (1320, 1200), (1280, 1240), (160, 0), (80, 40), (120, 80), (280, 120), (200, 160)]
        XCTAssertEqual(try ordered(times).map { $0?.dts }, times.map(\.1))
        // In a file whose times were all left alone, a picture without one is not left out, and nothing changes, not even a decode time that is the shown one.
        let healthy: [(Int64?, Int64?)] = times + [(320, 320), (240, 240)]
        let kept = try ordered(healthy, dropping: false).map { try XCTUnwrap($0, "a picture of a healthy file was left out") }
        XCTAssertEqual(kept.map(\.pts), healthy.map { $0.0 ?? REEL_AV_NOPTS_VALUE })
        XCTAssertEqual(kept.map(\.dts), healthy.map { $0.1 ?? REEL_AV_NOPTS_VALUE })
        // Without reordering, a packet without a time is the writer's to place.
        XCTAssertEqual(try ordered([(nil, nil), (40, 40)], delay: 0).map { $0 == nil }, [false, false])
    }
}
