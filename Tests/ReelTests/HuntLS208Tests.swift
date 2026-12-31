import CFFmpeg
import XCTest
@testable import Reel

/// Lane LS208: live sources. Made broadcasts from 127.0.0.1 (HuntLS208Support.swift), with small films made here by a software encoder.
enum LS208 {
    /// A minute in pieces of a second (320x180, 25 a second, a key picture every second, a tone).
    static func film() throws -> LV208.Film {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = LV208.folder.appendingPathComponent("film", isDirectory: true)
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("done").path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=60", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=60",
                           "-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p", "-ac", "2", "-c:a", "aac",
                           "-f", "hls", "-hls_time", "1", "-hls_list_size", "0", "-hls_segment_filename", folder.appendingPathComponent("s%04d.ts").path, "-y", folder.appendingPathComponent("list.m3u8").path])
            try Data().write(to: folder.appendingPathComponent("done"))
        }
        let made = LV208.Film("film", seconds: 60, first: 0)
        XCTAssertFalse(made.second(0).isEmpty, "no film")
        return made
    }
    static func show(_ seconds: Int, long: Int) throws -> [LV208.Piece] {
        let film = try film()
        return stride(from: 0, to: seconds, by: long).map { LV208.Piece(film: film, at: $0 % 60, long: long, clock: Double($0 / 60 * 60)) }
    }
}

@MainActor
final class HuntLS208LiveTests: XCTestCase {
    override func setUp() async throws { NetworkSettings.shared.cacheMode = .normal }
    override func tearDown() async throws { NetworkSettings.shared.cacheMode = .normal }

    private func behind(_ r: LV208Room) -> Double { r.model.liveTimeline.map { $0.behind(r.model.engine?.currentTime ?? 0) } ?? .infinity }

    /// The server stands for three seconds and goes on where it was: sound and picture come back, the viewer is that much behind, and one press is live again.
    func testAfterAStandOfTheServerItPlaysOn() throws {
        let s = try LV208.Pipe.film(LS208.show(60, long: 1), trouble: [LV208.Trouble(from: 3, long: 3, kind: .stands)])
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        r.watch(max(0, 9.5 - r.now))
        XCTAssertGreaterThan(r.sound(8, 9.5), 0.9, "the sound is back")
        XCTAssertGreaterThan(r.punctual(8, 9.5), 20, "pictures in time")
        XCTAssertEqual(r.room.hybrid?.sourceWaits.count, 1, "the clock waited once")
    }

    /// What came all at once after a stop: an ordinary broadcast is then behind (and Go to Live brings it back), one opened for low latency skips it.
    private func jam(_ mode: NetworkCacheMode) throws -> (behind: Double, after: Double) {
        NetworkSettings.shared.cacheMode = mode
        let s = try LV208.Pipe.film(LS208.show(60, long: 1), trouble: [LV208.Trouble(from: 3, long: 4, kind: .jams)])
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        r.watch(max(0, 9 - r.now))
        XCTAssertGreaterThan(r.sound(8, 9), 0.9, "it does not play")
        let was = behind(r)
        r.model.goToLive()
        r.watch(2)
        return (was, behind(r))
    }
    func testAnOrdinaryBroadcastIsBehindAfterAStopAndGoToLiveBringsItBack() throws {
        let n = try jam(.normal)
        XCTAssertGreaterThan(n.behind, 2.5)
        XCTAssertLessThan(n.after, 1.5)
    }
    func testLowLatencySkipsWhatCameAllAtOnce() throws {
        XCTAssertLessThan(try jam(.lowLatency).behind, 2.2)
    }

    /// Watched from behind at 1.5x: at the newest picture the speed goes back to 1x, and the sound stays.
    func testCatchingUpEndsAtNormalSpeed() throws {
        let s = try LV208.Pipe.film(LS208.show(60, long: 1))
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        r.watch(max(0, 4 - r.now))
        r.model.seek(by: -2.5)
        r.watch(0.5)
        r.model.rate = 1.5
        XCTAssertTrue(r.watch(8) { r.model.rate == 1 }, "still at \(r.model.rate)x, \(behind(r)) s behind")
        let at = r.now
        r.watch(2.5)
        XCTAssertGreaterThan(r.sound(at + 0.5, at + 2.5), 0.9)
    }

