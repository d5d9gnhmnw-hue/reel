import XCTest
@testable import Reel

/// Lane O6: the questions themselves (Services/DriveQuestions.swift), and what the opening state keeps for the file that follows.
@MainActor
final class HuntO6DriveTests: HuntO6Case {
    // MARK: Questions

    func testAnAnswerThatIsThereComesInTheSameTurn() {
        drive.wake()
        for n in 0..<200 {
            XCTAssertEqual(DriveQuestions.ask(about: "/") { n }.now(), n)
        }
    }

    func testTheShortWaitIsPaidOnceForADriveThatIsSilent() async {
        let path = drive.folder.path, url = drive.folder
        let first = DriveQuestions.ask(about: path) { DriveQuestions.looking(at: url); return 1 }
        let one = held { XCTAssertNil(first.now()) }
        XCTAssertGreaterThan(one, 0.1)
        XCTAssertLessThan(one, 0.6)
        let more = (0..<20).map { n in DriveQuestions.ask(about: path) { DriveQuestions.looking(at: url); return n } }
        XCTAssertLessThan(held { more.forEach { XCTAssertNil($0.now()) } }, 0.1)
        await wait(0.3)
        XCTAssertLessThanOrEqual(drive.waiters, DriveQuestions.threadsPerDrive, "a dead drive holds a few threads, not one for each click")
        more.prefix(10).forEach { $0.callOff() }
        drive.wake()
        for (n, question) in more.enumerated() {
            let answer = await question.later(within: 10)
            XCTAssertEqual(answer, n < 10 ? nil : n)
        }
        let last = await first.later(within: 10)
        XCTAssertEqual(last, 1)
        XCTAssertNotNil(DriveQuestions.ask(about: path) { 1 }.now(), "awake again: the short wait counts again")
    }

    func testAQuestionThatWasCalledOffIsNotPutToTheDrive() async {
        let path = drive.folder.path, url = drive.folder
        let waiting = (0..<DriveQuestions.threadsPerDrive).map { _ in DriveQuestions.ask(about: path) { DriveQuestions.looking(at: url) } }
        await wait(5) { self.drive.waiters == DriveQuestions.threadsPerDrive }
        let queued = DriveQuestions.ask(about: path) { DriveQuestions.looking(at: url) }
        queued.callOff()
        drive.wake()
        for question in waiting { _ = await question.later(within: 10) }
        await wait(0.2)
        XCTAssertEqual(drive.asked, DriveQuestions.threadsPerDrive)
    }

    func testADriveThatKeepsAnsweringHasAllTheTimeItNeeds() async {
        drive.wake()
        let path = drive.folder.path, url = drive.folder
        let slow = DriveQuestions.ask(about: path) { () -> Int in
            for _ in 0..<20 { DriveQuestions.looking(at: url); Thread.sleep(forTimeInterval: 0.1) }
            return 20
        }
        let answer = await slow.later(within: 1)
        XCTAssertEqual(answer, 20, "two seconds of work, with a sign of life every tenth")
        let silent: Void? = await DriveQuestions.ask(about: path) { Thread.sleep(forTimeInterval: 2) }.later(within: 0.5)
        XCTAssertNil(silent)
    }

    func testWhichDriveAPathIsOn() {
        XCTAssertEqual(DriveQuestions.drive(of: "/Volumes/Films/a/b.mkv"), "/Volumes/Films")
        XCTAssertEqual(DriveQuestions.drive(of: "/Volumes/Films"), "/Volumes/Films")
        XCTAssertEqual(DriveQuestions.drive(of: "/net/nas/films/b.mkv"), "/net/nas")
        XCTAssertEqual(DriveQuestions.drive(of: "/Users/someone/Movies/a.mkv"), "/")
        XCTAssertEqual(DriveQuestions.drive(of: "/Volumes"), "/")
        XCTAssertEqual(DriveQuestions.drive(of: ""), "/")
        XCTAssertEqual(DriveQuestions.drive(of: "/System/Volumes/Data/x"), "/System/Volumes/Data")
    }

    // MARK: Awake drives: nothing is different

    func testWithADriveThatIsAwakeTheOpenGoesOnInTheSameTurn() async throws {
        drive.wake()
        let film = try drive.put("pattern-h264-aac.mp4"), model = model(), controller = PlayerWindowController(model: model)
        defer { model.shutdown(); controller.window?.close() }
        for _ in 0..<5 {
            model.open(film)
            XCTAssertNil(model.driveWait)
            XCTAssertEqual(model.status, .loading)
            XCTAssertEqual(controller.window?.representedURL, film, "set at once, as before")
            XCTAssertEqual(model.discLookup?.url, film)
        }
        await assertPlays(model, film)
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    func testADriveThatWakesInTheShortWaitIsNotNoticed() async throws {
        DriveQuestions.shortWait = 0.5
        let film = try drive.put("pattern-h264-aac.mp4"), model = model(); defer { model.shutdown() }
        let drive = drive!
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { drive.wake() }
        model.open(film)
        XCTAssertNil(model.driveWait)
        await assertPlays(model, film)
    }

    // MARK: What is asked for while the drive is waited for

    func testAPauseAndAStartTimeHoldForTheFileThatFollows() async throws {
        let film = try drive.put("chapters-titled.mp4"), model = model(); defer { model.shutdown() }
        model.open(film)
        XCTAssertNotNil(model.driveWait)
        model.fallbackSeek = 2
        model.togglePlayPause()
        XCTAssertFalse(model.playIsWanted)
        drive.wake()
        await wait(20) { model.status == .ready }
        await wait(0.5)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.currentTime, 2, accuracy: 0.5)
    }

