import AppKit
import XCTest
@testable import Reel

/// P16: the film whose drive went away and is back (the branches that H8CheckReturnTests does not reach), and one failed read of an MPEG-TS file.
@MainActor
final class HuntP16DriveTests: Hunt8ACase {
    override func tearDown() async throws {
        H8BadRead.left = 0
        H8Disk.tells = true
        PlayerModel.returnPlaysWithin = 60
        sleeping?.wake()
        try await super.tearDown()
        if sleeping != nil { SleepingDrive.noMore(); sleeping = nil }
    }

    private func playing(_ label: String) async throws -> (model: PlayerModel, film: URL) {
        disk = try H8Disk(label: label)
        let film = try disk.put(try clip("mkv"), as: "film.mkv"), model = model()
        model.open(film)
        await wait(25) { model.status == .ready && model.currentTime > 7 }
        try reelSkipUnless(model.currentTime > 7, "the film did not start")
        return (model, film)
    }

    /// The disk is plugged in long after the card came: the film stands at its place, without sound, until Play is pressed.
    func testADiskThatIsBackMuchLaterStartsNoSound() async throws {
        let (model, _) = try await playing("pl"), disk = disk!
        PlayerModel.returnPlaysWithin = 0
        await off { disk.pull() }
        await wait(30) { self.isFailed(model) }
        XCTAssertTrue(isFailed(model))
        let place = model.currentTime
        await wait(1)
        await off { disk.plug() }
        await wait(15) { model.status == .ready }
        await wait(3)
        say("P16 the disk is back much later", model)
        XCTAssertEqual(model.status, .ready)
        XCTAssertFalse(model.isPlaying, "nobody pressed Play")
        XCTAssertFalse(model.playIsWanted)
        XCTAssertEqual(model.currentTime, place, accuracy: 1.5)
        model.togglePlayPause()
        await wait(10) { model.isPlaying && model.currentTime > place + 1 }
        XCTAssertGreaterThan(model.currentTime, place + 0.5)
    }

    /// A drive that drops off again at once: the second card stays, and Try Again still goes on at the place.
    func testItComesBackByItselfOnlyOnceInAWhile() async throws {
        let (model, film) = try await playing("po"), disk = disk!
        await off { disk.pull() }
        await wait(30) { self.isFailed(model) }
        await off { disk.plug() }
        await wait(15) { model.status == .ready && model.isPlaying }
        XCTAssertTrue(model.isPlaying, "it did not come back: the test shows nothing")
        await off { disk.pull() }
        await wait(30) { self.isFailed(model) }
        let place = model.currentTime
        await off { disk.plug() }
        await wait(5)
        say("P16 pulled twice", model)
        XCTAssertTrue(isFailed(model), "opened again and again")
        XCTAssertTrue(model.retryFailedOpen())
        await wait(15) { model.status == .ready && model.isPlaying && model.currentTime > place }
        XCTAssertEqual(model.url, film.ownAddress)
        XCTAssertGreaterThan(model.currentTime, place - 2)
    }

    /// Try Again is pressed before the disk is back: the new card waits for it just the same.
    func testTryAgainThatCameTooEarly() async throws {
        let (model, _) = try await playing("pt"), disk = disk!
        await off { disk.pull() }
        await wait(30) { self.isFailed(model) }
        let place = model.currentTime
        XCTAssertTrue(model.retryFailedOpen())
        await wait(20) { self.isFailed(model) }
        XCTAssertTrue(isFailed(model))
        await off { disk.plug() }
        await wait(15) { model.status == .ready && model.isPlaying && model.currentTime > place }
        say("P16 Try Again came too early, then the disk is back", model)
        XCTAssertEqual(model.status, .ready)
        XCTAssertGreaterThan(model.currentTime, place - 2)
    }

