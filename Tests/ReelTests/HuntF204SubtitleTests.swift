import XCTest
@testable import Reel

/// Lane F204: text pieces that are ranges of one file, with short times (mm:ss.mmm). Loopback only; the pictures are libx264.
final class HuntF204RangeTests: XCTestCase {
    private var server: StubServer!

    override func setUpWithError() throws { server = try StubServer() }
    override func tearDown() { server?.stop() }

    private func short(_ t: Double) -> String { String(format: "%02d:%06.3f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

    /// The server gives exactly the bytes that are asked for.
    private func serve(_ path: String, _ data: Data) {
        server.route(path) { request, conn in
            let asked = (request.headers["range"] ?? "").dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            let from = (asked.first ?? 0) ?? 0, to = min((asked.count > 1 ? asked[1] : nil) ?? data.count - 1, data.count - 1)
            conn.send("HTTP/1.1 206 Partial Content\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(from)-\(to)/\(data.count)\r\nContent-Type: text/vtt\r\nContent-Length: \(to - from + 1)\r\nConnection: close\r\n\r\n")
            conn.send(data[from...to])
            conn.close()
        }
    }

    /// Four lines a piece: none of them may be cut off because their times are written longer than they were.
    func testRangePiecesWithShortTimesKeepEveryLine() throws {
        var whole = Data(), list = CheckB203.head()
        for n in 0..<14 {
            var piece = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00.000\n\n"
            for k in 0..<4 { let at = Double(n) + 0.1 + 0.2 * Double(k); piece += "\(short(at)) --> \(short(at + 0.15))\nLine \(n * 4 + k)\n\n" }
            let data = Data(piece.utf8)
            list += "#EXTINF:1.0,\n#EXT-X-BYTERANGE:\(data.count)@\(whole.count)\nall.vtt\n"
            whole += data
        }
        serve("/all.vtt", whole)
        let url = try CheckB203.serve(server, count: 14, start: 10, subs: list + "#EXT-X-ENDLIST\n")
        let lines = try B203.readAlone(url)
        XCTAssertEqual(lines.keys.sorted(), Array(0..<56), "\(lines.count) of 56 lines")
        for (n, second) in lines { XCTAssertEqual(second, Double(n / 4) + 0.1 + 0.2 * Double(n % 4), accuracy: 0.05, "line \(n)") }
        XCTAssertFalse(server.requests.contains { $0.path == "/all.vtt" && $0.headers["range"] == nil }, "the list's ranges were not used: this test shows nothing")
    }
}
