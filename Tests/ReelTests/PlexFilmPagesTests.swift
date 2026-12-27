import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// Questions that answer late, or with a fault, as the test says.
private final class PXSlowQueries: PlexQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<String> = []
    private var fault: PlexError?
    let answers = PlexSampleQueries(films: 60)

    func hold(_ id: PlexItemID) { lock.withLock { _ = held.insert(id.raw) } }
    func letGo() { lock.withLock { held = [] } }
    func fail(_ error: PlexError?) { lock.withLock { fault = error } }

    func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
        while lock.withLock({ held.contains(item.raw) }) { try? await Task.sleep(for: .milliseconds(10)) }
        if let fault = lock.withLock({ fault }) { throw fault }
        return try await answers.details(item)
    }

    func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
    func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
    func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
    func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
    func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
}

/// Lane PX-FILM: the look, a film's page, the flight. Invented titles; the only server is the stand-in on 127.0.0.1.
final class PlexFilmPagesTests: PlexHouseCase {
    override func setUp() async throws {
        try await super.setUp()
        PlexSeen.shared.forget()
    }

    override func tearDown() async throws {
        PlexFlight.shared.land()
        PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        PlexSeen.shared.forget()
        try await super.tearDown()
    }

    // MARK: Words

    func testWhatThePageSays() {
        XCTAssertFalse(PlexFilmWords.resumes(place: 5, of: 7_200))
        XCTAssertTrue(PlexFilmWords.resumes(place: 6, of: 7_200))
        XCTAssertFalse(PlexFilmWords.resumes(place: 7_191, of: 7_200), "in the last ten seconds the player starts over, so the button must not say Resume")
        XCTAssertEqual(PlexFilmWords.timeLeft(place: 4_500, of: 7_020), "42 min left")
        XCTAssertEqual(PlexFilmWords.length(7_020), "1 h 57 min")
        XCTAssertEqual(PlexFilmWords.length(.nan), "")
        XCTAssertEqual(PlexFilmWords.position(12, of: 1_204), "12 of 1,204")

        var big = PlexVersion(id: 1, index: 0, width: 3840, height: 1600, bitrate: 62_000, videoCodec: "hevc", bitDepth: 10, range: .dolbyVision, audioCodec: "truehd", audioChannels: 8)
        XCTAssertEqual(PlexFilmWords.quality(big), "4K · HEVC · Dolby Vision")
        XCTAssertEqual(PlexFilmWords.rates(big), "62 Mbps · TrueHD 7.1")
        big.streams = ["eng", "ger", "eng", "fra", "spa"].enumerated().map { PlexVersion.Stream(id: $0.offset, kind: .subtitle, codec: "srt", language: $0.element) }
        XCTAssertEqual(PlexFilmWords.subtitles(big), "Subtitles: English, German, French and 1 more")
        let mac = MediaEngineFacts(decodesAV1: false)
        XCTAssertEqual(PlexFilmWords.promise(big, mac: mac), "Plays the original file. This Mac's media engine decodes it.")
        XCTAssertTrue(PlexFilmWords.promise(PlexVersion(id: 2, index: 1, videoCodec: "mpeg2video"), mac: mac).hasSuffix("in software."))

        var small = big
        (small.width, small.height, small.videoCodec, small.range, small.bitrate) = (1920, 800, "h264", .sdr, 9_800)
        let four = PlexVersion(id: 9, index: 3, width: 3840, height: 2160, videoCodec: "hevc")
        XCTAssertEqual(PlexFilmWords.choice(small, among: [four, small]), "1080p · H.264")
        var other = PlexVersion(id: 3, index: 2, width: 1920, height: 800, bitrate: 4_000, videoCodec: "h264")
        XCTAssertEqual(PlexFilmWords.choice(small, among: [small, other]), "1080p · H.264 · 10 Mbps", "two of one quality are told apart by the data rate")
        other.bitrate = small.bitrate
        XCTAssertEqual(PlexFilmWords.choice(other, among: [small, other]), "1080p · H.264 · 10 Mbps (2)")

        var episode = PlexDetails(title: PlexTitle(id: PlexSample.id(1), kind: .episode, title: "The Long Way", sortTitle: ""))
        episode.episode = PlexEpisodePlace(show: PlexSample.id(2), showTitle: "Northline", season: 2, number: 5)
        XCTAssertEqual(PlexFilmWords.playTitle(episode.title, episode), "Northline · S2 E5 · The Long Way")
    }

