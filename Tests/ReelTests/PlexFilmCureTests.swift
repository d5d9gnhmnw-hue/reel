import AppKit
import SwiftUI
import XCTest
@testable import Reel

// What the check of lane PX-FILM found (REVIEWS/PX-FILM.md). Several of these are the checker's own probes (CK…).

/// Questions that are written down, and answer when the test says so.
private final class PXFilmQueries: PlexQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var held = false, log: [String] = [], change: (@Sendable (inout PlexDetails) -> Void)?, fault: PlexError?
    /// Seconds an answer takes.
    private var takes = 0.0
    let answers = PlexSampleQueries(films: 400)

    var isHeld: Bool { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
    var asked: [String] { lock.withLock { log } }
    func take(_ seconds: Double) { lock.withLock { takes = seconds } }
    func fail(_ error: PlexError?) { lock.withLock { fault = error } }
    func answer(_ change: @escaping @Sendable (inout PlexDetails) -> Void) { lock.withLock { self.change = change } }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        lock.withLock { log.append(item.raw) }
        // (What the server knew when it was asked.)
        var found = try await answers.details(item)
        lock.withLock { change }?(&found)
        let takes = lock.withLock { takes }
        if takes > 0 { do { try await Task.sleep(for: .seconds(takes)) } catch { throw .canceled } }
        while isHeld { do { try await Task.sleep(for: .milliseconds(10)) } catch { throw .canceled } }
        if let fault = lock.withLock({ fault }) { throw fault }
        return found
    }
    func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
}

/// A list that grows, as that of a library that is being read, and loses what its filter does not show.
private actor PXGrowingStore: PlexTitleStoring {
    private var titles: [PlexTitle]
    private var listeners: [AsyncStream<Void>.Continuation] = []
    init(_ titles: [PlexTitle]) { self.titles = titles }

    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement {
        let left = show == .unwatched ? titles.filter { $0.watched == .no } : titles
        return PlexArrangement(titles: left, keys: left.map { PlexArrangement.folded($0.title) })
    }
    func changes() async -> AsyncStream<Void> { AsyncStream { listeners.append($0) } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {
        for index in titles.indices where items.contains(titles[index].id) { titles[index].watched = watched; titles[index].place = place }
        listeners.forEach { $0.yield() }
    }
    func put(first new: [PlexTitle]) { titles = new + titles; listeners.forEach { $0.yield() } }
}

/// Posters that hang (a server whose picture converter does), or one that comes late; the wide pictures are there.
private final class PXFilmPictures: PlexPictureSource, @unchecked Sendable {
    let base = PlexSamplePictures()
    private let lock = NSLock()
    private var hangs = false, late: String?, asked = 0
    let lateImage = PlexSamplePictures.picture("late", size: (20, 30))!
    var postersHang: Bool { get { lock.withLock { hangs } } set { lock.withLock { hangs = newValue } } }
    /// The first asking for this one fails, the second takes half a second.
    var latePoster: String? { get { lock.withLock { late } } set { lock.withLock { late = newValue } } }
    var lateAsked: Int { lock.withLock { asked } }

    func ready(_ key: PlexPictureKey) -> CGImage? { postersHang || latePoster != nil ? nil : base.ready(key) }
    func load(_ key: PlexPictureKey, urgency: PlexUrgency) async -> CGImage? {
        if postersHang, key.path.contains("thumb") { try? await Task.sleep(for: .seconds(3)); return nil }
        if key.path == latePoster {
            let turn = lock.withLock { asked += 1; return asked }
            if turn == 1 { return nil }
            // (Not ended by its task: as a picture that was on its way already.)
            let end = Date().addingTimeInterval(0.5)
            while Date() < end { await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value }
            return lateImage
        }
        return await base.load(key, urgency: urgency)
    }
    func leave(_ key: PlexPictureKey) {}
}

private final class PXFilmReports: PlexReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    var isHeld: Bool { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
    func note(_ event: PlaybackEvent, item: PlexItemAddress, at place: Double, of length: Double, when: Date) {}
    func mark(_ items: [PlexItemID], watched: Bool, when: Date) async throws(PlexError) { while isHeld, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) } }
    func takeOutOfContinueWatching(_ item: PlexItemID) async throws(PlexError) {}
    func sendWaiting() async {}
    func waiting() async -> Int { 0 }
}

