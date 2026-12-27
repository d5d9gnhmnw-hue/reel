import AppKit
import XCTest
@testable import Reel

/// A server that takes its time with a mark, or refuses it, as the test says.
private final class FH4Reports: PlexReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []
    private var isHeld = false
    private var fault: PlexError?
    var told: [String] { lock.withLock { kept } }
    func hold(_ on: Bool) { lock.withLock { isHeld = on } }
    func fail(_ error: PlexError?) { lock.withLock { fault = error } }

    func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) {
        let until = Date().addingTimeInterval(5)
        while lock.withLock({ isHeld }), Date() < until { try? await Task.sleep(for: .milliseconds(10)) }
        if let fault = lock.withLock({ fault }) { throw fault }
        lock.withLock { kept.append("\(watched ? "watched" : "unwatched") \(items.map(\.raw).joined(separator: ","))") }
    }
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
    func sendWaiting() async {}
    func waiting() async -> Int { 0 }
}

/// Pictures that come late for the paths the test names.
private final class FH4Pictures: PlexPictureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<String> = [], asked: Set<String> = []
    private let inner = PlexSamplePictures()
    func hold(_ path: String) { lock.withLock { _ = held.insert(path) } }
    func isAsked(_ path: String) -> Bool { lock.withLock { asked.contains(path) } }
    func letGo() { lock.withLock { held = [] } }

    func ready(_ key: PlexPictureKey) -> CGImage? { lock.withLock({ held.contains(key.path) }) ? nil : inner.ready(key) }
    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        let until = Date().addingTimeInterval(5)
        lock.withLock { _ = asked.insert(key.path) }
        while lock.withLock({ held.contains(key.path) }), Date() < until { try? await Task.sleep(for: .milliseconds(10)) }
        return await inner.load(key, urgency: urgency)
    }
    func leave(_ key: PlexPictureKey) {}
}

/// Counts what the server is asked about each title, and answers late when the test says so.
private final class FH4Queries: PlexQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var isHeld = false
    func hold(_ on: Bool) { lock.withLock { isHeld = on } }
    let answers = PlexSampleQueries(films: 60)
    func asked(_ id: PlexItemID) -> Int { lock.withLock { counts[id.raw] ?? 0 } }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        lock.withLock { counts[item.raw, default: 0] += 1 }
        let found = try await answers.details(item), until = Date().addingTimeInterval(5)
        while lock.withLock({ isHeld }), Date() < until { try? await Task.sleep(for: .milliseconds(10)) }
        return found
    }
    func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
}

/// Hardening lane FH4: a film's page while the person goes on to the next film. Invented titles, nobody is asked.
final class HuntFH4FilmTests: PlexHouseCase {
    override func setUp() async throws {
        try await super.setUp()
        PlexSeen.shared.forget()
    }

    override func tearDown() async throws {
        PlexSeen.shared.forget()
        try await super.tearDown()
    }

    private func model(_ number: Int, reports: FH4Reports = FH4Reports(), queries: any PlexQuerying = PlexSampleQueries(films: 60), pictures: any PlexPictureSource = PlexSamplePictures(),
                       onWall: Bool = true) async -> (PlexFilmModel, PlexDesk) {
        let desk = PlexDesk(server: PlexSample.server, queries: queries, pictures: pictures, reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
        let catalog = desk.catalog(PlexSample.films)
        catalog.arrange(.added, show: .everything)
        await wait({ catalog.count == 60 }, "the catalog")
        return (PlexFilmModel(desk: desk, catalog: onWall ? catalog : nil, id: PlexSample.film(number).id), desk)
    }

    /// The server refused a mark, the notice offers Try Again; the person goes on to the next film and then presses it. The mark is for the film it was asked for.
    func testTryAgainAfterAnArrowMarksTheFilmThatWasMeant() async {
        let reports = FH4Reports()
        let (model, desk) = await model(58, reports: reports)
        house.desk = desk
        let first = model.id
        reports.fail(.refused(code: 403, serverSays: nil))
        PlexFilmPage.mark(model, first, watched: true, house: house)
        await wait({ self.house.noticeButton == "Try Again" }, "the notice")
        XCTAssertTrue(model.step(-1))
        XCTAssertNotEqual(model.id, first)
        reports.fail(nil)
        house.actOnNotice()
        await wait({ !reports.told.isEmpty }, "the mark")
        XCTAssertEqual(reports.told, ["watched \(first.raw)"], "the server was told about the film the mark was asked for, not the one shown now")
    }

    /// The server's yes to a mark comes after an arrow: the film shown now was not marked and does not say so.
    func testAMarkAnsweredAfterAnArrowDoesNotShowOnTheNextFilm() async throws {
        let reports = FH4Reports()
        let (model, _) = await model(58, reports: reports)
        let first = model.id
        reports.hold(true)
        let marking = Task { try await model.mark(watched: true) }
        await pause(0.1)
        XCTAssertTrue(model.step(-1))
        XCTAssertEqual(model.title?.watched, .no)
        reports.hold(false)
        try await marking.value
        XCTAssertEqual(reports.told, ["watched \(first.raw)"])
        XCTAssertEqual(model.id, PlexSample.film(59).id)
        XCTAssertEqual(model.title?.watched, .no, "film 59 was not marked")
    }

    /// A page that knows nothing of its film beforehand (opened from a result): its poster is asked for after the answer. When that picture comes after the page
    /// went on to another film, it is not that film's poster.
    func testAPosterThatComesLateDoesNotLandOnTheNextFilm() async throws {
        let pictures = FH4Pictures()
        let (model, _) = await model(58, pictures: pictures, onWall: false)
        XCTAssertNil(model.title, "nothing is known before the answer")
        let path = try XCTUnwrap(PlexSample.film(58).picture)
        pictures.hold(path)
        let late = Task { await model.load() }
        await wait({ model.details != nil }, "the answer")
        model.go(to: PlexSample.film(59).id)
        XCTAssertNil(model.poster)
        pictures.letGo()
        await late.value
        XCTAssertNil(model.poster, "the picture that came belongs to the film before")
        await model.load()
        XCTAssertNotNil(model.poster)
    }

    /// A film is marked on its page; the arrows go to the next film and back. What was kept of the film for the arrows says the mark too, also before the
    /// server is asked again (it may be asleep by then).
    func testAMarkedFilmIsStillMarkedWhenTheArrowsComeBackToIt() async throws {
        let (model, _) = await model(56)
        await model.load()
        XCTAssertTrue(model.canResume, "film 56 was stopped in the middle")
        let catalog = try XCTUnwrap(model.catalog), film = model.id
        try await model.mark(watched: true)
        // (The wall swaps its new list in a moment later; here nobody has pressed a key by then.)
        await wait({ (0..<catalog.count).contains { catalog.title(at: $0).map { $0.id == film && $0.watched == .yes } ?? false } }, "the wall says it")
        XCTAssertTrue(model.step(1))
        XCTAssertTrue(model.step(-1))
        XCTAssertEqual(model.id, film)
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume, "the place was forgotten with the mark")
    }

