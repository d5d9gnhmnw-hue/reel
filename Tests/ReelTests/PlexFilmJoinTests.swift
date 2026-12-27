import AppKit
import XCTest
@testable import Reel

/// The film pages with what the join gave them (`navigation.replace`, `provider.pick`, `.plexPlayed` from the house): what the lane alone could not show.
final class PlexFilmJoinTests: PlexHouseCase {
    override func setUp() async throws {
        try await super.setUp()
        PlexSeen.shared.forget()
        PlexFlight.shared.reduceMotion = { true }
    }

    override func tearDown() async throws {
        PlexFlight.shared.reduceMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        try await super.tearDown()
    }

    private func right(_ window: NSWindow) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)))
    }

    /// CK22: after an arrow the window stands at the film that is seen: Open in New Window of the menu bar, Back and Forward.
    func testAfterAnArrowTheWindowMeansTheFilmThatIsSeen() async throws {
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        let catalog = try XCTUnwrap(PlexCommands.catalog(window)), first = try XCTUnwrap(catalog.title(at: 2)), next = try XCTUnwrap(catalog.title(at: 3))
        window.navigation.go(to: .film(first.id))
        await wait({ window.firstResponder is PlexFilmKeyView }, "the page")
        try right(window)
        await wait({ window.title == next.title && window.subtitle == "4 of 60" }, "the next film")
        XCTAssertEqual(window.navigation.place, .film(next.id))
        PlexCommands.openInNewWindow(window)
        let other = try XCTUnwrap(house.windows.last)
        XCTAssertFalse(other === window)
        XCTAssertEqual(other.navigation.place, .film(next.id))
        window.navigation.back()
        await wait({ window.isOnWall }, "the wall")
        window.navigation.forward()
        await wait({ window.title == next.title }, "the film that was seen last, not \(window.title)")
    }

    /// The house says it when the server knows where the film stopped: the page asks again.
    func testAfterPlayingTheHouseTellsThePage() async throws {
        let window = try await open(.library("1"))
        await wait({ PlexCommands.catalog(window)?.count == 60 }, "the wall")
        let desk = try XCTUnwrap(house.desk), film = try XCTUnwrap(PlexCommands.catalog(window)?.title(at: 1))
        window.navigation.go(to: .film(film.id))
        await wait({ PlexSeen.shared.entry(film.id, desk) != nil }, "the page")
        await pause(0.5)
        PlexSeen.shared.forget()
        house.played(on: desk.server.id)
        await wait({ PlexSeen.shared.entry(film.id, desk) != nil }, "asked again")
    }

    /// A choice on the page counts also when the film is started from the wall.
    func testAChosenFilePlaysFromTheWallToo() async throws {
        let px = try PXPlay(long: false)
        defer { px.end() }
        let item = PlexItemID("100005")!
        let desk = PlexDesk(server: px.server, queries: px.queries, pictures: PlexSamplePictures(), reports: px.reporter) { _ in PlexSampleStore([]) }
        let model = PlexFilmModel(desk: desk, catalog: nil, id: item)
        await model.load()
        let best = try XCTUnwrap(model.best), other = try XCTUnwrap(model.details?.versions.first { $0.id != best.id })
        model.choose(other.id)
        PlexPlayer.play([PlexPlayable(item: item, title: "Two Files", duration: 40)], from: .beginning, server: px.server.id, in: px.player())
        await wait({ (try? px.requests("/video/:/transcode/universal/decision").isEmpty) == false }, "the question about the file", seconds: 15)
        XCTAssertEqual(try px.requests("/video/:/transcode/universal/decision").last?.query["mediaIndex"], String(other.index))
        model.choose(best.id)
    }
}
