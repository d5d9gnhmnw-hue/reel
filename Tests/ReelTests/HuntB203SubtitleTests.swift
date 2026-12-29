import XCTest
@testable import Reel

/// Lane B203: WebVTT in pieces of its own: its time map (X-TIMESTAMP-MAP), and a track read on its own. Loopback only; the pieces are libx264.
@MainActor
final class HuntB203SubtitleTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []

    override func setUp() async throws { server = try StubServer() }
    override func tearDown() async throws {
        models.forEach { $0.shutdown() }
        models = []
        server?.stop()
    }

    private static let wrap = 8_589_934_592.0 / 90_000

    private func check(_ at: [Int: Double], _ lines: Range<Int>, shift: Double = 0, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(at.keys.sorted(), Array(lines), "\(what): lines", file: file, line: line)
        for (n, second) in at { XCTAssertEqual(second, Double(n) + 0.1 + shift, accuracy: 0.15, "\(what): line \(n)", file: file, line: line) }
    }

    private func readAlone(start: Double, mpegts: Int?, local: Double = 0) throws -> [Int: Double] {
        server.stop()
        server = try StubServer()
        return try B203.readAlone(try B203.serve(server, start: start, mpegts: mpegts, local: local))
    }

    // MARK: The time map

    /// As Apple's tools make them: pictures from 10 s.
    func testAStreamThatStartsAtTenSecondsHasItsLinesInTime() throws {
        check(try readAlone(start: 10, mpegts: 900_000), 0..<14, "900000")
    }

    func testTheUsualOffsetOf126000() throws { check(try readAlone(start: 1.4, mpegts: 126_000), 0..<14, "126000") }

    func testAMapWhoseLocalTimeIsNotZero() throws { check(try readAlone(start: 10, mpegts: 900_000, local: 5), 0..<14, "LOCAL 5") }

    func testAStreamThatStartsAtZeroStaysAsItWas() throws { check(try readAlone(start: 0, mpegts: 0), 0..<14, "0") }

    /// Without a map nothing is moved: as before, the pictures' own start is taken off the cue times.
    func testAListWithoutAMapStaysAsItWas() throws { check(try readAlone(start: 1.4, mpegts: nil).filter { $0.key > 1 }, 2..<14, shift: -1.4, "no map") }

    /// The 33-bit clock of the pictures turns over 0.7 s into the film. FFmpeg then counts the pictures of a web film from 0.7 s before zero, and the
    /// lines have to be on the same clock.
    func testAClockThatTurnsOver() throws {
        let start = Self.wrap.rounded(.down), before = Self.wrap - start
        let at = try readAlone(start: start, mpegts: Int(start * 90_000))
        check(at.filter { $0.key > 0 }, 1..<14, shift: -before, "wrap")
    }

    /// A broadcast joined near its end: its clock starts where it was joined.
    func testABroadcastHasItsLinesByTheClockOfItsPictures() throws {
        let url = try B203.serve(server, start: 10, mpegts: 900_000, live: true)
        let demuxer = try Demuxer(url: url, sharesNetworkSession: false)
        let index = try XCTUnwrap(demuxer.info.subtitleStreams.first?.index)
        demuxer.setActiveStreams([index, try XCTUnwrap(demuxer.info.primaryVideo?.index)])
        let start = demuxer.startOffsetSeconds, began = Date()
        var checked = 0
        while checked < 2, Date().timeIntervalSince(began) < 20 {
            guard case .packet(let packet) = demuxer.readPacket() else { break }
            guard packet.streamIndex == index else { continue }
            let clock = try XCTUnwrap(FFmpeg.seconds(packet.pts, demuxer.timeBase(index)))
            XCTAssertGreaterThan(start, 11, "not joined near the end: the test shows nothing")
            XCTAssertEqual(clock - 10, (clock - 10).rounded(.down) + 0.1, accuracy: 0.05)
            XCTAssertLessThan(abs(clock - start), 6, "the line is nowhere near the pictures")
            checked += 1
        }
        XCTAssertEqual(checked, 2, "no lines")
    }

    /// Line ends of two characters, a byte order mark, short times and settings behind them; and nothing changes where nothing is to move.
    func testTheMapOfFilesWrittenOtherWays() throws {
        let text = "\u{FEFF}WEBVTT\r\nX-TIMESTAMP-MAP=LOCAL:00:00.000,MPEGTS:900000\r\n\r\nNOTE a --> b\r\n\r\n1\r\n00:01.500 --> 00:02.000 line:0 align:start\r\nat 12:30 --> go\r\n"
        let moved = String(decoding: try XCTUnwrap(WebVTTTimeMap.apply(to: Data(text.utf8), clockStart: 9.98)), as: UTF8.self)
        // (The byte order mark is not kept; nobody needs it.)
        XCTAssertEqual(moved, text.dropFirst().replacingOccurrences(of: "00:01.500 --> 00:02.000", with: "00:00:11.500 --> 00:00:12.000"))
        XCTAssertNil(WebVTTTimeMap.apply(to: Data("WEBVTT\n\n00:01.000 --> 00:02.000\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n".utf8), clockStart: 10), "a line of the text is no map")
        XCTAssertNil(WebVTTTimeMap.apply(to: Data("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n00:01.000 --> 00:02.000\nx\n".utf8), clockStart: 0))
        XCTAssertNil(WebVTTTimeMap.apply(to: Data("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:soon,LOCAL:later\n\n".utf8), clockStart: 0))
    }

    // MARK: In the player

    private func shown(_ url: URL, jumpTo place: Double? = nil, until: Double) -> [String: Double] {
        let model = H8K.player([url])
        models.append(model)
        K6.spin(20) { model.isPlaying && !model.embeddedSubtitleTracks.isEmpty }
        if let id = model.embeddedSubtitleTracks.first?.id, model.selectedEmbeddedSubtitleID == nil { model.selectSubtitleTrack(id) }
        if let place { model.seek(to: place) }
        var shown: [String: Double] = [:]
        K6.spin(25) {
            for cue in model.activeCues { if let text = cue.text, shown[text] == nil { shown[text] = model.currentTime } }
            return model.currentTime > until
        }
        return shown
    }

    func testThePlayerShowsTheLinesOfATenSecondStreamInTime() throws {
        let shown = shown(try B203.serve(server, start: 10, mpegts: 900_000), until: 5)
        for n in 0..<4 { XCTAssertEqual(try XCTUnwrap(shown["Line \(n)"], "line \(n) of \(shown)"), Double(n) + 0.1, accuracy: 0.4, "line \(n)") }
    }

    /// Jumped into the middle: the lines of that place come at once, not ten seconds later.
    func testATenSecondStreamHasItsLinesAtOnceAfterAJump() throws {
        let shown = shown(try B203.serve(server, start: 10, mpegts: 900_000), jumpTo: 7, until: 11.5)
        for n in 8..<11 { XCTAssertEqual(try XCTUnwrap(shown["Line \(n)"], "line \(n) of \(shown)"), Double(n) + 0.1, accuracy: 0.4, "line \(n)") }
    }
}
