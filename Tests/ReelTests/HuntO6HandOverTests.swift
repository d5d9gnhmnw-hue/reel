import XCTest
@testable import Reel

/// Lane O6: a drive that falls asleep between two songs makes no gap: the next song is open already, and nobody waits for its drive.
@MainActor
final class HuntO6HandOverTests: HuntM1Case {
    private func assertNoWait(crossfade: Double) async throws {
        let drive = try SleepingDrive(asleep: false)
        defer { drive.wake(); SleepingDrive.noMore() }
        handOver(gapless: true, crossfade: crossfade)
        let songs = try ["o6-a.flac", "o6-b.flac"].map { name in
            let song = drive.folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: tone(name, seconds: 6), to: song)
            return SystemAddress.of(song.path)
        }
        let model = makeModel(); defer { model.shutdown() }
        await play(songs, in: model)
        await spin(10) { model.music.gapless.prepared != nil }
        let queued = try XCTUnwrap(model.music.gapless.prepared?.engine)
        drive.fallAsleep()
        var longest = 0.0, last = Date(), waited = false
        await spin(12) {
            longest = max(longest, Date().timeIntervalSince(last)); last = Date()
            if model.driveWait != nil { waited = true }
            return model.url == songs[1] && model.status == .ready
        }
        XCTAssertEqual(model.url, songs[1])
        XCTAssertTrue(model.engine === queued, "taken over, not opened again")
        XCTAssertFalse(waited, "the window went to its opening state between two songs")
        XCTAssertLessThan(longest, 0.6, "the main thread waited for the drive")
        XCTAssertEqual(drive.askedOnMain, 0)
        await spin(5) { model.currentTime > 1 }
        XCTAssertGreaterThan(model.currentTime, 1)
    }

    func testAGaplessJoin() async throws { try await assertNoWait(crossfade: 0) }
    func testACrossfade() async throws { try await assertNoWait(crossfade: 2) }
}
