import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-FIND: search, the keys of its field, dragging and the windows of last time. Invented titles; nobody is asked.
final class PlexFindTests: PlexHouseCase {
    /// The sample's answers, with an episode for every search, a delay and a note of what was asked.
    final class Queries: PlexQuerying, @unchecked Sendable {
        let answers = PlexSampleQueries(films: 60)
        private let lock = NSLock()
        private var log: [String] = []
        /// (It does not notice that nobody waits for an answer any more: an old one really comes, and comes last.)
        var delays: [String: Double] = [:]
        /// Of a search; the libraries are answered all the same.
        var failure: PlexError?
        var asked: [String] { lock.withLock { log } }

        static func episode(_ text: String) -> PlexTitle {
            PlexTitle(id: PlexSample.id(2_000_000), kind: .episode, title: "The \(text) Affair", sortTitle: "\(text) Affair", duration: 2_700)
        }

        func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try await answers.started(limit: limit) }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try await answers.newest(in: library, limit: limit) }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { try await answers.details(item) }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try await answers.episodes(of: show) }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] {
            lock.withLock { log.append(text) }
            if let delay = delays[text] { await Task.detached { try? await Task.sleep(for: .seconds(delay)) }.value }
            if let failure { throw failure }
            return try await answers.search(text, in: library) + [Self.episode(text)]
        }
    }

    private var queries: Queries!
    private var keepsWindows: (() -> Bool)!

    override func setUp() async throws {
        try await super.setUp()
        queries = Queries()
        PlexFind.house = { [unowned self] in house }
        PlexFind.localFiles = { _ in [] }
        PlexFind.pause = 0.1
        PlexRestoration.house = { [unowned self] in house }
        keepsWindows = PlexRestoration.systemKeepsWindows
        PlexRestoration.systemKeepsWindows = { true }
        Preferences.shared.defaults.removeObject(forKey: PlexRestoration.key)
    }

    override func tearDown() async throws {
        PlexRestoration.reset()
        Preferences.shared.defaults.removeObject(forKey: PlexRestoration.key)
        PlexRestoration.house = { .shared }
        PlexRestoration.systemKeepsWindows = keepsWindows
        PlexRestoration.remembered = { await ($0.queries as? any PlexRemembering)?.seenLibraries() }
        PlexFind.house = { .shared }
        PlexFind.localFiles = PlexLocalFiles.shared.find
        PlexFind.pause = PlexSearchModel.pause
        SourceItems.remove()
        PlexPlayer.provider = .shared
        try await super.tearDown()
    }

    private func model(_ films: Int = 60) -> PlexSearchModel {
        let queries = queries!
        let desk = PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(PlexSample.titles(in: $0, films: films)) }
        let model = PlexSearchModel(desk: desk, libraries: PlexSample.libraries)
        model.localFiles = { _ in [] }
        model.pause = 0.2
        // As the page does: the titles are read, and the model hears of them.
        for library in PlexSample.libraries { let catalog = desk.catalog(library); catalog.arrange(catalog.sort, show: catalog.show) }
        return model
    }

    private func titles(_ model: PlexSearchModel, _ kind: PlexFoundGroup.Kind) -> [String] {
        model.groups.first { $0.kind == kind }?.items.compactMap { if case .title(let title) = $0 { title.title } else { nil } } ?? []
    }

    private func ready(_ model: PlexSearchModel) async { await wait({ model.desk.catalog(PlexSample.films).version > 0 && model.desk.catalog(PlexSample.shows).version > 0 }, "the titles") }

    // MARK: Search

    func testOnlyTheLastWordsGoToTheServerAndOnlyAfterThePause() async throws {
        let model = model()
        await ready(model)
        for text in ["h", "ha", "har"] { model.type(text); await pause(0.05) }
        XCTAssertEqual(queries.asked, [], "asked while the person was still typing")
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(queries.asked, ["har"])
    }

    func testTitlesThatAreHereShowBeforeTheServerAnswersAndStayWhereTheyAre() async throws {
        let model = model()
        await ready(model)
        queries.delays["harbor"] = 0.8
        model.type("harbor")
        await wait({ !titles(model, .films).isEmpty }, "films from here", seconds: 2)
        XCTAssertTrue(model.isAsking)
        XCTAssertEqual(titles(model, .episodes), [])
        let first = titles(model, .films)
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(titles(model, .films), first)
        XCTAssertEqual(titles(model, .episodes), ["The harbor Affair"])
        XCTAssertTrue(first.count <= PlexSearchModel.perGroup)
    }

    func testAnOlderAnswerNeverReplacesANewerOne() async throws {
        let model = model()
        await ready(model)
        queries.delays["harbor"] = 1.0
        model.type("harbor")
        await wait({ queries.asked == ["harbor"] }, "the first question")
        model.type("meadow")
        await wait({ !model.isAsking }, "the second answer")
        await pause(1.2)
        XCTAssertEqual(titles(model, .episodes), ["The meadow Affair"])
        XCTAssertTrue(titles(model, .films).allSatisfy { $0.contains("Meadow") }, "\(titles(model, .films))")
    }

    func testASleepingServerStillFindsWhatIsHereAndSaysSo() async throws {
        let model = model()
        await ready(model)
        queries.failure = .unreachable(server: "Den Server")
        model.type("harbor")
        await wait({ !model.isAsking }, "the failure")
        XCTAssertFalse(titles(model, .films).isEmpty)
        XCTAssertEqual(model.error, .unreachable(server: "Den Server"))
    }

    func testFilmsShowsAndFilesAreGroupsOfSixAtMostAndEmptyingClears() async throws {
        let model = model()
        await ready(model)
        model.localFiles = { _ in (0..<9).map { URL(fileURLWithPath: "/nowhere/Street \($0).mkv") } }
        model.type("st")
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(model.groups.map(\.kind), [.films, .shows, .episodes, .mac])
        XCTAssertTrue(model.groups.allSatisfy { $0.items.count <= 6 })
        XCTAssertEqual(queries.asked, ["st"], "only the words go to the server")
        model.type("")
        XCTAssertEqual(model.groups.count, 0)
        XCTAssertFalse(model.isAsking)
    }

    func testNamesThatBeginWithTheWordsComeFirst() async {
        func title(_ number: Int, _ name: String) -> PlexTitle { PlexTitle(id: PlexSample.id(number), title: name, sortTitle: name) }
        let found = await PlexSearchModel.matching("art", in: [title(1, "Heart"), title(2, "State of the Art"), title(3, "Árt Walk")])
        XCTAssertEqual(found.map(\.title), ["Árt Walk", "State of the Art", "Heart"])
    }

    func testWhatTheWallCannotShowIsCounted() {
        let found = [PlexSample.film(0), Queries.episode("Quiet"), PlexSample.film(5)]
        // Film 0 holds the words, the episode is none of the wall's, film 5 is another spelling.
        XCTAssertEqual(PlexSearchMore.beyond(found, words: "quiet harbor", kind: .movie), 2)
    }

    // MARK: Keys and the wall

    func testTheWallNarrowsWithTheFirstLetterAlsoWhileTheServerSleeps() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 60 }, "the wall")
        world.queries.failure = .unreachable(server: "Den Server")
        window.bar.typed("h")
        await wait({ catalog.count < 60 && catalog.count > 0 }, "fewer titles")
    }

    func testDownGoesToTheWallReturnOpensTheFirstAndEscapeEmpties() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 60 && window.wall != nil }, "the wall")
        let field = try XCTUnwrap(window.bar.search?.searchField)
        func key(_ selector: Selector) -> Bool { window.bar.control(field, textView: NSTextView(), doCommandBy: selector) }
        window.bar.typed("harbor")
        await wait({ catalog.count < 60 }, "narrowed")
        XCTAssertTrue(key(#selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(window.firstResponder === window.wall)
        XCTAssertEqual(window.wall?.selection.ids, Set([catalog.title(at: 0)!.id]))
        let first = catalog.title(at: 0)!
        XCTAssertTrue(key(#selector(NSResponder.insertNewline(_:))))
        await wait({ window.navigation.place == .film(first.id) }, "the first film", seconds: 2)
        window.navigation.back()
        await wait({ window.navigation.searchText == "harbor" }, "back")
        XCTAssertTrue(key(#selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(window.navigation.searchText, "")
        await wait({ catalog.count == 60 }, "widened")
    }

    func testTheArrowsGoThroughTheResultsAndBackToTheField() async throws {
        let model = model()
        await ready(model)
        model.type("harbor")
        await wait({ !model.isAsking }, "the answer")
        let count = model.flat.count
        XCTAssertTrue(model.move(by: 1))
        XCTAssertEqual(model.cursor, 0)
        for _ in 0..<count + 3 { _ = model.move(by: 1) }
        XCTAssertEqual(model.cursor, count - 1)
        for _ in 0..<count - 1 { XCTAssertTrue(model.move(by: -1)) }
        XCTAssertFalse(model.move(by: -1))
        XCTAssertNil(model.cursor)
    }

    /// No wall was opened yet, so the page reads the titles itself; when they come, the order is the wall's and not the server's.
    func testThePageShowsTheTitlesOfLibrariesThatWereNeverOpened() async throws {
        let window = try await open(.watch)
        window.bar.typed("st")
        let first = PlexSample.titles(in: PlexSample.films, films: 60).filter { PlexArrangement.folded($0.title).contains("st") }.sorted { $0.sortTitle < $1.sortTitle }.prefix(6).map(\.id)
        await wait({ () -> Bool in
            let films = PlexFind.model(of: window.navigation)?.groups.first { $0.kind == .films }?.items ?? []
            return films.map(\.id) == first.map { "t" + $0.raw }
        }, "the titles in the order of the wall", seconds: 4)
    }

    func testTheHeadingOpensTheNarrowedWall() async throws {
        let window = try await open(.watch)
        window.bar.typed("street")
        XCTAssertEqual(window.navigation.place, .search("street"))
        await wait({ PlexFind.model(of: window.navigation) != nil }, "the page")
        PlexFind.openWall(PlexFind.model(of: window.navigation)?.library(of: .shows), words: "street", in: window.navigation)
        XCTAssertEqual(window.navigation.place, .library("2"))
        XCTAssertEqual(window.navigation.searchText, "street")
    }

    func testTwoWindowsKeepTheirOwnPlaceAndTheirOwnSearch() async throws {
        let one = try await open(.watch)
        house.show(.watch, inNewWindow: true)
        let two = try XCTUnwrap(house.windows.last)
        one.bar.typed("harbor")
        two.bar.typed("meadow")
        XCTAssertEqual(one.navigation.place, .search("harbor"))
        XCTAssertEqual(two.navigation.place, .search("meadow"))
        await wait({ PlexFind.model(of: one.navigation)?.text == "harbor" && PlexFind.model(of: two.navigation)?.text == "meadow" }, "two searches")
        XCTAssertFalse(PlexFind.model(of: one.navigation) === PlexFind.model(of: two.navigation))
    }

    // MARK: Dragging

    private func pasteboard(_ urls: [URL]) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("reel.test.plexfind.\(ProcessInfo.processInfo.processIdentifier)"))
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map(PlexDrag.pasteboardItem))
        return pasteboard
    }

    func testWhatIsDraggedIsTheItemAddressAndNothingElseAndAPlayerTakesItInTheOrderOfTheWall() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 60 }, "the wall")
        let chosen: Set<PlexItemID> = [catalog.title(at: 7)!.id, catalog.title(at: 2)!.id, catalog.title(at: 4)!.id]
        let titles = PlexDrag.titles(chosen, in: catalog)
        XCTAssertEqual(titles.map(\.id), [2, 4, 7].map { catalog.title(at: $0)!.id })
        let urls = PlexDrag.offer(titles, house: window.house)
        XCTAssertEqual(urls.count, 3)
        let board = pasteboard(urls)
        for item in board.pasteboardItems ?? [] {
            XCTAssertEqual(item.types, [.URL])
            let text = try XCTUnwrap(item.string(forType: .URL))
            XCTAssertTrue(text.hasPrefix("reelplex://"), text)
            XCTAssertFalse(text.contains("127.0.0.1") || text.contains("STAND-IN") || text.contains("http"), text)
        }
        // What the player's drop places read, and what they make of it.
        let read = try XCTUnwrap(board.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(read, urls)
        XCTAssertEqual(PlaylistImport.inDragOrder(urls.reversed(), pasteboard: board), urls)
        XCTAssertEqual(DropLook.of(read).media, urls)
        XCTAssertEqual(PlaylistImport.contents(of: read, languages: []).groups.flatMap(\.urls), urls)
        XCTAssertEqual(urls.map(\.shownName), titles.map(\.title))
    }

    func testShowsAreNotDraggedAndNothingIsOfferedWithoutAServer() {
        XCTAssertEqual(PlexDrag.offer([PlexSample.film(1)], house: house), [], "no server yet")
    }

    func testEverythingOutsideReelIsRefused() {
        let session = NSDraggingSession()
        XCTAssertEqual(PlexDrag.source.draggingSession(session, sourceOperationMaskFor: .outsideApplication), [])
        XCTAssertEqual(PlexDrag.source.draggingSession(session, sourceOperationMaskFor: .withinApplication), .copy)
    }

    func testAPressOnASelectedPosterKeepsWhatWasSelectedAndASmallMoveIsNoDrag() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 60 && window.wall?.geometry.count == 60 }, "the wall")
        let wall = try XCTUnwrap(window.wall)
        wall.select(0)
        wall.select(1, command: true)
        let centre = wall.convert(CGPoint(x: wall.geometry.frame(1).midX, y: wall.geometry.frame(1).minY + 40), to: nil)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        XCTAssertNotNil(PlexDrag.handle(event(.leftMouseDown, centre)))
        XCTAssertNil(PlexDrag.handle(event(.leftMouseDragged, CGPoint(x: centre.x + 1, y: centre.y))), "held back until it is a drag")
        XCTAssertNotNil(PlexDrag.handle(event(.leftMouseUp, centre)))
        XCTAssertNotNil(PlexDrag.handle(event(.leftMouseDragged, CGPoint(x: centre.x + 30, y: centre.y))), "no press, no drag")
    }

    // MARK: On This Mac

    func testOnThisMacReadsTheFoldersOfTheLibraryAndNothingElse() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("plexfind-\(UUID().uuidString)")
        let films = base.appendingPathComponent("films"), support = base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: films, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for name in ["Old Harbor.mkv", "Harbor Light.mp4", "Meadow.mkv", "Harbor notes.txt"] { FileManager.default.createFile(atPath: films.appendingPathComponent(name).path, contents: Data()) }
        let local = PlexLocalFiles(directory: support)
        var found = await local.find("harbor")
        XCTAssertEqual(found, [], "no folders, nothing")
        let store = LibraryStore(directory: support)
        store.save([store.makeFolder(for: films)])
        found = await local.find("harbor")
        XCTAssertEqual(found.map(\.lastPathComponent), ["Harbor Light.mp4", "Old Harbor.mkv"])
        LibraryExclusions(directory: support).add([films.resolvingSymlinksInPath().appendingPathComponent("Old Harbor.mkv").path])
        found = await PlexLocalFiles(directory: support).find("harbor")
        XCTAssertEqual(found.map(\.lastPathComponent), ["Harbor Light.mp4"], "removed from the Library")
    }

    // MARK: The windows of last time

    func testTheWindowsOfLastTimeComeBackWhereTheyWereBeforeTheServerIsAsked() async throws {
        world = PlexFakeWorld(films: 600)
        house.services = world.services
        let one = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 600 && one.wall?.geometry.count == 600 }, "the wall")
        let wall = try XCTUnwrap(one.wall)
        wall.scroll(to: wall.geometry.frame(200).minY - 30)
        await pause(0.3)
        let anchor = try XCTUnwrap(catalog.title(at: wall.visible.first!)).id.raw
        house.show(.library("2"), inNewWindow: true)
        let two = try XCTUnwrap(house.windows.last)
        two.setFrame(NSRect(x: 120, y: 90, width: 1000, height: 640), display: false)
        two.navigation.go(to: .film(PlexSample.id(1_001)))
        two.sidebar.isCollapsed = true
        one.makeKeyAndOrderFront(nil)
        let frames = [one.frame, two.frame]
        PlexRestoration.save()
        let saved = try XCTUnwrap(Preferences.shared.defaults.data(forKey: PlexRestoration.key))
        let text = String(decoding: saved, as: UTF8.self)
        XCTAssertFalse(text.contains("127.0.0.1") || text.contains("STAND-IN") || text.contains("http"), text)

        house.windows.forEach { $0.close() }
        house = PlexHouse()
        world = PlexFakeWorld(films: 600)
        house.services = world.services
        PlexRestoration.remembered = { _ in PlexSample.libraries }
        var askedWhenShown: Int?
        var shownPages = 0
        let queries = world.queries
        PlexRestoration.shown = { [unowned self] in (askedWhenShown, shownPages) = (queries.librariesAsked, house.libraries.count) }
        defer { PlexRestoration.shown = {} }
        PlexRestoration.launched()
        XCTAssertTrue(PlexRestoration.bringsWindow)
        XCTAssertTrue(house.hasWindow, "no empty player window beside them")
        await PlexRestoration.job?.value
        XCTAssertFalse(PlexRestoration.bringsWindow)
        XCTAssertEqual(house.windows.count, 2)
        XCTAssertEqual(askedWhenShown, 0)
        XCTAssertEqual(shownPages, 2, "the last seen pages were in the windows")
        await wait({ queries.librariesAsked == 1 }, "then the server is asked")
        let back = house.windows
        let wallBack = try XCTUnwrap(back.first { $0.navigation.place == .library("1") })
        let film = try XCTUnwrap(back.first { $0.navigation.place == .film(PlexSample.id(1_001)) })
        XCTAssertEqual(film.navigation.library, "2")
        XCTAssertTrue(film.sidebar.isCollapsed)
        XCTAssertEqual(film.frame, frames[1])
        XCTAssertEqual(wallBack.frame, frames[0])
        await wait({ wallBack.wall.map { grid in grid.visible.first.flatMap { grid.catalog.title(at: $0)?.id.raw } == anchor } == true }, "the same poster at the top")
    }

    func testNothingIsKeptWhenMacOSClosesWindowsAndNothingComesBackForSomebodySignedOut() async throws {
        _ = try await open(.watch)
        PlexRestoration.systemKeepsWindows = { false }
        PlexRestoration.save()
        XCTAssertNil(PlexRestoration.load())
        PlexRestoration.systemKeepsWindows = { true }
        PlexRestoration.save()
        XCTAssertEqual(PlexRestoration.load()?.windows.count, 1)
        house.windows.forEach { $0.close() }
        world.account.signInState = .signedOut
        let opened = WindowManager.shared.controllers.count
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        XCTAssertEqual(house.windows.count, 0)
        XCTAssertNil(PlexRestoration.load())
        // (Reel then opens its ordinary window.)
        for controller in WindowManager.shared.controllers.dropFirst(opened) { controller.window?.close() }
    }
}
