import XCTest
@testable import Reel

/// Lane HUNT8/C: servers that fail halfway. Loopback only.
enum H8C {
    enum Way: String { case hangsUp, closes, silent, busy = "503 Service Unavailable", tooMany = "429 Too Many Requests", forbidden = "403 Forbidden", gone = "404 Not Found" }

    static func fail(_ way: Way, _ conn: StubServer.Connection) {
        switch way {
        case .hangsUp: conn.drop()
        case .closes: conn.close()
        case .silent: Thread.sleep(forTimeInterval: 6); conn.close()
        case .busy, .tooMany, .forbidden, .gone: conn.send("HTTP/1.1 \(way.rawValue)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close()
        }
    }

    /// What fails now, shared between the test and the server's threads.
    final class Fault: @unchecked Sendable {
        private let lock = NSLock()
        private var _way: Way?, _failed = 0
        /// How long each refusal takes (a server far away).
        let delay: useconds_t
        init(delay: useconds_t = 0) { self.delay = delay }
        var way: Way? { get { lock.withLock { _way } } set { lock.withLock { _way = newValue } } }
        var failed: Int { lock.withLock { _failed } }
        func hit() { lock.withLock { _failed += 1 } }
    }

    /// `count` seconds as one-second pieces p000.ts … in a folder of their own, with sound.
    static func pieces(_ count: Int) throws -> URL {
        try reelSkipUnless(Fixtures.available, "ffmpeg is not installed")
        let dir = Fixtures.dir.appendingPathComponent("h8c-pieces-\(count)", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("done").path) { return dir }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(count)", "-f", "lavfi", "-i", "sine=duration=\(count)", "-c:v", "libx264", "-preset", "ultrafast", "-b:v", "400k",
                       "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-c:a", "aac", "-f", "segment", "-segment_time", "1", "-segment_format", "mpegts", "-y", dir.appendingPathComponent("p%03d.ts").path])
        try Data().write(to: dir.appendingPathComponent("done"))
        return dir
    }

    /// An HLS server: `list` says what the list holds at this moment (nil: the list fails as `fault` says, or 404).
    static func serveHLS(_ server: StubServer, count: Int, pieces fault: Fault, list listFault: Fault, _ list: @escaping @Sendable () -> String) throws {
        let dir = try pieces(count)
        for n in 0..<count {
            let data = try Data(contentsOf: dir.appendingPathComponent(String(format: "p%03d.ts", n)))
            server.route("/p\(String(format: "%03d", n)).ts") { _, conn in
                if let way = fault.way { fault.hit(); usleep(fault.delay); fail(way, conn); return }
                server.respond(conn, type: "video/mp2t", body: data)
            }
        }
        server.route("/list.m3u8") { _, conn in
            if let way = listFault.way { listFault.hit(); fail(way, conn); return }
            server.respond(conn, type: "application/vnd.apple.mpegurl", text: list())
        }
    }

    static func list(_ range: Range<Int>, ends: Bool) -> String {
        "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(range.lowerBound)\n" + (ends ? "#EXT-X-PLAYLIST-TYPE:VOD\n" : "")
            + range.map { "#EXTINF:1.0,\n" + String(format: "p%03d.ts\n", $0) }.joined() + (ends ? "#EXT-X-ENDLIST\n" : "")
    }

    @MainActor
    static func say(_ name: String, _ model: PlayerModel, _ url: URL) -> String {
        "H8C \(name): status \(model.status) playing \(model.isPlaying) at \(String(format: "%.1f", model.currentTime))/\(String(format: "%.1f", model.duration)) stillHere \(model.url == url) saved \(String(describing: model.preferences.savedPosition(for: url))) attempts \(model.networkPlayback.attempts) hud \(model.hud?.text ?? "-")"
    }
}

/// Prints, and writes to HUNT8/C/out.txt (a parallel run hides what a passing test prints).
func h8cLog(_ items: Any...) {
    print(items.map { "\($0)" }.joined(separator: " "))
}