    // MARK: The model

    private func model(_ number: Int, queries: PXSlowQueries = PXSlowQueries(), reports: PlexSampleReports = PlexSampleReports(), catalog arranged: Bool = true) async -> (PlexFilmModel, PlexCatalog, PlexDesk) {
        let desk = PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) }
        let catalog = desk.catalog(PlexSample.films)
        if arranged { catalog.arrange(.added, show: .everything) }
        await wait({ catalog.count == 60 || !arranged }, "the catalog")
        // (Newest first: film number 59 stands first.)
        return (PlexFilmModel(desk: desk, catalog: catalog, id: PlexSample.film(number).id), catalog, desk)
    }

    func testTheFirstFrameHasWhatTheWallKnows() async {
        let queries = PXSlowQueries()
        queries.hold(PlexSample.film(58).id)
        let (model, _, _) = await model(58, queries: queries)
        XCTAssertEqual(model.title?.title, PlexSample.film(58).title)
        XCTAssertEqual(model.position, "2 of 60")
        XCTAssertNil(model.details)
        let loading = Task { await model.load() }
        await pause(0.1)
        XCTAssertNil(model.version, "nothing to promise before the server said what the file is")
        queries.letGo()
        await loading.value
        XCTAssertEqual(model.version?.videoCodec, "hevc")
        XCTAssertNotNil(model.wide)
    }

    /// An answer about the film before must not land on the page of the next one.
    func testALateAnswerForAnotherFilmIsThrownAway() async {
        let queries = PXSlowQueries()
        let (model, _, _) = await model(58, queries: queries)
        queries.hold(PlexSample.film(58).id)
        let late = Task { await model.load() }
        await pause(0.1)
        XCTAssertTrue(model.step(1))
        XCTAssertEqual(model.id, PlexSample.film(57).id)
        queries.letGo()
        await late.value
        XCTAssertNil(model.details, "the answer was about the film before")
        await model.load()
        XCTAssertEqual(model.details?.id, PlexSample.film(57).id)
    }

    func testTheWallEndsWhereItEnds() async {
        let (first, _, _) = await model(59)
        XCTAssertFalse(first.step(-1))
        XCTAssertEqual(first.position, "1 of 60")
        let (last, _, _) = await model(0)
        XCTAssertFalse(last.step(1))
        XCTAssertEqual(last.position, "60 of 60")
    }

    func testTheNeighborsAreReadyBeforeTheArrow() async {
        let (model, catalog, desk) = await model(58)
        await model.load()
        model.readyNeighbors()
        let neighbors = [catalog.title(at: 0)!.id, catalog.title(at: 2)!.id]
        await wait({ neighbors.allSatisfy { PlexSeen.shared.entry($0, desk)?.wide != nil } }, "both neighbors, with their wide pictures")
        model.step(1)
        XCTAssertNotNil(model.details, "there in the same frame")
        XCTAssertNotNil(model.wide)
    }

    func testAFilmThatIsGoneAndAServerThatDoesNotAnswer() async {
        let queries = PXSlowQueries()
        let (model, _, _) = await model(58, queries: queries)
        queries.fail(.unreachable(server: "Den Server"))
        await model.load()
        XCTAssertFalse(model.isGone)
        XCTAssertEqual(model.title?.title, PlexSample.film(58).title, "what the wall knows stays")
        queries.fail(.gone)
        await model.load()
        XCTAssertTrue(model.isGone)
    }

    func testAMarkShowsAtOnceAndReachesTheServer() async throws {
        let reports = PlexSampleReports()
        let (model, catalog, _) = await model(58, reports: reports)
        await model.load()
        try await model.mark(watched: true)
        XCTAssertEqual(model.title?.watched, .yes)
        XCTAssertFalse(model.canResume)
        XCTAssertEqual(reports.told, ["watched \(model.id.raw)"])
        await wait({ catalog.title(at: 1)?.watched == .yes }, "the mark on the wall")
    }

    func testAnEpisodeShowsItsStillAndAFilmItsWidePicture() async {
        let (_, _, desk) = await model(58)
        var details = PlexSampleQueries.details(of: PlexSample.film(1))
        XCTAssertEqual(PlexSeen.wideKey(details, desk)?.path, details.wide)
        details.title.kind = .episode
        XCTAssertEqual(PlexSeen.wideKey(details, desk)?.path, details.title.picture)
    }

    // MARK: The chosen file

    /// Film 5 of the stand-in has two files. The one the person chose is the one the server is asked about and the player gets, although
    /// the player would choose the other by itself, and although starting a film forgets which file was played before.
    func testAChoiceOfAFileWinsForThisPlay() async throws {
        let px = try PXPlay(long: false)
        defer { px.end() }
        let item = PlexItemID("100005")!
        let desk = PlexDesk(server: px.server, queries: px.queries, pictures: PlexSamplePictures(), reports: px.reporter) { _ in PlexSampleStore([]) }
        let model = PlexFilmModel(desk: desk, catalog: nil, id: item)
        await model.load()
        let versions = try XCTUnwrap(model.details?.versions)
        XCTAssertEqual(versions.count, 2)
        let best = try XCTUnwrap(model.best)
        let other = try XCTUnwrap(versions.first { $0.id != best.id })
        model.choose(other.id)
        XCTAssertEqual(model.version?.id, other.id)
        let player = px.player()
        PlexFilmPlay.play(model, from: .beginning, in: player)
        await wait({ (try? px.requests("/video/:/transcode/universal/decision").isEmpty) == false }, "the question about the file", seconds: 15)
        let asked = try XCTUnwrap(px.requests("/video/:/transcode/universal/decision").last)
        XCTAssertEqual(asked.query["mediaIndex"], String(other.index))
        await wait({ (try? px.requests(other.parts[0].key).isEmpty) == false }, "the chosen file", seconds: 15)
        XCTAssertTrue(try px.requests(best.parts[0].key).isEmpty)

        // And back to the best one: the choice before must not stick.
        model.choose(best.id)
        XCTAssertNil(model.pick)
        PlexFilmPlay.play(model, from: .beginning, in: player)
        await wait({ (try? px.requests(best.parts[0].key).isEmpty) == false }, "the best file again", seconds: 15)
    }

    // MARK: The window

    private func key(_ code: UInt16, _ window: NSWindow, _ flags: NSEvent.ModifierFlags = [], file: StaticString = #filePath, line: UInt = #line) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                     characters: code == 49 ? " " : "", charactersIgnoringModifiers: code == 49 ? " " : "", isARepeat: false, keyCode: code)
        guard let event else { XCTFail("no event", file: file, line: line); return }
        window.firstResponder?.keyDown(with: event)
    }

    private func wall() async throws -> (PlexWindow, PlexWallGrid, PlexCatalog) {
        let window = try await open(.library("1"))
        let catalog = try XCTUnwrap(house.desk).catalog(try XCTUnwrap(house.libraries.first))
        await wait({ catalog.count == 60 && PlexCommands.wall(in: window.contentView, of: catalog)?.cells.isEmpty == false }, "the wall")
        let grid = try XCTUnwrap(PlexCommands.wall(in: window.contentView, of: catalog))
        // (A poster that is not here yet does not fly.)
        await wait({ grid.missingPictures == 0 }, "the posters", seconds: 30)
        return (window, grid, catalog)
    }

    func testTheLookOverTheWall() async throws {
        let (window, grid, catalog) = try await wall()
        let first = try XCTUnwrap(catalog.title(at: 0))
        window.makeFirstResponder(grid)

        PlexLookOverlay.toggle(first, in: window)
        var look = try XCTUnwrap(PlexLookOverlay.current(in: window))
        XCTAssertTrue(window.firstResponder === look)
        XCTAssertEqual(grid.cursorIndex, 0)
        await wait({ look.model.details != nil }, "the summary")
        XCTAssertLessThanOrEqual(look.panelFrame.width, look.bounds.width * 0.86)

        key(124, window)
        XCTAssertEqual(grid.cursorIndex, 1, "the arrows go on through the wall")
        XCTAssertEqual(look.model.id, catalog.title(at: 1)?.id)
        XCTAssertTrue(PlexLookOverlay.current(in: window) === look, "the panel stays")

        key(49, window)
        XCTAssertNil(PlexLookOverlay.current(in: window), "Space closes it")
        XCTAssertTrue(window.firstResponder === grid, "and the keys are the wall's again")

        PlexLookOverlay.toggle(first, in: window)
        look = try XCTUnwrap(PlexLookOverlay.current(in: window))
        key(53, window)
        XCTAssertNil(PlexLookOverlay.current(in: window), "Escape closes it")

        PlexLookOverlay.toggle(first, in: window)
        look = try XCTUnwrap(PlexLookOverlay.current(in: window))
        let beside = look.convert(NSPoint(x: 8, y: 8), to: nil)
        look.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: beside, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                              eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertNil(PlexLookOverlay.current(in: window), "a click beside it closes it")

        PlexLookOverlay.toggle(first, in: window)
        key(36, window)
        XCTAssertNil(PlexLookOverlay.current(in: window))
        XCTAssertEqual(window.navigation.place, .film(first.id), "Return opens its page")
        XCTAssertEqual(world.reports.told, [], "the look tells the server nothing")
    }

    /// One walk through the page: the flight in, what stays in place when the answer comes, the arrows, and the way back to a wall that
    /// is the same one.
    func testAFilmsPageAndTheWayBack() async throws {
        PlexFlight.shared.reduceMotion = { false }
        PlexFlight.shared.pace = 10
        defer { PlexFlight.shared.pace = 1 }
        let (window, grid, catalog) = try await wall()
        let first = try XCTUnwrap(catalog.title(at: 0))
        window.makeFirstResponder(grid)
        window.navigation.go(to: .film(first.id))
        await wait({ PlexFlight.shared.flying.contains(first.id) }, "the poster in the air", seconds: 30)
        await wait({ PlexFlight.shared.flying.isEmpty }, "the poster at its place", seconds: 30)
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page's keys")
        await wait({ window.subtitle == "1 of 60" }, "the count under the title, not \(window.subtitle)")
        XCTAssertEqual(window.title, first.title)

        key(124, window)
        await wait({ window.subtitle == "2 of 60" }, "the next film, not \(window.subtitle)")
        await wait({ window.title == catalog.title(at: 1)?.title }, "its name")
        XCTAssertEqual(grid.cursorIndex, 1, "the wall beneath goes along")
        XCTAssertEqual(window.navigation.behind.count, 1, "Back still leads to the wall, not to the film before")

        key(53, window)
        await wait({ window.isOnWall }, "the wall, by Escape")
        XCTAssertTrue(PlexCommands.wall(in: window.contentView, of: catalog) === grid, "the wall was never taken apart")
        await wait({ PlexFlight.shared.flying.isEmpty }, "landed", seconds: 30)
        await wait({ grid.cells[1]?.picture.opacity == 1 }, "the poster back in its cell")
        XCTAssertNil(PlexFlightPane.of(window)?.layer?.sublayers?.first { $0.animationKeys()?.contains("flight") == true })
    }

    func testWithReduceMotionNothingFlies() async throws {
        PlexFlight.shared.reduceMotion = { true }
        var done = 0
        let window = try await open(.library("1"))
        let image = PlexSamplePictures.picture("a", size: (20, 30))
        XCTAssertFalse(PlexFlight.shared.fly(PlexSample.id(1), image: image, from: CGRect(x: 0, y: 0, width: 20, height: 30), to: CGRect(x: 100, y: 100, width: 20, height: 30),
                                             in: window, seconds: 1) { done += 1 })
        XCTAssertEqual(done, 1, "what waits for the landing still happens")
        XCTAssertTrue(PlexFlight.shared.flying.isEmpty)
    }

    /// Escape in the middle: the poster turns around from where it is, it does not jump to the page first.
    func testAFlightTurnsAroundFromWhereItIs() async throws {
        PlexFlight.shared.reduceMotion = { false }
        let window = try await open(.library("1"))
        let image = PlexSamplePictures.picture("a", size: (20, 30))
        let (a, b) = (CGRect(x: 40, y: 40, width: 100, height: 150), CGRect(x: 640, y: 440, width: 180, height: 270))
        // Core Animation drops a movement in a window that macOS does not show yet (right after it was opened): begin again until it is kept.
        for _ in 0..<60 {
            PlexFlight.shared.fly(PlexSample.id(1), image: image, from: a, to: b, in: window, seconds: 40)
            await pause(0.1)
            if PlexFlightPane.of(window)?.layer?.sublayers?.last?.animation(forKey: "flight") != nil { break }
            PlexFlight.shared.land()
        }
        await wait({ (PlexFlight.shared.frame?.minX ?? 0) > 60 }, "it is under way", seconds: 30)
        let midway = try XCTUnwrap(PlexFlight.shared.frame)
        XCTAssertGreaterThan(midway.minX, 45)
        XCTAssertLessThan(midway.minX, 600)
        var landed = false
        PlexFlight.shared.fly(PlexSample.id(1), image: image, from: b, to: a, in: window, seconds: 0.3) { landed = true }
        let turned = try XCTUnwrap(PlexFlightPane.of(window)?.layer?.sublayers?.last?.animation(forKey: "flight") as? CAAnimationGroup)
        let start = try XCTUnwrap((turned.animations?.first as? CABasicAnimation)?.fromValue as? NSValue).pointValue
        XCTAssertEqual(start.x, midway.midX, accuracy: 40, "it starts where it was, not at the page")
        await wait({ landed }, "the landing")
        XCTAssertTrue(PlexFlight.shared.flying.isEmpty)
    }

    /// Nothing jumps: the poster stands where it stood before the server answered.
    func testThePosterDoesNotMoveWhenTheAnswerComes() async throws {
        PlexFlight.shared.reduceMotion = { true }
        let slow = PXSlowQueries()
        var services = world.services
        let reports = world.reports
        services.desk = { server, _ in PlexDesk(server: server, queries: slow, pictures: PlexSamplePictures(), reports: reports) { PlexSampleStore(PlexSample.titles(in: $0, films: 60)) } }
        house.services = services
        let (window, _, catalog) = try await wall()
        let first = try XCTUnwrap(catalog.title(at: 0))
        slow.hold(first.id)
        window.navigation.go(to: .film(first.id))
        func anchors(_ view: NSView) -> [CGRect] { (view is PlexAnchorView ? [view.convert(view.bounds, to: nil)] : []) + view.subviews.flatMap(anchors) }
        await wait({ window.contentView.map { anchors($0).count } == 2 }, "poster and wide picture")
        await pause(0.5)
        let before = anchors(try XCTUnwrap(window.contentView))
        slow.letGo()
        await pause(0.8)
        XCTAssertEqual(anchors(try XCTUnwrap(window.contentView)), before)
    }
}
