import Darwin
import XCTest
@testable import Reel

/// The check of lane D204. Loopback only; the pieces are libx264.
/// A broadcast whose piece n has the clock `clock(n)`; its words are "<language> n", 0.1 s after its picture.
@MainActor
final class HuntD204CheckSubtitleTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private var oldChoice = TimeShiftSettings.shared.choice

    override func setUp() async throws {
        server = try StubServer()
        oldChoice = TimeShiftSettings.shared.choice
        TimeShiftSettings.shared.choice = .five
    }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop()
        TimeShiftSettings.shared.choice = oldChoice
    }

    /// `refuses`: whether a list (by its name) is refused now, given how often it was asked for before. `starts`: which clock and which of its seconds piece n has.
    private func broadcast(_ count: Int = 90, window: Int = 6, qualities: [String] = ["v"], languages: [String] = ["en", "de"], jumps: Set<Int> = [],
                           starts: (Int) -> (Double, Int) = { (10, $0) }, early: Int = 0, refuses: @escaping @Sendable (String, Int) -> Bool = { _, _ in false }) throws -> URL {
        for n in 0..<count {
            let (start, second) = starts(n)
            let data = try Data(contentsOf: try CheckB203.pieces(90, start: start).appendingPathComponent(String(format: "p%03d.ts", second)))
            for q in qualities { server.route("/\(q)-\(n).ts") { [unowned server] _, conn in server!.respond(conn, type: "video/mp2t", body: data) } }
            for language in languages {
                CheckB203.text(server, "/\(language)-\(n).vtt", "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(Int(start * 90_000)),LOCAL:00:00:00.000\n\n\(B203.stamp(Double(second) + 0.1)) --> \(B203.stamp(Double(second) + 0.8))\n\(language) \(n)\n")
            }
        }
        let began = Date()
        let lock = NSLock()
        nonisolated(unsafe) var asked: [String: Int] = [:]
        func list(_ name: String, _ ext: String) {
            server.route("/\(name).m3u8") { [unowned server] _, conn in
                let before = lock.withLock { () -> Int in let n = asked[name, default: 0]; asked[name] = n + 1; return n }
                if refuses(name, before) { conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
                let last = min(count, window + Int(Date().timeIntervalSince(began)) + (ext == "vtt" ? early : 0)), first = last - window
                var out = CheckB203.head(first, ends: false) + "#EXT-X-DISCONTINUITY-SEQUENCE:\(jumps.filter { $0 < first }.count)\n"
                for n in first..<last { out += (jumps.contains(n) ? "#EXT-X-DISCONTINUITY\n" : "") + "#EXTINF:1.0,\n\(name)-\(n).\(ext)\n" }
                server!.respond(conn, type: "application/vnd.apple.mpegurl", text: out)
            }
        }
        qualities.forEach { list($0, "ts") }
        languages.forEach { list($0, "vtt") }
        let names = ["en": "English", "de": "Deutsch", "fr": "Français"]
        let media = languages.map { "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(names[$0]!)\",LANGUAGE=\"\($0)\",DEFAULT=NO,AUTOSELECT=YES,URI=\"\($0).m3u8\"\n" }.joined()
        let variants = qualities.enumerated().map { "#EXT-X-STREAM-INF:BANDWIDTH=\(500_000 * ($0 + 1)),CODECS=\"avc1.42c00d,mp4a.40.2\",SUBTITLES=\"subs\"\n\($1).m3u8\n" }.joined()
        W16.serve(server, "/master.m3u8", "#EXTM3U\n" + (qualities.count > 1 ? variants + media : media + variants))
        return server.base("/master.m3u8")
    }

    private func play(_ url: URL) throws -> (PlayerModel, HybridEngine) {
        let preferences = K6.preferences()
        preferences.preferredSubtitleLanguage = "off"
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, playlist: Playlist.explicit([url]), autoplay: true)
        models.append(model)
        K6.spin(30) { model.isPlaying && !model.embeddedSubtitleTracks.isEmpty }
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertNotNil(engine.demuxer.shift, "no rewind buffer: the test proves nothing")
        return (model, engine)
    }

    private func choose(_ model: PlayerModel, _ place: Int) { model.selectSubtitleTrack(model.embeddedSubtitleTracks[place].id) }

    private func words(_ model: PlayerModel, _ limit: Double, until: (Set<String>) -> Bool = { _ in false }) -> Set<String> {
        var seen: Set<String> = []
        K6.spin(limit) { seen.formUnion(model.activeCues.compactMap(\.text).filter { !$0.isEmpty }); return until(seen) }
        return seen
    }

    /// The chosen language's list is away for a moment when it is chosen. (FFmpeg then leaves the track out, and the next language has its number.)
    func testAListThatIsAwayAtTheChoiceBringsNoOtherLanguage() throws {
        let (model, _) = try play(try broadcast(refuses: { $0 == "en" && (1...3).contains($1) }))
        XCTAssertEqual(model.embeddedSubtitleTracks.count, 2)
        choose(model, 0)
        let seen = words(model, 30) { $0.filter { $0.hasPrefix("en") }.count >= 3 }
        XCTAssertTrue(seen.filter { $0.hasPrefix("de") }.isEmpty, "English was chosen: \(seen.sorted())")
        XCTAssertGreaterThanOrEqual(seen.filter { $0.hasPrefix("en") }.count, 3, "\(seen.sorted())")
    }

    /// One of two qualities is gone after the opening: the subtitle tracks have other numbers on the second connection.
    func testAQualityThatIsGoneBringsNoOtherLanguage() throws {
        let (model, _) = try play(try broadcast(qualities: ["v", "w"], languages: ["en", "de", "fr"], refuses: { $0 == "w" && $1 >= 1 }))
        XCTAssertEqual(model.embeddedSubtitleTracks.count, 3)
        choose(model, 0)
        let seen = words(model, 20) { $0.filter { $0.hasPrefix("en") }.count >= 3 }
        XCTAssertGreaterThanOrEqual(seen.filter { $0.hasPrefix("en") }.count, 3, "English was chosen: \(seen.sorted())")
        XCTAssertTrue(seen.allSatisfy { $0.hasPrefix("en") }, "English was chosen: \(seen.sorted())")
    }

    /// Ads with a clock of their own come and go three times: every line stands with its picture, the first one behind an ad too.
    func testEveryLineAroundAdsStandsWithItsPicture() throws {
        let edges = [14, 20, 28, 34, 42, 48]
        let (model, engine) = try play(try broadcast(80, languages: ["en"], jumps: Set(edges), starts: { n in edges.filter { $0 <= n }.count % 2 == 1 ? (4000, n) : (10, n) }))
        choose(model, 0)
        let seen = words(model, 70) { $0.contains("en 52") }
        XCTAssertTrue(seen.contains("en 52"), "\(seen.sorted())")
        // Every piece has one key picture, at its start; the first piece loaded is number 3. A line belongs 0.1 s after its picture, wherever the buffer put that.
        let store = try XCTUnwrap(engine.demuxer.shift).store
        var pictures: [Double] = []
        for step in 0..<4000 { if let seq = store.anchor(atOrBefore: Double(step) / 10), let at = store.time(ofSeq: seq), pictures.last != at { pictures.append(at) } }
        pictures.sort()
        var wrong: [String] = []
        for cue in engine.embeddedSubtitles?.all ?? [] {
            guard let n = cue.text.flatMap({ Int($0.dropFirst(3)) }), pictures.indices.contains(n - 3) else { continue }
            let off = cue.start - pictures[n - 3] - 0.1
            if abs(off) > 0.15 { wrong.append("\(n): \(off)") }
        }
        XCTAssertGreaterThan(pictures.count, 45)
        XCTAssertTrue(wrong.isEmpty, "\(wrong)")
    }

    /// After a good minute the broadcast's encoder starts again and counts from its old beginning; its words are there a moment before the pictures.
    func testAnEncoderThatStartsAgainKeepsItsWords() throws {
        let (model, _) = try play(try broadcast(95, languages: ["en"], jumps: [75], starts: { n in (10, n < 75 ? n : n - 75) }, early: 1))
        choose(model, 0)
        let seen = words(model, 100) { $0.contains("en 80") }
        XCTAssertTrue(Set((70...80).map { "en \($0)" }).isSubset(of: seen), "\(seen.compactMap { Int($0.dropFirst(3)) }.sorted())")
    }

    /// The subtitles are chosen and turned off quickly many times: nothing goes on loading afterward.
    func testManyChoicesLeaveNoReaderBehind() throws {
        let (model, _) = try play(try broadcast())
        for n in 0..<12 { choose(model, n % 2); K6.spin(0.15) }
        model.selectSubtitleTrack(nil)
        K6.spin(4)
        let asked = server.requests.filter { $0.path.hasSuffix(".vtt") || $0.path.hasPrefix("/en") || $0.path.hasPrefix("/de") }.count
        XCTAssertTrue(words(model, 5).isEmpty)
        XCTAssertEqual(server.requests.filter { $0.path.hasSuffix(".vtt") || $0.path.hasPrefix("/en") || $0.path.hasPrefix("/de") }.count, asked)
        choose(model, 1)
        let seen = words(model, 25) { $0.count >= 3 }
        XCTAssertGreaterThanOrEqual(seen.count, 3)
        XCTAssertTrue(seen.allSatisfy { $0.hasPrefix("de") }, "\(seen)")
    }
}

