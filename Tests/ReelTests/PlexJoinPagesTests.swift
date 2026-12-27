import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The window without the pages that can be left out (`PlexPage`), and what stands in for them. (An invented account and invented titles: nobody is asked.)
final class PlexJoinPagesTests: PlexHouseCase {
    override func setUp() async throws {
        try await super.setUp()
        PlexPage.offersAll = false
        PlexPage.off = Set(PlexPage.allCases)
    }

    override func tearDown() async throws {
        PlexPage.off = []
        try await super.tearDown()
    }

    private func table(_ window: PlexWindow) -> NSTableView? {
        func find(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first }
        return window.split.splitView.arrangedSubviews.last.flatMap(find)
    }

    private func event(_ kind: NSEvent.EventType, _ grid: PlexWallGrid, _ index: Int) throws -> NSEvent {
        let frame = grid.geometry.frame(index)
        return try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: grid.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil), modifierFlags: [], timestamp: 0, windowNumber: grid.window!.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    // MARK: What is not there is not offered

    func testAWindowStartsAtTheFirstLibraryAndNothingLeadsToAnUnfinishedPage() async throws {
        let window = try await open()
        XCTAssertEqual(window.navigation.place, .library("1"))
        XCTAssertEqual(window.navigation.behind, [], "Back leads nowhere")
        await wait({ window.title == "Movies" && window.subtitle == "60 films" }, "the wall")
        let menu = try XCTUnwrap(PlexCommands.contextMenu(window, for: [try XCTUnwrap(PlexCommands.catalog(window)?.title(at: 0)?.id)]))
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Open", "Play", "Start from Beginning", "Mark as Watched", "Mark as Unwatched"])
        // Opening a film never leads to a page of its own, a show has its plain list.
        let film = try XCTUnwrap(PlexCommands.catalog(window)?.title(at: 0))
        XCTAssertFalse(PlexCommands.hasPage(film))
        window.navigation.go(to: .library("2"))
        await wait({ PlexCommands.catalog(window)?.count ?? 0 > 0 }, "the shows")
        let show = try XCTUnwrap(PlexCommands.catalog(window)?.title(at: 0))
        PlexCommands.open(show, in: window)
        XCTAssertEqual(window.navigation.place, .show(show.id))
        await wait({ self.table(window)?.numberOfRows ?? 0 > 0 }, "the list of episodes")
        // What is typed there narrows the list, and does not lead to the search of the whole server.
        let all = try XCTUnwrap(table(window)).numberOfRows
        XCTAssertTrue(window.canSearch)
        window.bar.typed("zzzz")
        await pause()
        XCTAssertEqual(window.navigation.place, .show(show.id))
        await wait({ self.table(window)?.numberOfRows ?? 0 == 0 }, "nothing is found")
        window.bar.typed("")
        await wait({ self.table(window)?.numberOfRows == all }, "all of them again")
        window.navigation.back()
        XCTAssertEqual(window.navigation.place, .library("2"))
        window.close()
    }

    func testAServerWithoutFilmsOrShowsSaysSo() async throws {
        let queries = PlexFakeQueries(films: 10), reports = world.reports
        final class Nothing: PlexQuerying, @unchecked Sendable {
            let answers: PlexFakeQueries
            init(_ answers: PlexFakeQueries) { self.answers = answers }
            func libraries() async throws(PlexError) -> [PlexLibrary] { [] }
            func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
            func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
            func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { try await answers.details(item) }
            func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
            func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
        }
        house.services.desk = { server, _ in PlexDesk(server: server, queries: Nothing(queries), pictures: PlexSamplePictures(), reports: reports) { _ in PlexSampleStore([]) } }
        let window = try await open()
        XCTAssertTrue(house.showsServer)
        XCTAssertEqual(window.title, "Xelp Streaming")
        XCTAssertFalse(window.canSearch)
        // And one that has some the next time shows them.
        house.services = world.services
        house.use(PlexFakeWorld.second)
        await wait({ window.navigation.place == .library("1") }, "the first library")
        window.close()
    }

