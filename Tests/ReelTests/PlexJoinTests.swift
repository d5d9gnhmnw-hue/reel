import AppKit
import XCTest
@testable import Reel

/// The three lanes together: the stand-in server, and everything else as in the app, with the app's own ways between them. Nothing here is a stand-in of a lane for another one.
/// (Two things are the tests': the sign-in is kept in memory, and the "browser" says yes by itself.)
@MainActor
final class PlexJoinTests: XCTestCase {
    private var standIn: PlexStandIn!
    private var transport: PlexURLTransport!
    private var secrets: PlexMemorySecrets!
    private var saved: PlexHouseServices!
    private var savedHDR = InterfaceHDRStrength.off
    private let house = PlexHouse.shared
    private var film: PlayerModel!

    private func start(realDurations: Bool = true, media: String = "chapters-titled.mkv") throws {
        var options = PlexStandIn.Options()
        options.media = [try PXSeam.fixture(media)]
        options.realDurations = realDurations
        let standIn = try PlexStandIn(options), transport = PlexURLTransport(), secrets = PlexMemorySecrets()
        self.standIn = standIn
        self.transport = transport
        self.secrets = secrets
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        house.services = PlexHouseServices(
            account: account,
            client: { server, justSignedIn in await PlexNet.client(for: server, justSignedIn: justSignedIn, transport: transport, secrets: secrets, account: account) },
            desk: saved.desk,
            browse: { _ in try? standIn.claim() },
            retryWaits: [0.3, 0.3])
    }

    override func setUp() {
        _ = NSApplication.shared
        PlexFeature.forced = true
        savedHDR = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .off
        saved = house.services
        LogStore.shared.clear()
    }

    override func tearDown() {
        WindowManager.shared.controllers.forEach { $0.window?.close() }
        house.windows.forEach { $0.close() }
        house.forget()
        K6.spin(6) { !PlexHouse.isLeaving }
        house.services = saved
        film = nil
        transport?.close()
        standIn?.stop()
        (standIn, transport, secrets) = (nil, nil, nil)
        Preferences.shared.interfaceHDR = savedHDR
        PlexFeature.forced = nil
    }

    @discardableResult
    private func wait(_ what: String, _ seconds: Double = 12, line: UInt = #line, _ done: () -> Bool) -> Bool {
        K6.spin(seconds) { done() }
        let isDone = done()
        XCTAssertTrue(isDone, "waited for \(what)", line: line)
        return isDone
    }

    /// From the first page to the wall: the sign-in in the "browser", the question about encryption (the stand-in has none), the films.
    private func signIn() throws -> (PlexWindow, PlexCatalog) {
        house.show()
        let window = try XCTUnwrap(house.windows.first)
        wait("the first page") { house.entry == .signIn(nil) }
        house.startSignIn()
        wait("the question about encryption", 25) { if case .unencrypted = house.entry { true } else { false } }
        guard case .unencrypted(let server) = house.entry else { throw reelSkip("no question: \(house.entry)") }
        XCTAssertEqual(try standIn.counts().wrongToken, 0)
        house.allowUnencrypted(server)
        wait("the server") { house.showsServer && !house.libraries.isEmpty }
        XCTAssertEqual(window.navigation.place, .watch, "where a window starts")
        window.navigation.go(to: .library("1"))
        wait("the wall") { PlexCommands.catalog(window)?.count == 20_000 }
        return (window, try XCTUnwrap(PlexCommands.catalog(window)))
    }

    /// An empty player window, silent: the next title opens in it.
    private func player() -> PlayerModel {
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        film = model
        return model
    }

    private func item(_ id: PlexItemID) throws -> [String: Any] { try XCTUnwrap(standIn.get("/library/metadata/\(id.raw)").items.first) }

