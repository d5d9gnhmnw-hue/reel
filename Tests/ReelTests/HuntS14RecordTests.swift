import Darwin
import XCTest
@testable import Reel

/// Recordings of a network stream whose server is away for a while, or whose camera starts again.
@MainActor
final class HuntS14RecordTests: XCTestCase {
    private var server: StubServer!
    private var scratch: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        scratch = try X5.scratch("s14record")
        folder = scratch.appendingPathComponent("rec", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = try StubServer()
    }
    override func tearDown() {
        server?.stop()
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func broadcast() throws -> Data {
        let file = scratch.appendingPathComponent("broadcast.ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p",
                       "-f", "mpegts", "-y", file.path])
        return try Data(contentsOf: file)
    }

    /// The first connection gets the first half; then the server is busy (503) for `outage` seconds (nil: for good); then the second half, then
    /// (after one 404) the whole broadcast from its start, which ends the recording.
    private func busyFor(_ outage: TimeInterval?, _ data: Data) {
        let half = data.count / 2 / 188 * 188
        let first = StubServer.Counter(), after = StubServer.Counter()
        let ended = StubServer.Box<Date?>(nil)
        server.route("/live.ts") { [server] _, conn in
            func send(_ body: Data) {
                guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
                _ = conn.send(body)
                conn.close()
            }
            _ = server
            if first.next() == 1 { send(data.subdata(in: 0..<half)); ended.value = Date(); return }
            guard let gone = ended.value, let outage, Date().timeIntervalSince(gone) >= outage else {
                _ = conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return
            }
            switch after.next() {
            case 1: send(data.subdata(in: half..<data.count))
            case 2: _ = conn.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
            default: send(data)
            }
        }
    }

    private func recorder(patience: TimeInterval) -> LiveRecorder {
        let r = LiveRecorder(source: server.base("/live.ts"), folder: folder, baseName: "rec")
        r.endRetrySeconds = patience
        r.start()
        return r
    }

    func testAServerThatIsBusyForAWhileIsWaitedFor() throws {
        busyFor(12, try broadcast())
        let r = recorder(patience: 40)
        let outcome = r.waitUntilFinished(timeout: 90) ?? r.stop(timeout: 10)
        let summary = try XCTUnwrap(outcome, "hang").get()
        XCTAssertEqual(summary.reconnects, 1)
        XCTAssertEqual(summary.parts.count, 1)
        let seconds = try MediaProbe.probe(summary.url).duration
        XCTAssertGreaterThan(seconds, 6, "the rest of the broadcast is missing")
        XCTAssertLessThan(seconds, 14, "nothing was recorded twice")
    }

    func testAServerThatStaysBusyIsGivenUpInTime() throws {
        busyFor(nil, try broadcast())
        let began = Date()
        let r = recorder(patience: 3)
        let result = try XCTUnwrap(r.waitUntilFinished(timeout: 40), "waits for ever")
        let took = Date().timeIntervalSince(began)
        XCTAssertGreaterThan(took, 2.5)
        XCTAssertLessThan(took, 14)
        switch result {
        case .success(let summary): XCTAssertEqual(summary.stoppedBecause, LiveRecorder.lostMessage)
        case .failure: break
        }
        XCTAssertNotNil(try? MediaProbe.probe(XCTUnwrap(r.parts.first ?? r.outputURL)), "what arrived is kept")
    }

    func testStopDuringAnOutageAnswersAtOnce() throws {
        busyFor(nil, try broadcast())
        let r = recorder(patience: 90)
        Thread.sleep(forTimeInterval: 9)   // by now the pauses between the tries are long
        let began = Date()
        let result = try XCTUnwrap(r.stop(timeout: 10), "hang")
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
        XCTAssertNoThrow(try result.get(), "it had ended before Stop")
    }

    /// An IP camera that restarts closes its connection and counts from zero on the next one.
    func testACameraThatStartsAgainGoesOnInTheSameRecording() throws {
        let camera = try CameraStandIn(downFor: 2, firstLasts: 3)
        defer { camera.stop() }
        let r = LiveRecorder(source: camera.url, folder: folder, baseName: "cam")
        r.endRetrySeconds = 30
        r.start()
        let end = Date().addingTimeInterval(45)
        while r.reconnects == 0, r.waitUntilFinished(timeout: 0.1) == nil, Date() < end {}
        Thread.sleep(forTimeInterval: 2)
        let result = try XCTUnwrap(r.stop(timeout: 10), "hang")
        let summary = try result.get()
        XCTAssertNil(summary.stoppedBecause, "the camera is back")
        XCTAssertEqual(summary.reconnects, 1)
        XCTAssertGreaterThan(try MediaProbe.probe(summary.url).duration, 4)
    }
}

/// A small RTSP camera on 127.0.0.1: one PCMU sound track, sent in the connection itself. The first connection is closed after a while, and the
/// camera is then away for some seconds.
private final class CameraStandIn: @unchecked Sendable {
    let url: URL
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var played = 0
    private var goneSince: Date?
    private let downFor: TimeInterval
    private let firstLasts: TimeInterval

    init(downFor: TimeInterval, firstLasts: TimeInterval) throws {
        self.downFor = downFor
        self.firstLasts = firstLasts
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
                if lock.withLock({ goneSince.map { Date().timeIntervalSince($0) < downFor } ?? false }) { close(client); continue }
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
            let lines = request.components(separatedBy: "\r\n")
            let cseq = lines.first { $0.lowercased().hasPrefix("cseq:") } ?? "CSeq: 1"
            let method = String(request.prefix { $0 != " " })
            var status = "200 OK", extra = "", body = ""
            switch method {
            case "OPTIONS": extra = "Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n"
            case "DESCRIBE":
                body = "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=cam\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 0 RTP/AVP 0\r\na=control:trackID=1\r\n"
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
        let first = lock.withLock { () -> Bool in played += 1; return played == 1 }
        let began = Date()
        var sequence: UInt16 = 0, time: UInt32 = 0, sent = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !lock.withLock({ stopped }), Date().timeIntervalSince(began) < (first ? firstLasts : 60) {
            var packet = Data([0x24, 0, 0, 172, 0x80, 0, UInt8(sequence >> 8), UInt8(sequence & 0xff)])
            for shift in [24, 16, 8, 0] { packet.append(UInt8((time >> shift) & 0xff)) }
            packet.append(contentsOf: [0, 0, 0, 1])
            packet.append(Data(repeating: 0xff, count: 160))
            guard send(fd, packet) else { return }
            sequence &+= 1
            time &+= 160
            sent += 1
            _ = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)   // what the player says meanwhile
            let wait = Double(sent) * 0.02 - Date().timeIntervalSince(began)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        if first { lock.withLock { goneSince = Date() } }
    }
}