final class PlexFilmCureTests: PlexHouseCase {
    private var queries: PXFilmQueries!, pictures: PXFilmPictures!, reports: PXFilmReports!, store: PXGrowingStore!

    override func setUp() async throws {
        try await super.setUp()
        PlexSeen.shared.forget()
        (queries, pictures, reports) = (PXFilmQueries(), PXFilmPictures(), PXFilmReports())
        store = PXGrowingStore((0..<60).map(PlexSample.film))
        PlexFlight.shared.reduceMotion = { false }
    }

    override func tearDown() async throws {
        (queries.isHeld, reports.isHeld) = (false, false)
        PlexFlight.shared.pace = 1
        PlexFlight.shared.land()
        PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        PlexSeen.shared.forget()
        try await super.tearDown()
    }

    // MARK: What the tests stand on

    private func desk() -> PlexDesk {
        let store = store!
        return PlexDesk(server: PlexSample.server, queries: queries, pictures: pictures, reports: reports) { library -> any PlexTitleStoring in library.kind == .show ? PlexSampleStore([]) : store }
    }

    private func model(_ number: Int, show: PlexShow = .everything) async -> (PlexFilmModel, PlexCatalog, PlexDesk) {
        let desk = desk(), catalog = desk.catalog(PlexSample.films)
        catalog.arrange(.added, show: show)
        await wait({ catalog.count > 0 }, "the catalog")
        return (PlexFilmModel(desk: desk, catalog: catalog, id: PlexSample.film(number).id), catalog, desk)
    }

    private func wall() async throws -> (PlexWindow, PlexWallGrid, PlexCatalog) {
        var services = world.services
        let made = desk()
        services.desk = { _, _ in made }
        house.services = services
        let window = try await open(.library("1"))
        let catalog = made.catalog(try XCTUnwrap(house.libraries.first))
        await wait({ catalog.count > 0 && PlexCommands.wall(in: window.contentView, of: catalog)?.cells[0]?.picture.contents != nil }, "the wall and its first poster")
        await pause(0.5)
        return (window, try XCTUnwrap(PlexCommands.wall(in: window.contentView, of: catalog)), catalog)
    }

    private func place(of id: PlexItemID, in catalog: PlexCatalog) -> Int? { (0..<catalog.count).first { catalog.title(at: $0)?.id == id } }