    /// A page is left out by its name in one line; with none there everything leads to all of them.
    func testEveryPageThatIsLeftOutIsLeftOutInOnePlace() async throws {
        PlexPage.off = []
        XCTAssertEqual(Set(PlexPage.allCases.filter { !$0.isOffered }), PlexPage.unfinished)
        PlexPage.offersAll = true
        XCTAssertTrue(PlexPage.allCases.allSatisfy(\.isOffered))
        let window = try await open()
        XCTAssertEqual(window.navigation.place, .watch)
        XCTAssertEqual(window.title, "Watch")
        let film = PlexSample.film(1)
        PlexCommands.open(film, in: window)
        XCTAssertEqual(window.navigation.place, .film(film.id))
        window.close()
        PlexPage.offersAll = false
        for page in PlexPage.allCases {
            PlexPage.off = [page]
            XCTAssertEqual(PlexPage.allCases.filter { !$0.isOffered }, [page])
        }
    }

    /// Each page alone left out, all others there: the window stays whole, and nothing leads to the one that is missing.
    func testWithoutOnePageTheOthersStayWhole() async throws {
        let film = PlexSample.film(1), show = PlexSample.show(1)
        for page in PlexPage.allCases {
            PlexPage.off = [page]
            let window = try await open()
            await wait({ !house.libraries.isEmpty }, "the libraries (\(page))")
            await pause(0.1)
            XCTAssertEqual(window.navigation.place, page == .watch ? .library("1") : .watch, "\(page)")
            XCTAssertEqual(window.navigation.behind, [], "\(page)")
            XCTAssertEqual(window.canSearch, page != .search || window.isOnWall, "\(page)")
            // A film: its page, or it plays (which one double-click then does).
            XCTAssertEqual(PlexCommands.hasPage(film), page != .film, "\(page)")
            if page != .film {
                PlexCommands.open(film, in: window)
                XCTAssertEqual(window.navigation.place, .film(film.id), "\(page)")
                window.navigation.back()
            }
            // A show: its page, or the plain list.
            window.navigation.go(to: .library("2"))
            PlexCommands.open(show, in: window)
            XCTAssertEqual(window.navigation.place, .show(show.id), "\(page)")
            XCTAssertEqual(window.narrowsPage, page == .show, "\(page)")
            if page == .show { await wait({ table(window) != nil }, "the plain list") } else { await pause(0.2); XCTAssertNil(table(window), "\(page)") }
            window.navigation.back()
            // Space.
            window.look(film)
            XCTAssertEqual(PlexLookOverlay.current(in: window) != nil, page != .look, "\(page)")
            if let look = PlexLookOverlay.current(in: window) { look.close() }
            // Typing on a wall narrows it, also with the search of the whole server left out.
            window.bar.typed("harbor")
            XCTAssertEqual(window.navigation.place, .library("2"), "\(page)")
            window.close()
        }
    }

    /// Return on a new film in Watch: its page, or it plays where that page is left out.
    func testAFilmOnWatchPlaysWhereItsPageIsLeftOut() async throws {
        PlexPage.off = [.film]
        let window = try await open(), page = PlexWatchPages.model(for: window.navigation, desk: try XCTUnwrap(house.desk))
        await wait({ page.newest.contains { $0.kind == .movie } }, "new films")
        let film = try XCTUnwrap(page.newest.first { $0.kind == .movie })
        var played: [PlexItemID] = []
        page.play = { titles, _, _, _ in played += titles.map(\.item) }
        window.makeKeyAndOrderFront(nil)
        await pause()
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                   characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        page.selection = .poster(film.id)
        window.sendEvent(enter)
        await wait({ played == [film.id] }, "it plays")
        XCTAssertEqual(window.navigation.place, .watch)
        PlexPage.off = []
        window.sendEvent(enter)
        await wait({ window.navigation.place == .film(film.id) }, "its page")
        XCTAssertEqual(played, [film.id])
        window.close()
    }

    /// A window of last time that stood on a page which this version leaves out opens on the wall beneath it.
    func testAWindowOfLastTimeNeverOpensAPageThatIsLeftOut() {
        PlexPage.off = []
        for place in [PlexPlace.film(PlexSample.id(1)), .search("harbor"), .show(PlexSample.id(1)), .watch, .library("1")] { XCTAssertTrue(place.isOffered, "\(place)") }
        PlexPage.off = Set(PlexPage.allCases)
        XCTAssertFalse(PlexPlace.film(PlexSample.id(1)).isOffered)
        XCTAssertFalse(PlexPlace.search("harbor").isOffered)
        for place in [PlexPlace.show(PlexSample.id(1)), .watch, .library("1")] { XCTAssertTrue(place.isOffered, "\(place)") }
    }