    func testRepeatShuffleAndNewEntriesSurviveTheWait() async throws {
        let target = try drive.put("pattern-h264-aac.mp4", as: "target.mp4"), alias = drive.folder.appendingPathComponent("alias.mp4")
        try URL.writeBookmarkData(try target.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let more = fixture("bands-sdr.mp4"), model = model(); defer { model.shutdown() }
        model.open(alias)
        model.playlist.repeatMode = .all
        model.playlist.setShuffle(true)
        model.insertIntoPlaylist([more])
        drive.wake()
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.url?.lastPathComponent, "target.mp4")
        XCTAssertEqual(model.playlist.repeatMode, .all)
        XCTAssertTrue(model.playlist.isShuffled)
        XCTAssertTrue(model.playlist.items.contains(more), "added while the drive was waited for")
    }

    func testTheFolderIsQueuedOnceTheDriveAnswers() async throws {
        let a = try drive.put("pattern-h264-aac.mp4", as: "a 1.mp4"), b = try drive.put("bands-sdr.mp4", as: "a 2.mp4")
        let model = model { $0.queueNextEpisodes = true }; defer { model.shutdown() }
        model.open(a)
        XCTAssertEqual(model.playlist.items, [a])
        await wait(0.3)
        XCTAssertLessThanOrEqual(drive.asked, 1, "only one question is out")
        drive.wake()
        await wait(20) { model.playlist.count == 2 && model.bookmarksReady }
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), [a, b].map(\.lastPathComponent))
        XCTAssertTrue(model.bookmarksReady)
    }

    func testAFinderOpenOfOneFileQueuesItsFolderToo() async throws {
        _ = try drive.put("pattern-h264-aac.mp4", as: "a 1.mp4")
        let b = try drive.put("bands-sdr.mp4", as: "a 2.mp4"), manager = WindowManager.shared
        let saved = Preferences.shared.queueNextEpisodes
        Preferences.shared.queueNextEpisodes = true; defer { Preferences.shared.queueNextEpisodes = saved }
        manager.open([b])
        let model = try XCTUnwrap(manager.current)
        model.pause()
        drive.wake()
        await wait(20) { model.playlist.count == 2 && model.status == .ready }
        XCTAssertEqual(model.playlist.count, 2)
        XCTAssertEqual(model.url, b)
        XCTAssertFalse(model.isPlaying, "paused while the drive was waited for")
    }

    func testAFolderWalkGoesOnWhileTheDriveSleeps() async throws {
        drive.wake()
        let files = try ["a 1.mp4", "a 2.mp4", "a 3.mp4"].map { try drive.put("bands-sdr.mp4", as: $0) }
        let model = model(); defer { model.shutdown() }
        model.open(files[0])
        await wait(20) { model.status == .ready && model.folderWalk.count == 3 }
        drive.fallAsleep()
        XCTAssertLessThan(held { model.openNext(); model.openNext() }, quick)
        XCTAssertEqual(model.url?.lastPathComponent, "a 3.mp4")
        drive.wake()
        await wait(20) { model.status == .ready }
        XCTAssertEqual(model.url?.lastPathComponent, "a 3.mp4")
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    // MARK: Several requests

    func testTwoFinderOpensGetAWindowEach() async throws {
        let a = try drive.put("pattern-h264-aac.mp4", as: "a.mp4"), b = try drive.put("bands-sdr.mp4", as: "b.mp4"), manager = WindowManager.shared
        manager.open([a])
        let first = try XCTUnwrap(manager.current)
        manager.open([b])
        let second = try XCTUnwrap(manager.current)
        XCTAssertFalse(first === second, "a window that is opening something is not taken")
        drive.wake()
        await wait(20) { first.status == .ready && second.status == .ready }
        XCTAssertEqual(first.url, a)
        XCTAssertEqual(second.url, b)
    }

    func testAFileOpenedInTheWaitingWindowReplacesTheFinderOpen() async throws {
        let a = try drive.put("pattern-h264-aac.mp4", as: "a.mp4"), here = fixture("bands-sdr.mp4"), manager = WindowManager.shared
        manager.open([a])
        let model = try XCTUnwrap(manager.current)
        model.open(here)
        await assertPlays(model, here)
        drive.wake()
        await wait(0.5)
        XCTAssertEqual(model.url, here)
    }

    func testAFolderThatHoldsNothingLeavesTheWindowEmpty() async throws {
        let folder = drive.folder.appendingPathComponent("letters", isDirectory: true), manager = WindowManager.shared
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manager.open([folder])
        let model = try XCTUnwrap(manager.current)
        XCTAssertEqual(model.status, .loading)
        drive.wake()
        await wait(10) { model.status == .empty }
        XCTAssertEqual(model.status, .empty)
        XCTAssertTrue(manager.reusableModel() === model)
        XCTAssertTrue(model.playlist.items.isEmpty, "the folder is not left in the list")
    }

    // MARK: The card

    func testTheSentenceForASilentDrive() {
        for remote in [true, false] {
            for there in [true, false] {
                XCTAssertEqual(FailureWording.plain(for: ResilienceWording.noAnswer, fileExists: there, isRemote: remote), ResilienceWording.driveSilent)
            }
        }
        XCTAssertFalse(FailureWording.plain(for: "The server did not answer in time", fileExists: true, isRemote: true).contains("is not answering"))
    }
}
