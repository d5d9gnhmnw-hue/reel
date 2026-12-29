import XCTest
@testable import Reel

/// Lane D204: a live broadcast with subtitle lists of their own, played with Pause and Rewind Live Streams on (as shipped). Loopback only; the pieces are libx264.
/// Line n belongs to the picture stamped 10 + n + 0.1 s.
@MainActor
final class HuntD204SubtitleTests: XCTestCase {
    private var server: StubServer!
    private var models: [PlayerModel] = []
    private let hold = DispatchSemaphore(value: 0)
    private var oldChoice = TimeShiftSettings.shared.choice

    override func setUp() async throws {
        server = try StubServer()
        oldChoice = TimeShiftSettings.shared.choice
        TimeShiftSettings.shared.choice = .five
    }

    override func tearDown() async throws {
        for _ in 0..<50 { hold.signal() }
        models.forEach { $0.shutdown() }
        models = []
        server?.stop()
        TimeShiftSettings.shared.choice = oldChoice
    }

    enum Fault { case none, slow, refused, never }

    /// A broadcast of `count` one-second pieces, `window` in the list. `fault`: what the subtitle list does after the player's opening asked for it once.
    private func broadcast(_ count: Int = 90, window: Int = 6, fault: Fault = .none, languages: [String] = ["en"], jumpAt: Int? = nil) throws -> URL {
        let dir = try CheckB203.pieces(count, start: 10)
        let far = try jumpAt.map { _ in try CheckB203.pieces(count, start: 4000) }
        for n in 0..<count {
            let jumped = jumpAt.map { n >= $0 } ?? false
            let data = try Data(contentsOf: (jumped ? far! : dir).appendingPathComponent(String(format: "p%03d.ts", n)))
            server.route(String(format: "/p%03d.ts", n)) { [unowned server] _, conn in server!.respond(conn, type: "video/mp2t", body: data) }
            for language in languages { CheckB203.text(server, "/\(language)\(n).vtt", B203.text(n, mpegts: jumped ? 360_000_000 : 900_000, local: 0)) }
        }
        let began = Date()
        let hold = hold
        func list(_ name: @escaping (Int) -> String) -> String {
            let last = min(count, window + Int(Date().timeIntervalSince(began))), first = last - window
            var out = CheckB203.head(first, ends: false)
            if let jumpAt, first >= jumpAt { out += "#EXT-X-DISCONTINUITY-SEQUENCE:1\n" }
            for n in first..<last { out += (n == jumpAt ? "#EXT-X-DISCONTINUITY\n" : "") + "#EXTINF:1.0,\n" + name(n) + "\n" }
            return out
        }
        server.route("/v.m3u8") { [unowned server] _, conn in server!.respond(conn, type: "application/vnd.apple.mpegurl", text: list { String(format: "p%03d.ts", $0) }) }
        for language in languages {
            let lock = NSLock()
            nonisolated(unsafe) var asked = 0
            server.route("/\(language).m3u8") { [unowned server] _, conn in
                lock.lock(); asked += 1; let again = asked > 1; lock.unlock()
                switch again ? fault : .none {
                case .slow: _ = hold.wait(timeout: .now() + 10)
                case .refused: conn.send("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); conn.close(); return
                case .never: _ = hold.wait(timeout: .now() + 120); conn.close(); return
                case .none: break
                }
                server!.respond(conn, type: "application/vnd.apple.mpegurl", text: list { "\(language)\($0).vtt" })
            }
        }
        let names = ["en": "English", "de": "Deutsch"]
        let media = languages.map { "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(names[$0]!)\",LANGUAGE=\"\($0)\",DEFAULT=\($0 == "en" ? "YES" : "NO"),AUTOSELECT=YES,URI=\"\($0).m3u8\"\n" }.joined()
        W16.serve(server, "/master.m3u8", "#EXTM3U\n" + media + "#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS=\"avc1.42c00d,mp4a.40.2\",SUBTITLES=\"subs\"\nv.m3u8\n")
        return server.base("/master.m3u8")
    }

    private func play(_ url: URL, subtitles: Bool = true) throws -> (PlayerModel, HybridEngine) {
        let preferences = K6.preferences()
        if !subtitles { preferences.preferredSubtitleLanguage = "off" }
        let model = PlayerModel(preferences: preferences)
        model.volume = 0
        model.open(url, playlist: Playlist.explicit([url]), autoplay: true)
        models.append(model)
        K6.spin(30) { model.isPlaying && !model.embeddedSubtitleTracks.isEmpty }
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        XCTAssertNotNil(engine.demuxer.shift, "no rewind buffer: the test proves nothing")
        if subtitles, model.selectedEmbeddedSubtitleID == nil { model.selectSubtitleTrack(model.embeddedSubtitleTracks[0].id) }
        if !subtitles { XCTAssertNil(model.selectedEmbeddedSubtitleID) }
        return (model, engine)
    }

    private func words(_ model: PlayerModel, _ limit: Double, until: (Set<String>) -> Bool = { _ in false }) -> Set<String> {
        var seen: Set<String> = []
        K6.spin(limit) { seen.formUnion(model.activeCues.compactMap(\.text).filter { !$0.isEmpty }); return until(seen) }
        return seen
    }

    private func asked(_ prefix: String, _ suffix: String) -> Int { server.requests.filter { $0.path.hasPrefix(prefix) && $0.path.hasSuffix(suffix) }.count }

    /// Every line the track holds stands where its picture is.
    private func checkPlaces(_ engine: HybridEngine, shift: (Int) -> Double = { _ in 0 }, file: StaticString = #filePath, line: UInt = #line) {
        var counted = 0
        for cue in engine.embeddedSubtitles?.all ?? [] {
            guard let n = cue.text.flatMap({ Int($0.dropFirst(5)) }) else { continue }
            counted += 1
            XCTAssertEqual(cue.start + engine.demuxer.startOffsetSeconds, 10 + Double(n) + 0.1 + shift(n), accuracy: 0.15, "line \(n)", file: file, line: line)
        }
        XCTAssertGreaterThan(counted, 0, "no lines", file: file, line: line)
    }

    func testLinesOfABroadcastShowWithTheRewindBuffer() throws {
        let (model, engine) = try play(try broadcast())
        let seen = words(model, 25) { $0.count >= 6 }
        XCTAssertGreaterThanOrEqual(seen.count, 6, "\(seen)")
        checkPlaces(engine)
    }

    func testARewindShowsTheLinesLoadedSinceAndNoneFromBefore() throws {
        let (model, engine) = try play(try broadcast(), subtitles: false)
        K6.spin(8)
        XCTAssertEqual(asked("/en", ".vtt"), 0, "subtitles off loads pieces")
        let chosenAt = model.currentTime
        model.selectSubtitleTrack(model.embeddedSubtitleTracks[0].id)
        let live = words(model, 25) { $0.count >= 6 }
        XCTAssertGreaterThanOrEqual(live.count, 6, "\(live)")
        checkPlaces(engine)
        let first = try XCTUnwrap(engine.embeddedSubtitles?.all.compactMap { $0.text?.hasPrefix("Line") == true ? $0.start : nil }.min())
        // Back to what was loaded since it was chosen.
        model.seek(to: first + 1)
        XCTAssertFalse(words(model, 6) { !$0.isEmpty }.isEmpty, "no line after rewinding")
        // Back before it was chosen: no lines, and the picture goes on.
        let start = engine.liveTimeline?.start ?? 0
        XCTAssertLessThan(start + 3, chosenAt, "nothing before the choice is left")
        model.seek(to: start)
        let before = words(model, 3)
        XCTAssertLessThan(model.currentTime, first, "the look went past the first line")
        XCTAssertTrue(before.isEmpty, "\(before)")
        XCTAssertGreaterThan(model.currentTime, start + 1, "the picture stands")
    }

    func testSubtitlesOffLoadsNoneAndOnlyTheChosenLanguageIsLoaded() throws {
        let url = try broadcast(languages: ["en", "de"])
        let (model, _) = try play(url, subtitles: false)
        K6.spin(8)
        XCTAssertEqual(asked("/en", ".vtt") + asked("/de", ".vtt"), 0)
        XCTAssertEqual(asked("/en", ".m3u8"), 1, "only the opening")
        XCTAssertEqual(asked("/de", ".m3u8"), 1, "only the opening")
        let german = try XCTUnwrap(model.embeddedSubtitleTracks.first { $0.title.contains("German") || $0.title.contains("Deutsch") } ?? model.embeddedSubtitleTracks.last)
        model.selectSubtitleTrack(german.id)
        let seen = words(model, 25) { $0.count >= 3 }
        XCTAssertGreaterThanOrEqual(seen.count, 3, "\(model.embeddedSubtitleTracks)")
        XCTAssertGreaterThan(asked("/de", ".vtt"), 0)
        XCTAssertEqual(asked("/en", ".vtt"), 0, "a language nobody asked for")
        // The other language, then off.
        model.selectSubtitleTrack(try XCTUnwrap(model.embeddedSubtitleTracks.first { $0.id != german.id }).id)
        XCTAssertGreaterThanOrEqual(words(model, 25) { $0.count >= 3 }.count, 3)
        model.selectSubtitleTrack(nil)
        K6.spin(3)
        let requests = asked("/", ".vtt")
        XCTAssertTrue(words(model, 5).isEmpty)
        XCTAssertEqual(asked("/", ".vtt"), requests, "loading goes on after subtitles were turned off")
        // And on again.
        model.selectSubtitleTrack(german.id)
        XCTAssertGreaterThanOrEqual(words(model, 25) { $0.count >= 3 }.count, 3)
    }

    /// How far the picture and what is buffered come in `seconds`, and the longest the picture stood.
    private func advance(_ model: PlayerModel, _ engine: HybridEngine, _ seconds: Double) -> (played: Double, buffered: Double, longestStand: Double) {
        let from = model.currentTime, end = engine.liveTimeline?.end ?? 0
        var last = from, since = Date(), longest = 0.0
        K6.spin(seconds) {
            if model.currentTime > last + 0.001 { last = model.currentTime; since = Date() }
            longest = max(longest, -since.timeIntervalSinceNow)
            return false
        }
        return (model.currentTime - from, (engine.liveTimeline?.end ?? 0) - end, longest)
    }

    private func picturesGoOn(_ fault: Fault) throws {
        let (model, engine) = try play(try broadcast(fault: fault))
        K6.spin(3)
        let run = advance(model, engine, 20)
        print("D204 \(fault): played \(run.played) s, buffered \(run.buffered) s, longest stand \(run.longestStand) s, subtitle list asked \(asked("/en", ".m3u8")) times")
        XCTAssertGreaterThan(run.played, 17, "the picture")
        XCTAssertGreaterThan(run.buffered, 17, "what is read")
        XCTAssertLessThan(run.longestStand, 1)
        XCTAssertGreaterThan(asked("/en", ".m3u8"), 1, "the subtitles were not asked for: the test proves nothing")
    }

    func testASubtitleListThatAnswersLateStopsNoPicture() throws { try picturesGoOn(.slow) }
    func testASubtitleListThatSaysNoStopsNoPicture() throws { try picturesGoOn(.refused) }
    func testASubtitleListThatNeverAnswersStopsNoPictureAndCloses() throws {
        try picturesGoOn(.never)
        let began = Date()
        models.forEach { $0.shutdown() }
        XCTAssertLessThan(-began.timeIntervalSinceNow, 1.5, "closing waits for the subtitle server")
    }

    /// The broadcast's clock jumps (an ad splice): lines stay with their pictures.
    func testLinesAfterAJumpOfTheClock() throws {
        let (model, engine) = try play(try broadcast(jumpAt: 16))
        let seen = words(model, 45) { $0.contains("Line 22") }
        XCTAssertTrue(seen.contains("Line 22"), "\(seen)")
        // On the running clock the piece after the jump follows the one before it, give or take what the join leaves.
        for cue in engine.embeddedSubtitles?.all ?? [] {
            guard let n = cue.text.flatMap({ Int($0.dropFirst(5)) }), n >= 16 else { continue }
            XCTAssertEqual(cue.start + engine.demuxer.startOffsetSeconds, 10 + Double(n) + 0.1, accuracy: 0.6, "line \(n)")
        }
    }
}
