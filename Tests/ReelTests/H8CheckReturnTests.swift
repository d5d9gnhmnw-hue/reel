import AppKit
import XCTest
@testable import Reel

/// Findings 3 and 4: the film's drive drops off and is back; what Try Again does. (The notice that a disk was mounted is given by hand, see H8Disk.tell.)
@MainActor
final class H8CheckReturnTests: Hunt8ACase {
    override func tearDown() async throws {
        H8BadRead.left = 0
        H8Disk.tells = true
        try await super.tearDown()
    }

    private func playing(_ ext: String, label: String, to seconds: Double = 12, length: Double = 90, resume: Bool = true) async throws -> (model: PlayerModel, film: URL) {
        disk = try H8Disk(label: label)
        let film = try disk.put(try clip(ext, seconds: length), as: "film.\(ext)")
        let model = model { $0.resumePlayback = resume }
        model.open(film)
        await wait(25) { model.status == .ready && model.currentTime > seconds }
        try reelSkipUnless(model.currentTime > seconds, "the film did not start")
        return (model, film)
    }

    /// Paused, the drive was away for some seconds and is back; then Play is pressed. The film goes on, the loop is kept.
    private func pausedPulledAndBack(_ ext: String) async throws {
        let (model, _) = try await playing(ext, label: "rp\(ext)")
        let disk = disk!
        model.setLoopStart()
        let loop = model.abLoop.a
        model.togglePlayPause()
        await wait(1)
        let place = model.currentTime
        await off { disk.pull() }
        await wait(3)
        await off { disk.plug() }
        await wait(3)
        if !model.isPlaying, !isFailed(model) { model.togglePlayPause() }
        await wait(30) { model.status == .ready && model.isPlaying && model.currentTime > place + 15 }
        say("CHECK 3 \(ext) paused at \(String(format: "%.1f", place)), pulled and back, Play; loop start \(model.abLoop.a ?? -1)", model)
        XCTAssertFalse(isFailed(model), "the card stands although the file is there")
        XCTAssertGreaterThan(model.currentTime, place + 10)
        XCTAssertEqual(model.abLoop.a, loop, "the loop is lost")
    }
    func testPausedPulledAndBackMKV() async throws { try await pausedPulledAndBack("mkv") }
    func testPausedPulledAndBackMP4() async throws { try await pausedPulledAndBack("mp4") }

    /// It drops off for a moment while the film plays.
    private func playingPulledAndBack(_ ext: String) async throws {
        let (model, _) = try await playing(ext, label: "rq\(ext)", to: 7)
        let disk = disk!
        await off { disk.pull(); disk.plug() }
        let place = model.currentTime
        await wait(40) { model.isPlaying && model.currentTime > place + 25 }
        say("CHECK 3 \(ext) playing at \(String(format: "%.1f", place)), pulled and back at once", model)
        XCTAssertFalse(isFailed(model), "the card stands although the file is there")
        XCTAssertGreaterThan(model.currentTime, place + 20)
    }
    func testPlayingPulledAndBackMKV() async throws { try await playingPulledAndBack("mkv") }
    func testPlayingPulledAndBackMP4() async throws { try await playingPulledAndBack("mp4") }

    /// Paused, the Mac sleeps, the disk is back only some seconds after the wake. The film stands where it stood, and one press plays it.
    func testTheDriveComesBackAfterTheWake() async throws {
        let (model, _) = try await playing("mkv", label: "rw")
        let disk = disk!
        model.setLoopStart()
        let loop = model.abLoop.a
        model.togglePlayPause()
        await wait(1)
        let place = model.currentTime
        model.systemWillSleep()
        (model.engine as? HybridEngine)?.handleSystemWillSleep()
        await off { disk.pull() }
        (model.engine as? HybridEngine)?.handleSystemDidWake()
        await wait(4)
        say("CHECK 3 awake, the disk is not back yet", model)
        await off { disk.plug() }
        await wait(8) { model.status == .ready }
        await wait(1)
        say("CHECK 3 the disk is back, nothing pressed", model)
        XCTAssertEqual(model.status, .ready, "the card stands although the disk is back")
        XCTAssertFalse(model.isPlaying, "nobody pressed Play")
        XCTAssertEqual(model.currentTime, place, accuracy: 1.5)
        if !model.isPlaying, !isFailed(model) { model.togglePlayPause() }
        await wait(10) { model.isPlaying && model.currentTime > place + 2 }
        say("CHECK 3 Play pressed; loop start \(model.abLoop.a ?? -1)", model)
        XCTAssertGreaterThan(model.currentTime, place + 1)
        XCTAssertEqual(model.abLoop.a, loop, "the loop is lost")
    }