@MainActor
final class HuntD204CheckRecordTests: XCTestCase {
    private var server: StubServer!
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("d204check")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: Two short outages, far apart

    /// A broadcast in pieces. Its list is refused (404) for some seconds after piece 9 was fetched, and again after piece 24: twice an end that is none.
    /// (Seven refusals: the list's own tries, then the first try to open the address again. The one after that is answered.)
    private func twoOutages(refusals: Int = 7) throws -> Result<LiveRecorder.Summary, Error>? {
        let dir = try CheckB203.pieces(90, start: 10)
        final class State: @unchecked Sendable { let lock = NSLock(); var fetched = 0; var refused = [9: 0, 24: 0]; var last = 6; var since = Date() }
        let state = State(), began = Date()
        for n in 0..<90 {
            let data = try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", n)))
            server.route(String(format: "/p%03d.ts", n)) { [unowned server] _, conn in
                state.lock.withLock { state.fetched = max(state.fetched, n) }
                server!.respond(conn, type: "video/mp2t", body: data)
            }
        }
        server.route("/v.m3u8") { [unowned server] _, conn in
            let last: Int? = state.lock.withLock {
                for at in [9, 24] where state.fetched >= at && state.refused[at]! < refusals { state.refused[at]! += 1; state.since = Date(); return nil }
                // One piece a second, never past the place of the next outage.
                let stop = state.refused[9]! < refusals ? 10 : state.refused[24]! < refusals ? 25 : 90
                if Date().timeIntervalSince(state.since) >= 1 { state.last = min(stop, state.last + Int(Date().timeIntervalSince(state.since))); state.since = Date() }
                return state.last
            }
            guard let last else { conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return }
            server!.respond(conn, type: "application/vnd.apple.mpegurl", text: CheckB203.head(last - 6, ends: false) + (last - 6..<last).map { String(format: "#EXTINF:1.0,\np%03d.ts\n", $0) }.joined())
        }
        let r = LiveRecorder(source: server.base("/v.m3u8"), folder: folder, baseName: "rec")
        r.endRetrySeconds = 8
        r.start()
        // Until well past the second outage.
        var outcome: Result<LiveRecorder.Summary, Error>?
        while outcome == nil, state.lock.withLock({ state.fetched }) < 34, Date().timeIntervalSince(began) < 80 { outcome = r.waitUntilFinished(timeout: 0.1) }
        if outcome == nil { _ = r.stop(timeout: 20) }
        return outcome
    }