    /// A list with pieces of two seconds: Go to Live lands as far before the end as the next piece takes, so nothing stands after it.
    func testGoToLiveInAListDoesNotStandAgain() throws {
        let s = try LV208.HLS(LS208.show(60, long: 2), window: 4, lead: 4)
        defer { s.stop() }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(s.url)
        r.watch(max(0, 6.5 - r.now))
        let waits = r.room.hybrid?.sourceWaits.count ?? 0
        r.model.goToLive()
        r.watch(5)
        XCTAssertEqual(r.room.hybrid?.sourceWaits.count, waits, "it stood again after Go to Live")
        XCTAssertGreaterThan(r.sound(r.now - 3.5, r.now), 0.9)
        XCTAssertTrue(r.model.isAtLiveEdge, "\(behind(r)) s behind")
    }

    /// A broadcast that has played is tried fourteen times; a server that says no, five times as before.
    private func triesShown(_ away: H8C.Way) throws -> String {
        NetworkSettings.shared.cacheMode = .lowLatency
        let server = try StubServer()
        defer { server.stop() }
        let gone = StubServer.Box(false)
        let film = try LS208.show(60, long: 1).map(\.data)
        server.route("/live.ts") { _, conn in
            if gone.value { H8C.fail(away, conn); return }
            guard conn.send("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n") else { conn.close(); return }
            for (n, second) in film.enumerated() {
                if gone.value || !conn.send(second) { break }
                if n > 1 { Thread.sleep(forTimeInterval: 0.5) }
            }
            conn.drop()
        }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(server.base("/live.ts"))
        r.watch(1.5)
        gone.value = true
        r.watch(25) { r.model.hud?.text?.hasPrefix("Reconnecting") == true }
        return r.model.hud?.text ?? "nothing shown, \(r.model.status)"
    }
    func testALostBroadcastIsTriedFourteenTimes() throws {
        XCTAssertEqual(try triesShown(.busy), "Reconnecting… (try 1 of 14)")
    }
    func testABroadcastThatIsForbiddenIsTriedFiveTimesAsBefore() throws {
        XCTAssertEqual(try triesShown(.forbidden), "Reconnecting… (try 1 of 5)")
    }
}

/// The rules on their own.
final class HuntLS208RuleTests: XCTestCase {
    func testTheRetrySchedules() {
        XCTAssertEqual(ReconnectPolicy.standard.maxAttempts, 5)
        let waits = (1...20).compactMap { ReconnectPolicy.broadcast.delay(beforeAttempt: $0) }
        XCTAssertEqual(waits.count, 14)
        XCTAssertEqual(waits.reduce(0, +), 165, accuracy: 0.5)
    }

    /// What was never sent during a silence is closed up; a hole without a silence stays, and so does the slow step of a camera with a picture every two seconds.
    func testTheTimelineClosesUpOnlyWhatWasNotSent() {
        func run(_ stamps: [(at: Double, afterWait: Bool)]) -> [Double] {
            var line = TimelineContinuity()
            return stamps.map { stamp in
                var packet = av_packet_alloc()!
                defer { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }
                packet.pointee.pts = Int64(stamp.at * 90_000); packet.pointee.dts = packet.pointee.pts
                line.apply(packet, timeBase: AVRational(num: 1, den: 90_000), leads: true, afterWait: stamp.afterWait)
                return Double(packet.pointee.dts) / 90_000
            }
        }
        XCTAssertEqual(run([(10, false), (10.04, false), (15, true), (15.04, false)])[3], 10.1, accuracy: 0.01)
        XCTAssertEqual(run([(10, false), (10.04, false), (15, false)])[2], 15, accuracy: 0.001)
        XCTAssertEqual(run([(10, false), (12, true), (14, true), (16, true)]), [10, 12, 14, 16])
        XCTAssertEqual(run([(10, false), (10.04, false), (10.9, true)])[2], 10.9, accuracy: 0.001)
    }