    private func event(_ code: UInt16, _ window: NSWindow, _ flags: NSEvent.ModifierFlags = [], held: Bool = false, letters: String = "") throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                       characters: letters, charactersIgnoringModifiers: letters, isARepeat: held, keyCode: code))
    }

    /// The flying poster: where it starts and where it lands, on the pane.
    private func flight(_ window: NSWindow) throws -> (start: CGPoint, end: CGRect) {
        let layer = try XCTUnwrap(PlexFlightPane.of(window)?.layer?.sublayers?.last { $0.animation(forKey: "flight") != nil })
        let group = try XCTUnwrap(layer.animation(forKey: "flight") as? CAAnimationGroup)
        return (try XCTUnwrap((group.animations?.first as? CABasicAnimation)?.fromValue as? NSValue).pointValue, layer.frame)
    }

    private func onPane(_ index: Int, _ grid: PlexWallGrid, _ window: NSWindow) throws -> CGRect {
        try XCTUnwrap(PlexFlightPane.of(window)).convert(try XCTUnwrap(PlexWallSpot.poster(index, on: grid)), from: nil)
    }

    private func anchors(_ view: NSView?) -> [PlexAnchorView] { view.map { ($0 as? PlexAnchorView).map { [$0] } ?? $0.subviews.flatMap { anchors($0) } } ?? [] }

    /// The page's own scroll view.
    private func scroller(_ window: NSWindow) throws -> NSScrollView {
        func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
        return try XCTUnwrap(window.contentView.map(scrolls)?.first { !($0.documentView is PlexWallGrid) && !anchors($0).isEmpty })
    }

    // MARK: 1. The flight

    /// CK15, CK18. The wall gives up its inset under the toolbar while it is hidden: places asked then were 52 points off.
    func testTheFlightStartsAndLandsOnThePoster() async throws {
        let (window, grid, _) = try await wall()
        for (film, shown) in [(8, 8), (30, 40)] {
            if film > 8 {
                grid.scrollToVisible(grid.geometry.frame(shown))
                await pause(0.5)
            }
            let before = try onPane(film, grid, window)
            PlexFlight.shared.pace = 20
            window.navigation.go(to: .film(PlexSample.film(film).id))
            await wait({ PlexFlight.shared.frame != nil }, "the flight")
            XCTAssertTrue(try XCTUnwrap(grid.enclosingScrollView).isHidden)
            XCTAssertEqual(try flight(window).start.y, before.midY, accuracy: 1, "out, film \(film)")
            XCTAssertEqual(try flight(window).start.x, before.midX, accuracy: 1)
            PlexFlight.shared.pace = 1
            PlexFlight.shared.land()
            await pause(0.8)
            PlexFlight.shared.pace = 20
            window.navigation.back()
            await wait({ PlexFlight.shared.frame != nil }, "the flight back")
            let end = try flight(window).end
            await pause(0.8)
            let after = try onPane(film, grid, window)
            XCTAssertEqual(end.midY, after.midY, accuracy: 1, "back, film \(film)")
            XCTAssertEqual(before.midY, after.midY, accuracy: 1, "the wall stands where it stood")
            PlexFlight.shared.pace = 1
            PlexFlight.shared.land()
            await pause(0.4)
        }
    }

    // MARK: 2. A mark

    /// CK01, CK01b.
    func testAMarkStaysWithItsFilmWhenAnArrowIsPressedMeanwhile() async throws {
        let (model, _, _) = await model(6)
        await model.load()
        reports.isHeld = true
        let marking = Task { try? await model.mark(watched: true) }
        await pause(0.1)
        XCTAssertTrue(model.step(1))   // film 7: half watched
        await model.load()
        XCTAssertTrue(model.canResume)
        reports.isHeld = false
        await marking.value
        XCTAssertTrue(model.canResume, "film 7 was not marked")
        XCTAssertEqual(model.title?.watched, .partly(left: 0))
        model.step(-1)
        XCTAssertEqual(model.title?.watched, .yes, "film 6 was")
    }

    // MARK: 3. The list grows

    /// CK02.
    func testTheCountAndTheArrowsFollowAListThatGrows() async throws {
        let (model, catalog, _) = await model(10)
        let version = catalog.version
        XCTAssertEqual(model.position, "11 of 60")
        await store.put(first: (100..<120).map(PlexSample.film))
        await wait({ catalog.version > version }, "the new list")
        XCTAssertEqual(model.position, "31 of 80")
        model.step(1)
        XCTAssertEqual(model.id, PlexSample.film(11).id)
        XCTAssertEqual(model.position, "32 of 80")
    }

    /// CK02b.
    func testTheLookGoesBackToItsPosterInAListThatGrew() async throws {
        let (window, grid, catalog) = try await wall()
        PlexLookOverlay.toggle(PlexSample.film(3), in: window)
        await pause(0.6)
        let version = catalog.version
        await store.put(first: (100..<108).map(PlexSample.film))
        await wait({ catalog.version > version }, "the new list")
        await pause(0.3)
        PlexFlight.shared.pace = 10
        try XCTUnwrap(PlexLookOverlay.current(in: window)).close()
        let now = try onPane(try XCTUnwrap(place(of: PlexSample.film(3).id, in: catalog)), grid, window)
        let end = try flight(window).end
        XCTAssertEqual(end.midX, now.midX, accuracy: 2)
        XCTAssertEqual(end.midY, now.midY, accuracy: 2)
    }

    /// On a wall of what is not watched, a film that is marked as watched leaves the list: no count, but the arrows go on from where it stood.
    func testAFilmThatLeavesItsListKeepsItsNeighbors() async throws {
        let (model, catalog, _) = await model(8, show: .unwatched)
        await model.load()
        let at = try XCTUnwrap(model.index), before = catalog.title(at: at - 1)?.id, after = catalog.title(at: at + 1)?.id, count = catalog.count
        try await model.mark(watched: true)
        await wait({ catalog.count == count - 1 }, "it has left the list")
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertNil(model.position)
        XCTAssertTrue(model.step(1))
        XCTAssertEqual(model.id, after)
        XCTAssertTrue(model.step(-1))
        XCTAssertEqual(model.id, before)
    }

    // MARK: 4, 5. Posters

    /// CK04.
    func testPlayDoesNotWaitForAPosterThatHangs() async throws {
        pictures.postersHang = true
        let (model, _, _) = await model(5)
        var answered = false
        let loading = Task { await model.load { answered = true } }
        await wait({ model.version != nil }, "the file", seconds: 1)
        await wait({ answered }, "the page goes on", seconds: 1)
        XCTAssertNotNil(model.wide)
        XCTAssertNil(model.poster)
        loading.cancel()
        await loading.value
    }

    /// CK17.
    func testThePosterOfTheFilmBeforeIsThrownAway() async throws {
        pictures.latePoster = PlexSample.film(5).picture
        let (model, _, _) = await model(5)
        let first = Task { await model.load() }
        await wait({ pictures.lateAsked == 2 }, "asked once more after the first try failed")
        model.step(1)
        await model.load()
        let right = model.poster
        XCTAssertNotNil(right)
        await first.value
        await pause(0.8)
        XCTAssertFalse(model.poster === pictures.lateImage)
        XCTAssertTrue(model.poster === right)
    }

    /// The wall does not know the poster of a film: it comes with the answer.
    func testAPosterTheWallDoesNotKnowComesWithTheAnswer() async throws {
        let film = PlexSample.film(5)
        let model = PlexFilmModel(desk: desk(), catalog: nil, id: film.id)
        await model.load()
        XCTAssertNotNil(model.poster)
    }

    // MARK: 6. A held arrow

    /// CK03. On the page and in the look: a key that is held down passes films by, and only the one it stops at is asked for.
    func testAHeldArrowAsksOnlyWhereItStops() async throws {
        queries.take(0.02)
        let (window, _, _) = try await wall()
        window.navigation.go(to: .film(PlexSample.film(0).id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page's keys")
        await pause(0.8)
        func hold(_ what: String, _ last: Int) async throws {
            let before = queries.asked.count
            for step in 0..<20 { window.sendEvent(try event(124, window, held: step > 0)); await pause(0.03) }
            // (The film of the first press, which is no repeat, its neighbors at most, and nobody while the key is down.)
            XCTAssertLessThanOrEqual(queries.asked.count - before, 3, what)
            await wait({ queries.asked.dropFirst(before).contains(PlexSample.film(last).id.raw) }, "the film \(what) stopped at")
            await pause(0.5)
            XCTAssertLessThanOrEqual(queries.asked.count - before, 6, what)
        }
        try await hold("the page", 20)
        window.navigation.back()
        await pause(0.6)
        PlexLookOverlay.toggle(PlexSample.film(20), in: window)
        await pause(0.8)
        try await hold("the look", 40)
    }

    // MARK: 7. The look's landing

    /// The panel is under the poster all the way, exactly as large as it, and the poster melts into it before it lands: nothing shows through, and it is done in the time of the flight.
    func testTheLookOpensOutOfThePosterAndClosesIntoIt() async throws {
        let (window, grid, _) = try await wall()
        PlexFlight.shared.pace = 5
        let began = CACurrentMediaTime()
        PlexLookOverlay.toggle(PlexSample.film(3), in: window)
        let look = try XCTUnwrap(PlexLookOverlay.current(in: window)), panel = try XCTUnwrap(look.subviews.last)
        let poster = try XCTUnwrap(PlexFlightPane.of(window)?.layer?.sublayers?.last { $0.animation(forKey: "flight") != nil })
        func parts(_ layer: CALayer?) throws -> [CABasicAnimation] { try XCTUnwrap((layer?.animation(forKey: "flight") as? CAAnimationGroup)?.animations as? [CABasicAnimation]) }
        func place(_ value: Any?) throws -> CGRect {
            // (As Core Animation does it: around the anchor.)
            let layer = try XCTUnwrap(panel.layer), way = CATransform3DGetAffineTransform(try XCTUnwrap(value as? NSValue).caTransform3DValue), home = panel.frame
            let anchor = CGPoint(x: home.minX + layer.anchorPoint.x * home.width, y: home.minY + layer.anchorPoint.y * home.height)
            return home.offsetBy(dx: -anchor.x, dy: -anchor.y).applying(way).offsetBy(dx: anchor.x, dy: anchor.y)
        }
        func melts(_ layer: CALayer?) throws -> CABasicAnimation { try XCTUnwrap(try parts(layer).first { $0.keyPath == "opacity" }) }
        func moves() throws -> CABasicAnimation { try XCTUnwrap(try parts(panel.layer).first { $0.keyPath == "transform" }) }

        XCTAssertEqual(panel.alphaValue, 1, "there from the first moment")
        var end = try melts(poster)
        XCTAssertEqual(end.toValue as? Float, 0)
        XCTAssertEqual(end.beginTime + end.duration, PlexLookOverlay.outTime * 5, accuracy: 0.001, "melted when it lands, not later")
        let cell = try onPane(3, grid, window), from = try place(moves().fromValue)
        XCTAssertEqual(from.midX, cell.midX, accuracy: 1)
        XCTAssertEqual(from.midY, cell.midY, accuracy: 1)
        XCTAssertEqual(from.width, cell.width, accuracy: 1)
        XCTAssertEqual(try place(moves().toValue).width, panel.frame.width, accuracy: 1)
        await wait({ PlexFlight.shared.flying.isEmpty }, "landed")
        XCTAssertLessThan(CACurrentMediaTime() - began, 5 * PlexLookOverlay.outTime + 0.35)
        XCTAssertEqual(panel.alphaValue, 1, "and nothing is left to fade in")
        XCTAssertNil(panel.layer?.animation(forKey: "flight"))

        look.close()
        let flying = try XCTUnwrap(PlexFlightPane.of(window)?.layer?.sublayers?.last { $0.animation(forKey: "flight") != nil })
        end = try melts(flying)
        XCTAssertEqual(end.fromValue as? Float, 0, "the poster comes over the panel, it does not take its place at once")
        XCTAssertEqual(end.beginTime, 0)
        XCTAssertEqual(panel.alphaValue, 1)
        XCTAssertGreaterThanOrEqual(try melts(panel.layer).beginTime, end.duration - 0.001, "the panel goes only when the poster covers it")
        XCTAssertEqual(try place(moves().toValue).midX, cell.midX, accuracy: 1)
        await wait({ look.superview == nil }, "gone")
    }

    // MARK: 8. The chosen file

    /// CK05, PLAN 2.6.
    func testTheChosenVersionIsRememberedUntilTheSignOut() async throws {
        queries.answer { details in
            let first = details.versions[0]
            details.versions.append(PlexVersion(id: 77, index: 1, width: 1920, height: 1080, bitrate: 9_000, videoCodec: "h264", parts: first.parts))
        }
        let (model, _, desk) = await model(5)
        await model.load()
        XCTAssertEqual(model.version?.id, 1)
        model.choose(77)
        model.step(1)
        XCTAssertNil(model.pick, "the choice is that film's")
        await model.load()
        model.step(-1)
        await model.load()
        XCTAssertEqual(model.version?.id, 77)
        XCTAssertEqual(PlexFilmModel(desk: desk, catalog: nil, id: model.id).pick, 77, "in the look and in another window too")
        XCTAssertEqual(PlexPicked.shared.version(desk.server.id, model.id), 77)
        model.choose(1)
        XCTAssertNil(PlexPicked.shared.version(desk.server.id, model.id), "the best one again")
        model.choose(77)
        PlexSeen.shared.forget()
        XCTAssertNil(PlexPicked.shared.version(desk.server.id, model.id), "signed out")
    }

    // MARK: 9. What counts of a mark

    /// CK06, CK06b.
    func testWhatWasSeenBeforeDoesNotUndoAMark() async throws {
        let (model, catalog, desk) = await model(7)   // half watched
        await model.load()
        XCTAssertTrue(model.canResume)
        try await model.mark(watched: true)
        await wait({ catalog.title(at: 7)?.watched == .yes }, "the wall")
        XCTAssertFalse(model.canResume)
        queries.isHeld = true
        model.step(1)
        model.step(-1)
        XCTAssertNotNil(model.details, "seen before")
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume)

        // A mark on the wall, and the look.
        try await catalog.mark([model.id], watched: false, through: reports)
        await wait({ catalog.title(at: 7)?.watched == .no }, "the wall")
        XCTAssertEqual(model.title?.watched, .no, "the page that stands follows the wall")
        XCTAssertEqual(PlexFilmModel(desk: desk, catalog: catalog, id: model.id).title?.watched, .no)
        // Without a wall: what was seen before was put right by the page's own mark.
        XCTAssertEqual(PlexFilmModel(desk: desk, catalog: nil, id: model.id).title?.watched, .yes)
    }

    /// The server's answer is newer than what the wall has known for an hour; an answer from before a mark is not.
    func testTheNewestWordAboutTheMarkCounts() async throws {
        queries.answer { $0.title.watched = .partly(left: 0); $0.title.place = 1_800 }
        let (model, catalog, _) = await model(8)   // not watched, as the wall knows it
        XCTAssertFalse(model.canResume)
        await model.load()
        XCTAssertTrue(model.canResume, "watched on another device meanwhile")
        queries.isHeld = true
        let late = Task { await model.load() }
        await wait({ queries.asked.count == 2 }, "asked again")
        try await model.mark(watched: true)
        await wait({ catalog.title(at: 8)?.watched == .yes }, "the wall")
        queries.isHeld = false
        await late.value
        XCTAssertEqual(model.title?.watched, .yes, "that answer is from before the mark")
    }

    // MARK: 10. After playing

    func testThePageAsksAgainWhenTheServerKnowsWhereTheFilmStopped() async throws {
        let (window, _, _) = try await wall()
        window.navigation.go(to: .film(PlexSample.film(1).id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page")
        await pause(0.8)
        let id = PlexSample.film(1).id.raw, before = queries.asked.filter { $0 == id }.count
        queries.answer { $0.title.watched = .partly(left: 0); $0.title.place = 1_800 }
        NotificationCenter.default.post(name: PlexFilmPage.played, object: nil)
        await wait({ queries.asked.filter { $0 == id }.count == before + 1 }, "asked again")
        await wait({ house.desk.flatMap { PlexSeen.shared.entry(PlexSample.film(1).id, $0) }?.details.title.place == 1_800 }, "the new place")
    }

    // MARK: 11, 17. What can be played

    func testPlayIsOnlyThereForWhatCanBePlayed() async throws {
        queries.isHeld = true
        let (model, _, _) = await model(5)
        let loading = Task { await model.load() }
        await pause(0.1)
        XCTAssertTrue(model.mayStart(isStale: false), "the look does not wait for the server")
        XCTAssertFalse(PlexFilmPage.canPlay(model, isStale: false), "the page says what the file is first")
        XCTAssertFalse(model.mayStart(isStale: true), "a server that sleeps plays nothing")
        queries.isHeld = false
        await loading.value
        XCTAssertTrue(model.mayStart(isStale: false))
        XCTAssertTrue(PlexFilmPage.canPlay(model, isStale: false))
        XCTAssertFalse(PlexFilmPage.canPlay(model, isStale: true))
        queries.answer { $0.versions = [] }
        await model.load()
        XCTAssertFalse(model.mayStart(isStale: false), "the server has no file for it")
        XCTAssertFalse(PlexFilmPage.canPlay(model, isStale: false))
        model.step(1)
        queries.fail(.busy(retryAfter: nil))
        await model.load()
        XCTAssertFalse(model.mayStart(isStale: false), "nothing is on its way any more")
    }

    /// Return on the page and Command-Return in the look, while the server sleeps: no player opens.
    func testNoKeyPlaysWhileTheServerSleeps() async throws {
        let (window, _, _) = try await wall()
        let desk = try XCTUnwrap(house.desk), provider = PlexPlayer.provider
        defer {
            PlexPlayer.provider = provider
            WindowManager.shared.controllers.forEach { $0.window?.close() }
        }
        PlexPlayer.provider = PlexProvider()
        PlexPlayer.provider.connect(PlexLink(server: desk.server.id, client: Task { PlexFakeClient(server: desk.server.id) as any PlexServing }, queries: queries, pictures: pictures, reports: reports))
        let address = PlexItemAddress(server: desk.server.id, item: PlexSample.film(2).id, part: 0)
        window.navigation.go(to: .film(PlexSample.film(2).id))
        await wait({ window.firstResponder is PlexFilmKeyView && PlexSeen.shared.entry(PlexSample.film(2).id, desk) != nil }, "the page")
        house.services.retryWaits = []
        await house.failed(.unreachable(server: "Den Server"), of: desk)
        await wait({ house.isStale }, "it sleeps")
        window.sendEvent(try event(36, window, letters: "\r"))
        XCTAssertTrue(PlexPlayer.provider.items(of: address).isEmpty, "the page")
        window.navigation.back()
        await pause(0.6)
        PlexLookOverlay.toggle(PlexSample.film(2), in: window)
        let look = try XCTUnwrap(PlexLookOverlay.current(in: window))
        look.keyDown(with: try event(36, window, .command, letters: "\r"))
        XCTAssertTrue(PlexPlayer.provider.items(of: address).isEmpty, "the look")
        XCTAssertTrue(PlexLookOverlay.current(in: window) === look, "it stays")
    }

    // MARK: 12. The look and the rest of the window

    func testTheLookClosesWhenTheWindowGoesOn() async throws {
        let (window, _, _) = try await wall()
        func look() async throws {
            PlexLookOverlay.toggle(PlexSample.film(3), in: window)
            await pause(0.5)
            XCTAssertNotNil(PlexLookOverlay.current(in: window))
        }
        // CK08: a search.
        try await look()
        window.sendEvent(try event(3, window, .command, letters: "f"))
        await wait({ PlexLookOverlay.current(in: window) == nil }, "closed by the search")
        XCTAssertTrue(window.firstResponder is NSText, "and the search has the keys")
        window.makeFirstResponder(nil)
        await pause(0.4)
        // Another place.
        try await look()
        window.navigation.go(to: .film(PlexSample.film(9).id))
        await wait({ PlexLookOverlay.current(in: window) == nil }, "closed by another place")
        window.navigation.back()
        await pause(0.6)
        // The page of the sign-in.
        try await look()
        house.startSignIn()
        await wait({ PlexLookOverlay.current(in: window) == nil }, "closed by the page of the sign-in")
    }

    // MARK: 13. The summary

    /// Five lines are kept free before the answer; a longer summary is shown to its end.
    func testTheSummaryIsWholeAndItsRoomIsThereBeforeTheAnswer() async throws {
        let (window, _, _) = try await wall()
        window.setContentSize(PlexWindow.smallestSize)
        await pause(0.6)
        queries.answer { $0.summary = String(repeating: "She crosses the water to a town that remembers her differently than she does. ", count: 5) }
        queries.isHeld = true
        window.navigation.go(to: .film(PlexSample.film(1).id))
        await pause(0.8)
        let scroll = try scroller(window)
        let before = try XCTUnwrap(scroll.documentView).frame.height
        XCTAssertGreaterThan(before, scroll.frame.height, "a page to scroll")
        queries.isHeld = false
        await wait({ house.desk.flatMap { PlexSeen.shared.entry(PlexSample.film(1).id, $0) } != nil }, "the answer")
        await pause(0.4)
        XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height, before, accuracy: 4, "nothing below the summary has moved by a line (16)")

        func height(_ text: String) -> CGFloat { NSHostingController(rootView: PlexSummary(text: text).frame(width: 620)).sizeThatFits(in: CGSize(width: 620, height: 10_000)).height }
        let line = "One line."
        XCTAssertEqual(height(" "), height(line))
        XCTAssertEqual(height([line, line, line, line, line].joined(separator: "\n")), height(line), accuracy: 0.5)
        XCTAssertGreaterThan(height(Array(repeating: line, count: 12).joined(separator: "\n")), 2 * height(line), "twelve lines are twelve lines")
    }

    // MARK: 14. Words over the picture

    /// The title and the count in the toolbar are white: over a white picture they need 4.5 to 1, at the top of the page and where it is scrolled to.
    func testTheTitleCanBeReadOverAWhitePicture() async throws {
        let (model, _, _) = await model(1)
        let white = try XCTUnwrap(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue))
        white.setFillColor(CGColor(gray: 1, alpha: 1))
        white.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        let desk = desk()
        PlexSeen.shared.keep(.init(details: PlexSampleQueries.details(of: PlexSample.film(1)), wide: try XCTUnwrap(white.makeImage())), model.id, desk)
        let shown = PlexFilmModel(desk: desk, catalog: nil, id: model.id)
        XCTAssertNotNil(shown.wide)
        let scroll = PlexFilmScroll()
        /// How well white stands out from the picture, this far below the top of the window.
        func contrast(_ y: Int) throws -> Double {
            let renderer = ImageRenderer(content: PlexFilmPicture(model: shown, scroll: scroll, height: 347).frame(width: 640).background(.black))
            let image = try XCTUnwrap(renderer.cgImage), row = y + Int(scroll.by)
            var pixel: [UInt8] = [0, 0, 0, 0]
            let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: -100, y: row + 1 - image.height, width: image.width, height: image.height))
            let part = Double(pixel[0]) / 255, light = part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
            return 1.05 / (light + 0.05)
        }
        for by in [0, 60, 150] as [CGFloat] {
            scroll.by = by
            for y in [6, 18, 30, 44] { XCTAssertGreaterThan(try contrast(y), 4.5, "\(y) points below the top, scrolled by \(by)") }
        }
        scroll.by = 0
        XCTAssertLessThan(try contrast(110), 1.3, "and the picture is not darkened where nothing stands on it")
    }

    // MARK: 14, 15. A page that was scrolled

    /// CK07. The picture goes along with the page, and the poster flies from where it is seen.
    func testAScrolledPageTakesItsPictureAlongAndGoesBackFromWhereItIs() async throws {
        let (window, _, _) = try await wall()
        window.setContentSize(PlexWindow.smallestSize)
        await pause(0.6)
        window.navigation.go(to: .film(PlexSample.film(0).id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page")
        await pause(0.8)
        let scroll = try scroller(window), poster = try XCTUnwrap(anchors(scroll).first), wide = try XCTUnwrap(anchors(window.contentView).first { $0 !== poster })
        let before = (poster: try XCTUnwrap(poster.place), wide: try XCTUnwrap(wide.place))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        scroll.reflectScrolledClipView(scroll.contentView)
        await pause(0.4)
        let here = try XCTUnwrap(poster.place)
        XCTAssertEqual(here.minY - before.poster.minY, 150, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(wide.place).minY - before.wide.minY, 150, accuracy: 1, "the picture goes along")
        PlexFlight.shared.pace = 20
        window.navigation.back()
        await wait({ PlexFlight.shared.frame != nil }, "the flight")
        XCTAssertEqual(try flight(window).start.y, try XCTUnwrap(PlexFlightPane.of(window)).convert(here, from: nil).midY, accuracy: 2)
    }
}