    /// The whole evening, in one go.
    func testAnEveningFromTheSignInToTheSignOut() throws {
        try start()
        let (window, films) = try signIn()
        XCTAssertEqual(window.title, "Films")
        wait("the count under the title") { window.subtitle == "20,000 films" }
        let wall = try XCTUnwrap(PlexCommands.wall(in: window.contentView, of: films))
        weak var deskThen = house.desk

        // The second film of the newest (that has a name: the stand-in has some without), which was left at 0:12 on another device.
        let version = films.version
        films.arrange(.added, show: .everything)
        wait("the newest first") { films.version > version && (films.title(at: 0)?.addedAt ?? 0) >= (films.title(at: 1)?.addedAt ?? 1) }
        let place = try XCTUnwrap((0..<12).filter { films.title(at: $0)?.title.isEmpty == false }.dropFirst().first)
        let second = try XCTUnwrap(films.title(at: place))
        XCTAssertEqual(try standIn.get("/:/timeline?ratingKey=\(second.id.raw)&key=/library/metadata/\(second.id.raw)&state=stopped&time=12000", method: "POST").status, 200)
        wall.open(second)
        XCTAssertEqual(window.navigation.place, .film(second.id))
        wait("its page") { window.title == second.title && window.firstResponder is PlexFilmKeyView }
        let model = player()
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                   characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        window.sendEvent(enter)
        wait("the film", 25) { model.isPlaying && model.currentTime > 12.3 || PXSeam.failure(model) != nil }
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        XCTAssertEqual(model.currentTime, 12, accuracy: 3)
        XCTAssertEqual(model.title, second.title)
        XCTAssertTrue(house.windows.contains { $0 === window }, "it plays in a window of its own")
        model.seek(to: 20)
        wait("the jump") { model.currentTime > 20.2 }
        model.pause()
        K6.spin(0.6)
        let left = model.currentTime
        // The window of the film is closed: the server knows the place, and so does the wall.
        model.windowController?.window?.close()
        wait("the new place on the wall") { films.title(at: place).map { abs(Double($0.place) - left) < 1.5 } ?? false }
        XCTAssertEqual(try item(second.id)["viewOffset"] as? Double ?? 0, left * 1000, accuracy: 1_500)
        XCTAssertEqual(PlexOutbox.shared.all.count, 0, "nothing is unsent")

        // A show, and one episode marked as watched.
        window.navigation.go(to: .library("2"))
        wait("the shows") { PlexCommands.catalog(window)?.count == 400 }
        let shows = try XCTUnwrap(PlexCommands.catalog(window))
        let show = try XCTUnwrap((0..<12).compactMap(shows.title(at:)).first { $0.watched == .no && !$0.title.isEmpty })
        PlexCommands.open(show, in: window)
        XCTAssertEqual(window.navigation.place, .show(show.id))
        wait("the list of episodes") { window.title == show.title }
        let desk = try XCTUnwrap(house.desk), queries = desk.queries
        let episodes = try PXPlay.finish { try await queries.episodes(of: show.id) }
        XCTAssertGreaterThan(episodes.count, 3)
        PlexCommands.send([episodes[0].id], watched: true, to: desk, shows, house) {}   // (as the list of episodes does it)
        wait("the mark on the server") { (try? item(episodes[0].id)["viewCount"] as? Int) ?? 0 == 1 }
        wait("the mark at its show") { (0..<400).compactMap(shows.title(at:)).first { $0.id == show.id }?.watched == .partly(left: episodes.count - 1) }

        // Two episodes in a row.
        let screen = player()
        PlexPlayer.play(episodes.map { PlexPlayable($0) }, startingAt: 1, from: .resume, server: desk.server.id)
        wait("the second episode", 25) { screen.isPlaying && screen.currentTime > 0.3 || PXSeam.failure(screen) != nil }
        XCTAssertTrue(screen.isPlaying, "\(screen.status)")
        XCTAssertEqual(screen.title, PlexPlayable(episodes[1]).title)
        screen.seek(to: screen.duration - 1.5)
        wait("the third episode", 25) { screen.title == PlexPlayable(episodes[2]).title && screen.isPlaying && screen.currentTime > 0.3 }
        wait("the second one is watched") { (try? item(episodes[1].id)["viewCount"] as? Int) ?? 0 == 1 }

        // The server goes away while it plays, and comes back.
        try standIn.fault("gone")
        house.tryAgain()
        wait("the word about it") { house.isStale }
        XCTAssertTrue(house.notice?.contains("does not answer") == true, "\(house.notice ?? "")")
        XCTAssertEqual(films.count, 20_000, "what was seen stays")
        try standIn.faultsOff()
        house.tryAgain()
        wait("the server again") { house.error == nil && !house.isStale }
        wait("the film goes on", 25) { screen.isPlaying }

        // Signing out while it plays.
        XCTAssertGreaterThan(PlexDisk.shared.bytes(.titles), 0)
        let name = desk.server.name, playing = try XCTUnwrap(screen.url)
        house.forget()
        XCTAssertEqual(PXSeam.failure(screen), PlexError.notSignedIn.sentence)
        XCTAssertNil(screen.engine)
        XCTAssertFalse(house.showsServer)
        XCTAssertEqual(house.entry, .signIn(nil))
        XCTAssertNil(SourceItems.provider(for: playing))
        wait("the end of the sign-out", 6) { !PlexHouse.isLeaving }
        XCTAssertGreaterThan(try standIn.counts().kinds["signout"] ?? 0, 0)
        let stopped = try standIn.requests(last: 500).last { $0.path == "/:/timeline" && $0.query["ratingKey"] == episodes[2].id.raw }
        XCTAssertEqual(stopped?.query["state"], "stopped", "the server still heard where it stood")
        window.close()
        screen.windowController?.window?.close()

        // Nothing of the account is left: in files,
        let files = FileManager.default.enumerator(at: PlexDisk.shared.root, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.pathExtension } ?? []
        XCTAssertEqual(files.filter { !$0.isEmpty }, [])
        XCTAssertEqual(PlexOutbox.shared.all.count, 0)
        // in the store of secrets,
        XCTAssertNil(secrets.read()?.accountToken)
        XCTAssertEqual(secrets.read()?.serverTokens.count ?? 0, 0)
        // in the settings,
        let settings = "\(Preferences.shared.defaults.dictionaryRepresentation())"
        for word in [PlexItemAddress.scheme, name, second.title, show.title, episodes[2].title.title, "STAND-IN-TOKEN", desk.server.id.raw] {
            XCTAssertFalse(settings.contains(word), "\(word) is in the settings")
        }
        XCTAssertNil(Preferences.shared.defaults.object(forKey: PlexHouse.serverKey))
        XCTAssertNil(Preferences.shared.defaults.object(forKey: PlexHouse.signedInKey))
        // and in memory: no title's name, no page of the server, no way to it.
        XCTAssertNil(PlaylistMetadata.shared.declared[playing], "a name stays")
        XCTAssertNil(PlexPlayer.provider.entry(playing))
        XCTAssertEqual(PlexPlayer.provider.allLinks.count, 0)
        XCTAssertNil(PlexTrace.shared.line)
        _ = deskThen
        // The log holds no name, no address and no token.
        let log = LogStore.shared.snapshot().map(\.message).joined(separator: "\n")
        for word in ["STAND-IN-TOKEN", name, second.title, show.title, "127.0.0.1:\(standIn.server.port ?? 0)"] { XCTAssertFalse(log.contains(word), "\(word) is in the log") }
    }

