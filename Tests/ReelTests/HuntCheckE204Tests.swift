import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// 2.0.4, by the checker of lane E204.
@MainActor
final class HuntCheckE204ContinueTests: XCTestCase {
    private var px: PXPlay!

    override func tearDown() {
        px?.end()
        px = nil
    }

    private var film: PlexItemID { PlexItemID("100000")! }
    private func isStarted() throws -> Bool { try px.standIn.get("/hubs/continueWatching/items").items.contains { $0["ratingKey"] as? String == "100000" } }
    private func removals() throws -> Int { try px.requests("/actions/removeFromContinueWatching").count }
    private func takeOut() throws {
        let reporter = px.reporter, item = film
        try PXPlay.finish { try await reporter.takeOutOfContinueWatching(item) }
    }

    private func paused() throws -> PlayerModel {
        px = try PXPlay(long: true)
        let model = px.play(["100000"], from: .beginning)
        model.seek(to: 15)
        K6.spin(1)
        model.pause()
        K6.spin(1)
        XCTAssertTrue(try isStarted(), "not there to begin with")
        return model
    }

    /// Taken out here, gone on with on the television, and only then the paused window here is closed: the television's film stays where it is.
    func testAFilmPlayedOnElsewhereAfterwardStays() throws {
        let model = try paused()
        try takeOut()
        XCTAssertFalse(try isStarted())
        K6.spin(2.2)
        try px.place("100000", 30)
        XCTAssertTrue(try isStarted(), "played on elsewhere: back again")
        K6.spin(1)
        model.close()
        K6.spin(4) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        K6.spin(1.5)
        XCTAssertTrue(try isStarted(), "closing the paused window here took out what is watched elsewhere")
        XCTAssertEqual((try px.item("100000")["viewOffset"] as? NSNumber)?.doubleValue ?? 0, 30_000, accuracy: 1)
    }

    /// Taken out, played on (so it is back), then marked by hand and closed: nothing takes it out once more.
    func testPlayedOnTheRemovalIsForgotten() throws {
        let model = try paused()
        try takeOut()
        K6.spin(0.5)
        model.play()
        K6.spin(1.5)
        model.pause()
        K6.spin(1)
        XCTAssertTrue(try isStarted())
        XCTAssertEqual(try removals(), 1)
        let reporter = px.reporter, item = film
        try PXPlay.finish { try await reporter.mark([item], watched: false, when: Date()) }
        model.close()
        K6.spin(4) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        K6.spin(1)
        XCTAssertEqual(try removals(), 1, "a removal nobody asked for")
    }

    /// The same at the very start of the film, where the place told from here is also the one a mark leaves on the server: only the forgotten note decides.
    func testPlayedOnTheRemovalIsForgottenAtTheStartToo() throws {
        let model = try paused()
        try takeOut()
        K6.spin(0.5)
        model.play()
        K6.spin(1.5)
        model.pause()
        model.seek(to: 0)
        K6.spin(1.5)
        let reporter = px.reporter, item = film
        try PXPlay.finish { try await reporter.mark([item], watched: false, when: Date()) }
        model.close()
        K6.spin(4) { (try? px.standIn.counts().openSessions.isEmpty) == true }
        K6.spin(1)
        XCTAssertEqual(try removals(), 1, "a removal nobody asked for")
    }

    /// Reel quits with the paused film still open.
    func testQuittingLeavesItTakenOut() throws {
        _ = try paused()
        try takeOut()
        K6.spin(0.7)
        px.provider.flush(within: 3)
        XCTAssertFalse(try isStarted())
        XCTAssertEqual(try px.standIn.counts().openSessions, [])
    }
}

