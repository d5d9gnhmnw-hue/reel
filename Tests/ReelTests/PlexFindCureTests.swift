import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Lane PX-FIND, the cures of REVIEWS/PX-FIND.md. Each of these failed before its cure (or fails with it switched off: PX-FIND/mutate.py). Invented titles; nobody is asked.
final class PlexFindCureTests: PlexHouseCase {
    typealias Queries = PlexFindTests.Queries

    private var queries: Queries!
    private var keepsWindows: (() -> Bool)!

    override func setUp() async throws {
        try await super.setUp()
        queries = Queries()
        PlexFind.house = { [unowned self] in house }
        PlexFind.localFiles = { _ in [] }
        PlexFind.pause = 0.05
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
        PlexDrag.start = { $0.beginDraggingSession(with: $1, event: $2, source: PlexDrag.source) }
        SourceItems.remove()
        for controller in WindowManager.shared.controllers { controller.window?.close() }
        try await super.tearDown()
    }

    private func desk(_ queries: any PlexQuerying, titles: @escaping (PlexLibrary) -> [PlexTitle] = { PlexSample.titles(in: $0, films: 60) }) -> PlexDesk {
        PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(titles($0)) }
    }

    /// With all titles there.
    private func model(_ desk: PlexDesk, libraries: [PlexLibrary] = PlexSample.libraries) async -> PlexSearchModel {
        let model = PlexSearchModel(desk: desk, libraries: libraries)
        model.localFiles = { _ in [] }
        for library in libraries { let catalog = desk.catalog(library); catalog.arrange(catalog.sort, show: catalog.show) }
        await wait({ libraries.allSatisfy { desk.catalog($0).version > 0 } }, "the titles")
        return model
    }

    private func name(_ found: PlexFound) -> String {
        switch found {
        case .title(let title): title.title
        case .file(let url): "file " + url.lastPathComponent
        }
    }

    private func names(_ model: PlexSearchModel) -> [String] { model.flat.map(name) }

    /// A window whose server answers with `queries`.
    private func openWithQueries(_ place: PlexPlace = .watch) async throws -> PlexWindow {
        let queries = queries!
        house.services.desk = { [unowned self] _, _ in desk(queries) }
        return try await open(place)
    }

    private func film(_ place: PlexPlace) -> String {
        guard case .film(let id) = place else { return "\(place)" }
        return PlexSample.titles(in: PlexSample.films, films: 60).first { $0.id == id }?.title ?? "?"
    }

    // MARK: On This Mac

    private func library(files count: Int, _ body: (PlexLocalFiles, URL) async throws -> Void) async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("plexfind-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let films = base.appendingPathComponent("films"), support = base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: films, withIntermediateDirectories: true)
        for file in 0..<count { FileManager.default.createFile(atPath: films.appendingPathComponent("Harbor \(file).mkv").path, contents: Data()) }
        let store = LibraryStore(directory: support)
        store.save([store.makeFolder(for: films)])
        try await body(PlexLocalFiles(directory: support), films)
    }

    func testTheSecondLetterFindsTheFilesTooWhileTheFoldersAreStillBeingRead() async throws {
        try await library(files: 2_000) { local, _ in
            async let first = local.find("h")
            try await Task.sleep(for: .milliseconds(5))
            let second = await local.find("ha")
            XCTAssertEqual(second.count, PlexSearchModel.perGroup)
            let one = await first
            XCTAssertEqual(one.count, PlexSearchModel.perGroup)
        }
    }

    func testTheFoldersAreReadOnceAndThenKnown() async throws {
        try await library(files: 3) { local, films in
            var found = await local.find("harbor")
            XCTAssertEqual(found.count, 3)
            try FileManager.default.removeItem(at: films)
            found = await local.find("harbor")
            XCTAssertEqual(found.count, 3, "from memory: no letter reads the folders again")
        }
    }

    func testTheServerDoesNotWaitForASleepingDisk() async throws {
        let model = await model(desk(queries))
        model.pause = 0.1
        model.localFiles = { _ in try? await Task.sleep(for: .seconds(1.5)); return [URL(fileURLWithPath: "/nowhere/Harbor.mkv")] }
        model.type("harbor")
        await wait({ model.groups.contains { $0.kind == .episodes } }, "the server's episode", seconds: 1)
        XCTAssertFalse(model.groups.contains { $0.kind == .mac })
        XCTAssertTrue(model.isAsking, "the disk has not answered yet")
        await wait({ model.groups.last?.kind == .mac }, "the file")
        XCTAssertFalse(model.isAsking)
    }

    /// What is left of the words before is never taken for a result of the new ones.
    func testFilesOfTheWordsBeforeAreNotShownForNewOnes() async throws {
        let model = await model(desk(queries))
        model.localFiles = { words in
            if words != "harbor" { try? await Task.sleep(for: .seconds(0.6)) }
            return [URL(fileURLWithPath: "/nowhere/Harbor Light.mkv")].filter { PlexArrangement.folded($0.path).contains(words) }
        }
        model.type("harbor")
        await wait({ names(model).last == "file Harbor Light.mkv" }, "the file")
        model.type("harbor l")
        await wait({ model.listed == "harbor l" }, "the next list")
        XCTAssertEqual(names(model), ["file Harbor Light.mkv"], "it fits, so it stays")
        model.type("meadow")
        await wait({ model.listed == "meadow" }, "the next list")
        XCTAssertFalse(names(model).contains("file Harbor Light.mkv"))
    }

    // MARK: The outline and Return

    func testTheOutlineStaysOnItsResultWhenOthersComeAboveIt() async throws {
        let model = await model(desk(queries))
        model.pause = 0.4
        model.localFiles = { _ in [URL(fileURLWithPath: "/nowhere/Lantern at Home.mkv")] }
        model.type("lantern")
        await wait({ names(model).last == "file Lantern at Home.mkv" }, "the file", seconds: 2)
        while model.cursor != model.flat.count - 1 { XCTAssertTrue(model.move(by: 1)) }
        let steps = model.steps, before = try XCTUnwrap(model.cursor)
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(names(model)[try XCTUnwrap(model.cursor)], "file Lantern at Home.mkv")
        XCTAssertEqual(model.cursor, before + 1, "the episode came above it")
        XCTAssertGreaterThan(model.steps, steps, "it is kept in view")
    }

    func testReturnRightAfterTheLastLetterOpensTheFirstOfTheseWordsOnTheWall() async throws {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 60 }, "the wall")
        let field = try XCTUnwrap(window.bar.search?.searchField)
        window.bar.typed("meadow")
        XCTAssertTrue(window.bar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        await wait({ window.navigation.isOnTitle }, "a film", seconds: 2)
        XCTAssertEqual(film(window.navigation.place), "Blue Meadow")
    }

    func testReturnRightAfterTheLastLetterOpensTheFirstOfTheseWordsOnTheResults() async throws {
        let window = try await openWithQueries()
        let field = try XCTUnwrap(window.bar.search?.searchField)
        window.bar.typed("harbor")
        await wait({ PlexFind.model(of: window.navigation)?.isAsking == false && PlexFind.model(of: window.navigation)?.flat.isEmpty == false }, "results")
        window.bar.typed("meadow")
        XCTAssertTrue(window.bar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        await wait({ window.navigation.isOnTitle }, "a film", seconds: 2)
        XCTAssertEqual(film(window.navigation.place), "Blue Meadow")
    }

    /// Return, and then something else is typed or chosen: nothing opens by itself.
    func testAReturnThatWaitsIsForgottenWhenThePersonGoesOn() async throws {
        let model = await model(desk(queries))
        var opened: [String] = []
        model.type("harbor")
        model.openFirst(of: "harbor") { opened.append(self.name($0)) }
        model.type("meadow")
        await wait({ !model.isAsking && !model.flat.isEmpty }, "the answer")
        XCTAssertEqual(opened, [])
        model.openFirst(of: "meadow") { opened.append(self.name($0)) }
        XCTAssertEqual(opened, ["Blue Meadow"], "at once: the list is there")
    }

    // MARK: Clicks and arrows

    /// Those a person can see: the grid keeps cells of results that went away, hidden, to use them again.
    private func handles(_ window: NSWindow) -> [PlexDragHandleView] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return (window.contentView.map(all) ?? []).compactMap { $0 as? PlexDragHandleView }.filter { !$0.isHiddenOrHasHiddenAncestor }.sorted {
            let a = $0.convert($0.bounds, to: nil), b = $1.convert($1.bounds, to: nil)
            return abs(a.maxY - b.maxY) > 2 ? a.maxY > b.maxY : a.minX < b.minX
        }
    }

    private func click(_ view: NSView, count: Int = 1) {
        let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for click in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window!.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: click, pressure: 1)!
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
    }

    func testAClickSelectsAResultAndADoubleClickOpensIt() async throws {
        PlexFind.localFiles = { _ in [URL(fileURLWithPath: "/nowhere/Street Fair.mkv")] }
        let window = try await openWithQueries()
        window.bar.typed("st")
        await wait({ PlexFind.model(of: window.navigation)?.isAsking == false }, "results")
        await pause(0.4)
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation)), views = handles(window)
        XCTAssertEqual(views.count, model.flat.count)
        for (number, view) in views.enumerated() {
            click(view)
            XCTAssertEqual(window.navigation.place, .search("st"), "one click opens nothing: \(names(model)[number])")
            XCTAssertEqual(model.cursor, number)
            XCTAssertTrue(window.firstResponder is PlexResultKeysView, "the results have the keys")
        }
        click(views[1], count: 2)
        XCTAssertEqual(film(window.navigation.place), names(model)[1])
    }

    /// A library that is still being read when the server has already answered.
    private actor LateStore: PlexTitleStoring {
        let base: PlexSampleStore
        init(_ titles: [PlexTitle]) { base = PlexSampleStore(titles) }
        func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement {
            try? await Task.sleep(for: .seconds(0.5))
            return await base.arranged(sort, show: show)
        }
        func changes() async -> AsyncStream<Void> { await base.changes() }
        func loadAgain() async throws(PlexError) { try await base.loadAgain() }
        func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async { await base.set(watched, place: place, of: items) }
    }

    func testAClickMeansWhatIsSeenAfterTheTitlesCameLate() async throws {
        let queries = queries!
        house.services.desk = { _, _ in
            PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { LateStore(PlexSample.titles(in: $0, films: 60)) }
        }
        let window = try await open(.watch)
        window.bar.typed("st")
        await wait({ PlexFind.model(of: window.navigation)?.isAsking == false }, "the server's results")
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation)), before = names(model)
        await wait({ names(model) != before && PlexSample.libraries.allSatisfy { house.desk?.catalog($0).version ?? 0 > 0 } }, "the titles")
        await pause(0.4)
        let views = handles(window), content = try XCTUnwrap(window.contentView?.superview)
        XCTAssertEqual(views.count, model.flat.count)
        var hit = 0
        for (number, view) in views.enumerated() {
            let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            // (The last rows are below the edge of the window.)
            if content.bounds.contains(middle) { hit += 1; XCTAssertTrue(content.hitTest(middle) === view, "nothing old lies over result \(number)") }
            click(view)
            XCTAssertEqual(model.cursor, number)
        }
        XCTAssertGreaterThan(hit, 6)
    }

    func testTheMenuOfAResultHasTheWordsOfTheWallsMenu() async throws {
        let window = try await openWithQueries(), desk = try XCTUnwrap(house.desk)
        func words(_ found: PlexFound) -> [String] { PlexFind.menu(found, in: window, desk: desk).items.map { $0.title + ($0.isEnabled ? "" : " (off)") } }
        XCTAssertEqual(words(.title(PlexSample.film(1))), ["Open", "Open in New Window", "Play", "Start from Beginning"])
        XCTAssertEqual(words(.title(PlexSample.show(1))), ["Open", "Open in New Window"])
        XCTAssertEqual(words(.title(Queries.episode("x"))), ["Play", "Start from Beginning"])
        XCTAssertEqual(words(.file(URL(fileURLWithPath: "/nowhere/A.mkv"))), ["Play"])
        let menu = PlexFind.menu(.title(PlexSample.show(1)), in: window, desk: desk)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(window.navigation.place, .show(PlexSample.show(1).id))
    }

    /// Down goes to the poster below, as it is on the screen, and on to the next group; Up comes back in the same column.
    func testDownAndUpGoRowByRowAsThePageShowsThem() async throws {
        let window = try await openWithQueries()
        window.setContentSize(PlexWindow.smallestSize)
        window.bar.typed("st")
        await wait({ PlexFind.model(of: window.navigation)?.isAsking == false }, "results")
        await pause(0.5)
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation))
        XCTAssertEqual(model.groups.map(\.items.count), [6, 6, 1])
        // The whole page, so that every row is laid out.
        window.setContentSize(NSSize(width: PlexWindow.smallestSize.width, height: 1_600))
        await pause(0.5)
        let places = handles(window).map { $0.convert($0.bounds, to: nil) }
        XCTAssertEqual(places.count, 13)
        let wide = places.prefix(6).filter { abs($0.maxY - places[0].maxY) < 2 }.count
        XCTAssertTrue((2...5).contains(wide), "posters side by side in the smallest window: \(wide)")
        XCTAssertEqual(model.columns, wide)
        XCTAssertTrue(PlexSearchKeys.goToResults(in: window))
        XCTAssertTrue(model.move(by: 1))
        var seen = [1]
        for _ in 0..<5 { XCTAssertTrue(model.moveRow(by: 1)); seen.append(try XCTUnwrap(model.cursor)) }
        XCTAssertEqual(seen, [1, wide + 1, 7, 6 + wide + 1, 12, 12], "two rows of films, two of shows, the episode, and no further")
        XCTAssertEqual(places[seen[1]].midX, places[1].midX, accuracy: 1, "straight below")
        XCTAssertLessThan(places[seen[1]].midY, places[1].midY)
        for wanted in [6 + wide + 1, 7, wide + 1, 1] { XCTAssertTrue(model.moveRow(by: -1)); XCTAssertEqual(model.cursor, wanted) }
        XCTAssertFalse(model.moveRow(by: -1), "above the first row is the field")
        XCTAssertNil(model.cursor)
    }

    // MARK: Dragging

    func testMoreThanAListTakesIsDraggedAsItsFirstTitlesAndTheSelectionStays() async throws {
        world = PlexFakeWorld(films: 1_204)
        house.services = world.services
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        await wait({ catalog.count == 1_204 && window.wall?.geometry.count == 1_204 }, "the wall")
        let wall = try XCTUnwrap(window.wall)
        var dragged: [[String]] = []
        PlexDrag.start = { _, items, _ in dragged.append(items.compactMap { ($0.item as? NSPasteboardItem)?.string(forType: .URL) }) }
        let point = wall.convert(CGPoint(x: wall.geometry.frame(1).midX, y: wall.geometry.frame(1).minY + 40), to: nil)
        func event(_ type: NSEvent.EventType, _ at: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func drag() {
            if let down = PlexDrag.handle(event(.leftMouseDown, point)) { wall.mouseDown(with: down) }
            XCTAssertEqual(wall.selection.ids.count, 1, "the wall takes the press for a click")
            XCTAssertNil(PlexDrag.handle(event(.leftMouseDragged, CGPoint(x: point.x + 30, y: point.y))), "it is a drag")
            _ = PlexDrag.handle(event(.leftMouseUp, point))
        }
        func addresses(_ indexes: some Sequence<Int>) -> [String] { indexes.map { PlexItemAddress(server: PlexSample.server.id, item: catalog.title(at: $0)!.id, part: 0).url.absoluteString } }

        wall.selectAll(nil)
        drag()
        XCTAssertEqual(dragged.last, addresses(0..<PlexPlayer.longestList))
        XCTAssertEqual(wall.selection.ids.count, 1_204, "what was selected stays selected")

        // Not all of it: runs, and one alone.
        wall.select(0)
        wall.select(5, shift: true)
        for index in [9, 20, 21, 1_203] { wall.select(index, command: true) }
        let chosen = wall.selection.ids
        drag()
        XCTAssertEqual(dragged.last, addresses([0, 1, 2, 3, 4, 5, 9, 20, 21, 1_203]))
        XCTAssertEqual(wall.selection.ids, chosen)

        // The pressed one alone beside others.
        wall.select(1)
        for index in [3, 9] { wall.select(index, command: true) }
        drag()
        XCTAssertEqual(dragged.last, addresses([1, 3, 9]))
        XCTAssertEqual(wall.selection.ids.count, 3)
    }

    // MARK: Several windows and libraries

    private var sources: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel/Plex") }
    private func source(_ path: String) -> String { (try? String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)) ?? "" }
    /// Hook 5 of REPORT.md: the results have a list of their own. The function is in another lane's file.
    private var hasOwnList: Bool { source("Data/PlexCatalog.swift").contains("func everything()") }

    /// The condition for offering the search page (the one switch of the merge folder, House/PlexPages.swift).
    func testTheSearchPageIsOnlyOfferedOnceItsResultsHaveAListOfTheirOwn() {
        let pages = source("House/PlexPages.swift")
        guard let start = pages.range(of: "static let unfinished"), let end = pages.range(of: "]\n", range: start.upperBound..<pages.endIndex) else { return }
        let unfinished = pages[start.upperBound..<end.lowerBound].components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if !unfinished.contains(where: { $0.hasPrefix(".search") }) { XCTAssertTrue(hasOwnList, "a wall narrowed in another window takes results away: REPORT.md, hook 5") }
    }

    func testAWallNarrowedInAnotherWindowTakesNoResultAway() async throws {
        try reelSkipUnless(hasOwnList, "needs hook 5 of REPORT.md (PlexCatalog.everything)")
        let one = try await open(.watch)
        house.show(.library("1"), inNewWindow: true)
        let two = try XCTUnwrap(house.windows.last)
        await pause(0.5)
        world.queries.failure = .refused(code: 500, serverSays: nil)
        one.bar.typed("harbor")
        await wait({ PlexFind.model(of: one.navigation)?.isAsking == false }, "results")
        let model = try XCTUnwrap(PlexFind.model(of: one.navigation)), before = names(model)
        XCTAssertGreaterThan(before.count, 2)
        two.bar.typed("meadow")
        await pause(0.8)
        XCTAssertEqual(names(model), before)
        two.bar.typed("")
        let catalog = try XCTUnwrap(house.desk).catalog(PlexSample.films)
        catalog.arrange(.year, show: .unwatched)
        await pause(0.5)
        XCTAssertEqual(names(model), before, "nor does Show, Unwatched")
    }

    func testTheHeadingOpensTheLibraryThatHasTheMostOfTheWords() async throws {
        let kids = PlexLibrary(id: "7", title: "Kids", kind: .movie, changedAt: 1), more = PlexLibrary(id: "8", title: "More Movies", kind: .movie, changedAt: 1)
        let desk = desk(queries) { library in
            switch library.id {
            case "7": [PlexSample.film(50)]                       // Meadow
            case "8": [PlexSample.film(0), PlexSample.film(51)]   // Harbor, Meadow
            default: PlexSample.titles(in: library, films: 60)
            }
        }
        let model = await model(desk, libraries: [kids, more, PlexSample.films, PlexSample.shows])
        model.type("harbor")
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(model.library(of: .films)?.title, "Movies")
        XCTAssertEqual(model.library(of: .shows)?.title, "TV Shows")
        model.type("nothing of the kind")
        await wait({ !model.isAsking }, "the answer")
        XCTAssertEqual(model.library(of: .films)?.title, "Kids", "none has it: the first")
        let navigation = PlexNavigation(.search("harbor"))
        PlexFind.openWall(PlexSample.films, words: "harbor", in: navigation)
        XCTAssertEqual(navigation.place, .library("1"))
        XCTAssertEqual(navigation.searchText, "harbor")
    }

    /// Results and Return open a title through the one place that knows which pages are written (the merge folder's `PlexCommands.open`), not past it.
    func testNothingInTheSearchGoesToThePageOfATitlePastTheOneSwitch() {
        for file in ["Find/PlexSearch.swift", "Find/PlexSearchKeys.swift"] {
            let text = source(file)
            XCTAssertTrue(text.contains("PlexCommands.open("), file)
            for way in ["go(to: .film", "go(to: .show", "go(to: PlexCommands.page"] { XCTAssertFalse(text.contains(way), "\(file): \(way)") }
        }
    }

    // MARK: When the server does not answer

    func testAServerThatDoesNotAnswerIsSaidByTheWindowMovesNothingAndIsAskedOnceMore() async throws {
        let queries = queries!
        PlexFind.pause = 0.6
        let window = try await openWithQueries()
        queries.failure = .unreachable(server: "Den Server")
        window.bar.typed("harbor")
        await wait({ PlexFind.model(of: window.navigation)?.flat.isEmpty == false }, "the titles that are here")
        await pause(0.3)
        let model = try XCTUnwrap(PlexFind.model(of: window.navigation))
        XCTAssertTrue(model.isAsking)
        let before = handles(window).map { $0.convert($0.bounds, to: nil) }
        await wait({ house.notice != nil }, "the notice")
        await pause(0.3)
        XCTAssertEqual(house.notice, "The connection to Den Server was lost.")
        XCTAssertEqual(house.noticeButton, "Try Again")
        XCTAssertNotEqual(house.line, "At home")
        XCTAssertEqual(handles(window).map { $0.convert($0.bounds, to: nil) }, before, "nothing moved")
        XCTAssertEqual(PlexSearchPage.lastLine(model), "")

        // Everything answers but the search: asked once more, then the page says it, and nobody goes round in circles.
        house.actOnNotice()
        await wait({ queries.asked.count == 2 && !model.isAsking }, "the second question")
        await pause(0.6)
        XCTAssertEqual(queries.asked, ["harbor", "harbor"])
        XCTAssertNil(house.notice)
        XCTAssertEqual(PlexSearchPage.lastLine(model), "Your server could not be asked.")

        queries.failure = nil
        window.bar.typed("harbo")
        await wait({ names(model).last == "The harbo Affair" }, "the answer")
        XCTAssertEqual(PlexSearchPage.lastLine(model), "")
    }

    func testAfterTryAgainTheServersResultsCome() async throws {
        let window = try await openWithQueries()
        queries.failure = .unreachable(server: "Den Server")
        window.bar.typed("harbor")
        await wait({ house.notice != nil }, "the notice")
        queries.failure = nil
        house.actOnNotice()
        await wait({ PlexFind.model(of: window.navigation).map { names($0).last == "The harbor Affair" } == true }, "the server's episode")
        XCTAssertNil(house.notice)
    }

    /// A refusal of this one question is no matter of the whole window.
    func testARefusedSearchIsSaidUnderTheResults() async throws {
        let window = try await openWithQueries()
        queries.failure = .refused(code: 400, serverSays: nil)
        window.bar.typed("zzzz")
        await wait({ PlexFind.model(of: window.navigation)?.error != nil }, "the failure")
        await pause()
        XCTAssertNil(house.notice)
        XCTAssertEqual(PlexSearchPage.lastLine(try XCTUnwrap(PlexFind.model(of: window.navigation))), "Nothing here for “zzzz”. Your server could not be asked.")
    }

    // MARK: The windows of last time

    private func saved(_ places: [PlexPlace] = [.library("1")], server: PlexServerKey = PlexSample.server.id) throws {
        let windows = places.enumerated().map { number, place in
            PlexRestoration.Window(frame: NSStringFromRect(NSRect(x: 60 + 40 * number, y: 60, width: 1_000, height: 700)), place: place, library: { if case .library(let id) = place { id } else { nil } }(), search: "")
        }
        Preferences.shared.defaults.set(try JSONEncoder().encode(PlexRestoration.Saved(server: server.raw, name: "Den Server", owned: true, windows: windows)), forKey: PlexRestoration.key)
        PlexRestoration.remembered = { _ in PlexSample.libraries }
    }

    /// The Mac has just started and its Wi-Fi comes seconds later: the real client and the real queries over a table of answers.
    func testAWindowOfLastTimeFindsItsServerAsSoonAsTheNetworkIsThere() async throws {
        let up = PXNet.Switch(false), home = PXNet.connection("https://home.invalid:1", .home)
        let stub = PXNetStub { request, _ in
            guard up.value else { return .fails(.noNetwork) }
            switch request.url!.path {
            case "/identity": return .json(PXNet.identity)
            case "/library/sections/all": return .json(#"{"MediaContainer":{"Directory":[{"key":"1","type":"movie","title":"Movies","contentChangedAt":1}]}}"#)
            case "/library/sections/1/all": return .json(#"{"MediaContainer":{"totalSize":1,"Metadata":[{"ratingKey":"1","type":"movie","title":"The Harbor"}]}}"#)
            default: return .json("{}", 404)
            }
        }
        let secrets = PXNet.secrets(), made = PXNet.Switch(0)
        world.account.serverList = [PXNet.server([home])]
        world.account.failure = .noNetwork
        house.services.client = { info, _ in
            made.change { $0 += 1 }
            let connector = PXNet.connector(stub, info.connections, newAddresses: { up.value ? [home] : nil })
            return PlexServerClient(server: info.id, connector: connector, transport: stub, secrets: secrets, account: PlexAccount(transport: stub, secrets: secrets))
        }
        house.services.desk = { info, client in
            PlexDesk(server: info, queries: PlexQueries(client: client), pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexTitleStore(library: $0, client: client) }
        }
        try saved(server: PXNet.key)
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.error == .noNetwork }, "no network")
        let desk = try XCTUnwrap(house.desk)
        // It is tried a few times, and in vain.
        for _ in 0..<3 { house.tryAgain(); await pause(0.1) }
        XCTAssertEqual(house.error, .noNetwork)

        up.value = true
        world.account.failure = nil
        house.tryAgain()
        await wait({ house.error == nil && house.job == nil && house.line == "At home" }, "the server, at the first Try Again", seconds: 3)
        XCTAssertTrue(house.desk === desk, "the pages go on")
        XCTAssertEqual(made.value, 1, "one client, the window's own")
        XCTAssertEqual(house.libraries.map(\.title), ["Movies"])
        // What the pages ask goes the same way.
        let found = try await desk.queries.libraries()
        XCTAssertEqual(found.count, 1)
        let catalog = desk.catalog(house.libraries[0])
        catalog.loadAgain()
        await wait({ catalog.title(at: 0)?.title == "The Harbor" }, "the titles")
    }

    func testNothingOfTheDeskOfLastTimeOutlivesASignOut() async throws {
        for reached in [true, false] {
            house.windows.forEach { $0.close() }
            house = PlexHouse()
            world = PlexFakeWorld(films: 60)
            house.services = world.services
            if !reached { world.account.failure = .noNetwork }
            try saved([.search("something private")])
            PlexRestoration.reset()
            PlexRestoration.launched()
            await PlexRestoration.job?.value
            let old = try XCTUnwrap(house.desk)
            if reached {
                await wait({ house.job == nil && house.error == nil && house.reach == "At home" }, "connected")
                XCTAssertTrue(house.desk === old, "the server's answer makes no new desk")
                XCTAssertFalse(house.services.desk(PlexSample.server, PlexFakeClient(server: PlexSample.server.id)) === old, "it was handed over once")
            }
            XCTAssertNotNil(PlexRestoration.load())
            house.forget()
            await wait({ PlexRestoration.load() == nil }, "the windows are forgotten", seconds: 2)
            world.account.failure = nil
            await wait({ world.account.signOuts == 1 }, "signed out")
            world.account.claim()
            house.startSignIn()
            await wait({ house.desk != nil }, "signed in again")
            XCTAssertFalse(house.desk === old, "the desk of the sign-in that ended")
        }
    }

    func testAServerThatSleepsAtTheStartIsAsleepAndNotLost() async throws {
        try saved()
        world.queries.failure = .unreachable(server: "Den Server")
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.error != nil }, "the failure")
        XCTAssertEqual(house.notice, "Den Server does not answer. It may be asleep.")
        XCTAssertTrue(house.isStale, "dim: nothing of it can be played")
        XCTAssertEqual(house.line, "Does not answer")
        XCTAssertEqual(house.libraries.count, 2, "what was there the last time is shown")
        world.queries.failure = nil
        house.tryAgain()
        await wait({ house.error == nil }, "the answer")
        XCTAssertFalse(house.isStale)
        // From now on a connection can be lost.
        world.queries.failure = .unreachable(server: "Den Server")
        await house.refresh()
        XCTAssertEqual(house.notice, "The connection to Den Server was lost.")
    }

    /// Pages of last time must not lie over a question or over the list of servers.
    func testAServerThatIsGoneFromTheAccountAndOneWithoutEncryptionGetTheirPage() async throws {
        try saved()
        world.account.serverList = []
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.entry == .noServer && house.desk == nil }, "no server")
        XCTAssertFalse(house.showsServer)

        // The same when the account can only be asked later, and by a click.
        house.windows.forEach { $0.close() }
        house = PlexHouse()
        world = PlexFakeWorld(films: 60)
        house.services = world.services
        house.services.desk = { PlexDesk(server: $0, queries: PlexQueries(client: $1), pictures: PlexSamplePictures(), reports: PlexSampleReports()) { _ in PlexSampleStore([]) } }
        world.account.serverList = []
        world.account.failure = .noNetwork
        try saved()
        PlexRestoration.reset()
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.error == .noNetwork }, "no network")
        XCTAssertNotNil(house.desk)
        world.account.failure = nil
        house.tryAgain()
        await wait({ house.entry == .noServer && house.desk == nil }, "no server")

        house.windows.forEach { $0.close() }
        house = PlexHouse()
        world = PlexFakeWorld(films: 60)
        house.services = world.services
        world.queries.failure = .encryptionUnavailable
        try saved()
        PlexRestoration.reset()
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.entry == .unencrypted(PlexSample.server) }, "the question")
        XCTAssertFalse(house.showsServer)
    }

    func testAFilmThatStartedReelStaysInFrontAndTheWindowsKeepTheirOrder() async throws {
        try saved([.library("2"), .library("1")])
        let player = WindowManager.shared.newWindow()
        player.window?.makeKeyAndOrderFront(nil)
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await pause()
        let order = NSApp.orderedWindows.filter { $0.isVisible && ($0 is PlexWindow || $0 === player.window) }
        XCTAssertEqual(order.count, 3)
        XCTAssertTrue(order.first === player.window, "in front: \(order.map { type(of: $0) })")
        XCTAssertEqual(order.dropFirst().map { ($0 as? PlexWindow)?.navigation.place }, [.library("1"), .library("2")])
        XCTAssertNil(house.front, "the menus follow the film")
    }

    func testQuittingWhileTheWindowsStillComeKeepsWhatWasSaved() async throws {
        try saved([.library("1"), .library("2")])
        let before = try XCTUnwrap(PlexRestoration.load())
        PlexRestoration.launched()
        PlexRestoration.save()
        XCTAssertEqual(PlexRestoration.load(), before)
        await PlexRestoration.job?.value
        XCTAssertEqual(house.windows.count, 2)
    }

    // MARK: The way to the server until it is known

    func testUntilTheServerIsKnownTheAccountIsAskedOnceForAllAndNotForEveryPicture() async throws {
        let later = PlexLaterClient(server: PlexSample.server.id, name: "Den Server"), asked = PXNet.Switch(0)
        later.use {
            asked.change { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(100))
            return .noNetwork
        }
        @Sendable func question() async -> PlexError? { await PXNet.error { let _: PlexNothing = try await later.send(PlexRequest(path: "/identity")) } }
        @Sendable func picture() async -> PlexError? { await PXNet.error { try await later.data(path: "/library/metadata/1/thumb/1", query: [], maxBytes: 1, seconds: 1) } }
        async let one = question(), two = question(), three = picture()
        let errors = await [one, two, three]
        XCTAssertEqual(errors, [.noNetwork, .noNetwork, .noNetwork])
        XCTAssertEqual(asked.value, 1)
        for _ in 0..<5 { let error = await picture(); XCTAssertEqual(error, .noNetwork) }
        XCTAssertEqual(asked.value, 1, "pictures have nobody asked again")
        later.use { later.take(PlexFakeClient(server: PlexSample.server.id)); return nil }
        let error = await question()
        XCTAssertNil(error)
        let reached = await later.connection()
        XCTAssertEqual(reached?.reach, .home)
        let shown = await picture()
        XCTAssertEqual(shown, .gone, "what the client says")
    }

    func testJoinedComingToTheFrontTriesASleepingServerOfLastTime() async throws {
        try saved()
        world.queries.failure = .unreachable(server: "Den Server")
        PlexRestoration.launched()
        await PlexRestoration.job?.value
        await wait({ house.error != nil && house.job == nil }, "the failure")
        world.queries.failure = nil
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: house.windows[0])
        await pause(1)
        XCTAssertNil(house.error, "the server is awake, and the window came to the front")
    }

    /// The server answers for its libraries, and never for one film.
    func testJoinedAPageThatAlwaysFailsIsNotAskedWithoutEnd() async throws {
        final class Counts: PlexQuerying, @unchecked Sendable {
            let answers = PlexSampleQueries(films: 60)
            private let lock = NSLock()
            private var asked = (details: 0, libraries: 0)
            var count: (details: Int, libraries: Int) { lock.withLock { asked } }
            func libraries() async throws(PlexError) -> [PlexLibrary] { lock.withLock { asked.libraries += 1 }; return PlexSample.libraries }
            func started(limit: Int) async throws(PlexError) -> [PlexDetails] { try await answers.started(limit: limit) }
            func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { try await answers.newest(in: library, limit: limit) }
            func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails { lock.withLock { asked.details += 1 }; throw .unreachable(server: "") }
            func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { try await answers.episodes(of: show) }
            func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
        }
        let counts = Counts()
        house.services.desk = { [unowned self] _, _ in desk(counts) }
        house.services.retryWaits = [0.05, 0.1, 0.2, 0.4, 0.8]
        let window = try await open(.library(PlexSample.films.id))
        window.navigation.go(to: .film(PlexSample.titles(in: PlexSample.films, films: 60)[0].id))
        await pause(2)
        let first = counts.count
        await pause(3)
        let then = counts.count
        XCTAssertEqual(first.details, then.details, "it goes on asking")
    }
}
