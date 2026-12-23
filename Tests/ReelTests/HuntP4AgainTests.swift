import XCTest
@testable import Reel

/// Try Again asks for what was asked for, not for the one address the window happens to show.
@MainActor
final class HuntP4AgainTests: HuntO6Case {
    private func copies(_ names: [String], in folder: URL? = nil) throws -> [URL] {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let film = try Fixtures.make("p4-clip-8.mkv", E1Containers.video, seconds: 8), folder = folder ?? drive.folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.map { name in
            let url = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: film, to: url)
            return url
        }
    }

    private func season() throws -> URL {
        let folder = drive.folder.appendingPathComponent("Season", isDirectory: true)
        _ = try copies(["E1.mkv", "E2.mkv"], in: folder)
        return folder
    }

    private func names(_ model: PlayerModel) -> [String] { model.playlist.items.map(\.lastPathComponent) }

    /// The drive stays silent past the limit; then it wakes up.
    private func failed(by open: () async -> PlayerModel?) async throws -> PlayerModel {
        DriveQuestions.shortWait = 0.05
        DriveQuestions.limit = 0.6
        let asked = await open()
        let model = try XCTUnwrap(asked)
        model.isMuted = true
        await wait(10) { isFailed(model) }
        XCTAssertEqual(model.status, .failed(ResilienceWording.noAnswer))
        drive.wake()
        await wait(5) { self.drive.waiters == 0 }
        await wait(0.1)
        DriveQuestions.limit = 30
        return model
    }

    private func opened(_ urls: [URL]) -> PlayerModel? {
        WindowManager.shared.open(urls)
        return WindowManager.shared.current
    }

    private func playsAfterTryAgain(_ model: PlayerModel, _ expected: [String], line: UInt = #line) async {
        let windows = WindowManager.shared.controllers.count
        XCTAssertTrue(model.retryFailedOpen(), line: line)
        await wait(10) { model.status == .ready }
        XCTAssertEqual(model.status, .ready, line: line)
        XCTAssertEqual(names(model), expected, line: line)
        XCTAssertEqual(WindowManager.shared.controllers.count, windows, "it opens in the window with the button", line: line)
    }

    func testAFolder() async throws {
        let folder = try season()
        let model = try await failed { opened([folder]) }
        XCTAssertEqual(model.failedAddress?.lastPathComponent, "Season")
        await playsAfterTryAgain(model, ["E1.mkv", "E2.mkv"])
    }

    /// Try Again while the drive is still silent ends in the same card, and that one still knows the folder.
    func testAFolderAskedForTwiceOnASilentDrive() async throws {
        let folder = try season()
        let model = try await failed { opened([folder]) }
        drive.fallAsleep()
        _ = try await failed { XCTAssertTrue(model.retryFailedOpen()); return model }
        await playsAfterTryAgain(model, ["E1.mkv", "E2.mkv"])
    }

    func testAPlaylistFile() async throws {
        _ = try copies(["E1.mkv", "E2.mkv"])
        let list = drive.folder.appendingPathComponent("list.m3u")
        try Data("#EXTM3U\nE1.mkv\nE2.mkv\n".utf8).write(to: list)
        await playsAfterTryAgain(try await failed { opened([list]) }, ["E1.mkv", "E2.mkv"])
    }

    func testSeveralFiles() async throws {
        let was = Preferences.shared.openMultipleAsPlaylist
        Preferences.shared.openMultipleAsPlaylist = true
        defer { Preferences.shared.openMultipleAsPlaylist = was }
        let files = try copies(["E1.mkv", "E2.mkv", "E3.mkv"])
        await playsAfterTryAgain(try await failed { opened(files) }, ["E1.mkv", "E2.mkv", "E3.mkv"])
    }

    func testAFolderDroppedOnAWindow() async throws {
        let folder = try season(), model = model()
        defer { model.shutdown() }
        _ = try await failed { XCTAssertTrue(WindowManager.shared.drop([folder], on: model)); return model }
        await playsAfterTryAgain(model, ["E1.mkv", "E2.mkv"])
    }

    func testAFolderFromTheCommandLine() async throws {
        let folder = try season(), before = WindowManager.shared.current
        var options = LaunchOptions()
        options.inputs = [folder.path]
        WindowManager.shared.current = nil
        let model = try await failed {
            WindowManager.shared.openFromCommandLine(options)
            await wait(8) { WindowManager.shared.current != nil }
            return WindowManager.shared.current
        }
        await playsAfterTryAgain(model, ["E1.mkv", "E2.mkv"])
        WindowManager.shared.current = before
    }

    /// The share went away for good meanwhile: the card stays and says so, and works once the folder is back.
    func testAFolderThatIsGoneKeepsItsCard() async throws {
        let folder = try season(), away = drive.folder.appendingPathComponent("elsewhere", isDirectory: true)
        let model = try await failed { opened([folder]) }
        try FileManager.default.moveItem(at: folder, to: away)
        XCTAssertTrue(model.retryFailedOpen())
        await wait(5) { model.status == .failed("The file was not found.") }
        XCTAssertEqual(model.status, .failed("The file was not found."))
        try FileManager.default.moveItem(at: away, to: folder)
        await playsAfterTryAgain(model, ["E1.mkv", "E2.mkv"])
    }

    /// What was asked for is forgotten with the next open.
    func testALaterFilmIsTriedByItself() async throws {
        let folder = try season(), film = drive.folder.appendingPathComponent("later.mkv")
        let model = try await failed { opened([folder]) }
        model.open(film)
        await wait(5) { isFailed(model) && model.url?.lastPathComponent == "later.mkv" }
        XCTAssertTrue(isFailed(model))
        _ = try copies(["later.mkv"])
        XCTAssertTrue(model.retryFailedOpen())
        await wait(10) { model.status == .ready }
        XCTAssertEqual(model.url?.lastPathComponent, "later.mkv")
        XCTAssertEqual(model.status, .ready)
    }

    /// A folder that takes longer than the limit to walk is not a silent drive: every file it passes is a sign of life.
    func testALongWalkIsNotASilentDrive() async throws {
        drive.wake()
        let folders = try (0..<12).map { n in
            let folder = drive.folder.appendingPathComponent("d\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("notes.txt"))
            return folder
        }
        let answer = DriveQuestions.ask(about: drive.folder.path) { () -> Bool in
            for folder in folders { Thread.sleep(forTimeInterval: 0.25); _ = PlaylistImport.mediaFiles(in: folder) }
            return true
        }
        let done = await answer.later(within: 1.2)
        XCTAssertEqual(done, true, "a drive that answers all the time was given up")
    }
}

