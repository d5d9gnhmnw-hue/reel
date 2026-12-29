import XCTest
@testable import Reel

/// Taken over from the independent check of lane B203. Loopback only; the pieces are libx264.
enum CheckB203 {
    /// `count` one-second pieces whose clock starts at `start`.
    static func pieces(_ count: Int, start: Double) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let dir = Fixtures.dir.appendingPathComponent("checkb203-\(count)-\(Int(start * 1000))", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("done").path) { return dir }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(count)", "-f", "lavfi", "-i", "sine=duration=\(count)", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "300k",
                       "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-output_ts_offset", String(format: "%.6f", start), "-muxdelay", "0", "-muxpreload", "0",
                       "-f", "segment", "-segment_time", "1", "-segment_format", "mpegts", "-y", dir.appendingPathComponent("p%03d.ts").path])
        try Data().write(to: dir.appendingPathComponent("done"))
        return dir
    }

    static let master = "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"English\",LANGUAGE=\"en\",DEFAULT=YES,AUTOSELECT=YES,URI=\"subs.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS=\"avc1.42c00d,mp4a.40.2\",SUBTITLES=\"subs\"\nv.m3u8\n"
    static func head(_ first: Int = 0, ends: Bool = true, target: Int = 1) -> String {
        "#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:\(first)\n" + (ends ? "#EXT-X-PLAYLIST-TYPE:VOD\n" : "")
    }

    /// The pictures; the subtitle list is `subs`, and its pieces are the caller's.
    static func serve(_ server: StubServer, count: Int, start: Double, subs: String, v: String? = nil) throws -> URL {
        let dir = try pieces(count, start: start)
        for n in 0..<count {
            let data = try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", n)))
            server.route(String(format: "/p%03d.ts", n)) { [unowned server] _, conn in server.respond(conn, type: "video/mp2t", body: data) }
        }
        W16.serve(server, "/v.m3u8", v ?? head() + (0..<count).map { String(format: "#EXTINF:1.0,\np%03d.ts\n", $0) }.joined() + "#EXT-X-ENDLIST\n")
        W16.serve(server, "/subs.m3u8", subs)
        W16.serve(server, "/master.m3u8", master)
        return server.base("/master.m3u8")
    }

    static func text(_ server: StubServer, _ path: String, _ words: String) {
        server.route(path) { [unowned server] _, conn in server.respond(conn, type: "text/vtt", text: words) }
    }

    static func list(_ count: Int) -> String { head() + (0..<count).map { "#EXTINF:1.0,\ns\($0).vtt\n" }.joined() + "#EXT-X-ENDLIST\n" }
}

