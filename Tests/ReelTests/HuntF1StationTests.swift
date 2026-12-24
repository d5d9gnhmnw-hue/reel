import CFFmpeg
import XCTest
@testable import Reel

/// A live source that closes its connection in the ordinary way (a restarted station, a time limit on listeners) goes on with a new one at once,
/// and what was kept for rewinding stays. FFmpeg up to 9.0.1 did this for every answer without a length; since 9.0.3 it has to be asked for.
@MainActor
final class HuntF1StationTests: XCTestCase {
    private var server: StubServer!
    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws { server.stop() }

    /// Sends `first` on the first connection and the rest on the next ones, always closed in the ordinary way.
    private func route(_ path: String, data: Data, first: Int, pace: TimeInterval, headers: String) {
        let connections = Count()
        server.route(path) { _, connection in
            defer { connection.close() }
            let part = connections.next() == 1 ? data.prefix(first) : data.dropFirst(first)
            guard connection.send("HTTP/1.1 200 OK\r\n\(headers)Connection: close\r\n\r\n") else { return }
            var offset = part.startIndex
            while offset < part.endIndex {
                let end = min(part.endIndex, offset + 9400)
                guard connection.send(Data(part[offset..<end])) else { return }
                offset = end
                Thread.sleep(forTimeInterval: pace)
            }
        }
    }
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        func next() -> Int { lock.withLock { number += 1; return number } }
    }

    /// Seconds of the stream that one opening gives before it ends (or `until`).
    private func secondsRead(_ path: String, until: Double) throws -> Double {
        let demuxer = try Demuxer(url: server.base(path))
        let end = Date().addingTimeInterval(20)
        var newest = 0.0
        while Date() < end, newest < until {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            newest = max(newest, FFmpeg.seconds(packet.pts, demuxer.timeBase(packet.streamIndex)).map { $0 - demuxer.startOffsetSeconds } ?? 0)
        }
        return newest
    }

    func testABroadcastWhoseConnectionIsClosedGoesOn() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 20)
        let data = try Data(contentsOf: file.url)
        route("/live.ts", data: data, first: 9400 * Int(file.bytesPerSecond * 5 / 9400), pace: 0.002, headers: "Content-Type: video/mp2t\r\n")
        let seconds = try secondsRead("/live.ts", until: 12)
        XCTAssertGreaterThanOrEqual(server.requests.count, 2, "no new connection was made")
        XCTAssertGreaterThan(seconds, 11, "the broadcast ended with its first connection")
    }

    func testAStationWhoseConnectionIsClosedGoesOn() throws {
        let song = try Data(contentsOf: Fixtures.make("f1-station.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "128k"], seconds: 20))
        route("/radio", data: song, first: song.count / 4, pace: 0.002, headers: "Content-Type: audio/mpeg\r\nicy-name: Test Radio\r\nicy-br: 128\r\n")
        let seconds = try secondsRead("/radio", until: 12)
        XCTAssertGreaterThanOrEqual(server.requests.count, 2, "no new connection was made")
        XCTAssertGreaterThan(seconds, 11, "the station ended with its first connection")
    }

    /// A broadcast that closes its connection and is gone from its address has ended, with the rewind buffer and without; it did not fail.
    func testABroadcastThatIsGoneAfterItsLastConnectionHasEnded() throws {
        let file = try TimeShiftStreamTests.liveFile(seconds: 20)
        let data = try Data(contentsOf: file.url).prefix(9400 * 40)
        for shift in [nil, ShiftPolicy(maxSeconds: 300, maxBytes: 1 << 30, hotSeconds: 2, segmentBytes: 64 << 10)] {
            let path = shift == nil ? "/over.ts" : "/overkept.ts", connections = Count()
            server.route(path) { _, connection in
                defer { connection.close() }
                guard connections.next() == 1 else { connection.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); return }
                connection.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n")
                connection.send(Data(data))
            }
            let demuxer = try shift.map { try Demuxer(url: server.base(path), shift: $0) } ?? Demuxer(url: server.base(path))
            var ending = "none"
            let start = Date()
            while Date().timeIntervalSince(start) < 60 {
                let result = demuxer.readPacket()
                if case .packet = result { continue }
                if case .failure(let code) = result {
                    if code == REEL_AVERROR_EAGAIN { continue }
                    ending = "failure " + FFmpeg.message(for: code)
                } else { ending = "end" }
                break
            }
            XCTAssertEqual(ending, "end", path)
            XCTAssertLessThan(Date().timeIntervalSince(start), 20, "it took too long to notice")
        }
    }

    /// The other side: a song without a length that is no station ends once; it does not begin again.
    func testASongWithoutALengthEndsOnce() throws {
        let song = try Data(contentsOf: Fixtures.make("f1-song.mp3", ["-map", "1:a", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0"], seconds: 5))
        route("/song.mp3", data: song, first: song.count, pace: 0, headers: "Content-Type: audio/mpeg\r\n")
        let seconds = try secondsRead("/song.mp3", until: 12)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(seconds, 5, accuracy: 0.5)
        // Nor does a transport stream that said its length, from a server that cannot jump in it.
        let film = try Data(contentsOf: TimeShiftStreamTests.liveFile(seconds: 20).url)
        route("/film.ts", data: film, first: film.count, pace: 0, headers: "Content-Type: video/mp2t\r\nContent-Length: \(film.count)\r\n")
        XCTAssertEqual(try secondsRead("/film.ts", until: 25), 20, accuracy: 0.5)
        XCTAssertEqual(server.requests.filter { $0.path == "/film.ts" }.count, 1)
    }
}