/// The panel beside a film that is being opened.
@MainActor
final class HuntCheckE204PanelTests: PlexHouseCase {
    private func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap { self.scroll($0) }.first }

    func testThePanelKeepsItsWidthFromOneFilmToTheNext() async throws {
        let model = PlayerModel(preferences: K6.preferences())
        model.volume = 0
        model.transcript.width = 520
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerRootView(model: model))
        window.orderBack(nil)
        defer { model.close(); window.close() }
        let files = [try PXSeam.fixture("chapters-titled.mkv"), try PXSeam.fixture("chapters-many.mkv"), try PXSeam.fixture("chapters-single.mkv")]
        model.open(files[0], playlist: .explicit(files))
        model.listPanel.isShown = true
        await wait({ model.hasMedia && model.status == .ready }, "the first film", seconds: 15)
        await pause(1)
        let host = try XCTUnwrap(window.contentView)
        func width() -> CGFloat { host.layoutSubtreeIfNeeded(); return scroll(host)?.frame.width ?? -1 }
        let usual = width()
        XCTAssertGreaterThan(usual, 480)
        var seen: [CGFloat] = []
        for _ in 0..<2 {
            model.openNext()
            let end = Date().addingTimeInterval(2)
            while Date() < end {
                seen.append(width())
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        XCTAssertEqual(seen.min() ?? 0, usual, accuracy: 1, "the panel jumps with every film of the list")
        XCTAssertEqual(seen.max() ?? 0, usual, accuracy: 1, "the panel jumps with every film of the list")
    }

    /// A drive that takes its time: the whole wait long.
    func testThePanelKeepsItsWidthWhileADriveIsSlow() async throws {
        let model = PlayerModel(preferences: K6.preferences())
        model.volume = 0
        model.transcript.width = 520
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PlayerRootView(model: model))
        window.orderBack(nil)
        defer { model.close(); window.close() }
        let files = [try PXSeam.fixture("chapters-titled.mkv"), try PXSeam.fixture("chapters-many.mkv")]
        model.open(files[0], playlist: .explicit(files))
        model.listPanel.isShown = true
        await wait({ model.hasMedia && model.status == .ready }, "the first film", seconds: 15)
        await pause(1)
        let host = try XCTUnwrap(window.contentView)
        func width() -> CGFloat { host.layoutSubtreeIfNeeded(); return scroll(host)?.frame.width ?? -1 }
        let usual = width()
        let answer = DriveAnswer<FileLook>(patience: 0) { Date() }
        model.open(files[1], playlist: .explicit(files), word: .pending(answer))
        await pause(0.8)
        XCTAssertEqual(model.status, .loading)
        XCTAssertFalse(model.hasMedia)
        XCTAssertEqual(width(), usual, accuracy: 1, "the panel jumps while the next film is being opened")
        answer.callOff()
    }
}

/// An episode from search, and what was asked for before it.
@MainActor
final class HuntCheckE204SearchTests: PlexHouseCase {
    private final class Queries: PlexQuerying, @unchecked Sendable {
        let answers = PlexSampleQueries(films: 3)
        func libraries() async throws(PlexError) -> [PlexLibrary] { try await answers.libraries() }
        func started(limit: Int) async throws(PlexError) -> [PlexDetails] { [] }
        func newest(in library: PlexLibrary, limit: Int) async throws(PlexError) -> [PlexTitle] { [] }
        func details(_ item: PlexItemID) async throws(PlexError) -> PlexDetails {
            try? await Task.sleep(for: .seconds(1.2))
            var one = PlexDetails(title: HuntCheckE204SearchTests.episode)
            one.episode = PlexEpisodePlace(show: PlexSample.id(3_000_000), showTitle: "Northline", season: 2, number: 5)
            return one
        }
        func episodes(of show: PlexItemID) async throws(PlexError) -> [PlexDetails] { [] }
        func search(_ text: String, in library: PlexLibrary?) async throws(PlexError) -> [PlexTitle] { [] }
    }

    nonisolated static let episode = PlexTitle(id: PlexSample.id(2_000_000), kind: .episode, title: "The Long Way", sortTitle: "Long Way", duration: 2_700)
    private var provider: PlexProvider!
    private var desk: PlexDesk!

    override func setUp() async throws {
        try await super.setUp()
        provider = PlexProvider()
        PlexPlayer.provider = provider
        let queries = Queries()
        desk = PlexDesk(server: PlexSample.server, queries: queries, pictures: PlexSamplePictures(), reports: PlexSampleReports()) { PlexSampleStore(PlexSample.titles(in: $0, films: 3)) }
        provider.connect(PlexLink(server: PlexSample.server.id, client: Task { PXData() as any PlexServing }, queries: queries, pictures: desk.pictures, reports: desk.reports))
    }

    override func tearDown() async throws {
        SourceItems.remove()
        PlexPlayer.provider = .shared
        for controller in WindowManager.shared.controllers { controller.window?.close() }
        try await super.tearDown()
    }

    private var shown: String? { provider.name(PlexItemAddress(server: PlexSample.server.id, item: Self.episode.id, part: 0).url) }