    // MARK: The wall's three ways out

    func testTheWallAsksTheWindowForItsMenuAndForSpace() async throws {
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        await wait({ !grid.cells.isEmpty }, "the posters")
        let menu = try XCTUnwrap(grid.menu(for: try event(.rightMouseDown, grid, 2)))
        XCTAssertEqual(menu.items.first?.title, "Open")
        let third = try XCTUnwrap(grid.catalog.title(at: 2))
        XCTAssertEqual(grid.selection.ids, [third.id], "what was clicked is selected")
        var looked: [PlexItemID] = []
        window.look = { looked.append($0.id) }
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        grid.keyDown(with: space)
        XCTAssertEqual(looked, [third.id])
        XCTAssertEqual(window.navigation.place, .library("1"))
        window.close()
    }

    /// While the wall flies the pictures come from disk or not at all; the rest is asked for once it stands (design 15.2).
    func testAFlyingWallTakesPicturesFromDiskAndAsksTheServerWhenItStands() async throws {
        final class Kept: PlexPictureSource, PlexKeptPictures, @unchecked Sendable {
            private let lock = NSLock(), image: CGImage
            private var disk: [PlexPictureKey] = [], server: [PlexPictureKey] = []
            init() {
                let context = CGContext(data: nil, width: 8, height: 12, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
                image = context.makeImage()!
            }
            var fromDisk: [PlexPictureKey] { lock.withLock { disk } }
            var fromServer: [PlexPictureKey] { lock.withLock { server } }
            func ready(_ key: PlexPictureKey) -> CGImage? { nil }
            func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? { lock.withLock { server.append(key) }; return image }
            func leave(_ key: PlexPictureKey) {}
            /// Every second one is on this Mac.
            func kept(_ key: PlexPictureKey) async -> CGImage? { lock.withLock { disk.append(key); return disk.count % 2 == 0 ? image : nil } }
        }
        let pictures = Kept(), titles = (0..<5_000).map(PlexSample.film)
        house.services.desk = { server, _ in PlexDesk(server: server, queries: PlexFakeQueries(films: 1), pictures: pictures, reports: PlexSampleReports()) { _ in PlexSampleStore(titles) } }
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 5_000 }, "the wall")
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView))
        await wait({ !pictures.fromServer.isEmpty && pictures.fromDisk.isEmpty }, "the first pictures")
        await pause(0.5)
        // (The first step has no speed yet: what it asks for is on its way before the wall flies.)
        for step in 1...4 { grid.scroll(to: CGFloat(step) * 1_500); await pause(0.016) }
        let before = pictures.fromServer.count
        var flown = 0
        for step in 5...34 {
            grid.scroll(to: CGFloat(step) * 1_500)
            if grid.isFlying { flown += 1; XCTAssertEqual(pictures.fromServer.count, before, "a server is asked in flight") }
            await pause(0.016)
        }
        XCTAssertGreaterThan(flown, 20)
        XCTAssertGreaterThan(pictures.fromDisk.count, 20)
        await wait({ !grid.isFlying }, "it stands")
        await wait({ grid.cells.values.allSatisfy { !$0.waits } }, "every picture in view")
        XCTAssertGreaterThan(pictures.fromServer.count, before)
        window.close()
    }

    // MARK: Marks

    /// An episode is marked in the list, and the page asks again; a refused one says so as on the wall.
    func testAMarkFromAListWaitsForTheServer() async throws {
        let window = try await open(.library("2"))
        let desk = try XCTUnwrap(house.desk), id = PlexItemID("300001")!
        var asked = 0
        PlexCommands.send([id], watched: true, to: desk, nil, house) { asked += 1 }
        await wait({ asked == 1 }, "the answer")
        XCTAssertEqual(world.reports.told.last, "watched 300001")
        window.close()
    }

    // MARK: The player and the pages

    func testAfterPlayingThePagesAskAgainAndWithNoWindowAsSoonAsOneOpens() async throws {
        let window = try await open()
        let server = PlexSample.server.id, before = house.news, asked = world.queries.librariesAsked
        house.played(on: PlexFakeWorld.second.id)
        await pause()
        XCTAssertEqual(house.news, before, "another server's title is nothing to this one")
        house.played(on: server)
        await wait({ house.news > before }, "the news")
        XCTAssertEqual(world.queries.librariesAsked, asked + 1)
        window.close()
        house.played(on: server)
        await pause()
        XCTAssertEqual(world.queries.librariesAsked, asked + 1, "nobody looks, so nobody is asked")
        house.show()
        await wait({ world.queries.librariesAsked == asked + 2 }, "a window opens")
        house.windows.forEach { $0.close() }
    }

    func testWhatConcernsMoreThanTheFilmIsSaidInTheWindowOnce() async throws {
        let window = try await open(), server = PlexSample.server.id
        for harmless in [PlexError.busy(retryAfter: 1), .gone, .refused(code: 1, serverSays: nil), .canceled] { house.playerFailed(harmless, on: server) }
        await pause()
        XCTAssertNil(house.error)
        house.playerFailed(.unreachable(server: "Den Server"), on: PlexFakeWorld.second.id)
        await pause()
        XCTAssertNil(house.error)
        world.queries.failure = .unreachable(server: "Den Server")
        for _ in 0..<4 { house.playerFailed(.unreachable(server: "Den Server"), on: server) }
        await wait({ house.error != nil }, "the notice")
        XCTAssertTrue(house.isRetrying)
        world.queries.failure = nil
        house.tryAgain()
        await wait({ house.error == nil }, "the answer")
        window.close()
    }

    func testThereIsOneWatchForAllWindowsAndForWhatPlays() async throws {
        XCTAssertFalse(house.isWatching)
        let first = try await open()
        house.show(.library("2"), inNewWindow: true)
        XCTAssertTrue(house.isWatching)
        house.holdWatch()   // (a title begins to play)
        first.close()
        house.windows.forEach { $0.close() }
        XCTAssertTrue(house.isWatching, "a title still plays")
        house.releaseWatch()
        XCTAssertFalse(house.isWatching, "nothing open, nothing playing: nobody listens")
    }

    // MARK: In front

    func testAWindowThatComesToTheFrontLooksForNewsButNotTooOften() async throws {
        let window = try await open()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        house.services.now = { now }
        let before = house.news, asked = world.queries.librariesAsked
        func toFront() async { NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window); await pause(0.2) }
        await toFront()
        XCTAssertEqual(house.news, before, "just looked")
        now += PlexHouse.looksAgainAfter + 1
        await toFront()
        XCTAssertEqual(house.news, before + 1)
        XCTAssertEqual(world.queries.librariesAsked, asked, "the walls look, the list of libraries is young")
        now += PlexHouse.staleAfter + 1
        await toFront()
        XCTAssertEqual(world.queries.librariesAsked, asked + 1)
        window.close()
    }

    // MARK: Signing out

    /// What plays ends and is reported, then everything on this Mac goes, and the account forgets last.
    func testTheOrderOfASignOut() async throws {
        final class Order: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [String] = []
            func add(_ what: String) { lock.withLock { all.append(what) } }
            var steps: [String] { lock.withLock { all } }
        }
        let order = Order()
        final class Reports: PlexReporting, @unchecked Sendable {
            let order: Order
            init(_ order: Order) { self.order = order }
            func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
            func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
            func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {}
            func waiting() async -> Int { 0 }
            func sendWaiting() async { order.add(PlexDisk.shared.bytes(.titles) > 0 ? "sent, all still there" : "sent") }
        }
        let made = world.services.desk
        house.services.desk = { server, client in
            let desk = made(server, client)
            return PlexDesk(server: server, queries: desk.queries, pictures: desk.pictures, reports: Reports(order)) { _ in PlexSampleStore([]) }
        }
        _ = try await open()
        let disk = PlexDisk.shared, key = PlexSample.server.id
        disk.write(Data(repeating: 1, count: 100), key, "0123", .titles, generation: disk.generation(key))
        PlexOutbox.shared.put(server: key.raw, item: "1", session: "a", state: "paused", place: 5, length: 100, when: Date(), ended: false, continuing: false)
        let steps = order.steps.count
        house.forget()
        XCTAssertTrue(PlexHouse.isLeaving)
        XCTAssertFalse(house.showsServer, "the window shows it at once")
        // Whoever signs in at once waits for the end of it.
        await wait({ !PlexHouse.isLeaving }, "the end")
        XCTAssertEqual(Array(order.steps.dropFirst(steps)), ["sent, all still there"])
        XCTAssertEqual(disk.bytes(.titles), 0)
        XCTAssertEqual(PlexOutbox.shared.all.count, 0)
        XCTAssertEqual(world.account.signOuts, 1)
        house.windows.forEach { $0.close() }
    }

    func testAServerThatTakesNoLastWordDoesNotHoldTheSignOut() async throws {
        final class Slow: PlexReporting, @unchecked Sendable {
            func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
            func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
            func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {}
            func waiting() async -> Int { 0 }
            func sendWaiting() async { try? await Task.sleep(for: .seconds(30)) }
        }
        let made = world.services.desk
        house.services.desk = { server, client in
            let desk = made(server, client)
            return PlexDesk(server: server, queries: desk.queries, pictures: desk.pictures, reports: Slow()) { _ in PlexSampleStore([]) }
        }
        _ = try await open()
        let began = ContinuousClock.now
        house.forget()
        await wait({ world.account.signOuts == 1 }, "the account", seconds: 5)
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(4))
        // Quitting in the middle of one: the rest is done at once.
        world.account.signInState = .signedIn
        house.show()
        house.connect()
        await wait({ house.showsServer }, "signed in again")
        PlexOutbox.shared.put(server: PlexSample.server.id.raw, item: "1", session: "a", state: "paused", place: 5, length: 100, when: Date(), ended: false, continuing: false)
        house.forget()
        PlexHouse.finishLeaving()
        XCTAssertEqual(PlexOutbox.shared.all.count, 0)
        await wait({ !PlexHouse.isLeaving }, "the end", seconds: 5)
        house.windows.forEach { $0.close() }
    }

    // MARK: Settings

    func testTheSizeOnThisMacIsSaidAndCleared() async throws {
        XCTAssertEqual(PlexSettingsPane.words(nil), "…")
        XCTAssertEqual(PlexSettingsPane.words(0), "none")
        XCTAssertEqual(PlexSettingsPane.words(184_000_000), "184 MB")
        let disk = PlexDisk.shared, key = PlexSample.server.id
        await PlexData.clear()
        for (index, kind) in PlexDisk.Kind.allCases.enumerated() { disk.write(Data(repeating: 1, count: 1_000), key, "\(index)", kind, generation: disk.generation(key)) }
        let size = await PlexData.size()
        XCTAssertGreaterThanOrEqual(size, 3_000)
        await PlexData.clear()
        let after = await PlexData.size()
        XCTAssertEqual(after, 0)
        // And what is read from now on is kept again.
        XCTAssertTrue(disk.write(Data(repeating: 1, count: 10), key, "9", .titles, generation: disk.generation(key)))
        await PlexData.clear()
    }

    // MARK: The line of detail

    func testTheDetailIsOnlyInTheTrialCopy() {
        XCTAssertFalse(PlexDetailLine.isShown)
        PlexDetailLine.isForced = true
        XCTAssertTrue(PlexDetailLine.isShown)
        PlexDetailLine.isForced = false
    }

    /// Also a second try that ends as the first did: the page is told, though nothing else on it changes.
    func testThePageHearsOfEveryNewDetail() async throws {
        defer { PlexTrace.shared.forget() }
        PlexTrace.shared.note(.servers, "status 500")
        await wait({ PlexTraceSeen.shared.line == "Detail: the list of servers · status 500" }, "the first")
        PlexTrace.shared.note(.servers, "status 503")
        await wait({ PlexTraceSeen.shared.line == "Detail: the list of servers · status 503" }, "the second")
        PlexTrace.shared.forget()
        await wait({ PlexTraceSeen.shared.line == nil }, "none")
        // (A server says it too, not only the account.)
        XCTAssertFalse(PlexError.busy(retryAfter: 1).sentence.contains("sign-in"))
    }

    /// Settings, after Sign Out: what is there once everything is gone, not a moment before.
    func testTheSizeAfterASignOutIsReadWhenEverythingIsGone() async throws {
        _ = try await open()
        let disk = PlexDisk.shared, key = PlexSample.server.id
        for number in 0..<40 { disk.write(Data(repeating: 1, count: 100_000), key, "\(number)", .picture, generation: disk.generation(key)) }
        house.forget()
        await house.hasLeft()
        let size = await PlexData.size()
        XCTAssertEqual(size, 0)
        house.windows.forEach { $0.close() }
    }
}
