import CFFmpeg
import XCTest
import zlib
@testable import Reel

/// Stream lists from a hostile server: Reel's own FFmpeg (tools/ffmpeg/hls-limits.patch) gives up on a list that would fill the memory.
/// Everything runs over 127.0.0.1. Skipped with another FFmpeg build (tools/check-bundle.sh keeps such a build out of a release).
@MainActor
final class HuntF1StreamListTests: XCTestCase {
    override func setUp() async throws {
        try reelSkipUnless(String(cString: av_version_info()).hasSuffix("-reel"), "this is not Reel's own FFmpeg")
    }

    private static func packed(head: String, block: String, times: Int, tail: String = "") -> Data {
        var z = z_stream()
        deflateInit2_(&z, 9, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&z) }
        var out = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16)
        func add(_ text: [UInt8], _ flush: Int32) {
            var input = text
            input.withUnsafeMutableBufferPointer { source in
                z.next_in = source.baseAddress; z.avail_in = uInt(source.count)
                repeat {
                    let made = buffer.withUnsafeMutableBufferPointer { target -> Int in
                        z.next_out = target.baseAddress; z.avail_out = uInt(target.count)
                        deflate(&z, flush)
                        return target.count - Int(z.avail_out)
                    }
                    out.append(contentsOf: buffer[0..<made])
                } while z.avail_out == 0
            }
        }
        add(Array(head.utf8), Z_NO_FLUSH)
        let bytes = Array(block.utf8)
        for _ in 0..<times { add(bytes, Z_NO_FLUSH) }
        add(Array((tail + "\n").utf8), Z_FINISH)
        return out
    }

    private func serve(_ list: Data, on server: StubServer, at path: String = "/list.m3u8") {
        server.route(path) { _, connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Encoding: gzip\r\nContent-Length: \(list.count)\r\nConnection: close\r\n\r\n")
            connection.send(list)
            connection.close()
        }
    }

    /// Opens the list and says whether it opened, how long that took and by how much the memory grew meanwhile.
    private func open(_ address: URL) -> (opened: Bool, seconds: Double, megabytes: Double) {
        let token = IOInterruptToken(), done = DispatchSemaphore(value: 0), result = OpenResult()
        let before = LibraryDebug.footprintMegabytes(), start = Date()
        DispatchQueue.global().async {
            if (try? Demuxer(url: address, interrupt: token)) != nil { result.opened = true }
            done.signal()
        }
        var peak = before
        while done.wait(timeout: .now() + 0.02) == .timedOut {
            peak = max(peak, LibraryDebug.footprintMegabytes())
            if Date().timeIntervalSince(start) > 30 { token.cancel(); _ = done.wait(timeout: .now() + 30); break }
        }
        return (result.opened, Date().timeIntervalSince(start), peak - before)
    }
    private final class OpenResult: @unchecked Sendable { var opened = false }

    func testAnEndlessListIsRefusedBeforeItFillsTheMemory() throws {
        let server = try StubServer(); defer { server.stop() }
        // 16 million entries in about half a megabyte: without the limit about 2 GB.
        let list = Self.packed(head: "#EXTM3U\n#EXT-X-TARGETDURATION:1\n", block: String(repeating: "#EXTINF:1,\na.ts\n", count: 1000), times: 16_000)
        XCTAssertLessThan(list.count, 1_000_000)
        serve(list, on: server)
        let result = open(server.base("/list.m3u8"))
        XCTAssertFalse(result.opened)
        XCTAssertLessThan(result.megabytes, 1_000, "the list was kept without a limit")
        XCTAssertFalse(server.requests.contains { $0.path.contains("a.ts") }, "a list that was refused must not be played")
    }

    func testAListWithThousandsOfQualitiesIsRefusedAtOnce() throws {
        let server = try StubServer(); defer { server.stop() }
        let qualities = (0..<5_000).map { "#EXT-X-STREAM-INF:BANDWIDTH=1\nv\($0).m3u8\n" }.joined()
        serve(Self.packed(head: "#EXTM3U\n", block: qualities, times: 1), on: server)
        let result = open(server.base("/list.m3u8"))
        XCTAssertFalse(result.opened)
        XCTAssertFalse(server.requests.contains { $0.path.contains("/v") }, "every one of the 5,000 lists would be fetched")
    }

    /// The short names in a list stand for long addresses when the list itself has one. What counts is what is kept, not what the list says.
    func testInitSectionsOfAListWithALongAddressCountInFull() throws {
        let server = try StubServer(); defer { server.stop() }
        let folder = "/" + String(repeating: "d", count: 4_000)
        serve(Self.packed(head: "#EXTM3U\n#EXT-X-TARGETDURATION:1\n", block: String(repeating: "#EXT-X-MAP:URI=\"i\"\n", count: 1000), times: 200,
                          tail: "#EXTINF:1,\na.ts\n#EXT-X-ENDLIST"), on: server, at: folder + "/list.m3u8")
        server.route("/start.m3u8") { _, connection in
            connection.send("HTTP/1.1 302 Found\r\nLocation: \(server.base(folder + "/list.m3u8").absoluteString)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            connection.close()
        }
        let result = open(server.base("/start.m3u8"))
        XCTAssertFalse(result.opened)
        XCTAssertTrue(server.requests.contains { $0.path.hasSuffix("/list.m3u8") }, "the long address was never asked for")
        XCTAssertFalse(server.requests.contains { $0.path.hasSuffix(".ts") || $0.path.hasSuffix("/i") }, "200,000 addresses of 4 KB (800 MB) were kept and the list was played")
    }

    /// A live list is loaded again every few seconds, for days if need be: what the list before it held must go, or the stream grows until it is refused.
    func testALiveListKeepsNothingOfTheListsBeforeIt() throws {
        let piece = try Data(contentsOf: Fixtures.make("f1-live.ts", ["-map", "1:a", "-c:a", "aac"], seconds: 1))
        let server = try StubServer(); defer { server.stop() }
        let loads = Loads()
        server.route("/") { request, connection in
            var body = piece
            if request.path == "/live.m3u8" {
                let first = loads.next()
                // Every third list breaks off after its first entries: a failed reload must not keep the list before it either.
                body = Data(("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:\(first)\n" + (first..<first + 3).map { number in
                    String(repeating: "#EXT-X-MAP:URI=\"i.ts?\(String(repeating: "t", count: 400))\"\n", count: 2_000) + "#EXTINF:0.02,\n\(first % 3 == 0 && number == first + 2 ? "no.exe" : "p\(number).ts")\n"
                }.joined()).utf8)
            }
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n")
            connection.send(body)
            connection.close()
        }
        var context: UnsafeMutablePointer<AVFormatContext>?
        XCTAssertEqual(avformat_open_input(&context, server.base("/live.m3u8").absoluteString, nil, nil), 0)
        defer { avformat_close_input(&context) }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        let end = Date().addingTimeInterval(40)
        var early = 0.0
        while loads.count < 80, Date() < end {
            if av_read_frame(context, packet) < 0 { Thread.sleep(forTimeInterval: 0.01) }
            av_packet_unref(packet)
            if early == 0, loads.count >= 20 { early = LibraryDebug.footprintMegabytes() }
        }
        try reelSkipUnless(loads.count >= 80, "too slow a machine: the list was loaded \(loads.count) times")
        // 60 lists with 6,000 init sections of about half a kilobyte each: about 200 MB when they stay.
        XCTAssertLessThan(LibraryDebug.footprintMegabytes() - early, 80, "a live stream grows with every reload")
    }
    private final class Loads: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        var count: Int { lock.withLock { number } }
        func next() -> Int { lock.withLock { number += 1; return number } }
    }

    /// The other side: a whole day in two-second pieces with long signed addresses still opens.
    func testADayLongListWithLongAddressesStillOpens() throws {
        let piece = try Data(contentsOf: Fixtures.make("f1-piece.ts", ["-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"], seconds: 2))
        let server = try StubServer(); defer { server.stop() }
        let address = "a.ts?signature=" + String(repeating: "0123456789abcdef", count: 60)
        serve(Self.packed(head: "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n", block: "#EXTINF:2,\n\(address)\n", times: 43_200, tail: "#EXT-X-ENDLIST"), on: server)
        server.route("/a.ts") { _, connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: \(piece.count)\r\nConnection: close\r\n\r\n")
            connection.send(piece)
            connection.close()
        }
        let result = open(server.base("/list.m3u8"))
        XCTAssertTrue(result.opened, "took \(result.seconds) s")
    }
}