    /// The same on a page without a wall (opened from a result; Back and Forward between two films).
    func testAMarkedFilmWithoutAWallIsStillMarkedAfterAnother() async throws {
        let (model, _) = await model(56, onWall: false)
        await model.load()
        XCTAssertTrue(model.canResume)
        try await model.mark(watched: true)
        model.go(to: PlexSample.film(57).id)
        model.go(to: PlexSample.film(56).id)
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume)
    }

    /// The same when the mark was set while the wide picture was still coming: what is kept of the film is what is known by then.
    func testAMarkSetWhileTheWidePictureComesIsKept() async throws {
        let pictures = FH4Pictures()
        let (model, desk) = await model(56, pictures: pictures)
        let wide = try await desk.queries.details(PlexSample.film(56).id).wide
        let path = try XCTUnwrap(wide)
        pictures.hold(path)
        let loading = Task { await model.load() }
        await wait({ pictures.isAsked(path) }, "the wide picture is on its way")
        try await model.mark(watched: true)
        pictures.letGo()
        await loading.value
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertTrue(model.step(1))
        XCTAssertTrue(model.step(-1))
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume)
    }

    /// The server was asked about the film before it was marked and answers after the mark: that answer is the older one.
    func testAnAnswerFromBeforeTheMarkDoesNotTakeItBack() async throws {
        let queries = FH4Queries()
        let (model, _) = await model(56, queries: queries)
        queries.hold(true)
        let loading = Task { await model.load() }
        await wait({ queries.asked(model.id) > 0 }, "the question")
        try await model.mark(watched: true)
        queries.hold(false)
        await loading.value
        XCTAssertNotNil(model.details)
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume)
    }

    /// A film was looked at, then marked on the wall itself (or in another window), then opened again: the wall is right, not what was seen before.
    func testAFilmMarkedOnTheWallIsMarkedWhenItIsOpenedAgain() async throws {
        let (first, desk) = await model(56)
        await first.load()
        XCTAssertTrue(first.canResume)
        let catalog = try XCTUnwrap(first.catalog), film = first.id
        try await catalog.mark([film], watched: true, through: desk.reports)
        await wait({ (0..<catalog.count).contains { catalog.title(at: $0).map { $0.id == film && $0.watched == .yes } ?? false } }, "the wall says it")
        let again = PlexFilmModel(desk: desk, catalog: catalog, id: film)
        XCTAssertEqual(again.title?.watched, .yes)
        XCTAssertFalse(again.canResume)
    }

    /// The wall on Unwatched, a mark on the page, the right arrow, Back: the wall has selected the film that was looked at last. (Mark as Watched and Play in the
    /// menu bar mean the selected one.)
    func testAfterAMarkAndAnArrowTheWallHasSelectedTheFilmThatWasShown() async throws {
        PlexFlight.shared.reduceMotion = { true }
        defer { PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion } }
        house.show(.library("1"))
        await wait({ self.house.desk != nil }, "the server")
        let window = try XCTUnwrap(house.windows.last)
        let catalog = try XCTUnwrap(house.libraries.first.flatMap { window.catalog($0) })
        await wait({ catalog.count > 20 }, "the wall")
        catalog.arrange(.title, show: .unwatched)
        await wait({ catalog.count > 6 && (0..<catalog.count).allSatisfy { catalog.title(at: $0)?.watched != .yes } }, "the unwatched films")
        await wait({ PlexCommands.wall(in: window.contentView, of: catalog)?.geometry.count == catalog.count }, "the wall follows")
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView, of: catalog))
        let before = catalog.count
        let (here, next) = (try XCTUnwrap(catalog.title(at: 4)), try XCTUnwrap(catalog.title(at: 5)))
        grid.select(4)
        window.navigation.go(to: .film(here.id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page's keys")
        PlexCommands.send([here.id], watched: true, to: try XCTUnwrap(house.desk), catalog, house)
        await wait({ catalog.count == before - 1 }, "the film has left the list")
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        window.firstResponder?.keyDown(with: arrow)
        XCTAssertEqual(window.navigation.place, .film(next.id))
        window.navigation.back()
        await wait({ window.isOnWall }, "the wall")
        XCTAssertEqual(PlexCommands.selected(window).map(\.title), [next.title])
    }

    /// The wall shows Unwatched only. A film marked as watched on its page leaves that list, and the films after it move up by one: the right arrow
    /// goes to the film that followed, not to the one after it.
    func testAfterAMarkTookTheFilmOffTheWallTheArrowGoesToTheNextFilm() async throws {
        let desk = PlexDesk(server: PlexSample.server, queries: PlexSampleQueries(films: 60), pictures: PlexSamplePictures(), reports: FH4Reports()) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
        let catalog = desk.catalog(PlexSample.films)
        catalog.arrange(.title, show: .unwatched)
        await wait({ catalog.count > 10 && catalog.title(at: 6) != nil }, "the unwatched films")
        let before = catalog.count
        let (here, after, further) = (try XCTUnwrap(catalog.title(at: 4)), try XCTUnwrap(catalog.title(at: 5)), try XCTUnwrap(catalog.title(at: 6)))
        let earlier = try XCTUnwrap(catalog.title(at: 3))
        let model = PlexFilmModel(desk: desk, catalog: catalog, id: here.id)
        XCTAssertEqual(model.index, 4)
        try await model.mark(watched: true)
        await wait({ catalog.count == before - 1 }, "the film has left the list of unwatched ones")
        XCTAssertEqual(catalog.title(at: 4)?.id, after.id)
        XCTAssertEqual(model.neighbor(-1).flatMap { catalog.title(at: $0)?.id }, earlier.id, "to the left is the film that was there")
        XCTAssertTrue(model.step(1))
        XCTAssertEqual(model.title?.title, after.title, "the film that followed, not \(further.title)")
        XCTAssertTrue(model.step(1))
        XCTAssertEqual(model.id, further.id)
    }

    /// The right arrow held down on a film's page passes films by. The server is asked about the one the key stops at, not about each one on the way
    /// (the look has that rule; each question is a request with chapters and markers, and a wide picture after it).
    func testAHeldArrowOnAFilmsPageAsksOnlyAboutTheFilmItStopsAt() async throws {
        let queries = FH4Queries()
        let reports = world.reports
        house.services.desk = { server, _ in
            PlexDesk(server: server, queries: queries, pictures: PlexSamplePictures(), reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
        }
        PlexFlight.shared.reduceMotion = { true }
        let rest = PlexLookOverlay.rest
        // (Long enough that a crowded Mac cannot make a passed film look like one the key rested on.)
        PlexLookOverlay.rest = .seconds(60)
        defer {
            PlexLookOverlay.rest = rest
            PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        }
        house.show(.library("1"))
        await wait({ self.house.desk != nil }, "the server")
        let window = try XCTUnwrap(house.windows.last)
        let catalog = try XCTUnwrap(house.libraries.first.flatMap { window.catalog($0) })
        await wait({ catalog.count == 60 }, "the wall")
        let first = try XCTUnwrap(catalog.title(at: 0))
        window.navigation.go(to: .film(first.id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page's keys")
        await wait({ queries.asked(first.id) > 0 }, "the first film")
        for _ in 0..<12 {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: true, keyCode: 124))
            window.firstResponder?.keyDown(with: event)
            await pause(0.04)
        }
        XCTAssertEqual(window.navigation.place, .film(try XCTUnwrap(catalog.title(at: 12)).id))
        // (The films beside the first one were made ready before the key went down: 2 to 11 were only passed.)
        let passed = (2...11).compactMap { catalog.title(at: $0) }.filter { queries.asked($0.id) > 0 }
        XCTAssertEqual(passed.map(\.title), [], "films that were only passed by were asked about")
        // A press that is no repeat is asked about at once.
        let press = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124))
        window.firstResponder?.keyDown(with: press)
        let last = try XCTUnwrap(catalog.title(at: 13))
        await wait({ queries.asked(last.id) > 0 }, "the film of a single press", seconds: 10)
    }
}