@MainActor
final class HuntB203CheckSubtitleTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []

    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop()
        TimeShiftSettings.shared.choice = .five
    }

    private func check(_ at: [Int: Double], _ lines: Range<Int>, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(at.keys.sorted(), Array(lines), "\(what): lines", file: file, line: line)
        for (n, second) in at.sorted(by: { $0.key < $1.key }) { XCTAssertEqual(second, Double(n) + 0.1, accuracy: 0.15, "\(what): line \(n)", file: file, line: line) }
    }

    private func shown(_ url: URL, pick: Bool = true, jumpAt: Double = 0, jumpTo place: Double? = nil, until: Double, limit: Double = 40) -> [String: Double] {
        let model = H8K.player([url])
        models.append(model)
        K6.spin(20) { model.isPlaying && !model.embeddedSubtitleTracks.isEmpty }
        if pick, let id = model.embeddedSubtitleTracks.first?.id, model.selectedEmbeddedSubtitleID == nil { model.selectSubtitleTrack(id) }
        if let place { K6.spin(20) { model.currentTime > jumpAt }; model.seek(to: place) }
        var shown: [String: Double] = [:]
        K6.spin(limit) {
            for cue in model.activeCues { if let text = cue.text, shown[text] == nil { shown[text] = model.currentTime } }
            return model.currentTime > until
        }
        return shown
    }

    // MARK: Which turn of the clock

    /// Recorded from a broadcast that had run for 13 hours and 53 minutes: the pictures' clock starts at 50,000 s, the cues are on that clock already, and the map says so.
    func testAClockThatHasRunForFourteenHours() throws {
        for n in 0..<14 { CheckB203.text(server, "/s\(n).vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n\(B203.stamp(50_000 + Double(n) + 0.1)) --> \(B203.stamp(50_000 + Double(n) + 0.8))\nLine \(n)\n") }
        check(try B203.readAlone(try CheckB203.serve(server, count: 14, start: 50_000, subs: CheckB203.list(14))), 0..<14, "14 hours")
    }

    /// The cues count by the time of day (3 PM), and the map ties that to the pictures.
    func testCuesThatCountByTheTimeOfDay() throws {
        check(try B203.readAlone(try B203.serve(server, start: 10, mpegts: 900_000, local: 54_000)), 0..<14, "3 PM")
    }

    func testTheTurnIsChosenForTheCueAndNotForTheShift() throws {
        func moved(_ map: String, _ cue: String, _ start: Double) -> String? {
            WebVTTTimeMap.apply(to: Data("WEBVTT\nX-TIMESTAMP-MAP=\(map)\n\n\(cue) --> \(cue)\nx\n".utf8), clockStart: start).map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertNil(moved("MPEGTS:0,LOCAL:00:00:00.000", "13:53:21.000", 50_000))
        XCTAssertTrue(moved("MPEGTS:900000,LOCAL:00:00:00.000", "13:53:11.000", 50_000)?.contains("13:53:21.000 -->") == true)
        XCTAssertTrue(moved("MPEGTS:900000,LOCAL:15:00:00.000", "15:00:01.000", 10)?.contains("00:00:11.000 -->") == true)
    }

    /// Every piece that is handed on is given back: 200 jumps over a track of 600 KB.
    func testNothingIsKeptOfThePiecesHandedOn() throws {
        func footprint() -> Double {
            var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            return Double(info.phys_footprint) / 1_048_576
        }
        let line = String(repeating: "Something is said here. ", count: 20)
        CheckB203.text(server, "/all.vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n" + (0..<1_200).map { "\(B203.stamp(Double($0) + 0.1)) --> \(B203.stamp(Double($0) + 0.8))\n\(line)\n\n" }.joined())
        let demuxer = try Demuxer(url: try CheckB203.serve(server, count: 30, start: 10, subs: CheckB203.head(target: 30) + "#EXTINF:30.0,\nall.vtt\n#EXT-X-ENDLIST\n"), sharesNetworkSession: false)
        demuxer.setActiveStreams(Set([demuxer.info.subtitleStreams.first?.index, demuxer.info.primaryVideo?.index].compactMap { $0 }))
        func jumps(_ n: Int) throws { for i in 0..<n { try demuxer.seek(to: Double(i % 25)); for _ in 0..<3 { _ = demuxer.readPacket() } } }
        try jumps(30)
        let before = footprint()
        try jumps(200)
        let grown = footprint() - before
        XCTAssertLessThan(grown, 20)
    }

    /// What a server can send: times no film has, in the map and in the cues. Nothing falls over.
    func testTimesNoFilmHas() {
        let long = String(repeating: "9", count: 400)
        for map in ["MPEGTS:900000,LOCAL:inf:00:00.000", "MPEGTS:900000,LOCAL:nan:00:00.000", "MPEGTS:\(long),LOCAL:00:00:00.000", "MPEGTS:-900000,LOCAL:00:00:00.000", "MPEGTS:1e300,LOCAL:00:00:00.000", "MPEGTS:900000,LOCAL:1e300:00:00.000", "MPEGTS:900000,LOCAL:00:00:00.000"] {
            for cue in ["\(long):00:00.000", "\(String(repeating: "9", count: 200)):00:00.000", "00:00:01.000"] {
                for start in [0, 10, 95_000.0] { _ = WebVTTTimeMap.apply(to: Data("WEBVTT\nX-TIMESTAMP-MAP=\(map)\n\n\(cue) --> \(cue)\nx\n".utf8), clockStart: start) }
            }
        }
    }

    // MARK: Other ways to cut the text

    /// Every piece has a map of its own and counts from its own start.
    func testAMapOfItsOwnForEveryPiece() throws {
        for n in 0..<14 { CheckB203.text(server, "/s\(n).vtt", "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:\(900_000 + n * 90_000)\n\n00:00.100 --> 00:00.800\nLine \(n)\n") }
        check(try B203.readAlone(try CheckB203.serve(server, count: 14, start: 10, subs: CheckB203.list(14))), 0..<14, "own maps")
    }

    /// The whole track as one piece: what most small services do.
    func testTheWholeTrackInOnePiece() throws {
        CheckB203.text(server, "/all.vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n" + (0..<30).map { "\(B203.stamp(Double($0) + 0.1)) --> \(B203.stamp(Double($0) + 0.8))\nLine \($0)\n\n" }.joined())
        let url = try CheckB203.serve(server, count: 30, start: 10, subs: CheckB203.head(target: 30) + "#EXTINF:30.0,\nall.vtt\n#EXT-X-ENDLIST\n")
        check(try B203.readAlone(url), 0..<30, "one piece")
        let shown = shown(url, jumpAt: 1, jumpTo: 20, until: 25)
        for n in 21..<24 { XCTAssertEqual(try XCTUnwrap(shown["Line \(n)"], "line \(n) of \(shown)"), Double(n) + 0.1, accuracy: 0.4, "line \(n)") }
    }

    /// What moving a whole film's track costs: it happens on the thread that reads the film, at the start and at every jump.
    func testWhatAWholeTrackCosts() throws {
        for (count, words) in [(1_500, "Something is said here, and then something else."), (1_500, "Es wäre schön, größer zu sein – sagte er."), (8_000, "Es wäre schön, größer zu sein – sagte er."), (8_000, "他说了一些话，然后又说了一些别的话。")] {
            let text = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n" + (0..<count).map { "\(B203.stamp(Double($0) + 0.1)) --> \(B203.stamp(Double($0) + 0.8))\n\(words)\n\n" }.joined()
            let data = Data(text.utf8), began = Date()
            XCTAssertNotNil(WebVTTTimeMap.apply(to: data, clockStart: 10))
            let took = Date().timeIntervalSince(began)
            XCTAssertLessThan(took, 1, "\(count) lines took \(took) s")
        }
    }

    // MARK: Jumps

    /// A film whose first line comes late (after the titles): after a jump the lines of the new place are there at once.
    func testLinesAfterAJumpInAFilmWhoseFirstLineComesLate() throws {
        for n in 0..<30 {
            CheckB203.text(server, "/s\(n).vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n" + (n < 8 ? "" : "\(B203.stamp(Double(n) + 0.1)) --> \(B203.stamp(Double(n) + 0.8))\nLine \(n)\n"))
        }
        let shown = shown(try CheckB203.serve(server, count: 30, start: 10, subs: CheckB203.list(30)), jumpAt: 1.5, jumpTo: 12, until: 17)
        for n in 13..<16 { XCTAssertEqual(try XCTUnwrap(shown["Line \(n)"], "line \(n) of \(shown)"), Double(n) + 0.1, accuracy: 0.4, "line \(n)") }
    }

    // MARK: Broadcasts

    private func broadcast(_ count: Int, window: Int) throws -> URL {
        let began = Date()
        for n in 0..<count { CheckB203.text(server, "/s\(n).vtt", B203.text(n, mpegts: 900_000, local: 0)) }
        let url = try CheckB203.serve(server, count: count, start: 10, subs: "")
        let server = server!
        func now() -> Range<Int> { let last = min(count, window + Int(Date().timeIntervalSince(began))); return (last - window)..<last }
        for (path, name) in [("/v.m3u8", "p%03d.ts"), ("/subs.m3u8", "s%d.vtt")] {
            server.route(path) { [unowned server] _, conn in
                let range = now()
                server.respond(conn, type: "application/vnd.apple.mpegurl", text: CheckB203.head(range.lowerBound, ends: false) + range.map { "#EXTINF:1.0,\n" + String(format: name, $0) + "\n" }.joined())
            }
        }
        return url
    }

    /// The list moves on while it is read.
    func testABroadcastWhoseListMovesOn() throws {
        let demuxer = try Demuxer(url: try broadcast(40, window: 6), sharesNetworkSession: false)
        let index = try XCTUnwrap(demuxer.info.subtitleStreams.first?.index), video = try XCTUnwrap(demuxer.info.primaryVideo?.index)
        demuxer.setActiveStreams([index, video])
        var at: [Int: Double] = [:], picture = 0.0
        let began = Date()
        while at.count < 12, Date().timeIntervalSince(began) < 30 {
            guard case .packet(let packet) = demuxer.readPacket() else { continue }
            let clock = try XCTUnwrap(FFmpeg.seconds(packet.pts, demuxer.timeBase(packet.streamIndex)))
            if packet.streamIndex == video { picture = clock; continue }
            guard packet.streamIndex == index else { continue }
            let p = packet.pointer.pointee, words = String(decoding: Data(bytes: p.data, count: Int(p.size)), as: UTF8.self)
            at[Int(words.dropFirst(5)) ?? -1] = clock - 10
            XCTAssertLessThan(abs(clock - picture), 4, "\(words) is not beside its pictures")
        }
        XCTAssertGreaterThanOrEqual(at.count, 12)
        for (n, second) in at { XCTAssertEqual(second, Double(n) + 0.1, accuracy: 0.05) }
    }

    /// In the player, with Pause and Rewind Live Streams switched off. (With it, as shipped, the subtitles of a broadcast that have a list of their own are not read at all.)
    func testABroadcastInThePlayerWithoutTheRewindBuffer() throws {
        TimeShiftSettings.shared.choice = .off
        let model = H8K.player([try broadcast(40, window: 6)])
        models.append(model)
        K6.spin(20) { model.isPlaying && !model.embeddedSubtitleTracks.isEmpty }
        if let id = model.embeddedSubtitleTracks.first?.id, model.selectedEmbeddedSubtitleID == nil { model.selectSubtitleTrack(id) }
        var lines: Set<String> = []
        K6.spin(14) { lines.formUnion(model.activeCues.compactMap(\.text)); return lines.count > 6 }
        XCTAssertGreaterThan(lines.count, 6, "\(lines)")
    }

    // MARK: Pieces that go wrong

    /// Empty pieces, one that breaks off in its middle, one that is no text: nothing falls over, and the rest is right.
    func testOddPieces() throws {
        for n in 0..<14 { CheckB203.text(server, "/s\(n).vtt", B203.text(n, mpegts: 900_000, local: 0)) }
        server.route("/s3.vtt") { [unowned server] _, conn in server.respond(conn, type: "text/vtt", text: "") }
        server.route("/s5.vtt") { [unowned server] _, conn in server.respond(conn, type: "text/vtt", body: Data([0xFF, 0xFE, 0, 1, 2, 3, 0x80])) }
        server.route("/s7.vtt") { _, conn in conn.send("HTTP/1.1 200 OK\r\nContent-Type: text/vtt\r\nContent-Length: 5000\r\nConnection: close\r\n\r\nWEBVTT\nX-TIMES"); conn.drop() }
        let url = try CheckB203.serve(server, count: 14, start: 10, subs: CheckB203.list(14))
        for _ in 0..<3 {
            let demuxer = try Demuxer(url: url, sharesNetworkSession: false)
            let index = try XCTUnwrap(demuxer.info.subtitleStreams.first?.index)
            demuxer.setActiveStreams([index])
            try demuxer.rewind()
            var times: [Double] = []
            loop: while true {
                switch demuxer.readPacket() {
                case .packet(let p): if p.streamIndex == index { times.append(FFmpeg.seconds(p.pts, demuxer.timeBase(index))! - 10) }
                default: break loop
                }
                if times.count == 2 { try demuxer.seek(to: 1.5) ; times.append(-1) }   // (closed in the middle of a piece)
            }
            XCTAssertTrue(times.contains { abs($0 - 12.1) < 0.05 } || times.contains { abs($0 - 13.1) < 0.05 })
        }
    }
}