    /// Another film was opened meanwhile, or the window was closed: the disk that comes back changes nothing.
    func testTheDiskIsBackAfterSomethingElseWasOpened() async throws {
        let (model, _) = try await playing("pe"), disk = disk!, other = try clip("mp4")
        await off { disk.pull() }
        await wait(30) { self.isFailed(model) }
        XCTAssertTrue(isFailed(model))
        model.open(other)
        await wait(15) { model.status == .ready }
        await off { disk.plug() }
        await wait(4)
        XCTAssertEqual(model.url, other.ownAddress)
        XCTAssertNil(model.lostDrive)
        model.close()
        H8Disk.tell(NSWorkspace.didMountNotification, disk.mount)
        await wait(2)
        XCTAssertNil(model.url)
    }

    /// One read fails and the next one works: the film goes on. (Its reader otherwise says the old error again without asking the drive.)
    func testOneFailedReadDoesNotEndTheFilm() async throws {
        for ext in ["ts", "mp4"] {
            let model = model { $0.engineMode = .extended }
            model.open(try clip(ext))
            await wait(20) { model.status == .ready && model.currentTime > 5 }
            let engine = try XCTUnwrap(model.engine as? HybridEngine)
            H8BadRead.arm(engine.demuxer, times: 1)
            await wait(20) { H8BadRead.hit > 0 }
            XCTAssertEqual(H8BadRead.hit, 1, "\(ext): no read failed, the test shows nothing")
            let place = model.currentTime
            await wait(30) { self.isFailed(model) || model.currentTime > place + 20 }
            say("P16 one failed read, \(ext)", model)
            XCTAssertFalse(isFailed(model), ext)
            XCTAssertTrue(model.engine === engine, "\(ext): the film was opened again")
            XCTAssertGreaterThan(model.currentTime, place + 15, ext)
            model.shutdown()
        }
    }

    // MARK: After the review: a drive that is imitated (its looks wait while it sleeps; the reads of a film that is open go on)

    private var sleeping: SleepingDrive?

    /// A film on a drive that has just gone away: the card stands, and the drive is being asked.
    private func lost(_ drive: SleepingDrive, _ change: (Preferences) -> Void = { _ in }) async throws -> (model: PlayerModel, film: URL, place: Double) {
        let film = drive.folder.appendingPathComponent("film.mkv"), model = model(change)
        try? FileManager.default.removeItem(at: film)
        try FileManager.default.copyItem(at: try clip("mkv"), to: film)
        model.open(film)
        await wait(25) { model.status == .ready && model.currentTime > 6 }
        XCTAssertGreaterThan(model.currentTime, 6, "the film did not start")
        model.setLoopStart()
        drive.fallAsleep()
        let engine = try XCTUnwrap(model.engine as? HybridEngine)
        engine.pause()   // (as an engine that fails does)
        model.engine(engine, didFail: PlainFailure(ResilienceWording.driveGone))
        XCTAssertTrue(isFailed(model))
        XCTAssertNotNil(model.lostDrive, "nobody asks the drive: the test shows nothing")
        return (model, film, model.currentTime)
    }