    /// A file on a drive that takes its time was chosen first, the episode after it: the drive's answer within the wait does not call the episode off.
    func testWhatWasAskedForBeforeDoesNotWin() async throws {
        let file = try PXSeam.fixture("chapters-titled.mkv")
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        let answer = DriveAnswer<Int>(patience: 0) { Date() }
        WindowManager.shared.whenAnswered(answer, showing: file, in: model) { _, model in model.open(file) }
        await pause(0.3)
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        await pause(0.4)
        answer.give(1)
        await wait({ shown != nil }, "the episode, which was asked for last", seconds: 4)
    }

    /// The film in another window comes to its end and the next of its list begins by itself.
    func testTheNextFilmOfAListDoesNotCallItOff() async throws {
        let files = [try PXSeam.fixture("chapters-titled.mkv"), try PXSeam.fixture("chapters-many.mkv")]
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        model.open(files[0], playlist: .explicit(files))
        await wait({ model.status == .ready }, "the film", seconds: 15)
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        await pause(0.2)
        model.openingByItself { model.openNext() }
        await wait({ shown != nil }, "the episode", seconds: 4)
    }

    /// The person closes the film in another window meanwhile.
    func testAWindowClosedMeanwhileDoesNotCallItOff() async throws {
        let model = WindowManager.shared.newWindow().model
        model.volume = 0
        model.open(try PXSeam.fixture("chapters-titled.mkv"))
        await wait({ model.status == .ready }, "the film", seconds: 15)
        PlexFind.play(.title(Self.episode), from: .resume, desk: desk)
        await pause(0.2)
        model.windowController?.window?.close()
        await wait({ shown != nil }, "the episode", seconds: 4)
    }
}

/// The wall as its window lays it out: under the toolbar, down to the lower edge.
@MainActor
final class HuntCheckE204WallTests: PlexHouseCase {
    func testTheWallStandsWhereItStood() async throws {
        let titles = (1...40).map { PlexTitle(id: PlexSample.id($0), kind: .show, title: "Show \($0)", sortTitle: "Show \($0)", duration: 0) }
        for quality in [PlexArrangement.Qualities.known, .unknown] {
            let store = E204CheckStore(titles, quality)
            let catalog = PlexCatalog(store: store)
            let desk = PlexDesk(server: PlexSample.server, queries: PlexSampleQueries(films: 3), pictures: PlexSamplePictures(), reports: PlexSampleReports()) { _ in store }
            catalog.arrange(.title, show: .everything, quality: .uhd)
            await wait({ catalog.version > 0 })
            for width in [360.0, 900.0] {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500), styleMask: [.titled, .fullSizeContentView, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.toolbar = NSToolbar(identifier: "E204CHECK")
                let host = NSHostingView(rootView: PlexWall(desk: desk, catalog: catalog, open: { _ in }).ignoresSafeArea(.container, edges: .vertical).frame(maxWidth: .infinity, maxHeight: .infinity))
                window.contentView = host
                window.setContentSize(NSSize(width: width, height: 500))
                window.orderBack(nil)
                await pause(0.4)
                func scroll(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first }
                let found = try XCTUnwrap(scroll(host))
                let frame = found.convert(found.bounds, to: nil)
                XCTAssertEqual(frame, NSRect(x: 0, y: quality == .known ? 0 : 40, width: width, height: quality == .known ? 500 : 460), "\(quality), \(width)")
                XCTAssertGreaterThan(found.contentInsets.top, 0, "it goes on under the toolbar")
                window.close()
            }
        }
    }
}

private actor E204CheckStore: PlexTitleStoring {
    private let titles: [PlexTitle], qualities: PlexArrangement.Qualities
    init(_ titles: [PlexTitle], _ qualities: PlexArrangement.Qualities) { (self.titles, self.qualities) = (titles, qualities) }
    func arranged(_ sort: PlexSort, show: PlexShow) async -> PlexArrangement { await arranged(sort, show: show, quality: nil) }
    func arranged(_ sort: PlexSort, show: PlexShow, quality: PlexQuality?) async -> PlexArrangement {
        var made = PlexArrangement(titles: titles, keys: titles.map { PlexArrangement.folded($0.title) })
        made.qualities = qualities
        return made
    }
    func changes() async -> AsyncStream<Void> { AsyncStream { _ in } }
    func loadAgain() async throws(PlexError) {}
    func set(_ watched: PlexWatched, place: Float, of items: [PlexItemID]) async {}
}