    /// The file is there, but one place in it can never be read. Green before the cure and after it: the film is not opened again and again.
    func testAPlaceThatCannotBeReadIsNotOpenedAgainAndAgain() async throws {
        let film = try clip("mkv"), model = model()
        model.open(film)
        await wait(20) { model.status == .ready && model.currentTime > 5 }
        try reelSkipUnless(model.engine is HybridEngine, "the film did not start")
        let end = Date().addingTimeInterval(40)
        weak var armed: HybridEngine?
        var engines = 0   // (every opening makes one; `loadGeneration` stands still while the same film goes on)
        while Date() < end {
            if let engine = model.engine as? HybridEngine, engine !== armed {
                H8BadRead.arm(engine.demuxer, times: 1_000_000, code: -EIO)
                armed = engine
                engines += 1
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        H8BadRead.left = 0
        say("CHECK 3 a place that cannot be read: opened \(engines - 1) times more in 40 s", model)
        XCTAssertTrue(isFailed(model), "the card must stand in the end")
        XCTAssertLessThanOrEqual(engines - 1, 2)
    }

    // MARK: Try Again

    /// "Resume where playback stopped" is off; the card's button goes on at the lost place all the same.
    func testTryAgainGoesOnWhereTheFilmStoodWithoutResume() async throws {
        for ext in ["mkv", "mp4"] {
            let (model, _) = try await playing(ext, label: "rt\(ext)", resume: false)
            let disk = disk!
            await off { disk.pull() }
            await wait(30) { self.isFailed(model) }
            let place = model.currentTime
            XCTAssertTrue(isFailed(model))
            H8Disk.tells = false
            await off { disk.plug() }
            await wait(2)
            if isFailed(model) { model.retryFailedOpen() }
            await wait(15) { model.status == .ready && model.isPlaying && model.currentTime > 0.5 }
            await wait(1)
            say("CHECK 4 \(ext) without Resume, card at \(String(format: "%.1f", place)), Try Again", model)
            XCTAssertGreaterThan(model.currentTime, place - 2, "\(ext) starts at the beginning")
            XCTAssertLessThan(model.currentTime, place + 8)
            model.shutdown()
            await off { disk.away() }
            H8Disk.tells = true
        }
    }

    /// The drive goes in the last ten seconds, where the film counts as finished.
    func testTryAgainInTheLastSecondsGoesOnThere() async throws {
        let (model, _) = try await playing("mkv", label: "rl", to: 10.5, length: 14)
        let disk = disk!
        await off { disk.pull() }
        await wait(20) { self.isFailed(model) || model.reachedEnd }
        try reelSkipUnless(isFailed(model), "all of it was read ahead: nothing to try again")
        let place = model.currentTime
        H8Disk.tells = false
        await off { disk.plug() }
        await wait(2)
        if isFailed(model) { model.retryFailedOpen() }
        var first = -1.0
        await wait(15) { if model.status == .ready, model.isPlaying, model.currentTime > 0.3 { first = model.currentTime; return true }; return false }
        say("CHECK 4 card at \(String(format: "%.1f", place)) of 14, Try Again goes on at \(String(format: "%.1f", first))", model)
        XCTAssertGreaterThan(first, place - 2, "starts at the beginning")
    }
}