@MainActor
final class HuntB203CheckPlaceTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private var urls: [URL] = []

    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        urls.forEach { NetworkRetry.clear($0); NetworkRegistry.shared.forget($0) }
        urls = []
        server?.stop()
    }

    /// Breaks the film off, lets `then` happen while the try waits, and says where the NEW engine plays (the old one still runs in this test, so its clock proves nothing).
    private func goesOnAt(_ before: (PlayerModel) -> Void = { _ in }, _ then: (PlayerModel) -> Void) throws -> Double {
        try H8C.serveHLS(server, count: 60, pieces: H8C.Fault(), list: H8C.Fault()) { H8C.list(0..<60, ends: true) }
        let url = server.base("/list.m3u8")
        urls.append(url)
        let model = H8K.player([url])
        models.append(model)
        K6.spin(20) { model.isPlaying && model.currentTime > 2 }
        before(model)
        let old = try XCTUnwrap(model.engine)
        model.engine(old, didFail: FFmpegError(-5, "gone"))
        XCTAssertTrue(model.networkPlayback.isAwaitingRetry)
        then(model)
        K6.spin(30) { model.engine != nil && model.engine !== old && model.isPlaying && model.status == .ready && model.currentTime > 0.5 }
        K6.spin(0.5)
        XCTAssertFalse(model.engine === old, "no new engine")
        return model.currentTime
    }

    func testLetGoDuringTheWait() throws {
        let at = try goesOnAt({ $0.beginScrub(); $0.scrub(to: 20) }) { $0.scrub(to: 45); $0.endScrub() }
        XCTAssertEqual(at, 46, accuracy: 2)
    }

    func testDraggedOnlyDuringTheWait() throws {
        let at = try goesOnAt { $0.beginScrub(); $0.scrub(to: 45); $0.endScrub() }
        XCTAssertEqual(at, 46, accuracy: 2)
    }

    func testStillHeldWhenTheTryComes() throws {
        let at = try goesOnAt({ $0.beginScrub(); $0.scrub(to: 20) }) { $0.scrub(to: 45) }
        XCTAssertEqual(at, 46, accuracy: 2)
    }

    func testCalledOff() throws {
        let at = try goesOnAt({ $0.beginScrub(); $0.scrub(to: 45) }) { $0.cancelScrub(to: 3) }
        XCTAssertEqual(at, 4, accuracy: 2)
    }

    /// The same by an arrow key, a chapter or Skip Intro: a jump while the try waits.
    func testAJumpWithTheKeysDuringTheWait() throws {
        let at = try goesOnAt { $0.seek(to: 45) }
        XCTAssertEqual(at, 46, accuracy: 2, "the jump was forgotten")
    }
}