    /// The first outage ends with a connection that begins with pictures recorded already. The second one, longer after it than the patience, gets all its time.
    func testASecondOutageGetsAllItsTime() throws {
        XCTAssertNil(try twoOutages(), "given up at once")
    }

    // MARK: RTSP

    private func frames(_ args: [String], _ name: String) throws -> [[Data]] {
        let file = scratch.appendingPathComponent(name + ".h264")
        try X5.ffmpeg(args + ["-c:v", "libx264", "-preset", "veryfast", "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-x264-params", "repeat-headers=1:threads=1", "-bf", "0", "-f", "h264", "-y", file.path])
        let bytes = [UInt8](try Data(contentsOf: file))
        var starts: [(at: Int, after: Int)] = [], i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 { starts.append((i > 0 && bytes[i - 1] == 0 ? i - 1 : i, i + 3)); i += 3 } else { i += 1 }
        }
        var frames: [[Data]] = [], frame: [Data] = []
        for (n, start) in starts.enumerated() {
            let nal = Data(bytes[start.after..<(n + 1 < starts.count ? starts[n + 1].at : bytes.count)])
            frame.append(nal)
            if [1, 5].contains(nal[nal.startIndex] & 0x1f) { frames.append(frame); frame = [] }
        }
        return frames
    }

    /// An encoder on a computer or a projector shows a still card before the event ("We start soon", or a blue "No signal"). The connection drops while the
    /// card stands, the recorder comes back, and then the event begins. It has to be on the recording.
    func testAStillCardBeforeTheEventDoesNotEndTheRecording() throws {
        // 16 s of one color, then 10 s of moving pictures, one encoder that runs through.
        let all = try frames(["-f", "lavfi", "-i", "color=c=0x203060:size=160x120:rate=25:duration=16", "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=25:duration=10", "-filter_complex", "[0][1]concat=n=2:v=1"], "card")
        // The recording begins while the encoder has been running for 8 s; the connection drops at 11 s and is back at 14 s. (An encoder makes the same bytes of a still picture again and again.)
        let camera = try D204CameraStandIn { n in n == 1 ? Array(all[200..<275]) : Array(all[350...]) }
        defer { camera.stop() }
        try goesOn(camera, atLeast: 9, "card")
    }

    /// A relay hands every reader the last group of pictures first. The connection drops in its first second and is back before the next group.
    func testARelayThatRepeatsItsLastPicturesDoesNotEndTheRecording() throws {
        let all = try frames(["-f", "lavfi", "-i", "testsrc2=size=160x120:rate=25:duration=14"], "relay")
        let camera = try D204CameraStandIn { n in n == 1 ? Array(all[0..<15]) : all }
        defer { camera.stop() }
        try goesOn(camera, atLeast: 8, "relay")
    }

    private func goesOn(_ camera: D204CameraStandIn, atLeast seconds: Double, _ what: String) throws {
        let r = LiveRecorder(source: camera.url, folder: folder, baseName: what)
        r.endRetrySeconds = 30
        r.start()
        let outcome = r.waitUntilFinished(timeout: seconds + 6)
        XCTAssertNil(outcome, "ended by itself")
        let summary = try XCTUnwrap(outcome ?? r.stop(timeout: 10), "hang").get()
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, seconds)
    }
}

