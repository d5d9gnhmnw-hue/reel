import XCTest
@testable import Reel

/// The check of lane LS208: what its own tests left out. (Films and made servers: HuntLS208Support.swift, HuntLS208Tests.swift.)
@MainActor
final class HuntLS208CheckTests: XCTestCase {
    override func setUp() async throws { NetworkSettings.shared.cacheMode = .normal; TimeShiftSettings.shared.choice = .five }
    override func tearDown() async throws { NetworkSettings.shared.cacheMode = .normal; TimeShiftSettings.shared.choice = .five }

    /// Low latency, and a list with pieces of five seconds whose server had stopped once: the piece that comes then is played. Skipping to half a second before
    /// its end left nothing to play until the next piece, which was skipped in the same way, and so on for ever (7 % of the sound in half a minute).
    func testLowLatencyDoesNotSkipEveryPieceOfAList() throws {
        NetworkSettings.shared.cacheMode = .lowLatency
        let s = try LV208.HLS(LS208.show(60, long: 5), window: 4, lead: 1, trouble: [LV208.Trouble(from: 1, long: 2, kind: .stands)])
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        XCTAssertTrue(r.watch(20) { r.room.hybrid?.isWaitingForSource == true }, "it never waited")
        XCTAssertTrue(r.watch(20) { r.room.hybrid?.isWaitingForSource == false }, "no second piece")
        let at = r.now
        r.watch(4)
        XCTAssertGreaterThan(r.sound(at + 1, at + 3.8), 0.9, "after the wait the clock went to \(r.model.currentTime), \(r.model.secondsBehindLive) s behind")
    }

    /// Two seconds of silence, and four seconds of the broadcast that never come: "s ahead" in the statistics is what there is to play, not that and the four seconds.
    func testTheStatisticsSayHowMuchThereIsAfterAHole() throws {
        let film = try LS208.film()
        let pieces = (0..<4).map { LV208.Piece(film: film, at: $0, long: 1) } + (8..<50).map { LV208.Piece(film: film, at: $0, long: 1) }
        let s = try LV208.Pipe.film(pieces, trouble: [LV208.Trouble(from: 3, long: 2, kind: .stands)])
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        XCTAssertTrue(r.watch(20) { r.model.currentTime > 5.5 }, "it does not go on")
        let row = r.model.networkStatisticsRows.first { $0.0 == "Net buffer" }?.1 ?? ""
        let ahead = try XCTUnwrap(row.components(separatedBy: " · ").first { $0.hasSuffix("s ahead") }.flatMap { Double($0.dropLast(8)) }, row)
        XCTAssertEqual(ahead, r.model.secondsBehindLive, accuracy: 1.5, "“\(row)”")
    }

    /// A station that is not kept for rewinding (the setting is Off) is waited for, too.
    func testAStationWithoutTheRewindBufferPlaysOnAfterAStop() throws {
        TimeShiftSettings.shared.choice = .off
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: LV208.folder, withIntermediateDirectories: true)
        let mp3 = LV208.folder.appendingPathComponent("check-radio.mp3")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=30", "-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", "-id3v2_version", "0", "-y", mp3.path])
        let all = try Data(contentsOf: mp3)
        let radio = try LV208.Pipe(path: "/radio", type: "audio/mpeg", head: "icy-name: Made Radio\r\n", burst: 1, trouble: [LV208.Trouble(from: 2, long: 3, kind: .stands)]) { from, to in
            all[min(all.count, Int(from * 16_000))..<min(all.count, Int(to * 16_000))]
        }
        defer { radio.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(radio.url)
        XCTAssertNil(r.model.liveTimeline)
        r.watch(max(0, 9.5 - r.now))
        XCTAssertGreaterThan(r.sound(7.5, 9.5), 0.9, "the sound is back")
    }

    /// The broadcast is over while the clock waits for more of it: that is its end, and no wait without one.
    func testTheEndOfABroadcastThatComesDuringAWait() throws {
        let s = try LV208.HLS(LS208.show(4, long: 2), window: 6, lead: 2)
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        XCTAssertTrue(r.watch(20) { r.room.hybrid?.isWaitingForSource == true }, "it never waited")
        r.watch(0.5)
        XCTAssertFalse(r.model.reachedEnd)
        s.ends = true
        XCTAssertTrue(r.watch(20) { r.model.reachedEnd }, "no end; \(r.model.status), waiting \(r.room.hybrid?.isWaitingForSource ?? false)")
        XCTAssertGreaterThan(r.model.currentTime, 3.8)
    }

    /// A web camera sends one JPEG after another without a word about when each belongs; FFmpeg takes 25 a second for granted. One with ten a second is always
    /// "late" by that count, and must be shown as it comes: waited for, it stood for six seconds and then ran for three at two and a half times its speed.
    func testAWebCameraThatSendsOnlyPicturesIsNotWaitedFor() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        try FileManager.default.createDirectory(at: LV208.folder, withIntermediateDirectories: true)
        let folder = LV208.folder.appendingPathComponent("check-camera", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=2", "-pix_fmt", "yuvj420p", "-q:v", "5", "-y", folder.appendingPathComponent("p%02d.jpg").path])
        let pictures = try (1...20).map { try Data(contentsOf: folder.appendingPathComponent(String(format: "p%02d.jpg", $0))) }
        let camera = try StubServer()
        defer { camera.stop() }
        camera.route("/video") { _, conn in
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            let began = LV208.now
            for n in 0..<600 {
                usleep(useconds_t(max(0, Double(n) / 10 - (LV208.now - began)) * 1e6))
                let p = pictures[n % 20]
                guard conn.send(Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(p.count)\r\n\r\n".utf8) + p + Data("\r\n".utf8)) else { break }
            }
            conn.close()
        }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(camera.base("/video"))
        XCTAssertEqual(r.model.liveTimeline?.kind, .timeShift)
        r.watch(max(0, 5 - r.now))
        XCTAssertEqual(r.model.status, .ready)
        XCTAssertEqual(r.room.hybrid?.sourceWaits.count, 0, "the clock waited \(r.room.hybrid?.sourceWaits.seconds ?? 0) s for a camera that never stopped")
        XCTAssertGreaterThan(r.ear.pictures.filter { $0.host - r.zero > 1 }.count, 25, "pictures of four seconds")
    }
}