    // MARK: The next start

    /// What was seen the last time is there at once, also when the server sleeps; it is asked for only what is new, and the sign-in is read when the window opens.
    func testTheNextStartShowsWhatWasSeenWhileTheServerSleeps() throws {
        try start()
        let (window, films) = try signIn()
        let first = films.title(at: 0)
        K6.spin(20) { PlexDisk.shared.bytes(.titles) > 500_000 }
        window.close()
        try standIn.fault("gone")

        let next = PlexHouse()
        defer { next.windows.forEach { $0.close() } }
        next.services = house.services
        XCTAssertTrue(next.wasSignedIn)
        next.launched()
        K6.spin(0.3)
        XCTAssertNil(next.desk, "nobody has opened anything")
        next.show()
        let again = try XCTUnwrap(next.windows.first)
        wait("the libraries of the last time") { next.showsServer && next.libraries.map(\.id) == ["1", "2"] }
        again.navigation.go(to: .library("1"))
        wait("its films") { PlexCommands.catalog(again)?.count == 20_000 }
        XCTAssertEqual(PlexCommands.catalog(again)?.title(at: 0), first)
        wait("the word about it", 25) { next.isStale }
        XCTAssertEqual(next.line, "Does not answer")
        XCTAssertTrue(next.notice?.contains("does not answer") == true, "\(next.notice ?? "")")
        XCTAssertNotNil(PlexMenuState(again, selection: [first!.id]).play, "it cannot be played now")

        try standIn.faultsOff()
        try standIn.reset()
        next.tryAgain()
        wait("the answer") { next.error == nil && !next.isStale }
        wait("the look of the wall") { ((try? standIn.counts())?.kinds["sections"] ?? 0) + ((try? standIn.requests(last: 50).count) ?? 0) > 1 }
        K6.spin(0.5)
        XCTAssertFalse(try standIn.requests(last: 50).contains { $0.path.hasSuffix("/all") && $0.path != "/library/sections/all" }, "nothing has changed, so no list is read again")
    }

    /// The first try of the trial: the libraries come, a list does not. The page says why, and Load Again cures it.
    func testAListTheServerDoesNotGiveSaysWhyAndComesWithLoadAgain() throws {
        // (The trial had the walls only. The start page asks for the same list, and what it asks next would be the last thing said.)
        PlexPage.off = Set(PlexPage.allCases)
        defer { PlexPage.off = [] }
        try start()
        try standIn.fault("status", ["code": "503", "path": "/library/sections/1/all"])
        house.show()
        let window = try XCTUnwrap(house.windows.first)
        wait("the first page") { house.entry == .signIn(nil) }
        house.startSignIn()
        wait("the question about encryption", 25) { if case .unencrypted = house.entry { true } else { false } }
        if case .unencrypted(let server) = house.entry { house.allowUnencrypted(server) }
        wait("the libraries") { !house.libraries.isEmpty }
        window.navigation.go(to: .library("1"))
        let films = try XCTUnwrap(PlexCommands.catalog(window))
        wait("the reason") { films.failure != nil }
        XCTAssertEqual(films.version, 0)
        XCTAssertEqual(window.subtitle, "", "no count of something that is not there")
        XCTAssertTrue(PlexTrace.shared.line?.contains("503") == true, PlexTrace.shared.line ?? "no detail")
        try standIn.faultsOff()
        house.loadAgain(window)
        wait("the films") { films.count == 20_000 }
        XCTAssertNil(films.failure)
    }