    func testTheEdgeOfAListIsAWholePieceWide() {
        var t = LiveTimeline(kind: .timeShift, start: 0, end: 100)
        XCTAssertFalse(t.isAtEdge(92))
        t.piece = 6
        XCTAssertTrue(t.isAtEdge(92))
        XCTAssertFalse(t.isAtEdge(89))
    }

    func testACommaBeforeQuotesStaysInTheName() {
        func title(_ line: String) -> String? { PlaylistFile.lastCommaOutsideQuotes(in: line).map { String(line[line.index(after: $0)...]) } }
        XCTAssertEqual(title(#"-1 tvg-id="a" group-title="News, more",Kanal 1, "news""#), #"Kanal 1, "news""#)
        XCTAssertEqual(title(#"-1,Kanal 1, "news""#), #"Kanal 1, "news""#)
        XCTAssertEqual(title(#"-1 group-title="a,b",Name"#), "Name")
        XCTAssertEqual(title(#"-1 tvg-name=a,b tvg-id="x",Name"#), "Name")
    }
}

/// A file whose writer rests longer than Reel waits, and goes on.
@MainActor
final class HuntLS208GrowingTests: XCTestCase {
    private var quiet = 0.0
    override func setUp() async throws { quiet = GrowthFollower.quietSeconds; GrowthFollower.quietSeconds = 1.5 }
    override func tearDown() async throws { GrowthFollower.quietSeconds = quiet }

    private func atTheEnd(thenGrows: Bool) throws {
        let pieces = try LS208.show(20, long: 1).map(\.data)
        let file = Fixtures.dir.appendingPathComponent("ls208-growing-\(thenGrows).ts")
        try pieces[..<3].reduce(Data(), +).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        @Sendable func write(_ seconds: Range<Int>, every: Double) {
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            for n in seconds { Thread.sleep(forTimeInterval: every); try? handle.write(contentsOf: pieces[n]) }
        }
        Thread.detachNewThread { write(3..<7, every: 0.35) }
        let r = LV208Room(eyes: false)
        defer { r.end() }
        r.open(file)
        XCTAssertTrue(r.watch(20) { r.model.reachedEnd }, "no end")
        let end = r.model.currentTime
        XCTAssertGreaterThan(end, 5.5, "the growth was not followed")
        if thenGrows { write(7..<12, every: 0) }
        r.watch(1)
        r.model.togglePlayPause()
        r.watch(1.5)
        if thenGrows {
            XCTAssertGreaterThan(r.model.currentTime, end + 0.5, "it goes on from the place")
        } else {
            XCTAssertLessThan(r.model.currentTime, end - 3, "a finished file starts again")
        }
    }
    func testPlayAtTheEndOfAFileThatHasGrownGoesOn() throws { try atTheEnd(thenGrows: true) }
    func testPlayAtTheEndOfAFinishedFileStartsAgain() throws { try atTheEnd(thenGrows: false) }
}

/// What a recording has on the drive while it runs.
final class HuntLS208RecordingTests: XCTestCase {
    func testARadioRecordingIsWrittenEveryTwoSeconds() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = Fixtures.dir.appendingPathComponent("ls208-rec-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mp3 = folder.appendingPathComponent("radio.mp3")
        try X5.ffmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=30", "-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k", "-write_xing", "0", "-id3v2_version", "0", "-y", mp3.path])
        let all = try Data(contentsOf: mp3)
        let radio = try LV208.Pipe(path: "/radio", type: "audio/mpeg", burst: 1) { from, to in all[min(all.count, Int(from * 16_000))..<min(all.count, Int(to * 16_000))] }
        defer { radio.stop() }
        let recorder = LiveRecorder(source: radio.url, folder: folder, baseName: "radio")
        recorder.start()
        defer { _ = recorder.stop() }
        // Five seconds of the station have come; all but the last two or three belong on the drive.
        let deadline = Date().addingTimeInterval(15)
        while radio.sent < 5.5, Date() < deadline { usleep(50_000) }
        let url = try XCTUnwrap(recorder.outputURL)
        let bytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(bytes, 40_000, "after \(radio.sent) s of a 128 kb/s station")
    }
}
