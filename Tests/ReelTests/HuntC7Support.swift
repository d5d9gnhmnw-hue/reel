import XCTest
@testable import Reel

/// Pieces shared by the tests of lane C7: a film whose drive or server falls silent while it plays.
@MainActor
enum C7 {
    /// A drive that can fall silent: every read of a playing film waits until it wakes, `limit` seconds at most. Other readers of the same file (captions, the length) are not held.
    final class Drive: @unchecked Sendable {
        private let condition = NSCondition()
        private var silentUntil: Date?
        private var _waiting = 0
        var waiting: Int { condition.withLock { _waiting } }

        func attach() {
            Demuxer.beforeRead = { [self] in
                guard Thread.current.name == "reel.reader" else { return }
                condition.lock(); defer { condition.unlock() }
                _waiting += 1
                while let end = silentUntil, end > Date() { _ = condition.wait(until: end) }
                _waiting -= 1
            }
        }
        func fallSilent(_ limit: TimeInterval = 20) { condition.withLock { silentUntil = Date().addingTimeInterval(limit) } }
        func wake() { condition.lock(); silentUntil = nil; condition.broadcast(); condition.unlock() }

        /// The drive is gone: every read of this film from now on is an I/O error. Only while it is silent (the reader is not inside the file then).
        func pull(_ demuxer: Demuxer) {
            guard waiting > 0, let pb = demuxer.context.pointee.pb else { return XCTFail("the reader is at work") }
            pb.pointee.read_packet = { _, _, _ in -5 }
            pb.pointee.seek = { _, _, _ in -5 }
        }
    }

    /// A server on 127.0.0.1 that hands out a film up to a place the test sets (in seconds of the film; its pictures are all about as large).
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _allowed: Double
        private var stopped = false
        private let server: StubServer
        let url: URL
        var allowed: Double { get { lock.withLock { _allowed } } set { lock.withLock { _allowed = newValue } } }

        init(_ film: URL, seconds: Double, allowed: Double, contentType: String = "video/x-matroska", knownLength: Bool = true) throws {
            _allowed = allowed
            server = try StubServer()
            url = server.base("/\(film.lastPathComponent)")
            let data = try Data(contentsOf: film)
            let perSecond = Double(data.count) / seconds
            server.route("/") { [weak self] request, connection in
                // "bytes=5-" or "bytes=5-99" (the system's player asks for pieces).
                let asked = knownLength ? (request.headers["range"]?.dropFirst(6).split(separator: "-") ?? []).map { Int($0) ?? 0 } : []
                let from = min(asked.first ?? 0, data.count - 1), end = min(asked.count > 1 ? asked[1] + 1 : data.count, data.count)
                connection.send(knownLength
                    ? "HTTP/1.1 206 Partial Content\r\nContent-Type: \(contentType)\r\nAccept-Ranges: bytes\r\nContent-Length: \(end - from)\r\nContent-Range: bytes \(from)-\(end - 1)/\(data.count)\r\nConnection: close\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nConnection: close\r\n\r\n")
                var at = from
                // What lies in the last 512 KB (the index, the end of a transport stream) is always answered.
                while at < end {
                    guard let self, !self.lock.withLock({ self.stopped }) else { break }
                    let limit = from > data.count - 512 << 10 ? end : min(end, Int(self.allowed * perSecond))
                    guard at < limit else { Thread.sleep(forTimeInterval: 0.005); continue }
                    let next = min(limit, at + 4 << 10)
                    guard connection.send(data[at..<next]) else { break }
                    at = next
                }
                connection.close()
            }
        }
        func stop() { lock.withLock { stopped = true }; server.stop() }
    }

    /// What the viewer loses: seconds of the film the clock went through with no sound or no picture queued, and how long it stood.
    @MainActor final class Meter {
        let engine: HybridEngine
        private(set) var lostSound = 0.0, lostPicture = 0.0, stood = 0.0, stops = 0
        /// Seconds in which this process did not run at all (a crowded Mac): the clock goes on then, and no player can stop it.
        private(set) var asleep = 0.0
        /// The clock's largest step from one look to the next beyond the time that passed (the film jumped).
        private(set) var jumped = 0.0
        private(set) var stoodAt: [Double] = []
        private let sound: Bool, picture: Bool
        private var last: (clock: Double, wall: Date)?
        private var stands = false
        init(_ engine: HybridEngine) { self.engine = engine; sound = engine.audioStreamIndex != nil; picture = engine.videoStreamIndex != nil }

        /// Where the sound and the pictures handed over so far end.
        static func ends(_ e: HybridEngine) -> (picture: Double, sound: Double) {
            func end(_ name: String) -> Double {
                guard let part = e.traceLine.components(separatedBy: name + "=").last else { return 0 }
                let numbers = part.prefix { $0 != " " }.split(separator: "/")
                return numbers.count > 1 ? Double(numbers[1]) ?? 0 : 0
            }
            return (end("vfeed"), end("afeed"))
        }

        func look() {
            let clock = engine.currentTime, wall = Date()
            defer { last = (clock, wall) }
            guard let last else { return }
            let passed = clock - last.clock, took = wall.timeIntervalSince(last.wall)
            jumped = max(jumped, passed - took * Double(engine.rate))
            let ends = Self.ends(engine)
            if took > 0.2 {
                asleep += took
            } else if passed > 0 {
                if sound, clock > ends.sound + 0.04 { lostSound += min(passed, clock - ends.sound) }
                if picture, clock > ends.picture + 0.04 { lostPicture += min(passed, clock - ends.picture) }
                stands = false
            } else if engine.isPlaying {
                stood += took
                if !stands, engine.clockRate == 0 { stands = true; stops += 1; stoodAt.append(clock) }
            }
        }
        var line: String { String(format: "without sound %.2f s, without picture %.2f s, stood %.2f s (%d stops), at %.2f", lostSound, lostPicture, stood, stops, engine.currentTime) + (asleep > 0 ? String(format: " (the process stood still for %.2f s)", asleep) : "") }
    }

    static let picture = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30"]
    static func film(_ ext: String = "mkv") throws -> URL { try make("c7-film.\(ext)", picture + ["-c:a", "aac"]) }
    static func soundOnly() throws -> URL { try make("c7-sound.mka", ["-map", "1:a", "-c:a", "aac"]) }
    static func pictureOnly() throws -> URL { try make("c7-picture.mkv", ["-map", "0:v"] + picture) }
    static func make(_ name: String, _ args: [String], seconds: Double = 60) throws -> URL {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        return try Fixtures.make(name, args, seconds: seconds)
    }

    static func spin(_ seconds: Double, _ until: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds)
        while !until(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    /// What was measured, one line at a time, into the file REEL_C7_SAID names.
    nonisolated static func say(_ text: String) {
        guard let path = ProcessInfo.processInfo.environment["REEL_C7_SAID"] else { return }
        let f = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard f >= 0 else { return }
        let line = text + "\n"
        _ = line.withCString { write(f, $0, strlen($0)) }
        Darwin.close(f)
    }
}

