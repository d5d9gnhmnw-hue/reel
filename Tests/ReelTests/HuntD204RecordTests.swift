import Darwin
import XCTest
@testable import Reel

/// Lane D204: recordings of a network stream that ends, is sent again, or goes silent. Loopback only; the pictures are libx264.
@MainActor
final class HuntD204RecordTests: XCTestCase {
    private var server: StubServer!
    private var scratch: URL!
    private var folder: URL!
    private let hold = DispatchSemaphore(value: 0)

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("d204record")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() {
        for _ in 0..<20 { hold.signal() }
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: An RTSP address that plays something with an end

    private func pictures(_ seconds: Int) throws -> [[Data]] {
        let file = scratch.appendingPathComponent("p\(seconds).h264")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x120:rate=25:duration=\(seconds)", "-c:v", "libx264", "-preset", "ultrafast", "-g", "10", "-pix_fmt", "yuv420p",
                       "-x264-params", "repeat-headers=1:threads=1", "-f", "h264", "-y", file.path])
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

    /// An address that plays the same 4 s every time: the recording ends with them.
    func testAnRTSPPlaybackWithAnEndIsRecordedOnce() throws {
        let frames = try pictures(4)
        let camera = try VideoStandIn { _ in frames }
        defer { camera.stop() }
        let r = LiveRecorder(source: camera.url, folder: folder, baseName: "play")
        r.endRetrySeconds = 30
        r.start()
        let outcome = r.waitUntilFinished(timeout: 25)
        if outcome == nil { _ = r.stop(timeout: 10) }
        let summary = try XCTUnwrap(outcome, "goes on until Stop").get()
        XCTAssertNil(summary.stoppedBecause, "it was complete")
        XCTAssertLessThan(try MediaProbe.probe(summary.url).duration, 6, "recorded again")
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 3)
    }

    /// A camera that starts again shows something new: the recording goes on, although the two connections look alike.
    func testAnRTSPCameraThatStartsAgainGoesOn() throws {
        let frames = try pictures(12)
        let camera = try VideoStandIn { n in n == 1 ? Array(frames[0..<75]) : Array(frames[100...]) }
        defer { camera.stop() }
        let r = LiveRecorder(source: camera.url, folder: folder, baseName: "cam")
        r.endRetrySeconds = 30
        r.start()
        let end = Date().addingTimeInterval(30)
        while r.reconnects == 0, r.waitUntilFinished(timeout: 0.1) == nil, Date() < end {}
        Thread.sleep(forTimeInterval: 2)
        XCTAssertNil(r.waitUntilFinished(timeout: 0.1), "it ended")
        let summary = try XCTUnwrap(r.stop(timeout: 10), "hang").get()
        XCTAssertNil(summary.stoppedBecause)
        XCTAssertEqual(summary.reconnects, 1)
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 4)
    }

    // MARK: Patience

    private func broadcast() throws -> Data {
        let file = scratch.appendingPathComponent("broadcast.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p",
                       "-f", "mpegts", "-y", file.path])
        return try Data(contentsOf: file)
    }

    nonisolated private static func send(_ conn: StubServer.Connection, _ body: Data) {
        if conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") { _ = conn.send(body) }
    }

    /// A server that only ever sends what was recorded already, with a failed read now and then, is given up in time.
    func testWhatWasRecordedAlreadyDoesNotRenewThePatience() throws {
        let data = try broadcast()
        let half = data.count / 2 / 188 * 188, quarter = data.count / 4 / 188 * 188
        let count = StubServer.Counter()
        server.route("/live.ts") { _, conn in
            let n = count.next()
            if n % 2 == 0 { _ = conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") }
            else { Self.send(conn, n == 1 ? data.subdata(in: 0..<half) : data.subdata(in: quarter..<half)) }
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        r.endRetrySeconds = 6
        // The ends come 0.5, 1, 2 and 4 s apart, so the patience is over at the fifth. A read fails in the fourth of the connections, where only old
        // pictures come (150 pictures the first time, 75 each time after). Every other request is refused: that is how an end reaches the recorder.
        r.simulatedReadFailuresAfter = [330]
        let began = Date()
        r.start()
        let outcome = r.waitUntilFinished(timeout: 45)
        let took = Date().timeIntervalSince(began)
        if outcome == nil { _ = r.stop(timeout: 10) }
        print("D204 patience: ended after \(took) s, \(r.reconnects) reconnects, \(String(describing: outcome))")
        XCTAssertLessThan(took, 15, "the patience was renewed")
        // The patience ends it, not the limit on reconnects that the failed reads would reach in the end.
        XCTAssertEqual((try? outcome?.get())?.stoppedBecause, LiveRecorder.lostMessage, "\(String(describing: outcome))")
    }

    /// The connection fails and then says nothing more; the next try is refused. The one after that must not wait on the dead connection.
    func testAFailedReopeningDoesNotReadTheDeadConnectionAgain() throws {
        let data = try broadcast()
        let half = data.count / 2 / 188 * 188
        let count = StubServer.Counter()
        let hold = hold
        server.route("/live.ts") { _, conn in
            switch count.next() {
            case 1:
                Self.send(conn, data.subdata(in: 0..<half))
                _ = hold.wait(timeout: .now() + 60)
            case 2: _ = conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            default:
                Self.send(conn, data.subdata(in: half..<data.count))
                _ = hold.wait(timeout: .now() + 60)
            }
            conn.close()
        }
        let r = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        r.endRetrySeconds = 60
        r.simulatedReadFailuresAfter = [100]
        let began = Date()
        r.start()
        while r.reconnects == 0, Date().timeIntervalSince(began) < 40 { Thread.sleep(forTimeInterval: 0.1) }
        let took = Date().timeIntervalSince(began)
        print("D204 dead connection: back after \(took) s")
        for _ in 0..<5 { hold.signal() }
        _ = r.stop(timeout: 30)
        XCTAssertLessThan(took, 12, "the dead connection was waited for")
    }
}

/// A small RTSP server on 127.0.0.1 with one H.264 picture track sent in the connection itself; it closes the connection when it has sent what it has.
private final class VideoStandIn: @unchecked Sendable {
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
