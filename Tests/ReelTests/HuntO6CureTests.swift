import AppKit
import XCTest
@testable import Reel

/// Lane O6, second round: what the check of the lane found (addresses made by the system, drops of several files, the saved playlist, requests in between,
/// links on the Mac's own disk, long runs of missing files).
@MainActor
final class HuntO6CureTests: HuntO6Case {
    private func subtitles(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? drive.folder).appendingPathComponent(name)
        try "1\n00:00:00,000 --> 00:00:09,000\nhello\n".write(to: url, atomically: true, encoding: .utf8)
        return SystemAddress.of(url.path)
    }

    /// A folder on the Mac's own disk, beside the drive that sleeps.
    private func ownFolder() throws -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-own-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ScratchFiles.removeAtExit(folder)
        return folder
    }

    // MARK: Addresses made by the system (an NSURL asks the drive when its path is put into standard form)

    func testAnAddressOfTheSystemStaysTheSameWithoutAskingTheDrive() {
        drive.wake()
        for name in ["a b.mp4", "100% #1?.mp4", "a;b&c=d.mp4", "Cafe\u{301}.mp4", "日本語 \u{1F3AC}.mkv", "a%20b.mp4", "line\nbreak.mp4", "[x] {y}|z^`\"<>.mp4", "a//b.mp4"] {
            let system = NSURL(fileURLWithPath: "/Volumes/Some Drive/" + name, isDirectory: false) as URL, own = system.ownAddress
            XCTAssertEqual(own, system)
            XCTAssertEqual(Set([system]), [own], "the same entry of a list")
            XCTAssertEqual(Array(own.path.utf8), Array(system.path.utf8))
        }
        let title = URL(string: "file:///Volumes/Disc%20A/VIDEO_TS#title=2")!, stream = URL(string: "http://127.0.0.1/a%20b.m3u8?x=1#y")!
        XCTAssertEqual(title.ownAddress.absoluteString, title.absoluteString)
        XCTAssertEqual(stream.ownAddress, stream)
        XCTAssertTrue((NSURL(fileURLWithPath: "/Volumes/Some Drive/Folder", isDirectory: true) as URL).ownAddress.hasDirectoryPath)
        let asked = drive.asked, given = drive.address("film.mp4")
        _ = given.ownAddress.standardizedFileURL
        XCTAssertEqual(drive.asked, asked)
        _ = given.standardizedFileURL
        XCTAssertGreaterThan(drive.asked, asked, "the address of these tests does what the system's does")
    }

    /// Whether the address has the system's NSURL behind it.
    private func isTheSystems(_ url: URL) -> Bool { Mirror(reflecting: url).children.contains { "\(type(of: $0.value))" == "_BridgedURL" } }

    /// The queue of a folder, Previous and Next through it, the target of an alias: a folder listing hands out addresses of the system too.
    func testAddressesFromAFolderListingAreMadeAnew() async throws {
        drive.wake()
        let path = try drive.put("pattern-h264-aac.mp4", as: "a 1.mp4").path
        _ = try drive.put("bands-sdr.mp4", as: "a 2.mp4"); _ = try drive.put("bands-sdr.mp4", as: "a 3.mp4")
        try reelSkipUnless(isTheSystems(NSURL(fileURLWithPath: path) as URL) && !isTheSystems(URL(filePath: path)), "this system makes its addresses in another way")
        let film = URL(filePath: path), alias = drive.folder.appendingPathComponent("links.mp4")
        XCTAssertFalse(MediaTypes.siblings(of: film).contains(where: isTheSystems), "a folder listing")
        for queued in [true, false] {
            let model = model { $0.queueNextEpisodes = queued }; defer { model.shutdown() }
            model.open(film)
            await wait(10) { model.playlist.count == 3 || model.folderWalk.count == 3 }
            XCTAssertEqual(queued ? model.playlist.count : model.folderWalk.count, 3)
            XCTAssertFalse((model.playlist.items + model.folderWalk).contains(where: isTheSystems), "queued \(queued)")
        }
        try URL.writeBookmarkData(try film.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        XCTAssertEqual(FileLook.of(alias).url.lastPathComponent, "a 1.mp4")
        XCTAssertFalse(isTheSystems(FileLook.of(alias).url), "the target of an alias")
    }

    /// Every title Reel shows (rows, menus, windows) goes through here.
    func testATitleAsksNoDrive() {
        XCTAssertLessThan(held { _ = OpticalTitles.shared.title(for: drive.address("film.mp4")) }, 0.5, "the window hung")
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    /// Open Subtitles on a film that plays.
    func testASubtitleFileFromTheSystemDoesNotHoldTheWindow() async throws {
        let words = try subtitles("words.srt"), first = fixture("pattern-h264-aac.mp4")
        let model = model(); defer { model.shutdown() }
        model.preferences.rememberSubtitleEncoding(SubtitleTextEncoding.all.first, for: fixture("other.srt"))   // then the choice for each file is looked up
        model.open(first)
        await assertPlays(model, first)
        XCTAssertLessThan(held { model.loadSubtitleFile(words) }, quick, "the window hung")
        let stop = await longestStop(for: 0.5)
        XCTAssertLessThan(stop, 0.5, "the main thread stood still")
        XCTAssertEqual(drive.askedOnMain, 0)
        drive.wake()
        await wait(10) { model.activeExternalSubtitleID != nil }
        XCTAssertNotNil(model.activeExternalSubtitleID)
    }

    /// Files added to the list of a window (panel, Library): their rows and Next must not ask the drive on the main thread.
    func testFilesFromTheSystemAddedToAListDoNotHoldTheWindow() async throws {
        let more = try ["b.mp4", "c.mp4"].map { try drive.put("bands-sdr.mp4", as: $0) }, first = fixture("pattern-h264-aac.mp4")
        let model = model(); defer { model.shutdown() }
        model.open(first)
        await assertPlays(model, first)
        XCTAssertLessThan(held { model.addToPlaylist(more) }, quick, "the window hung")
        XCTAssertLessThan(held { model.insertIntoPlaylist(more) }, quick, "the window hung")
        XCTAssertEqual(model.playlist.items, [first] + more)
        XCTAssertLessThan(held { model.playlist.items.forEach { _ = OpticalTitles.shared.title(for: $0) } }, quick, "the rows of the list hold the window")
        XCTAssertLessThan(held { model.openNext() }, quick, "the window hung")
        XCTAssertEqual(drive.askedOnMain, 0)
        drive.wake()
        await assertPlays(model, more[0])
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    // MARK: Several files dropped together

    private func pasteboard(_ urls: [NSURL]) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("reel-o6-\(UUID().uuidString.prefix(8))"))
        board.clearContents()
        board.writeObjects(urls)
        return board
    }

    /// The two calls the window makes for a drop.
    func testADropOfSeveralFilesDoesNotHoldTheWindow() async throws {
        let files = try (0..<20).map { try drive.put("bands-sdr.mp4", as: "clip \($0).mp4") }
        let board = pasteboard(files.map { NSURL(fileURLWithPath: $0.path) }); defer { board.releaseGlobally() }
        let model = model(); defer { model.shutdown() }
        let arrived = files.shuffled()
        XCTAssertLessThan(held { _ = WindowManager.shared.drop(PlaylistImport.inDragOrder(arrived, pasteboard: board), on: model) }, quick, "the window hung")
        XCTAssertEqual(drive.askedOnMain, 0)
        drive.wake()
        await wait(20) { model.playlist.count == 20 && model.status == .ready }
        XCTAssertEqual(model.playlist.items, files, "in the order they were dragged in")
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    /// Some apps put a file's number on the pasteboard and not its path ("file:///.file/id=...").
    func testADragOfReferenceAddressesKeepsItsOrder() throws {
        drive.wake()
        let files = try (0..<6).map { try drive.put("tone.flac", as: "song \($0).flac") }
        let numbers = files.compactMap { ($0 as NSURL).perform(NSSelectorFromString("fileReferenceURL"))?.takeUnretainedValue() as? NSURL }
        XCTAssertEqual(numbers.count, 6)
        XCTAssertTrue(numbers.allSatisfy { $0.isFileReferenceURL() })
        let board = pasteboard(numbers); defer { board.releaseGlobally() }
        XCTAssertTrue(board.string(forType: .fileURL)?.contains("/.file/id=") == true)
        for arrived in [Array(files.reversed()), files.shuffled(), numbers.reversed().map { $0 as URL }] {
            XCTAssertEqual(PlaylistImport.inDragOrder(arrived, pasteboard: board).map(\.lastPathComponent), files.map(\.lastPathComponent))
        }
    }

    // MARK: The playlist kept for the next launch

    /// A window of its own, as at a launch by a double click.
    private func savedList(asleep: Bool, alias: Bool = false) async throws -> Bool {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), manager = WindowManager.shared
        var asked = film
        if alias {
            try FileManager.default.createDirectory(at: drive.folder.appendingPathComponent("links"), withIntermediateDirectories: true)
            asked = drive.address("links/alias.mp4")
            try URL.writeBookmarkData(try film.bookmarkData(options: .suitableForBookmarkFile), to: asked)
        }
        if !asleep { drive.wake() }
        let keep = Preferences.shared.savedPlaylistData; defer { Preferences.shared.savedPlaylistData = keep }
        let list = Playlist.explicit([fixture("pattern-h264-aac.mp4"), fixture("bands-sdr.mp4")])
        let model = manager.newWindow().model
        await wait(0.5)
        model.playlist = Playlist()
        let data = PlaylistStore.encode(list)
        XCTAssertNotNil(data)
        Preferences.shared.savedPlaylistData = data
        if alias { model.open(asked) } else { manager.open([asked]) }
        await wait(0.3)
        XCTAssertEqual(model.driveWait != nil, asleep)
        drive.wake()
        await wait(20) { model.url?.lastPathComponent == "film.mp4" && model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.playlist.items.map(\.lastPathComponent), ["film.mp4"])
        return Preferences.shared.savedPlaylistData == data
    }
    private let erased = "the playlist kept for the next launch was erased"
    func testTheSavedPlaylistSurvivesAFinderOpenFromASleepingDrive() async throws { let kept = try await savedList(asleep: true); XCTAssertTrue(kept, erased) }
    func testTheSavedPlaylistSurvivesAFinderOpenFromAnAwakeDrive() async throws { let kept = try await savedList(asleep: false); XCTAssertTrue(kept, erased) }
    func testTheSavedPlaylistSurvivesAnAliasOnASleepingDrive() async throws { let kept = try await savedList(asleep: true, alias: true); XCTAssertTrue(kept, erased) }

    /// Window 1 plays a list of two; a film from the Finder opens in window 2.
    private func otherWindowsList(asleep: Bool) async throws -> Bool {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), manager = WindowManager.shared
        if !asleep { drive.wake() }
        let keep = Preferences.shared.savedPlaylistData; defer { Preferences.shared.savedPlaylistData = keep }
        let one = manager.newWindow().model, list = [fixture("pattern-h264-aac.mp4"), fixture("bands-sdr.mp4")]
        one.isMuted = true
        one.open(list[0], playlist: .explicit(list), autoplay: false)
        await wait(20) { one.status == .ready }
        let data = Preferences.shared.savedPlaylistData
        XCTAssertNotNil(data)
        manager.open([film])
        let two = try XCTUnwrap(manager.current)
        XCTAssertFalse(one === two)
        await wait(0.3)
        drive.wake()
        await wait(20) { two.url == film && two.status == .ready }
        XCTAssertEqual(two.status, .ready)
        XCTAssertEqual(one.playlist.items, list)
        return Preferences.shared.savedPlaylistData == data
    }
    func testTheListOfAnotherWindowStaysSavedAsleep() async throws { let kept = try await otherWindowsList(asleep: true); XCTAssertTrue(kept, erased) }
    func testTheListOfAnotherWindowStaysSavedAwake() async throws { let kept = try await otherWindowsList(asleep: false); XCTAssertTrue(kept, erased) }

    // MARK: Something else is asked of a window that waits, and comes to nothing

    private func stillOpens(_ what: String, _ second: (PlayerModel) throws -> Void) async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), manager = WindowManager.shared
        let explain = manager.explainSubtitleNeedsVideo; defer { manager.explainSubtitleNeedsVideo = explain }
        manager.explainSubtitleNeedsVideo = { _, _ in }
        manager.open([film])
        let model = try XCTUnwrap(manager.current)
        XCTAssertEqual(model.status, .loading)
        try second(model)
        await wait(0.5)
        XCTAssertEqual(model.url, film)
        XCTAssertEqual(model.status, .loading, "\(what): the film is still being opened")
        drive.wake()
        await wait(8) { model.status == .ready && model.isPlaying }
        XCTAssertEqual(model.status, .ready, "\(what): the film never opens")
        XCTAssertEqual(model.url, film)
        XCTAssertNil(model.driveWait)
    }

    func testAFilmStillOpensAfterSubtitlesOfAnotherFilmWereDropped() async throws {
        let words = try subtitles("other.srt")
        try await stillOpens("subtitles dropped") { XCTAssertTrue(WindowManager.shared.drop([words], on: $0)) }
    }
    /// The subtitles lie on another drive, which answers late but before the film's: their answer must not take what belongs to the film.
    func testAFilmStillOpensAfterSubtitlesFromAnotherDrive() async throws {
        let folder = try ownFolder(), words = try subtitles("other.srt", in: folder), name = folder.lastPathComponent, before = DriveQuestions.beforeLook
        DriveQuestions.ownDiskWait = 0.05
        DriveQuestions.beforeLook = { if $0.path.contains(name) { Thread.sleep(forTimeInterval: 0.2) }; before?($0) }
        try await stillOpens("subtitles dropped") { XCTAssertTrue(WindowManager.shared.drop([words], on: $0)) }
    }
    func testAFilmStillOpensAfterAPathFromTheClipboard() async throws {
        let text = try subtitles("notes.txt")
        try await stillOpens("clipboard") { _ in WindowManager.shared.openFromClipboard(text: text.path) }
    }
    func testAFilmStillOpensAfterAnEmptyListWasOpened() async throws {
        let list = try ownFolder().appendingPathComponent("empty.m3u8")
        try "#EXTM3U\n".write(to: list, atomically: true, encoding: .utf8)
        try await stillOpens("empty list") { $0.openPlaylistFile(list) }
    }

    /// The sentence about the drive comes too, whatever was asked for in between.
    func testADeadDriveEndsWithItsSentenceAfterAnotherRequest() async throws {
        DriveQuestions.limit = 1
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), manager = WindowManager.shared
        let list = try ownFolder().appendingPathComponent("empty.m3u8")
        try "#EXTM3U\n".write(to: list, atomically: true, encoding: .utf8)
        manager.open([film])
        let model = try XCTUnwrap(manager.current)
        model.openPlaylistFile(list)
        await wait(6) { model.status != .loading }
        XCTAssertEqual(model.status, .failed(ResilienceWording.noAnswer))
        XCTAssertNil(model.driveWait)
    }

    /// Two requests that both open something: the later one wins, whichever answer comes first.
    func testALaterRequestThatOpensSomethingStillWins() async throws {
        for laterIsQuick in [true, false] {
            drive.fallAsleep()
            let film = try drive.put("pattern-h264-aac.mp4", as: "film \(laterIsQuick).mp4"), song = fixture("tone.flac"), manager = WindowManager.shared
            let list = try (laterIsQuick ? ownFolder() : drive.folder).appendingPathComponent("evening.m3u8")
            try "#EXTM3U\n\(song.path)\n".write(to: list, atomically: true, encoding: .utf8)
            manager.open([film])
            let model = try XCTUnwrap(manager.current)
            XCTAssertNotNil(model.driveWait)
            XCTAssertTrue(manager.drop([SystemAddress.of(list.path)], on: model))
            await wait(0.3)
            drive.wake()
            await wait(20) { model.url == song && model.status == .ready }
            await wait(0.5)
            XCTAssertEqual(model.url, song, "quick \(laterIsQuick)")
            XCTAssertEqual(model.status, .ready, "quick \(laterIsQuick)")
            XCTAssertNil(model.driveWait)
            model.windowController?.window?.close()
        }
    }

    /// The later one gets its answer after the film has opened by itself: it still counts (in a window of its own, as always).
    func testAFileFromTheClipboardOpensBesideTheFilmThatWasWaitedFor() async throws {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), song = try drive.put("tone.flac", as: "song.flac"), manager = WindowManager.shared
        manager.open([film])
        let model = try XCTUnwrap(manager.current)
        manager.openFromClipboard(text: song.path)
        drive.wake()
        await wait(20) { model.status == .ready && manager.controllers.contains { $0.model.url == song && $0.model.status == .ready } }
        XCTAssertEqual(model.url, film)
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(manager.controllers.contains { $0.model.url == song && $0.model.status == .ready }, "the later request was dropped")
    }

    /// A folder and a subtitle file chosen together in the Finder: the film beside the subtitles plays, as with an awake drive.
    private func folderAndSubtitles(asleep: Bool) async throws -> String {
        let film = try drive.put("pattern-h264-aac.mp4", as: "film.mp4"), words = try subtitles("film.srt"), manager = WindowManager.shared
        let folder = drive.folder.appendingPathComponent("letters", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !asleep { drive.wake() }
        manager.open([folder, words])
        await wait(0.3)
        drive.wake()
        await wait(5) { manager.controllers.contains { $0.model.url == film && $0.model.status == .ready } }
        return manager.controllers.map { "\($0.model.url?.lastPathComponent ?? "-") \($0.model.status)" }.joined(separator: "; ")
    }
    func testAFolderWithSubtitlesAsleep() async throws { let what = try await folderAndSubtitles(asleep: true); XCTAssertTrue(what.contains("film.mp4 ready"), what) }
    func testAFolderWithSubtitlesAwake() async throws { let what = try await folderAndSubtitles(asleep: false); XCTAssertTrue(what.contains("film.mp4 ready"), what) }

    // MARK: Links on the Mac's own disk that lead to a share that went away

    func testFilesThatHangOnTheOwnDiskDoNotBlockTheOthers() async throws {
        SleepingDrive.noMore()
        drive = try SleepingDrive(ownDisk: true)
        DriveQuestions.ownDiskWait = 0.3
        let names = (0..<8).map { "link \($0).mp4" }, here = fixture("pattern-h264-aac.mp4")
        let hang = try names.map { try drive.put("bands-sdr.mp4", as: $0) }
        let model = model(); defer { model.shutdown() }
        for url in hang {
            XCTAssertLessThan(held { model.open(url) }, quick, "the window hung")
            XCTAssertNotNil(model.driveWait)
        }
        await wait(1) { self.drive.waiters == 8 }
        XCTAssertEqual(drive.waiters, 8)
        await wait(0.4)
        model.open(here)
        XCTAssertNil(model.driveWait, "a healthy file on the same disk opens in the same turn, as always")
        await assertPlays(model, here)
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    func testThereIsALimitToTheThreadsOfTheOwnDiskToo() async throws {
        SleepingDrive.noMore()
        drive = try SleepingDrive(ownDisk: true)
        let url = drive.folder
        let all = (0..<60).map { n in DriveQuestions.ask(about: url.path) { () -> Int in DriveQuestions.looking(at: url); return n } }
        await wait(5) { self.drive.waiters >= DriveQuestions.threadsForOwnDisk }
        await wait(0.3)
        XCTAssertEqual(drive.waiters, DriveQuestions.threadsForOwnDisk)
        drive.wake()
        for (n, question) in all.enumerated() {
            let answer = await question.later(within: 10)
            XCTAssertEqual(answer, n)
        }
    }

    // MARK: Many missing files in a row

    /// A share that is slow but alive: every question takes a tenth of a second.
    private func slowShare() {
        drive.wake()
        let name = drive.folder.lastPathComponent, before = DriveQuestions.beforeLook
        DriveQuestions.beforeLook = { if $0.path.contains(name) { before?($0); Thread.sleep(forTimeInterval: 0.1) } }
    }

    func testManyMissingFilesOnASlowShareDoNotHoldTheWindow() async throws {
        let first = fixture("pattern-h264-aac.mp4"), last = try drive.put("bands-sdr.mp4", as: "last.mp4")
        let gone = (0..<30).map { drive.address("gone \($0).mp4") }
        let model = model(); defer { model.shutdown() }
        model.open(first, playlist: .explicit([first] + gone + [last]))
        await assertPlays(model, first)
        slowShare()
        XCTAssertLessThan(held { model.openNext() }, 0.5, "the window hung")
        var longest = 0.0, stood = 0.0, before = Date()
        let end = Date().addingTimeInterval(15)
        while model.url != last || model.status != .ready, Date() < end {
            try? await Task.sleep(for: .milliseconds(5))
            let stop = Date().timeIntervalSince(before)
            longest = max(longest, stop)
            if stop > 0.05 { stood += stop }
            before = Date()
        }
        XCTAssertLessThan(longest, 0.5, "the main thread stood still")
        XCTAssertLessThan(stood, 1.5, "the main thread waited for the share all along")
        await assertPlays(model, last)
        XCTAssertTrue(gone.allSatisfy(PlaylistMetadata.shared.isMissing), "dimmed in the list")
        XCTAssertEqual(model.playlist.index, 31)
        XCTAssertEqual(model.playlist.count, 32)
        XCTAssertEqual(drive.askedOnMain, 0)
    }

    /// Next pressed again while the missing files are passed: the one that is there still plays.
    func testNextAgainWhileMissingFilesArePassed() async throws {
        let first = fixture("pattern-h264-aac.mp4"), last = try drive.put("bands-sdr.mp4", as: "last.mp4")
        let gone = (0..<12).map { drive.address("gone \($0).mp4") }
        let model = model(); defer { model.shutdown() }
        model.open(first, playlist: .explicit([first] + gone + [last]))
        await assertPlays(model, first)
        slowShare()
        model.openNext()
        await wait(0.35)
        XCTAssertNotEqual(model.url, last)
        XCTAssertLessThan(held { model.openNext() }, 0.5)
        await assertPlays(model, last)
        XCTAssertEqual(model.playlist.index, 13)
    }

    func testAMissingFileCostsOneQuestion() {
        drive.wake()
        let gone = (0..<60).map { drive.address("gone \($0).mp4") }
        SystemAddress.factsAsked = 0
        for url in gone { XCTAssertFalse(FileLook.of(url).isThere) }
        XCTAssertEqual(SystemAddress.factsAsked, 0, "whether it is an alias is asked only about a file that is there")
        XCTAssertEqual(drive.asked, 60)
    }

    // MARK: Next, and nothing that follows is there

    private func nextIsMissing(asleep: Bool, paused: Bool = false, presses: Int = 1) async throws -> PlayerModel {
        let first = fixture("chapters-titled.mp4"), gone = ["x.mp4", "y.mp4"].map(drive.address)
        if !asleep { drive.wake() }
        let model = model { $0.resumePlayback = true }
        model.open(first, playlist: .explicit([first] + gone))
        await assertPlays(model, first)
        model.seek(to: 20)
        await wait(5) { abs(model.currentTime - 20) < 1 }
        if paused { model.pause(); await wait(2) { !model.isPlaying } }
        for _ in 0..<presses { model.openNext(); await wait(0.3) }
        XCTAssertEqual(model.driveWait != nil, asleep)
        drive.wake()
        await wait(10) { model.url == first && model.status == .ready }
        await wait(0.3)
        XCTAssertEqual(model.hud?.text, presses == 1 ? "Nothing to play: 2 files are missing" : "Nothing to play: 1 file is missing")
        XCTAssertEqual(model.url, first)
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.playlist.items, [first] + gone)
        XCTAssertEqual(model.playlist.index, 0)
        XCTAssertEqual(model.currentTime, 20, accuracy: 2.5, "it goes on where it was")
        return model
    }
    func testTheFilmGoesOnWhenNothingThatFollowsIsThereAsleep() async throws {
        let model = try await nextIsMissing(asleep: true); defer { model.shutdown() }
        await wait(5) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }
    func testTheFilmGoesOnWhenNothingThatFollowsIsThereAwake() async throws {
        let model = try await nextIsMissing(asleep: false); defer { model.shutdown() }
        XCTAssertTrue(model.isPlaying)
    }
    func testTheFilmGoesOnWhenNextWasPressedTwice() async throws {
        let model = try await nextIsMissing(asleep: true, presses: 2); defer { model.shutdown() }
        await wait(5) { model.isPlaying }
        XCTAssertTrue(model.isPlaying)
    }
    func testAPausedFilmStaysPausedWhenNothingThatFollowsIsThere() async throws {
        let model = try await nextIsMissing(asleep: true, paused: true); defer { model.shutdown() }
        XCTAssertFalse(model.isPlaying)
    }
}