    /// A title is opened while no window of the server was open since the start (from a playlist, or Open Recent).
    func testATitleOpensWithoutAWindowOfTheServer() throws {
        try start()
        let (window, films) = try signIn()
        let named = try XCTUnwrap((0..<20_000).lazy.compactMap(films.title(at:)).first { !$0.title.isEmpty })
        window.close()
        let server = try XCTUnwrap(house.desk?.server.id)
        PlexPlayer.provider.forgetAll()
        house.desk = nil
        let model = player()
        model.open(PlexItemAddress(server: server, item: named.id, part: 0).url)
        wait("the film", 25) { model.isPlaying && model.currentTime > 0.2 || PXSeam.failure(model) != nil }
        XCTAssertTrue(model.isPlaying, "\(model.status)")
        XCTAssertEqual(model.title, named.title)
        XCTAssertTrue(house.windows.isEmpty)
        XCTAssertTrue(house.isWatching, "the network is watched while it plays")
        model.windowController?.window?.close()
        wait("nobody watches any more") { !house.isWatching }
    }

    // MARK: Check This Server

    func testTheCheckReadsTheSelectedTitleAndCopiesNothingByItself() throws {
        try start()
        let (window, films) = try signIn()
        XCTAssertNil(PlexServerCheck.reason(house))
        let desk = try XCTUnwrap(house.desk), client = try XCTUnwrap(house.client(of: desk.server.id) as? PlexServerClient)
        let copied = NSPasteboard.general.changeCount
        let wall = try XCTUnwrap(PlexCommands.wall(in: window.contentView, of: films))
        wait("the posters") { !wall.cells.isEmpty }
        let house = house
        let first = try PXPlay.finish { await PlexServerCheck.title(house, window, desk) }
        XCTAssertEqual(first, films.title(at: 0)?.id, "with nothing selected the first film")
        window.navigation.go(to: .library("2"))
        wait("the shows") { PlexCommands.catalog(window)?.count == 400 }
        let show = try XCTUnwrap(PlexCommands.catalog(window)?.title(at: 0)?.id)
        let episode = try XCTUnwrap(try PXPlay.finish { await PlexServerCheck.title(house, window, desk) })
        XCTAssertEqual(try item(episode)["grandparentRatingKey"] as? String, show.raw)

        let check = PlexServerCheck()
        XCTAssertEqual(check.state, .checking)
        let title = try XCTUnwrap(films.title(at: 3)?.id)
        Task { await check.run(client: client, server: desk.server, libraries: house.libraries) { title } }
        wait("the text", 30) { check.state != .checking }
        guard case .done(let text) = check.state else { return XCTFail("\(check.state)") }
        for part in ["Server version: ", "Server's decision: 1000", "Ranges: yes", "Opened in "] { XCTAssertTrue(text.contains(part), "\(part)\n\(text)") }
        for secret in ["STAND-IN-TOKEN", desk.server.name, "127.0.0.1", films.title(at: 3)!.title] where !secret.isEmpty { XCTAssertFalse(text.contains(secret), "\(secret)\n\(text)") }
        XCTAssertEqual(NSPasteboard.general.changeCount, copied, "only the button copies")

        // The sheet has its size from the start and keeps it.
        PlexServerCheck.show(house)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let size = sheet.frame.size
        PlexServerCheck.show(house)
        XCTAssertEqual(window.sheets.count, 1, "one at a time")
        K6.spin(3)
        XCTAssertEqual(sheet.frame.size, size)
        window.endSheet(sheet)
        window.close()
        XCTAssertNotNil(PlexServerCheck.reason(house), "without a window there is nothing to check")
    }

    // MARK: What stays in memory

    /// A request that is done is let go at once, not when its time limit would have ended (No. 18 of the check of PX-DATA).
    func testFinishedRequestsAreLetGo() throws {
        try start()
        let transport = try XCTUnwrap(self.transport), server = standIn.server
        func ask(_ count: Int) throws {
            try PXPlay.finish(60) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0..<6 {
                        group.addTask { for _ in 0..<count / 6 { _ = try await transport.data(for: URLRequest(url: server.appendingPathComponent("identity")), maxBytes: 1 << 20, seconds: 120) } }
                    }
                    try await group.waitForAll()
                }
            }
        }
        try ask(600)
        let before = LibraryDebug.footprintMegabytes()
        try ask(6_000)
        let more = LibraryDebug.footprintMegabytes() - before
        print("JOIN 6,000 finished requests: \(more) MB more")
        XCTAssertLessThan(more, 15)
    }
}