    /// S1: the screen locks, the headphones go or the sleep timer runs out while the card stands. The film comes back, but it stands. (With nothing of that it plays.)
    func testAFilmThatComesBackStandsWhenNobodyIsThereAnyMore() async throws {
        let drive = try SleepingDrive(asleep: false)
        sleeping = drive
        for what in ["nothing", "headphones", "lock", "lock, switched off", "timer"] {
            let (model, _, place) = try await lost(drive) { $0.pauseWhenScreenLocks = what == "lock" }
            await wait(HeadphoneWatch.window + 0.3)   // (headphones that go in the same moment were noticed before, too)
            switch what {
            case "headphones": model.headphonesLost()
            case "lock", "lock, switched off": model.screenWentAway()
            case "timer":
                var clock = Date()
                let timer = SleepTimer(now: { clock }, targets: { [model] }, drivesItself: false)
                timer.start(.minutes(15))
                clock.addTimeInterval(16 * 60)
                timer.tick()
                XCTAssertFalse(timer.isRunning)
            default: break
            }
            XCTAssertTrue(isFailed(model), what)
            drive.wake()
            await wait(15) { model.status == .ready }
            await wait(2)
            say("P16 back after: \(what)", model)
            XCTAssertEqual(model.status, .ready, what)
            if what == "nothing" || what == "lock, switched off" {
                XCTAssertTrue(model.isPlaying, what)
            } else {
                XCTAssertFalse(model.isPlaying, "\(what): it plays although nobody is there")
                XCTAssertFalse(model.playIsWanted, what)
                XCTAssertEqual(model.currentTime, place, accuracy: 1.5, what)
                model.togglePlayPause()
                await wait(10) { model.isPlaying && model.currentTime > place + 1 }
                XCTAssertGreaterThan(model.currentTime, place + 0.5, what)
            }
            model.shutdown()
        }
    }

    /// C1: Try Again while the drive still wakes up, and it is another one: its film of the same name starts at its beginning, without the loop.
    func testTryAgainOnASlowDriveWithAnotherFilmOfThatName() async throws {
        let drive = try SleepingDrive(asleep: false)
        sleeping = drive
        let (model, film, place) = try await lost(drive) { $0.resumePlayback = false }
        try FileManager.default.removeItem(at: film)
        try FileManager.default.copyItem(at: try K6.film("mkv"), to: film)
        XCTAssertTrue(model.retryFailedOpen())
        XCTAssertNotNil(model.driveWait, "the drive answered at once: the test shows nothing")
        XCTAssertNotNil(model.abLoop.a)
        drive.wake()
        await wait(15) { model.status == .ready && model.isPlaying }
        say("P16 another film under the name, was at \(place)", model)
        XCTAssertTrue(model.isPlaying)
        XCTAssertLessThan(model.currentTime, place - 3, "the place of the other film")
        XCTAssertNil(model.abLoop.a, "the loop of the other film")
        XCTAssertEqual(model.duration, 60, accuracy: 2)
    }

    /// C1, stays: the same film on the slow drive goes on at its place with its loop.
    func testTryAgainOnASlowDriveWithTheSameFilm() async throws {
        let drive = try SleepingDrive(asleep: false)
        sleeping = drive
        let (model, _, place) = try await lost(drive) { $0.resumePlayback = false }
        let loop = model.abLoop.a
        XCTAssertTrue(model.retryFailedOpen())
        XCTAssertNotNil(model.driveWait)
        drive.wake()
        await wait(15) { model.status == .ready && model.isPlaying && model.currentTime > place }
        XCTAssertGreaterThan(model.currentTime, place - 1)
        XCTAssertLessThan(model.currentTime, place + 8)
        XCTAssertEqual(model.abLoop.a, loop)
    }

    /// C3: what counts as the same file at the same address.
    func testAFileThatGrewIsTheSameFile() {
        let film = FileIdentity(name: "a.ts", size: 1000, disk: "V/7")
        XCTAssertTrue(FileIdentity(name: "a.ts", size: 1000, disk: "V/9").isSameFile(as: film), "a stick may give new numbers")
        XCTAssertTrue(FileIdentity(name: "a.ts", size: 5000, disk: "V/7").isSameFile(as: film), "it grew")
        XCTAssertFalse(FileIdentity(name: "a.ts", size: 5000, disk: "V/9").isSameFile(as: film))
        XCTAssertFalse(FileIdentity(name: "a.ts", size: 500, disk: "V/7").isSameFile(as: film))
        XCTAssertFalse(FileIdentity(name: "a.ts", size: 5000, disk: nil).isSameFile(as: FileIdentity(name: "a.ts", size: 1000, disk: nil)))
        XCTAssertFalse(FileIdentity(name: "b.ts", size: 5000, disk: "V/7").isSameFile(as: film))
    }
}
