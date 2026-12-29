import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The pages as a person uses them, one after another, with the stand-in server and everything else as in the app (PlexJoinTests says which two things are the tests').
@MainActor
final class PlexJoinStoryTests: XCTestCase {
    private var standIn: PlexStandIn!
    private var transport: PlexURLTransport!
    private var secrets: PlexMemorySecrets!
    private var saved: PlexHouseServices!
    private var savedHDR = InterfaceHDRStrength.off
    private var keepsWindows: (() -> Bool)!
    private let house = PlexHouse.shared

    override func setUp() async throws {
        _ = NSApplication.shared
        PlexFeature.forced = true
        savedHDR = Preferences.shared.interfaceHDR
        Preferences.shared.interfaceHDR = .off
        saved = house.services
        keepsWindows = PlexRestoration.systemKeepsWindows
        PlexRestoration.systemKeepsWindows = { false }
        PlexFlight.shared.reduceMotion = { true }
        var options = PlexStandIn.Options()
        options.media = [try PXSeam.fixture("chapters-titled.mkv")]
        options.realDurations = true
        let standIn = try PlexStandIn(options), transport = PlexURLTransport(), secrets = PlexMemorySecrets()
        (self.standIn, self.transport, self.secrets) = (standIn, transport, secrets)
        let account = PlexAccount(transport: transport, secrets: secrets, tv: standIn.tv, clients: standIn.tv)
        house.services = PlexHouseServices(
            account: account,
            client: { server, justSignedIn in await PlexNet.client(for: server, justSignedIn: justSignedIn, transport: transport, secrets: secrets, account: account) },
            desk: saved.desk,
            browse: { _ in try? standIn.claim() },
            retryWaits: [0.3, 0.3])
    }

    override func tearDown() async throws {
        WindowManager.shared.controllers.forEach { $0.window?.close() }
        house.windows.forEach { $0.close() }
        house.forget()
        await house.hasLeft()
        PlexRestoration.reset()
        PlexRestoration.house = { .shared }
        PlexRestoration.systemKeepsWindows = keepsWindows
        PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        house.services = saved
        transport?.close()
        standIn?.stop()
        (standIn, transport, secrets) = (nil, nil, nil)
        Preferences.shared.interfaceHDR = savedHDR
        PlexPage.off = []
        PlexFeature.forced = nil
    }

    // MARK: Tools

    @discardableResult
    private func wait(_ what: String, _ seconds: Double = 12, line: UInt = #line, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        let isDone = done()
        XCTAssertTrue(isDone, "waited for \(what)", line: line)
        return isDone
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func signIn() async throws -> PlexWindow {
        if house.windows.isEmpty { house.show() }
        let window = try XCTUnwrap(house.windows.first)
        await wait("the first page") { house.entry == .signIn(nil) }
        house.startSignIn()
        await wait("the question about encryption, or the server", 25) { if case .unencrypted = house.entry { true } else { house.showsServer && !house.libraries.isEmpty } }
        if case .unencrypted(let server) = house.entry { house.allowUnencrypted(server) }
        await wait("the server") { house.showsServer && !house.libraries.isEmpty }
        return window
    }

    private func wall(_ window: PlexWindow, _ library: String = "1", _ count: Int = 20_000) async throws -> (PlexWallGrid, PlexCatalog) {
        window.navigation.go(to: .library(library))
        await wait("the wall") { PlexCommands.catalog(window)?.count == count && window.wall?.geometry.count == count }
        return (try XCTUnwrap(window.wall), try XCTUnwrap(PlexCommands.catalog(window)))
    }

    private enum Key { static let enter = (UInt16(36), "\r"), space = (UInt16(49), " "), escape = (UInt16(53), "\u{1B}"), right = (UInt16(124), "\u{F703}"), left = (UInt16(123), "\u{F702}"), down = (UInt16(125), "\u{F701}") }

    /// As from the keyboard, to the window.
    private func press(_ key: (UInt16, String), _ window: NSWindow, line: UInt = #line) {
        let flags: NSEvent.ModifierFlags = (123...126).contains(key.0) ? [.numericPad, .function] : []
        for kind in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                               characters: key.1, charactersIgnoringModifiers: key.1, isARepeat: false, keyCode: key.0) else { return XCTFail("no event", line: line) }
            window.sendEvent(event)
        }
    }

    private func player() -> PlayerModel {
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        return model
    }

    private func item(_ id: PlexItemID) throws -> [String: Any] { try XCTUnwrap(standIn.get("/library/metadata/\(id.raw)").items.first) }

    // MARK: Watch

    /// Reel starts, Return: on with the film of yesterday. An episode ends: Watch goes on with the next one.
    func testWatchGoesOnWithReturnAndShowsTheNextEpisodeAfterOneHasEnded() async throws {
        let window = try await signIn()
        XCTAssertEqual(window.navigation.place, .watch)
        let desk = try XCTUnwrap(house.desk), page = PlexWatchPages.model(for: window.navigation, desk: desk)
        await wait("what was started") { page.stage != nil }
        let stage = try XCTUnwrap(page.stage), screen = player()
        window.makeKeyAndOrderFront(nil)
        await pause(0.3)
        press(Key.enter, window)
        await wait("the title of the stage", 25) { screen.isPlaying && screen.currentTime > 0.2 || PXSeam.failure(screen) != nil }
        XCTAssertTrue(screen.isPlaying, "\(screen.status)")
        XCTAssertEqual(screen.title, PlexWords.playable(stage).title)
        XCTAssertGreaterThanOrEqual(screen.currentTime, Double(stage.title.place) - 1)
        screen.windowController?.window?.close()

        // An episode, to its end.
        let one = try XCTUnwrap(page.started.first { $0.episode != nil && $0.id != stage.id && $0.title.title.isEmpty == false }), show = try XCTUnwrap(one.episode?.show)
        let episodes = try await desk.queries.episodes(of: show)
        let at = try XCTUnwrap(episodes.firstIndex { $0.id == one.id })
        XCTAssertGreaterThan(episodes.count, at + 1)
        let next = player()
        page.play(one, from: .resume)
        await wait("the episode", 25) { next.isPlaying && next.duration > 1 || PXSeam.failure(next) != nil }
        XCTAssertEqual(next.title, PlexWords.playable(one).title)
        next.seek(to: next.duration - 1.2)
        await wait("the one after it", 25) { next.title == PlexWords.playable(episodes[at + 1]).title && next.isPlaying }
        next.windowController?.window?.close()
        await wait("the next episode on the stage") { page.stage?.id == episodes[at + 1].id }
        XCTAssertFalse(page.started.contains { $0.id == one.id }, "the one that was seen is not one to go on with")
    }

    /// Space on Watch: the look, and afterward the page has its keys again.
    func testSpaceOnWatchAndOnAShowLooksAndGivesTheKeysBack() async throws {
        let window = try await signIn()
        let desk = try XCTUnwrap(house.desk), page = PlexWatchPages.model(for: window.navigation, desk: desk)
        await wait("the page") { page.stage != nil && page.others.count > 1 }
        window.makeKeyAndOrderFront(nil)
        await pause(0.3)
        press(Key.right, window)
        await wait("the first card") { page.selection == .card(page.others[0].id) }
        press(Key.space, window)
        await wait("the look") { PlexLookOverlay.current(in: window)?.model.id == page.others[0].id }
        press(Key.space, window)
        await wait("the look has gone") { PlexLookOverlay.current(in: window) == nil }
        press(Key.right, window)
        await wait("the keys are the page's again") { page.selection == .card(page.others[1].id) }

        let (_, shows) = try await wall(window, "2", 400)
        let show = try XCTUnwrap((0..<20).compactMap(shows.title(at:)).first { !$0.title.isEmpty && $0.watched == .no })
        PlexCommands.open(show, in: window)
        let list = PlexShowPages.model(for: window.navigation, desk: desk, id: show.id)
        await wait("the episodes") { list.episodes.count > 3 && list.selected != nil }
        await pause(0.3)
        let first = try XCTUnwrap(list.selected)
        press(Key.space, window)
        await wait("the look of the episode") { PlexLookOverlay.current(in: window)?.model.id == list.episodes[first].id }
        press(Key.escape, window)
        await wait("the look has gone") { PlexLookOverlay.current(in: window) == nil }
        XCTAssertEqual(window.navigation.place, .show(show.id), "Escape closed the look, not the page")
        press(Key.down, window)
        await wait("the next row") { list.selected == first + 1 }
    }

    // MARK: Films

    /// Space, arrows and Return on the wall, then the film's page: on and back with the arrows, another file of it, and Return plays.
    func testFromTheWallThroughTheLookToAFilmsPageAndIntoThePlayer() async throws {
        let window = try await signIn()
        let (grid, films) = try await wall(window)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(grid)
        let start = try XCTUnwrap((1..<60).first { at in (at...at + 2).allSatisfy { films.title(at: $0)?.title.isEmpty == false } })
        grid.select(start)
        press(Key.space, window)
        let look = try XCTUnwrap(PlexLookOverlay.current(in: window))
        await wait("the summary") { look.model.details != nil }
        press(Key.right, window)
        XCTAssertEqual(look.model.id, films.title(at: start + 1)?.id)
        press(Key.enter, window)
        let second = try XCTUnwrap(films.title(at: start + 1)), third = try XCTUnwrap(films.title(at: start + 2))
        XCTAssertEqual(window.navigation.place, .film(second.id))
        await wait("the page's name and place") { window.title == second.title && window.subtitle == PlexFilmWords.position(start + 2, of: 20_000) }
        await wait("the page's keys") { window.firstResponder is PlexFilmKeyView }
        press(Key.right, window)
        await wait("the film after it") { window.title == third.title && window.subtitle == PlexFilmWords.position(start + 3, of: 20_000) }
        XCTAssertEqual(window.navigation.place, .film(third.id), "a window of its own and the next start mean this film")
        XCTAssertEqual(window.navigation.behind.last, .library("1"), "Back leads to the wall")
        press(Key.left, window)
        await wait("back to the second") { window.navigation.place == .film(second.id) && window.title == second.title }
        await pause(0.5)
        let screen = player()
        press(Key.enter, window)
        await wait("the film", 25) { screen.isPlaying && screen.currentTime > 0.2 || PXSeam.failure(screen) != nil }
        XCTAssertTrue(screen.isPlaying, "\(screen.status)")
        XCTAssertEqual(screen.title, second.title)
        screen.windowController?.window?.close()
        press(Key.escape, window)
        await wait("the wall") { window.isOnWall }
        XCTAssertTrue(window.wall === grid, "the same wall")
        XCTAssertEqual(grid.cursorIndex, start + 1)

        // A mark on a film's page: Watch no longer goes on with it.
        let desk = try XCTUnwrap(house.desk), watch = PlexWatchModel(desk: desk)
        watch.appeared()
        await watch.settle()
        let begun = try XCTUnwrap(watch.started.first { $0.episode == nil }), page = PlexFilmModel(desk: desk, catalog: films, id: begun.id)
        await page.load()
        try await page.mark(watched: true)
        XCTAssertFalse(watch.started.contains { $0.id == begun.id })
        XCTAssertEqual(try item(begun.id)["viewCount"] as? Int, 1)

        // A film with two files: the one that was chosen is the one that is asked for, in the app's own way to the server.
        let model = PlexFilmModel(desk: try XCTUnwrap(house.desk), catalog: nil, id: PlexItemID("100005")!)
        await model.load()
        let best = try XCTUnwrap(model.best), other = try XCTUnwrap(model.details?.versions.first { $0.id != best.id })
        model.choose(other.id)
        let next = player()
        PlexFilmPlay.play(model, from: .beginning)
        await wait("the other file", 25) { next.isPlaying || PXSeam.failure(next) != nil }
        let asked = try standIn.requests(last: 400).last { $0.path == "/video/:/transcode/universal/decision" }
        XCTAssertEqual(asked?.query["mediaIndex"], String(other.index))
    }

    // MARK: A show

    func testAShowIsMarkedUpToAnEpisode() async throws {
        let window = try await signIn()
        let (_, shows) = try await wall(window, "2", 400)
        let desk = try XCTUnwrap(house.desk)
        let show = try XCTUnwrap((0..<8).compactMap(shows.title(at:)).first { $0.watched == .no && !$0.title.isEmpty })
        PlexCommands.open(show, in: window)
        XCTAssertEqual(window.navigation.place, .show(show.id))
        let list = PlexShowPages.model(for: window.navigation, desk: desk, id: show.id)
        await wait("the episodes") { list.episodes.count > 6 && window.title == show.title }
        let count = list.episodes.count
        list.markAllBefore(4)
        await wait("the marks on the server") { (0..<4).allSatisfy { ((try? item(list.episodes[$0].id)["viewCount"] as? Int) ?? 0) == 1 } }
        XCTAssertEqual((try item(list.episodes[4].id)["viewCount"] as? Int) ?? 0, 0)
        XCTAssertEqual(list.next?.id, list.episodes[4].id, "the page goes on with the fifth")
        window.navigation.back()
        await wait("the show's mark on the wall") { (0..<400).compactMap(shows.title(at:)).first { $0.id == show.id }?.watched == .partly(left: count - 4) }
    }

    // MARK: Search

    func testASearchOpensItsFirstResultAndEscapeLeadsBack() async throws {
        let window = try await signIn()
        XCTAssertTrue(window.canSearch)
        let (_, films) = try await wall(window)
        let film = try XCTUnwrap((0..<200).compactMap(films.title(at:)).first { $0.title.count > 5 && $0.title.count < 40 })
        window.navigation.go(to: .watch)
        window.bar.typed(film.title)
        XCTAssertEqual(window.navigation.place, .search(film.title))
        await wait("the results") { PlexFind.model(of: window.navigation).map { !$0.flat.isEmpty && !$0.isAsking } ?? false }
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation))
        guard case .title(let first) = try XCTUnwrap(model.flat.first) else { return XCTFail("no title") }
        XCTAssertEqual(first.title, film.title)
        PlexSearchKeys.openFirst(in: window)
        await wait("its page") { window.navigation.place == .film(first.id) }
        await wait("its name") { window.title == first.title }
        press(Key.escape, window)
        await wait("the results again") { window.navigation.place == .search(film.title) }
        await wait("they are there") { PlexFind.model(of: window.navigation)?.flat.isEmpty == false }
        window.bar.typed("")
        XCTAssertEqual(window.navigation.place, .watch)

        // Over a narrowed wall: what only the server knows, and back to the wall as it was.
        let (_, wallAgain) = try await wall(window)
        window.bar.typed("harbor")
        await wait("the narrowed wall") { wallAgain.count < 20_000 && wallAgain.count > 0 }
        let narrowed = wallAgain.count
        window.navigation.go(to: .search("harbor"))
        await wait("the results of the wall's words") { PlexFind.model(of: window.navigation)?.groups.first { $0.kind == .films }?.items.count == PlexSearchModel.perGroup }
        window.navigation.back()
        XCTAssertEqual(window.navigation.searchText, "harbor")
        await pause(0.3)
        XCTAssertEqual(PlexCommands.catalog(window)?.count, narrowed)
    }

    // MARK: Dragging

    /// Two films from the wall onto a player window: through the pasteboard and the window's own way to take a drop. (No mouse.)
    func testTwoFilmsAreDroppedOnAPlayer() async throws {
        let window = try await signIn()
        let (_, films) = try await wall(window)
        let named = (0..<60).filter { films.title(at: $0)?.title.isEmpty == false && films.title(at: $0)?.watched != .partly(left: 0) }
        let titles = PlexDrag.titles([films.title(at: named[1])!.id, films.title(at: named[0])!.id], in: films)
        let urls = PlexDrag.offer(titles, house: house)
        let board = NSPasteboard(name: NSPasteboard.Name("reel.test.plexstory.\(ProcessInfo.processInfo.processIdentifier)"))
        board.clearContents()
        board.writeObjects(urls.map(PlexDrag.pasteboardItem))
        let read = PlaylistImport.inDragOrder(try XCTUnwrap(board.readObjects(forClasses: [NSURL.self]) as? [URL]), pasteboard: board)
        board.releaseGlobally()
        let screen = player()
        XCTAssertTrue(WindowManager.shared.drop(read, on: screen))
        await wait("the first film", 25) { screen.isPlaying && screen.currentTime > 0.2 || PXSeam.failure(screen) != nil }
        XCTAssertTrue(screen.isPlaying, "\(screen.status)")
        XCTAssertEqual(screen.playlist.items.map(\.absoluteString), urls.map(\.absoluteString))
        XCTAssertEqual(screen.title, titles[0].title)
        XCTAssertEqual(urls.map(\.shownName), titles.map(\.title))
    }

    // MARK: The next start

    /// Two windows on the same library, each with a search and an order of its own, are there again after a quit, before the server has been asked.
    func testTwoWindowsComeBackEachWithItsOwnSearch() async throws {
        PlexRestoration.systemKeepsWindows = { true }
        let one = try await signIn()
        let (_, films) = try await wall(one)
        one.bar.typed("harbor")
        await wait("the first search") { films.count < 20_000 }
        house.show(.library("1"), inNewWindow: true)
        let two = try XCTUnwrap(house.windows.last)
        await wait("the second wall") { PlexCommands.catalog(two)?.count == 20_000 }
        let orders = PlexCommands.catalog(two)?.version ?? 0
        PlexCommands.catalog(two)?.arrange(.year, show: .everything, quality: .hd720)
        await wait("what is there in 720p") { PlexCommands.catalog(two)?.version ?? 0 > orders }
        let in720 = PlexCommands.catalog(two)?.count ?? 0
        XCTAssertGreaterThan(in720, 0)
        await wait("the titles on disk", 20) { PlexDisk.shared.bytes(.titles) > 500_000 }
        await pause(0.5)
        let narrowed = films.count
        PlexRestoration.save()
        house.windows.forEach { $0.close() }

        let next = PlexHouse()
        defer { next.windows.forEach { $0.close() } }
        next.services = house.services
        PlexRestoration.house = { next }
        try standIn.fault("gone")
        XCTAssertTrue(next.wasSignedIn)
        next.launched()
        XCTAssertTrue(next.hasWindow)
        await PlexRestoration.job?.value
        XCTAssertEqual(next.windows.count, 2)
        await wait("both walls") { next.windows.allSatisfy { PlexCommands.catalog($0)?.version ?? 0 > 0 } }
        let searching = try XCTUnwrap(next.windows.first { $0.navigation.searchText == "harbor" }), whole = try XCTUnwrap(next.windows.first { $0.navigation.searchText.isEmpty })
        await wait("the search of the first") { PlexCommands.catalog(searching)?.count == narrowed }
        await wait("the order of the second") { PlexCommands.catalog(whole)?.count == in720 && PlexCommands.catalog(whole)?.sort == .year }
        XCTAssertEqual(PlexCommands.catalog(whole)?.quality, .hd720)
        XCTAssertNil(PlexCommands.catalog(searching)?.quality)
        XCTAssertEqual(PlexCommands.catalog(searching)?.sort, .title)
        try standIn.faultsOff()
        next.tryAgain()
        await wait("the server again", 20) { next.error == nil && next.seenAt != nil }
        XCTAssertEqual(next.windows.count, 2)
    }

    // MARK: Signing out

    /// What must be gone afterward; held weakly, so that the test is not the one that keeps it.
    private final class Left {
        weak var desk: PlexDesk?
        weak var page: PlexWatchModel?
        var server = PlexSample.server
        var words: [String] = []
    }

    private func go(to name: String, _ window: PlexWindow, _ left: Left) async throws {
        let desk = try XCTUnwrap(house.desk), page = PlexWatchPages.model(for: window.navigation, desk: desk)
        (left.desk, left.page, left.server) = (desk, page, desk.server)
        await wait("Watch") { page.isShown && !page.started.isEmpty }
        left.words = [desk.server.name, desk.server.id.raw, "STAND-IN-TOKEN", PlexItemAddress.scheme] + page.started.map(\.title.title).filter { $0.count > 4 }
        switch name {
        case "look on watch": PlexLookOverlay.open(try XCTUnwrap(page.stage?.title), in: window)
        case "wall": _ = try await wall(window)
        case "film":
            let (_, films) = try await wall(window)
            window.navigation.go(to: .film(films.title(at: 4)!.id))
            await wait("the film") { !PlexSeen.shared.isEmpty }
        case "show":
            let (_, shows) = try await wall(window, "2", 400)
            window.navigation.go(to: .show(shows.title(at: 4)!.id))
            await pause(0.5)
        case "search":
            window.bar.typed("harbor")
            await wait("results") { PlexFind.model(of: window.navigation)?.flat.isEmpty == false }
        default: break
        }
    }

    /// From every page: the window shows the first page at once, and nothing of the account is left.
    func testSigningOutFromEveryPageLeavesNothing() async throws {
        for name in ["watch", "look on watch", "wall", "film", "show", "search"] {
            let window = try await signIn(), left = Left()
            try await go(to: name, window, left)
            let server = left.server, words = left.words
            PlexRestoration.systemKeepsWindows = { true }
            PlexRestoration.save()
            PlexRestoration.systemKeepsWindows = { false }
            XCTAssertNotNil(Preferences.shared.defaults.data(forKey: PlexRestoration.key))
            house.forget()
            XCTAssertFalse(house.showsServer, name)
            XCTAssertEqual(house.entry, .signIn(nil), name)
            await house.hasLeft()
            await wait("the look has gone (\(name))") { PlexLookOverlay.current(in: window) == nil }
            XCTAssertEqual(window.navigation.place, .watch, name)
            XCTAssertEqual(window.navigation.behind, [], name)
            XCTAssertEqual(window.title, PlexFeature.name, name)
            XCTAssertEqual(window.subtitle, "", name)
            XCTAssertTrue(PlexSeen.shared.isEmpty, name)
            window.close()
            await wait("the desk has gone (\(name))") { left.desk == nil }
            XCTAssertNil(left.page, name)
            let settings = "\(Preferences.shared.defaults.dictionaryRepresentation())"
            for word in words { XCTAssertFalse(settings.contains(word), "\(word) is in the settings (\(name))") }
            XCTAssertNil(Preferences.shared.defaults.object(forKey: PlexRestoration.key), name)
            XCTAssertNil(Preferences.shared.defaults.object(forKey: PlexWatchModel.visitKey + server.id.raw), name)
            let files = FileManager.default.enumerator(at: PlexDisk.shared.root, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.pathExtension } ?? []
            XCTAssertEqual(files.filter { !$0.isEmpty }, [], name)
            XCTAssertEqual(PlexPlayer.provider.allLinks.count, 0, name)
            XCTAssertNil(secrets.read()?.accountToken, name)
        }
    }
}
