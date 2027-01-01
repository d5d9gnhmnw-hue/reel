import CFFmpeg
import XCTest
@testable import Reel

/// A jump in a recording (MPEG-TS has no index: Reel looks for the key picture itself) on a line that answers slowly: it landed at the start of the
/// film when the looking took longer than three seconds (found by a full run of 2.0.10 on a busy Mac, Jan 1 2027).
final class HuntTS210Tests: XCTestCase {
    private var servers: [K207CheckServer] = []
    override func tearDown() { servers.forEach { $0.stop() }; servers = []; super.tearDown() }

    private func serve(_ data: Data, _ change: (inout K207CheckServer.Way) -> Void) throws -> K207CheckServer {
        let s = try K207CheckServer(data, seed: 5, change)
        servers.append(s)
        return s
    }

    /// The first picture after a jump to `seconds` that is a key picture, in seconds of the film.
    private func landing(_ d: Demuxer, _ seconds: Double) throws -> (at: Double, took: Double) {
        let began = Date()
        try d.seek(to: seconds)
        let took = -began.timeIntervalSinceNow
        for _ in 0..<5000 {
            guard case .packet(let p) = d.readPacket() else { break }
            guard p.streamIndex == 0 else { continue }
            XCTAssertTrue(p.isKeyframe, "the first picture after the jump to \(seconds) is no key picture")
            return (Double(p.pointer.pointee.pts) / 90_000 - d.startOffsetSeconds, took)
        }
        return (-1, took)
    }

    func testAJumpOnASlowLineDoesNotGoBackToTheStart() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        // A key picture every two seconds, as in a broadcast.
        let file = try Fixtures.make("ts210-slow.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-r", "25", "-c:a", "aac"], seconds: 120)
        let data = try Data(contentsOf: file)
        let local = try Demuxer(url: file)
        for keeps in [true, false] {
            let s = try serve(data) { $0.rtt = 0.6 }
            let d = try Demuxer(url: s.url, keeps: keeps)
            for seconds in [61.9, 100.3, 33.1] {
                let here = try landing(local, seconds), there = try landing(d, seconds)
                print("TS210 keeps \(keeps) to \(seconds): from disk \(here), slow line \(there), requests \(s.asked.count)")
                XCTAssertGreaterThan(there.at, seconds - 10, "the jump to \(seconds) went back to \(there.at)")
                XCTAssertLessThan(there.at, seconds + 2.1, "the jump to \(seconds) went on to \(there.at)")
            }
        }
    }

    /// A line so slow that the time is up before the key picture is found: on from the place it got to, not back to the start.
    func testWhenTheTimeIsUpItGoesOnFromThere() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let file = try Fixtures.make("ts210-rare.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "250", "-r", "25", "-c:a", "aac"], seconds: 120)
        let s = try serve(try Data(contentsOf: file)) { $0.rtt = 2.2 }
        let d = try Demuxer(url: s.url, keeps: true), there = try landing(d, 78.5)
        print("TS210 very slow line to 78.5: \(there), requests \(s.asked.count)")
        XCTAssertGreaterThan(there.at, 59, "went back to \(there.at)")
        XCTAssertLessThan(there.at, 88.6, "went on to \(there.at)")
    }

    /// A film with one key picture, its first: there the start is right, and it still goes there.
    func testAFilmWithOneKeyPictureStillStartsAtItsBeginning() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let file = try Fixtures.make("ts210-one.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "9999", "-keyint_min", "9999", "-sc_threshold", "0", "-r", "25", "-c:a", "aac"], seconds: 60)
        for url in [file, try serve(try Data(contentsOf: file)) { _ in }.url] {
            let there = try landing(try Demuxer(url: url), 41.5)
            XCTAssertEqual(there.at, 0, accuracy: 0.1, "\(url.isFileURL ? "disk" : "server")")
        }
    }

    /// In the window: the film goes on near the place that was jumped to, and the clock with it.
    @MainActor
    func testTheWindowGoesOnAtThePlace() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let file = try Fixtures.make("ts210-slow.ts", ["-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-r", "25", "-c:a", "aac"], seconds: 120)
        let s = try serve(try Data(contentsOf: file)) { $0.rtt = 0.6 }
        let m = PlayerModel(preferences: K6.preferences()); m.volume = 0
        defer { m.shutdown() }
        m.open(s.url, playlist: Playlist.explicit([s.url]), autoplay: true)
        K6.spin(40) { m.isPlaying && m.currentTime > 0.5 }
        try reelSkipUnless(m.isPlaying, "the film did not start")
        for seconds in [100.3, 61.9] {
            m.seek(to: seconds)
            let began = Date()
            K6.spin(30) { m.isPlaying && m.currentTime > seconds + 0.4 && m.currentTime < seconds + 8 }
            print("TS210 window to \(seconds): at \(m.currentTime) after \(-began.timeIntervalSinceNow) s, \(m.status)")
            XCTAssertEqual(m.currentTime, seconds + 1, accuracy: 7.5)
        }
    }
}