/// A station's playlist address that cannot be read.
@MainActor
final class HuntP4StationTests: HuntP4Case {
    private let dead = URL(string: "http://127.0.0.1:9/radio.pls")!

    private func hasServerCard(_ model: PlayerModel) -> Bool { model.status == .failed("Could not reach the server") }

    func testTheCardIsAboutTheStation() async throws {
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.openNetworkStream(dead)
        await wait { isFailed(model) }
        XCTAssertTrue(hasServerCard(model), "\(model.status)")
        XCTAssertEqual(model.failedAddress, dead)
        XCTAssertTrue(FailureWording.plain(for: "Could not reach the server", fileExists: false, isRemote: true).hasPrefix("Reel could not reach the server"))
        XCTAssertTrue(FailureWording.plain(for: "The server did not answer in time", fileExists: true, isRemote: true).hasPrefix("Reel could not reach the server"))
        XCTAssertTrue(model.retryFailedOpen())
        await wait { isFailed(model) }
        XCTAssertEqual(model.failedAddress, dead)
        model.close()
        XCTAssertNil(model.failedAddress)
        XCTAssertFalse(model.retryFailedOpen(), "nothing failed in an empty window")
    }

    func testTheCardOfAFailedFilmBecomesTheStations() async throws {
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        let gone = try scratch().appendingPathComponent("gone.mkv")
        model.open(gone)
        await wait { isFailed(model) }
        XCTAssertEqual(model.failedAddress?.lastPathComponent, "gone.mkv")
        model.openNetworkStream(dead)
        await wait { self.hasServerCard(model) }
        XCTAssertEqual(model.failedAddress, dead)
        try FileManager.default.copyItem(at: try clip(), to: gone)
        XCTAssertTrue(model.retryFailedOpen())
        await wait(3) { model.status == .ready }
        XCTAssertNotEqual(model.url?.lastPathComponent, "gone.mkv", "Try Again on the station's card opened the film")
        XCTAssertEqual(model.failedAddress, dead)
    }

    func testTryAgainPlaysAStationThatIsBack() async throws {
        let server = try StubServer()
        defer { server.stop() }
        let film = HuntO6Case.root.appendingPathComponent("Fixtures/pattern-mpeg2-mp2.ts")
        try reelSkipUnless(FileManager.default.fileExists(atPath: film.path), "the fixture is not built")
        server.serve("/stream.ts", data: try Data(contentsOf: film), .init(contentType: "video/mp2t"))
        let asked = NSLock()
        nonisolated(unsafe) var times = 0
        server.route("/radio.pls") { [server] _, conn in
            let n = asked.withLock { times += 1; return times }
            if n == 1 { server.respond(conn, status: "503 Service Unavailable", type: "text/plain", text: ""); return }
            server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=\(server.base("/stream.ts").absoluteString)\nNumberOfEntries=1\n")
        }
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.openNetworkStream(server.base("/radio.pls"))
        await wait { isFailed(model) }
        XCTAssertEqual(model.status, .failed("The server answered 503"))
        XCTAssertTrue(model.retryFailedOpen())
        await wait { model.status == .ready }
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.failedAddress?.lastPathComponent, "stream.ts")
    }

    /// A station address dropped on a film: when it cannot be read, the film goes on and can be paused.
    func testAPlayingFilmGoesOn() async throws {
        let model = PlayerModel(preferences: preferences())
        defer { model.shutdown() }
        model.isMuted = true
        model.open(try clip(seconds: 90))
        await wait { model.status == .ready && model.isPlaying }
        model.openAddress(dead)
        await wait { isFailed(model) || model.hud?.text?.contains("Could not reach the server") == true }
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.hud?.text?.contains("Could not reach the server"), true, model.hud?.text ?? "no message")
        let place = model.currentTime
        await wait(5) { model.currentTime > place + 0.5 }
        XCTAssertGreaterThan(model.currentTime, place + 0.5)
        model.togglePlayPause()
        await wait(3) { !model.isPlaying }
        XCTAssertFalse(model.isPlaying)
    }
}