/// A small RTSP server on 127.0.0.1 with one H.264 picture track sent in the connection itself; it closes the connection when it has sent what it has.
private final class D204CameraStandIn: @unchecked Sendable {
    let url: URL
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var played = 0
    private let content: @Sendable (Int) -> [[Data]]

    init(_ content: @escaping @Sendable (Int) -> [[Data]]) throws {
        self.content = content
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = listener
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(listener, 8) == 0 else { throw NSError(domain: "camera", code: 1) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        url = URL(string: "rtsp://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/cam")!
        Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 || lock.withLock({ stopped }) { if client >= 0 { close(client) }; return }
                Thread { [self] in serve(client) }.start()
            }
        }.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    private func send(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, data.count, 0) } == data.count
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var text = ""
        while !lock.withLock({ stopped }) {
            while !text.contains("\r\n\r\n") {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n <= 0 { return }
                text += String(decoding: buffer[0..<n], as: UTF8.self)
            }
            let split = text.range(of: "\r\n\r\n")!
            let request = String(text[..<split.lowerBound])
            text = String(text[split.upperBound...])
            let cseq = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cseq:") } ?? "CSeq: 1"
            let method = String(request.prefix { $0 != " " })
            var status = "200 OK", extra = "", body = ""
            switch method {
            case "OPTIONS": extra = "Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n"
            case "DESCRIBE":
                body = "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=cam\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 packetization-mode=1\r\na=control:trackID=1\r\n"
                extra = "Content-Base: \(url.absoluteString)/\r\nContent-Type: application/sdp\r\n"
            case "SETUP":
                if request.contains("RTP/AVP/TCP") { extra = "Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\nSession: 1\r\n" }
                else { status = "461 Unsupported Transport" }
            default: extra = "Session: 1\r\n"
            }
            let answer = "RTSP/1.0 \(status)\r\n\(cseq)\r\n\(extra)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
            guard send(fd, Data(answer.utf8)) else { return }
            if method == "PLAY" { play(fd); return }
            if method == "TEARDOWN" { return }
        }
    }

    private func play(_ fd: Int32) {
        let frames = content(lock.withLock { () -> Int in played += 1; return played })
        let began = Date()
        var sequence: UInt16 = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        func packet(_ payload: Data, _ time: UInt32, last: Bool) -> Bool {
            var out = Data([0x24, 0, UInt8((payload.count + 12) >> 8), UInt8((payload.count + 12) & 0xff), 0x80, (last ? 0x80 : 0) | 96, UInt8(sequence >> 8), UInt8(sequence & 0xff)])
            for shift in [24, 16, 8, 0] { out.append(UInt8((time >> shift) & 0xff)) }
            out.append(contentsOf: [0, 0, 0, 1])
            out.append(payload)
            sequence &+= 1
            return send(fd, out)
        }
        for (n, frame) in frames.enumerated() {
            if lock.withLock({ stopped }) { return }
            let time = UInt32(n * 3600)
            for (k, unit) in frame.enumerated() {
                let nal = Data(unit), lastUnit = k == frame.count - 1
                if nal.count <= 1400 { guard packet(nal, time, last: lastUnit) else { return }; continue }
                var at = 1
                while at < nal.count {
                    let size = min(1400, nal.count - at), end = at + size == nal.count
                    var part = Data([nal[0] & 0xe0 | 28, (at == 1 ? 0x80 : 0) | (end ? 0x40 : 0) | (nal[0] & 0x1f)])
                    part.append(nal.subdata(in: at..<at + size))
                    guard packet(part, time, last: end && lastUnit) else { return }
                    at += size
                }
            }
            _ = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            let wait = Double(n + 1) * 0.04 - Date().timeIntervalSince(began)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
    }
}