extension C7 {
    /// A broadcast: every sound packet stands `late` seconds behind its picture in the file.
    static func broadcast(late: Double) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent("c7-broadcast-\(late).ts")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let bytes = [UInt8](try Data(contentsOf: try film("ts")))
        func pts(_ i: Int) -> Double? {
            guard bytes[i + 1] & 0x40 != 0, bytes[i + 3] & 0x10 != 0 else { return nil }
            let p = i + 4 + (bytes[i + 3] & 0x20 != 0 ? 1 + Int(bytes[i + 4]) : 0)
            guard p + 14 < i + 188, bytes[p] == 0, bytes[p + 1] == 0, bytes[p + 2] == 1, bytes[p + 7] & 0x80 != 0 else { return nil }
            return Double(UInt64(bytes[p + 9] >> 1 & 7) << 30 | UInt64(bytes[p + 10]) << 22 | UInt64(bytes[p + 11] >> 1) << 15 | UInt64(bytes[p + 12]) << 7 | UInt64(bytes[p + 13] >> 1)) / 90_000
        }
        var out = Data(capacity: bytes.count), waiting: [(time: Double, at: Int)] = [], sent = 0, shown = 0.0, heard = 0.0
        for i in stride(from: 0, to: bytes.count - 187, by: 188) {
            let pid = Int(bytes[i + 1] & 0x1F) << 8 | Int(bytes[i + 2])
            if pid == 257 { heard = pts(i) ?? heard; waiting.append((heard, i)); continue }
            if pid == 256 { shown = pts(i) ?? shown }
            out.append(contentsOf: bytes[i..<i + 188])
            while sent < waiting.count, waiting[sent].time + late <= shown { out.append(contentsOf: bytes[waiting[sent].at..<waiting[sent].at + 188]); sent += 1 }
        }
        for w in waiting[sent...] { out.append(contentsOf: bytes[w.at..<w.at + 188]) }
        try out.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }

    /// Zeros over a stretch of the film's data.
    static func damaged(_ film: URL, from: Double, to: Double) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent("c7-damaged.\(film.pathExtension)")
        var data = try Data(contentsOf: film)
        for i in Int(Double(data.count) * from)..<Int(Double(data.count) * to) where i % 7 != 0 { data[i] = 0 }
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        return url
    }
}
